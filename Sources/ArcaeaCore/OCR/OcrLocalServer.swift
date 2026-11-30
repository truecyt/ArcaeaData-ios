import Foundation
import Network

public final class OcrLocalServer: @unchecked Sendable {
    private let bundle: Bundle
    private let activeWebCatalog: () -> Data?
    private let activeJacketsFp: () -> Data?
    private let lock = NSLock()
    private var currentSession: Session?

    public init(bundle: Bundle, activeWebCatalog: @escaping () -> Data?, activeJacketsFp: @escaping () -> Data?) {
        self.bundle = bundle
        self.activeWebCatalog = activeWebCatalog
        self.activeJacketsFp = activeJacketsFp
    }

    deinit { stop() }

    public func start(inputImageData: Data) async throws -> UInt16 {
        try Task.checkCancellation()
        let session = Session(
            bundle: bundle, activeWebCatalog: activeWebCatalog,
            activeJacketsFp: activeJacketsFp, inputImageData: inputImageData
        )
        replaceSession(with: session)?.stop()
        do {
            let port = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    session.start(continuation)
                }
            } onCancel: {
                session.stop()
            }
            try Task.checkCancellation()
            return port
        } catch {
            removeSession(session)
            session.stop()
            throw error
        }
    }

    public func stop() {
        replaceSession(with: nil)?.stop()
    }

    private func replaceSession(with session: Session?) -> Session? {
        lock.lock()
        defer { lock.unlock() }
        let previous = currentSession
        currentSession = session
        return previous
    }

    private func removeSession(_ session: Session) {
        lock.lock()
        defer { lock.unlock() }
        if currentSession === session { currentSession = nil }
    }

    private final class Session: @unchecked Sendable {
        private struct Resource: Sendable {
            let directory: String
            let filename: String
            let contentType: String
        }

        private static let resources: [String: Resource] = [
            "/ocr/index.html": Resource(directory: "OCR", filename: "index.html", contentType: "text/html; charset=utf-8"),
            "/ocr/recognize.js": Resource(directory: "OCR", filename: "recognize.js", contentType: "text/javascript; charset=utf-8"),
            "/ocr/worker.min.js": Resource(directory: "OCR", filename: "worker.min.js", contentType: "text/javascript; charset=utf-8"),
            "/ocr/tesseract-core-lstm.wasm.js": Resource(
                directory: "OCR", filename: "tesseract-core-lstm.wasm.js", contentType: "text/javascript; charset=utf-8"
            ),
            "/ocr/eng.traineddata.gz": Resource(directory: "OCR", filename: "eng.traineddata.gz", contentType: "application/octet-stream"),
            "/ocr/jpn.traineddata.gz": Resource(directory: "OCR", filename: "jpn.traineddata.gz", contentType: "application/octet-stream"),
            "/ocr/web-catalog.json": Resource(directory: "Catalog", filename: "web-catalog.json", contentType: "application/json; charset=utf-8"),
            "/ocr/jackets-fp.json": Resource(directory: "OCR", filename: "jackets-fp.json", contentType: "application/json; charset=utf-8")
        ]
        private static let maximumHeaderBytes = 16 * 1024
        private static let headerTerminator = Data([13, 10, 13, 10])

        private let bundle: Bundle
        private let activeWebCatalog: () -> Data?
        private let activeJacketsFp: () -> Data?
        private var inputImageData: Data
        private let inputIsOversized: Bool
        private let queue = DispatchQueue(label: "ArcaeaCore.OcrLocalServer", qos: .userInitiated)
        private let queueKey = DispatchSpecificKey<UInt8>()
        private var listener: NWListener?
        private var startup: CheckedContinuation<UInt16, Error>?
        private var startupTimeout: DispatchWorkItem?
        private var clients: [UUID: Client] = [:]
        private var stopped = false

        init(bundle: Bundle, activeWebCatalog: @escaping () -> Data?, activeJacketsFp: @escaping () -> Data?,
             inputImageData: Data) {
            self.bundle = bundle
            self.activeWebCatalog = activeWebCatalog
            self.activeJacketsFp = activeJacketsFp
            let oversized = inputImageData.count > OcrImageNormalizer.maxBytes
            inputIsOversized = oversized
            self.inputImageData = oversized ? Data() : inputImageData
            queue.setSpecific(key: queueKey, value: 1)
        }

        func start(_ continuation: CheckedContinuation<UInt16, Error>) {
            onQueue {
                guard !stopped else { return continuation.resume(throwing: CancellationError()) }
                startup = continuation
                do {
                    let parameters = NWParameters.tcp
                    parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
                    let listener = try NWListener(using: parameters, on: .any)
                    self.listener = listener
                    listener.stateUpdateHandler = { [weak self, weak listener] state in
                        guard let self, let listener, !self.stopped, self.listener === listener else { return }
                        switch state {
                        case .ready:
                            guard let port = listener.port else { return self.shutdown(error: Failure.portUnavailable) }
                            let continuation = self.startup
                            self.startup = nil
                            self.startupTimeout?.cancel()
                            self.startupTimeout = nil
                            continuation?.resume(returning: port.rawValue)
                        case let .failed(error), let .waiting(error): self.shutdown(error: error)
                        case .cancelled: self.shutdown(error: CancellationError())
                        default: break
                        }
                    }
                    listener.newConnectionHandler = { [weak self] connection in
                        guard let self, !self.stopped else { return connection.cancel() }
                        self.accept(connection)
                    }
                    let timeout = DispatchWorkItem { [weak self] in
                        guard let self, self.startup != nil else { return }
                        self.shutdown(error: Failure.startupTimedOut)
                    }
                    startupTimeout = timeout
                    queue.asyncAfter(deadline: .now() + 10, execute: timeout)
                    listener.start(queue: queue)
                } catch {
                    shutdown(error: error)
                }
            }
        }

        func stop() {
            onQueue { shutdown(error: CancellationError()) }
        }

        private func onQueue(_ operation: () -> Void) {
            if DispatchQueue.getSpecific(key: queueKey) != nil { operation() }
            else { queue.sync(execute: operation) }
        }

        private func shutdown(error: Error) {
            guard !stopped else { return }
            stopped = true
            let continuation = startup
            startup = nil
            startupTimeout?.cancel()
            startupTimeout = nil
            listener?.stateUpdateHandler = nil
            listener?.cancel()
            listener = nil
            for client in clients.values {
                client.timeout?.cancel()
                client.connection.stateUpdateHandler = nil
                client.connection.cancel()
            }
            clients.removeAll()
            inputImageData = Data()
            continuation?.resume(throwing: error)
        }

        private func accept(_ connection: NWConnection) {
            let client = Client(connection: connection)
            clients[client.id] = client
            connection.stateUpdateHandler = { [weak self, weak client] state in
                guard let self, let client else { return }
                switch state {
                case .failed, .cancelled: self.close(client)
                default: break
                }
            }
            scheduleTimeout(for: client, after: 10)
            connection.start(queue: queue)
            receive(client)
        }

        private func receive(_ client: Client) {
            guard !stopped, clients[client.id] === client, !client.responding else { return }
            let remaining = Self.maximumHeaderBytes + 1 - client.header.count
            client.connection.receive(minimumIncompleteLength: 1, maximumLength: min(4096, remaining)) {
                [weak self, weak client] data, _, complete, error in
                guard let self, let client, !self.stopped,
                      self.clients[client.id] === client, !client.responding else { return }
                if let data { client.header.append(data) }
                if let terminator = client.header.range(of: Self.headerTerminator) {
                    guard terminator.upperBound <= Self.maximumHeaderBytes else {
                        return self.send(.failure(431, "Request Header Fields Too Large"), to: client)
                    }
                    let header = Data(client.header[..<terminator.lowerBound])
                    return self.send(self.response(for: header), to: client)
                }
                if client.header.count >= Self.maximumHeaderBytes {
                    return self.send(.failure(431, "Request Header Fields Too Large"), to: client)
                }
                if complete || error != nil { return self.close(client) }
                self.receive(client)
            }
        }

        private func response(for data: Data) -> Response {
            guard let header = String(data: data, encoding: .ascii),
                  let requestLine = header.components(separatedBy: "\r\n").first else {
                return .failure(400, "Bad Request")
            }
            let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
            guard parts.count == 3, parts[2] == "HTTP/1.0" || parts[2] == "HTTP/1.1" else {
                return .failure(400, "Bad Request")
            }
            guard parts[0] == "GET" else { return .failure(405, "Method Not Allowed", headers: ["Allow": "GET"]) }
            let path = String(parts[1])
            guard !path.contains("?"), !path.contains("..") else { return .failure(404, "Not Found") }
            if path == "/ocr/input" {
                return Response(
                    status: inputIsOversized ? 413 : 200, reason: inputIsOversized ? "Payload Too Large" : "OK",
                    contentType: "application/octet-stream", body: inputImageData,
                    headers: ["Cache-Control": "no-store"]
                )
            }
            guard let resource = Self.resources[path] else { return .failure(404, "Not Found") }
            let active: Data?
            switch path {
            case "/ocr/web-catalog.json": active = activeWebCatalog()
            case "/ocr/jackets-fp.json": active = activeJacketsFp()
            default: active = nil
            }
            if let active { return Response(contentType: resource.contentType, body: active) }
            guard let url = bundle.url(forResource: resource.filename, withExtension: nil, subdirectory: resource.directory),
                  let body = try? Data(contentsOf: url, options: .mappedIfSafe) else {
                return .failure(500, "Internal Server Error")
            }
            if path == "/ocr/recognize.js" {
                guard let protected = try? OcrScriptSafety.protect(body) else {
                    return .failure(500, "OCR Safety Validation Failed")
                }
                return Response(contentType: resource.contentType, body: protected)
            }
            return Response(contentType: resource.contentType, body: body)
        }

        private func send(_ response: Response, to client: Client) {
            guard !stopped, clients[client.id] === client, !client.responding else { return }
            client.responding = true
            client.header = Data()
            scheduleTimeout(for: client, after: 30)
            var header = "HTTP/1.1 \(response.status) \(response.reason)\r\n"
            header += "Content-Type: \(response.contentType)\r\nContent-Length: \(response.body.count)\r\n"
            header += "Connection: close\r\nX-Content-Type-Options: nosniff\r\n"
            for (name, value) in response.headers { header += "\(name): \(value)\r\n" }
            header += "\r\n"
            var content = Data(header.utf8)
            content.append(response.body)
            client.connection.send(content: content, contentContext: .finalMessage, isComplete: true,
                                   completion: .contentProcessed { [weak self, weak client] _ in
                guard let self, let client else { return }
                self.close(client)
            })
        }

        private func scheduleTimeout(for client: Client, after seconds: Double) {
            client.timeout?.cancel()
            let timeout = DispatchWorkItem { [weak self, weak client] in
                guard let self, let client else { return }
                self.close(client)
            }
            client.timeout = timeout
            queue.asyncAfter(deadline: .now() + seconds, execute: timeout)
        }

        private func close(_ client: Client) {
            guard clients.removeValue(forKey: client.id) != nil else { return }
            client.timeout?.cancel()
            client.connection.stateUpdateHandler = nil
            client.connection.cancel()
        }

        private final class Client: @unchecked Sendable {
            let id = UUID()
            let connection: NWConnection
            var header = Data()
            var responding = false
            var timeout: DispatchWorkItem?

            init(connection: NWConnection) { self.connection = connection }
        }

        private struct Response {
            var status = 200
            var reason = "OK"
            let contentType: String
            let body: Data
            var headers: [String: String] = [:]

            static func failure(_ status: Int, _ reason: String, headers: [String: String] = [:]) -> Response {
                Response(
                    status: status, reason: reason, contentType: "text/plain; charset=utf-8",
                    body: Data(reason.utf8), headers: headers
                )
            }
        }

        private enum Failure: LocalizedError {
            case portUnavailable
            case startupTimedOut

            var errorDescription: String? {
                switch self {
                case .portUnavailable: return "The OCR loopback server did not receive a listening port."
                case .startupTimedOut: return "The OCR loopback server could not start in time."
                }
            }
        }
    }
}
