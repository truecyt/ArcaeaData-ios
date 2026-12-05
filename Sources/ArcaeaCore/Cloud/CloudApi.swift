import Foundation

public struct CloudHttpError: LocalizedError, Equatable, Sendable {
    public let status: Int
    public let loginRequired: Bool
    public let retryAfter: Int?
    public let authorizationExpired: Bool
    public let message: String

    public var errorDescription: String? { message }

    init(status: Int, loginRequired: Bool, retryAfter: Int?, pairing: Bool) {
        self.status = status
        self.loginRequired = loginRequired
        self.retryAfter = retryAfter
        authorizationExpired = status == 401 && !loginRequired && !pairing
        switch status {
        case 401:
            if loginRequired {
                message = "网站入口目前要求登录，暂时无法从 App 访问。"
            } else if pairing {
                message = "网站拒绝了配对请求（401）。"
            } else {
                message = "设备授权已失效，请重新配对。"
            }
        case 403: message = "网站拒绝了此请求（403）。"
        case 404: message = pairing ? "配对码无效、已使用或已过期。" : "找不到该成绩档案。"
        case 409: message = "服务端无法为该档案返回 Best 50。"
        case 429:
            if let retryAfter {
                message = "请求过多，请在 \(retryAfter) 秒后重试。"
            } else {
                message = "请求过多，请稍后重试。"
            }
        default: message = "网页成绩暂时无法读取（HTTP \(status)）。"
        }
    }
}

public actor CloudApi {
    private let configuration: URLSessionConfiguration

    public init(sessionConfiguration: URLSessionConfiguration = .ephemeral) {
        configuration = sessionConfiguration.copy() as! URLSessionConfiguration
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 12
        configuration.waitsForConnectivity = false
    }

    public func pair(_ input: CloudPairing) async throws -> CloudSession {
        let body = try JSONEncoder().encode(RedeemRequest(code: input.code, name: "Arcaea iOS"))
        let data = try await request(api: input.api, endpoint: "/pairings/redeem", body: body)
        let response = try decode(RedeemResponse.self, data: data)
        return try CloudSession(api: input.api, profileId: response.profileId, token: response.token,
                                mode: response.mode ?? .standard, key: response.mode == .e2ee ? input.key : nil,
                                role: response.role ?? "readonly")
    }

    public func fetchPractice(session: CloudSession) async throws -> PracticeSnapshot {
        let data = try await practiceRequest(session: session, method: "GET")
        return try PracticeWire.decodeFetch(data, session: session)
    }

    public func uploadPractice(session: CloudSession, plan: PracticeMergePlan) async throws -> Int64 {
        guard session.canWritePractice else { throw PracticeSyncError.readonly }
        let body = try PracticeWire.encodeUpload(plan, session: session)
        let data = try await practiceRequest(session: session, method: "PUT", body: body)
        return try PracticeWire.decodeSaved(data, requestedRevision: plan.revision)
    }

    private func practiceRequest(session: CloudSession, method: String, body: Data? = nil) async throws -> Data {
        do {
            return try await request(api: session.api, endpoint: "/profiles/\(session.profileId)/practice",
                                     token: session.token, body: body, method: method)
        } catch let error as CloudHttpError {
            switch error.status {
            case 404, 405, 501: throw PracticeSyncError.unsupported(error.status)
            case 401: throw PracticeSyncError.authorizationRequired
            case 403: throw PracticeSyncError.readonly
            case 409: throw PracticeSyncError.revisionConflict
            default: throw error
            }
        }
    }

    public func fetchBest(session: CloudSession, catalog: CloudCatalog) async throws -> CloudResponse {
        let path = "/profiles/\(session.profileId)"
        let unsupported = "网站暂未提供独立通关纪录，当前显示旧版成绩。"
        if session.mode == .standard {
            let data = try await request(api: session.api, endpoint: path + "/b50", token: session.token)
            let response = try decode(StandardResponse.self, data: data)
            guard (0...PracticeSnapshot.maximumRevision).contains(response.revision), response.b50.entries.count <= 50,
                  response.b50.calculated >= 0, response.b50.unavailable >= 0, response.b50.unmatched >= 0 else {
                throw CloudError.invalidResponse
            }
            let matchingCatalog = response.catalogVersion == catalog.version ? catalog : nil
            guard let clears = try await fetchClearRecords(path: path, session: session, catalog: matchingCatalog) else {
                return CloudResponse(revision: response.revision, catalogVersion: response.catalogVersion, best: response.b50, detailNotice: unsupported)
            }
            let scoreData = try await request(api: session.api, endpoint: path + "/scores", token: session.token)
            let scores = try decode(StandardScores.self, data: scoreData)
            guard (0...PracticeSnapshot.maximumRevision).contains(scores.revision), scores.scores.schemaVersion == 1 else { throw CloudError.invalidResponse }
            guard let matchingCatalog else {
                return CloudResponse(revision: response.revision, catalogVersion: response.catalogVersion, best: response.b50,
                                     detailNotice: "网页与设备的曲库版本不同。当前显示网页排名，更新设备曲库后可查看两局明细。")
            }
            let resolved = CloudScores.resolve(charts: matchingCatalog.charts, records: scores.scores.records,
                                               overrides: scores.scores.overrides, clearRecords: clears.charts)
            guard response.revision == scores.revision, response.b50.entries == resolved.best.entries else {
                return CloudResponse(revision: response.revision, catalogVersion: response.catalogVersion, best: response.b50,
                                     detailNotice: "网页排名的成绩或通关纪录与本次明细不一致。请刷新后查看两局。")
            }
            return CloudResponse(revision: response.revision, catalogVersion: response.catalogVersion, best: response.b50,
                                 clearRevision: clears.revision, plays: resolved.plays, historicalClears: resolved.historicalClears)
        }
        guard let key = session.key else { throw CloudError.missingKey }
        let data = try await request(api: session.api, endpoint: path + "/scores", token: session.token)
        let response = try decode(EncryptedResponse.self, data: data)
        guard (1...PracticeSnapshot.maximumRevision).contains(response.revision), response.mode == .e2ee,
              response.encrypted.v == 1, response.encrypted.alg == "AES-256-GCM" else {
            throw CloudError.invalidEncryptedPayload
        }
        let plaintext = try CloudCrypto.decrypt(key: key, revision: response.revision, iv: response.encrypted.iv,
                                                ciphertext: response.encrypted.ciphertext)
        let snapshot = try decode(Snapshot.self, data: plaintext)
        guard snapshot.schemaVersion == 1 else { throw CloudError.invalidEncryptedPayload }
        let clears = try await fetchClearRecords(path: path, session: session, catalog: catalog)
        try Task.checkCancellation()
        let resolved = CloudScores.resolve(charts: catalog.charts, records: snapshot.records,
                                           overrides: snapshot.overrides, clearRecords: clears?.charts)
        return CloudResponse(revision: response.revision, catalogVersion: catalog.version, best: resolved.best,
                             clearRevision: clears?.revision, plays: resolved.plays, historicalClears: resolved.historicalClears,
                             detailNotice: clears == nil ? unsupported : nil)
    }

    private func fetchClearRecords(path: String, session: CloudSession, catalog: CloudCatalog?) async throws -> CloudClearSnapshot? {
        do {
            let data = try await request(api: session.api, endpoint: path + "/clear-records", token: session.token)
            return try CloudClearSnapshot.read(data, session: session, catalog: catalog)
        } catch let error as CloudHttpError where error.status == 404 || error.status == 405 {
            return nil
        } catch is DecodingError {
            throw CloudError.invalidResponse
        }
    }

    private func request(api: String, endpoint: String, token: String? = nil, body: Data? = nil, method: String? = nil) async throws -> Data {
        guard CloudOrigin.isAllowed(api), let url = URL(string: api + endpoint) else { throw CloudError.untrustedOrigin }
        guard configuration.identifier == nil else { throw CloudError.unsupportedSessionConfiguration }
        try Task.checkCancellation()
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.httpMethod = method ?? (body == nil ? "GET" : "POST")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        let result = try await CloudTransfer.fetch(request, configuration: configuration)
        try Task.checkCancellation()
        guard (200...299).contains(result.response.statusCode) else {
            let status = result.response.statusCode
            let failure = try? JSONDecoder().decode(ErrorResponse.self, from: result.data)
            let loginRequired = status == 401 && failure?.error.contains("请先登录") == true
            let retryAfter = result.response.value(forHTTPHeaderField: "Retry-After")
                .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }.flatMap { $0 > 0 ? $0 : nil }
            throw CloudHttpError(status: status, loginRequired: loginRequired, retryAfter: retryAfter,
                                 pairing: endpoint == "/pairings/redeem")
        }
        return result.data
    }

    private func decode<Value: Decodable>(_ type: Value.Type, data: Data) throws -> Value {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw CloudError.invalidResponse
        }
    }

    private struct RedeemRequest: Encodable {
        let code: String
        let name: String
    }

    private struct RedeemResponse: Decodable {
        let profileId: String
        let token: String
        let mode: CloudMode?
        let role: String?
    }

    private struct StandardResponse: Decodable {
        let revision: Int64
        let catalogVersion: String
        let b50: CloudBest
    }

    private struct StandardScores: Decodable {
        let revision: Int64
        let scores: Snapshot
    }

    private struct EncryptedResponse: Decodable {
        let mode: CloudMode
        let revision: Int64
        let encrypted: EncryptedPayload
    }

    private struct EncryptedPayload: Decodable {
        let v: Int
        let alg: String
        let iv: String
        let ciphertext: String
    }

    private struct ErrorResponse: Decodable {
        let error: String
    }

    private struct Snapshot: Decodable {
        let schemaVersion: Int
        let records: [CloudRecord]
        let overrides: [String: CloudManual?]

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            schemaVersion = try values.decode(Int.self, forKey: .schemaVersion)
            records = try values.decode([CloudRecord].self, forKey: .records)
            let changes = try values.nestedContainer(keyedBy: ChartKey.self, forKey: .overrides)
            var overrides: [String: CloudManual?] = [:]
            for key in changes.allKeys {
                let manual = try changes.decodeIfPresent(CloudManual.self, forKey: key)
                overrides.updateValue(manual, forKey: key.stringValue)
            }
            self.overrides = overrides
        }

        private enum CodingKeys: String, CodingKey {
            case schemaVersion, records, overrides
        }

        private struct ChartKey: CodingKey {
            let stringValue: String
            let intValue: Int? = nil

            init?(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { return nil }
        }
    }
}

private final class CloudTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    struct Result {
        let response: HTTPURLResponse
        let data: Data
    }

    private static let byteLimit = 12 * 1024 * 1024
    private let queue = DispatchQueue(label: "dev.chartarchive.arcaea.cloud-transfer")
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var continuation: CheckedContinuation<Result, Error>?
    private var timer: DispatchSourceTimer?
    private var timeoutDeadline: DispatchTime?
    private var response: HTTPURLResponse?
    private var data = Data()
    private var cancelled = false
    private var requestURL: URL?

    static func fetch(_ request: URLRequest, configuration: URLSessionConfiguration) async throws -> Result {
        let transfer = CloudTransfer()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                transfer.start(request, configuration: configuration, continuation: continuation)
            }
        } onCancel: {
            transfer.cancel()
        }
    }

    private func start(_ request: URLRequest, configuration: URLSessionConfiguration,
                       continuation: CheckedContinuation<Result, Error>) {
        queue.async {
            self.continuation = continuation
            guard !self.cancelled else { return self.finish(.failure(CancellationError())) }
            self.requestURL = request.url
            let delegateQueue = OperationQueue()
            delegateQueue.maxConcurrentOperationCount = 1
            delegateQueue.underlyingQueue = self.queue
            let session = URLSession(configuration: configuration, delegate: self, delegateQueue: delegateQueue)
            self.session = session
            let task = session.dataTask(with: request)
            self.task = task
            self.armTimeout(seconds: 8)
            task.resume()
        }
    }

    private func cancel() {
        queue.async {
            self.cancelled = true
            self.finish(.failure(CancellationError()))
        }
    }

    private func armTimeout(seconds: Int) {
        let deadline = DispatchTime.now() + .seconds(seconds)
        timeoutDeadline = deadline
        if let timer {
            timer.schedule(deadline: deadline)
        } else {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: deadline)
            timer.setEventHandler { [weak self] in
                guard let self, let deadline = self.timeoutDeadline, DispatchTime.now() >= deadline else { return }
                self.finish(.failure(URLError(.timedOut)))
            }
            self.timer = timer
            timer.resume()
        }
    }

    private func finish(_ result: Swift.Result<Result, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        timer?.cancel()
        timer = nil
        timeoutDeadline = nil
        task?.cancel()
        task = nil
        session?.invalidateAndCancel()
        session = nil
        response = nil
        data = Data()
        continuation.resume(with: result)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
        finish(.failure(CloudError.redirectRejected))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard continuation != nil else { return completionHandler(.cancel) }
        guard let http = response as? HTTPURLResponse, http.url == requestURL else {
            completionHandler(.cancel)
            return finish(.failure(CloudError.invalidResponse))
        }
        guard !(300...399).contains(http.statusCode) else {
            completionHandler(.cancel)
            return finish(.failure(CloudError.redirectRejected))
        }
        guard http.expectedContentLength <= Int64(Self.byteLimit) else {
            completionHandler(.cancel)
            return finish(.failure(CloudError.responseTooLarge))
        }
        self.response = http
        armTimeout(seconds: 12)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        guard continuation != nil else { return }
        guard chunk.count <= Self.byteLimit - data.count else { return finish(.failure(CloudError.responseTooLarge)) }
        data.append(chunk)
        armTimeout(seconds: 12)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { return finish(.failure(error)) }
        guard let response else { return finish(.failure(CloudError.invalidResponse)) }
        finish(.success(Result(response: response, data: data)))
    }
}
