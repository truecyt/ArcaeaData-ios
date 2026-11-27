import CryptoKit
import Foundation

public enum CatalogSyncOutcome: Equatable, Sendable {
    case notModified
    case upToDate
    case updated(CatalogManifest)
    case failed(String)
}

public struct CatalogSyncStatus: Sendable {
    public let lastCheckedAt: Date?
    public let etag: String?
    public let activeManifest: CatalogManifest?
}

public actor CatalogSync {
    private let packages: CatalogPackageStore
    private let configuration: URLSessionConfiguration

    public init(syncRoot: URL = FilePaths.catalogSyncRoot, sessionConfiguration: URLSessionConfiguration = .ephemeral) {
        packages = CatalogPackageStore(root: syncRoot.standardizedFileURL)
        configuration = sessionConfiguration.copy() as! URLSessionConfiguration
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForResource = 120
    }

    public func status() -> CatalogSyncStatus {
        let active = packages.readActive()
        let receipt = readReceipt()
        return CatalogSyncStatus(lastCheckedAt: receipt?.date, etag: receipt?.etag(for: active),
                                 activeManifest: active?.manifest)
    }

    public func lastSuccessfulCheck() -> Date? {
        readReceipt()?.date
    }

    public func sync(manual: Bool) async -> CatalogSyncOutcome {
        // Actor isolation releases at network awaits. Queue the whole transaction, including manual retries.
        let root = packages.root
        await CatalogSyncGate.shared.acquire(root)
        let outcome: CatalogSyncOutcome
        do {
            outcome = try await check(manual: manual)
        } catch {
            outcome = .failed(error.localizedDescription)
        }
        await CatalogSyncGate.shared.release(root)
        return outcome
    }

    private func check(manual: Bool) async throws -> CatalogSyncOutcome {
        guard configuration.identifier == nil else { throw CatalogSyncError("曲库同步需要前台网络会话。") }
        try packages.prepare()
        let active = packages.readActive()
        let etag = manual ? nil : readReceipt()?.etag(for: active)
        let manifestURL = URL(string: CatalogOrigin.production)!.appendingPathComponent("manifest.json")
        var request = URLRequest(url: manifestURL, timeoutInterval: 15)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        let fetched = try await CatalogTransfer.fetch(request, configuration: configuration)
        if fetched.response.statusCode == 304 {
            guard let active, let etag else { throw CatalogSyncError("服务器返回了无对应本地曲库的 304 响应。") }
            saveReceipt(hash: active.manifestHash, etag: etag)
            return .notModified
        }

        guard let raw = String(data: fetched.data, encoding: .utf8) else { throw CatalogSyncError("曲库清单不是有效的 UTF-8。") }
        let manifest = try CatalogManifestParser.parse(raw)
        let newTag = fetched.response.value(forHTTPHeaderField: "ETag")?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let active, manifest.sameContent(as: active.manifest) {
            saveReceipt(hash: active.manifestHash, etag: newTag)
            return .upToDate
        }

        var staged: [String: URL] = [:]
        defer {
            for file in staged.values { try? FileManager.default.removeItem(at: file) }
        }
        for entry in manifest.entries {
            if let file = staged[entry.sha256] {
                guard packages.verifies(file, against: entry) else { throw CatalogSyncError("曲库清单的重复文件大小不一致。") }
                continue
            }
            if packages.verifies(packages.blob(entry), against: entry) { continue }
            let file = packages.staging.appendingPathComponent(entry.sha256 + ".tmp")
            staged[entry.sha256] = file
            let url = manifestURL.deletingLastPathComponent().appendingPathComponent(entry.path)
            let blobRequest = URLRequest(url: url, timeoutInterval: 20)
            _ = try await CatalogTransfer.fetch(blobRequest, configuration: configuration, entry: entry, file: file)
        }
        _ = try packages.readContents(of: manifest) { staged[$0.sha256] ?? packages.blob($0) }
        try packages.activate(manifest, raw: fetched.data, staged: staged, previous: active?.manifest)
        saveReceipt(hash: CatalogPackageStore.hash(fetched.data), etag: newTag)
        return .updated(manifest)
    }

    private var receiptURL: URL { packages.root.appendingPathComponent("last-check.json") }

    private struct Receipt: Codable {
        let date: Date
        let manifestHash: String
        let entityTag: String?

        func etag(for active: CatalogPackageStore.Active?) -> String? {
            // A crash between the atomic manifest and receipt writes must never validate a different generation.
            guard manifestHash == active?.manifestHash else { return nil }
            return entityTag
        }
    }

    private func readReceipt() -> Receipt? {
        guard let data = try? Data(contentsOf: receiptURL) else { return nil }
        return try? JSONDecoder().decode(Receipt.self, from: data)
    }

    private func saveReceipt(hash: String, etag: String?) {
        let receipt = Receipt(date: Date(), manifestHash: hash, entityTag: etag?.isEmpty == false ? etag : nil)
        // Bookkeeping is recoverable by an unconditional request after a disk failure.
        if let data = try? JSONEncoder().encode(receipt) { try? data.write(to: receiptURL, options: .atomic) }
    }
}

private actor CatalogSyncGate {
    static let shared = CatalogSyncGate()
    private var queues: [URL: [CheckedContinuation<Void, Never>]] = [:]

    func acquire(_ root: URL) async {
        guard queues[root] != nil else {
            queues[root] = []
            return
        }
        await withCheckedContinuation { queues[root, default: []].append($0) }
    }

    func release(_ root: URL) {
        if queues[root]?.isEmpty == false {
            queues[root]?.removeFirst().resume()
        } else {
            queues[root] = nil
        }
    }
}

/// A transfer owns a serial URLSession delegate queue. Chunk callbacks bound both disk writes and manifest memory.
private final class CatalogTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    struct Result {
        let response: HTTPURLResponse
        let data: Data
    }

    private let request: URLRequest
    private let entry: CatalogFileEntry?
    private let file: FileHandle?
    private let limit: Int
    private var response: HTTPURLResponse?
    private var data = Data()
    private var received = 0
    private var digest = SHA256()
    private var failure: Error?
    private var completion: CheckedContinuation<Result, Error>?

    private init(request: URLRequest, entry: CatalogFileEntry?, file: FileHandle?) {
        self.request = request
        self.entry = entry
        self.file = file
        limit = entry?.bytes ?? CatalogManifestParser.byteLimit
    }

    static func fetch(_ request: URLRequest, configuration: URLSessionConfiguration,
                      entry: CatalogFileEntry? = nil, file: URL? = nil) async throws -> Result {
        var handle: FileHandle?
        if let file {
            guard FileManager.default.createFile(atPath: file.path, contents: nil) else {
                throw CatalogSyncError("无法写入曲库暂存文件。")
            }
            try FilePaths.excludeFromBackup(file)
            handle = try FileHandle(forWritingTo: file)
        }
        let transfer = CatalogTransfer(request: request, entry: entry, file: handle)
        return try await withCheckedThrowingContinuation { continuation in
            transfer.completion = continuation
            let session = URLSession(configuration: configuration, delegate: transfer, delegateQueue: nil)
            session.dataTask(with: request).resume()
            session.finishTasksAndInvalidate()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, http.url == request.url else {
            failure = CatalogSyncError("曲库服务器返回了无效的响应地址。")
            return completionHandler(.cancel)
        }
        guard http.statusCode == 200 || (entry == nil && http.statusCode == 304) else {
            failure = CatalogSyncError("曲库服务器返回 HTTP \(http.statusCode)。")
            return completionHandler(.cancel)
        }
        guard http.statusCode == 304 || http.expectedContentLength <= Int64(limit) else {
            failure = CatalogSyncError("曲库文件超过大小限制。")
            return completionHandler(.cancel)
        }
        self.response = http
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        guard failure == nil else { return }
        guard chunk.count <= limit - received else {
            failure = CatalogSyncError("曲库文件超过大小限制。")
            return dataTask.cancel()
        }
        received += chunk.count
        if let file {
            do {
                try file.write(contentsOf: chunk)
                digest.update(data: chunk)
            } catch {
                failure = error
                dataTask.cancel()
            }
        } else {
            data.append(chunk)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        do {
            try file?.close()
            if let error = failure ?? error { throw error }
            guard let response else { throw URLError(.badServerResponse) }
            if let entry {
                guard received == entry.bytes, CatalogPackageStore.hex(digest.finalize()) == entry.sha256 else {
                    throw CatalogSyncError("曲库文件 \(entry.path) 的大小或 SHA-256 校验失败。")
                }
            }
            completion?.resume(returning: Result(response: response, data: data))
        } catch {
            completion?.resume(throwing: error)
        }
        completion = nil
    }
}
