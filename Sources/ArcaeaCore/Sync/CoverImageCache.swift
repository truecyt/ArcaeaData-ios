import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

public struct PrecacheProgress: Equatable, Sendable {
    public fileprivate(set) var done = 0
    public fileprivate(set) var downloaded = 0
    public let total: Int
    public fileprivate(set) var failedURLs: [String] = []
    public var failed: Int { failedURLs.count }
    public fileprivate(set) var cancelled = false
}

public typealias PrecacheResult = PrecacheProgress

public struct CoverCacheStats: Equatable, Sendable {
    public let fileCount: Int
    public let totalBytes: Int64

    public init(fileCount: Int, totalBytes: Int64) {
        self.fileCount = fileCount
        self.totalBytes = totalBytes
    }
}

public actor CoverImageCache {
    private static let invalidFilenameCharacters = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/\\"))

    private let cacheDirectory: URL
    private let session: URLSession
    private let endpoint: URLComponents?
    public nonisolated let coversBaseUrl: String
    private let redirectPolicy = NoRedirects()
    private let memory = NSCache<NSString, CGImage>()
    private var inFlight: [String: Flight] = [:]
    private var generation = UUID()
    private var retired = false

    private enum Fetch: Sendable {
        case cached(CGImage), fetched(CGImage, persisted: Bool), failed, cancelled
    }

    private struct Flight {
        let id: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<Fetch, Never>]

        func resumeWaiters(with result: Fetch) {
            for waiter in waiters.values { waiter.resume(returning: result) }
        }
    }

    public init(cacheDirectory: URL, session: URLSession, coversBaseUrl: String = CoverIndex.defaultBaseUrl) {
        self.cacheDirectory = cacheDirectory
        self.session = session
        self.coversBaseUrl = coversBaseUrl
        endpoint = CatalogOrigin.allowedCoversBase(coversBaseUrl) ? URLComponents(string: coversBaseUrl) : nil
        memory.countLimit = 128
    }

    public nonisolated func scoped(to baseUrl: String) -> CoverImageCache {
        CoverImageCache(cacheDirectory: cacheDirectory, session: session, coversBaseUrl: baseUrl)
    }

    public func retire() async {
        retired = true
        for flight in cancelFlights().values {
            await flight.task.value
            flight.resumeWaiters(with: .cancelled)
        }
    }

    private func cancelFlights() -> [String: Flight] {
        let flights = inFlight
        inFlight.removeAll()
        for flight in flights.values { flight.task.cancel() }
        return flights
    }

    private func coverFiles() throws -> [URL] {
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(
                at: cacheDirectory, includingPropertiesForKeys: [.fileResourceTypeKey, .fileSizeKey]
            )
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return []
        }
        return files.filter { file in
            file.pathExtension.lowercased() == "webp" &&
                (try? file.resourceValues(forKeys: [.fileResourceTypeKey]).fileResourceType) == .regular
        }
    }

    public func cacheStats() -> CoverCacheStats {
        let files = (try? coverFiles()) ?? []
        var totalBytes: Int64 = 0
        for file in files {
            if let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 {
                totalBytes += min(Int64(size), Int64.max - totalBytes)
            }
        }
        return CoverCacheStats(fileCount: files.count, totalBytes: totalBytes)
    }

    public func clearDiskCache() throws {
        // Invalidate queued workers and thumbnail continuations before removing any files.
        generation = UUID()
        for flight in cancelFlights().values { flight.resumeWaiters(with: .cancelled) }
        memory.removeAllObjects()
        for file in try coverFiles() {
            do {
                try FileManager.default.removeItem(at: file)
            } catch CocoaError.fileNoSuchFile {
                continue
            }
        }
    }

    public func cachedCGImage(for urlString: String) -> CGImage? {
        if let image = memory.object(forKey: urlString as NSString) { return image }
        guard let image = diskImage(for: urlString) else { return nil }
        memory.setObject(image, forKey: urlString as NSString)
        return image
    }

    private func diskImage(for urlString: String) -> CGImage? {
        guard let data = try? Data(contentsOf: diskFileURL(for: urlString), options: .mappedIfSafe) else { return nil }
        return Self.decode(data)
    }

    public func loadCGImage(for urlString: String) async -> CGImage? {
        let generation = self.generation
        let result = await fetch(urlString, requireDisk: false, generation: generation)
        guard generation == self.generation else { return nil }
        switch result {
        case let .cached(image): return image
        case let .fetched(image, _):
            guard !Task.isCancelled else { return nil }
            memory.setObject(image, forKey: urlString as NSString)
            return image
        case .failed, .cancelled: return nil
        }
    }

    public func precache(urls: [String], maxConcurrency: Int = 4,
                         onProgress: @Sendable (PrecacheProgress) -> Void) async -> PrecacheResult {
        let generation = self.generation
        var seen = Set<String>()
        let unique = urls.filter { seen.insert($0).inserted }
        var progress = PrecacheProgress(total: unique.count)
        onProgress(progress)
        var next = unique.makeIterator()
        await withTaskGroup(of: (String, Fetch).self) { group in
            for _ in 0..<min(max(1, maxConcurrency), 4) {
                guard !Task.isCancelled, !retired, let url = next.next() else { break }
                group.addTask { (url, await self.fetch(url, requireDisk: true, generation: generation)) }
            }
            for await (url, result) in group {
                guard generation == self.generation else { break }
                switch result {
                case .cancelled: continue
                case .cached: break
                case .fetched(_, persisted: true): progress.downloaded += 1
                case .fetched(_, persisted: false), .failed: progress.failedURLs.append(url)
                }
                progress.done += 1
                onProgress(progress)
                if !Task.isCancelled, !retired, let url = next.next() {
                    group.addTask { (url, await self.fetch(url, requireDisk: true, generation: generation)) }
                }
            }
        }
        progress.cancelled = Task.isCancelled || retired || generation != self.generation
        return progress
    }

    private func fetch(_ key: String, requireDisk: Bool, generation: UUID) async -> Fetch {
        guard !Task.isCancelled, !retired, generation == self.generation else { return .cancelled }
        guard let url = URL(string: key), isProductionURL(url) else { return .failed }
        if let image = requireDisk ? diskImage(for: key) : cachedCGImage(for: key) { return .cached(image) }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled, !retired, generation == self.generation else {
                    return continuation.resume(returning: .cancelled)
                }
                if inFlight[key] != nil {
                    inFlight[key]?.waiters[waiterID] = continuation
                    return
                }
                let id = UUID()
                let task = Task {
                    let result = await download(url, cacheKey: key)
                    guard inFlight[key]?.id == id, let flight = inFlight.removeValue(forKey: key) else { return }
                    flight.resumeWaiters(with: result)
                }
                inFlight[key] = Flight(id: id, task: task, waiters: [waiterID: continuation])
            }
        } onCancel: {
            Task { await self.cancelWaiter(waiterID, for: key) }
        }
    }

    private func cancelWaiter(_ id: UUID, for key: String) async {
        guard let waiter = inFlight[key]?.waiters.removeValue(forKey: id) else { return }
        if inFlight[key]?.waiters.isEmpty == true, let flight = inFlight.removeValue(forKey: key) {
            flight.task.cancel()
            await flight.task.value
        }
        waiter.resume(returning: .cancelled)
    }

    public func diskFileURL(for urlString: String) -> URL {
        let digest = SHA256.hash(data: Data(urlString.utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined() + ".webp"
        return cacheDirectory.appendingPathComponent(name, isDirectory: false)
    }

    private func download(_ url: URL, cacheKey: String) async -> Fetch {
        // Background sessions automatically follow redirects and cannot enforce this policy.
        guard session.configuration.identifier == nil, !Task.isCancelled else { return .failed }
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        guard let (file, response) = try? await session.download(for: request, delegate: redirectPolicy) else { return .failed }
        defer { try? FileManager.default.removeItem(at: file) }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let responseURL = http.url, responseURL == url, isProductionURL(responseURL),
              !Task.isCancelled, !retired, let data = try? Data(contentsOf: file, options: .mappedIfSafe),
              let image = Self.decode(data) else { return .failed }

        do {
            try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
            try? FilePaths.excludeFromBackup(cacheDirectory)
            try data.write(to: diskFileURL(for: cacheKey), options: .atomic)
            return .fetched(image, persisted: true)
        } catch {
            return .fetched(image, persisted: false)
        }
    }

    private func isProductionURL(_ url: URL) -> Bool {
        guard let endpoint,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == endpoint.scheme,
              components.host?.lowercased() == endpoint.host,
              components.port == nil || components.port == 443,
              components.user == nil, components.password == nil,
              components.percentEncodedQuery == nil, components.percentEncodedFragment == nil else { return false }

        let path = components.percentEncodedPath
        let prefix = endpoint.percentEncodedPath
        // Match the directory before decoding so escaped path separators cannot change its boundary.
        guard path.hasPrefix(prefix),
              let filename = String(path.dropFirst(prefix.count)).removingPercentEncoding,
              filename.count > ".webp".count, filename.lowercased().hasSuffix(".webp"),
              filename.rangeOfCharacter(from: Self.invalidFilenameCharacters) == nil else { return false }
        return true
    }

    private static func decode(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source), type as String == UTType.webP.identifier,
              CGImageSourceGetStatus(source) == .statusComplete else { return nil }
        let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, options),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { return nil }
        return image
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }
}
