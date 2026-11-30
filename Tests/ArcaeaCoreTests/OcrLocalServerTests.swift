import Foundation
import Network
import XCTest
@testable import ArcaeaCore

final class OcrLocalServerTests: XCTestCase {
    private let input = Data([137, 80, 78, 71, 13, 10, 26, 10])

    func testWhitelistServesAll9PathsWithExactMimeTypes() async throws {
        let (_, port) = try await runningServer()
        let routes: [(String, String, String?, String?)] = [
            ("/ocr/index.html", "text/html; charset=utf-8", "OCR", "index.html"),
            ("/ocr/recognize.js", "text/javascript; charset=utf-8", "OCR", "recognize.js"),
            ("/ocr/worker.min.js", "text/javascript; charset=utf-8", "OCR", "worker.min.js"),
            ("/ocr/tesseract-core-lstm.wasm.js", "text/javascript; charset=utf-8", "OCR", "tesseract-core-lstm.wasm.js"),
            ("/ocr/eng.traineddata.gz", "application/octet-stream", "OCR", "eng.traineddata.gz"),
            ("/ocr/jpn.traineddata.gz", "application/octet-stream", "OCR", "jpn.traineddata.gz"),
            ("/ocr/web-catalog.json", "application/json; charset=utf-8", "Catalog", "web-catalog.json"),
            ("/ocr/jackets-fp.json", "application/json; charset=utf-8", "OCR", "jackets-fp.json"),
            ("/ocr/input", "application/octet-stream", nil, nil)
        ]

        for (path, mime, directory, filename) in routes {
            let (body, response) = try await request(port: port, path: path)
            XCTAssertEqual(response.statusCode, 200, path)
            XCTAssertEqual(response.value(forHTTPHeaderField: "Content-Type"), mime, path)
            XCTAssertEqual(response.value(forHTTPHeaderField: "Content-Length"), String(body.count), path)
            XCTAssertNil(response.value(forHTTPHeaderField: "Access-Control-Allow-Origin"), path)
            if let directory, let filename {
                let resource = try XCTUnwrap(Bundle.main.url(forResource: filename, withExtension: nil, subdirectory: directory))
                let original = try Data(contentsOf: resource)
                if path == "/ocr/recognize.js" {
                    XCTAssertEqual(body, try OcrScriptSafety.protect(original), path)
                    XCTAssertEqual(original.count, 90_002)
                    XCTAssertEqual(try Data(contentsOf: resource), original)
                } else {
                    XCTAssertEqual(body, original, path)
                }
            } else {
                XCTAssertEqual(body, input)
                XCTAssertEqual(response.value(forHTTPHeaderField: "Cache-Control"), "no-store")
            }
            if path == "/ocr/tesseract-core-lstm.wasm.js" { XCTAssertEqual(body.count, 3_896_484) }
        }
    }

    func testTraineddataNeverSetsContentEncodingGzip() async throws {
        let (_, port) = try await runningServer()

        for path in ["/ocr/eng.traineddata.gz", "/ocr/jpn.traineddata.gz"] {
            let (body, response) = try await request(port: port, path: path)
            XCTAssertEqual(response.statusCode, 200)
            XCTAssertNil(response.value(forHTTPHeaderField: "Content-Encoding"))
            XCTAssertEqual(response.value(forHTTPHeaderField: "Content-Type"), "application/octet-stream")
            XCTAssertEqual(Array(body.prefix(2)), [0x1f, 0x8b])
        }
    }

    func testRejectsQueryStringsNonWhitelistPathsAndPostMethods() async throws {
        let (_, port) = try await runningServer()

        for path in ["/ocr/index.html?x=1", "/ocr/input?", "/ocr/missing.js", "/ocr/", "/index.html", "/ocr/tesseract-LICENSE.md"] {
            let (_, response) = try await request(port: port, path: path)
            XCTAssertEqual(response.statusCode, 404, path)
        }
        let (_, response) = try await request(port: port, path: "/ocr/input", method: "POST")
        XCTAssertEqual(response.statusCode, 405)
        XCTAssertEqual(response.value(forHTTPHeaderField: "Allow"), "GET")
    }

    func testOversizedInputReturns413() async throws {
        let (_, port) = try await runningServer(input: Data(repeating: 0, count: 16 * 1024 * 1024 + 1))

        let (_, response) = try await request(port: port, path: "/ocr/input")

        XCTAssertEqual(response.statusCode, 413)
        XCTAssertEqual(response.value(forHTTPHeaderField: "Cache-Control"), "no-store")
    }

    func testPrefersSyncedWebCatalogOverBundled() async throws {
        let synced = Data("{\"version\":\"synced\"}".utf8)
        let (_, port) = try await runningServer(activeWebCatalog: { synced })

        let (body, response) = try await request(port: port, path: "/ocr/web-catalog.json")

        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(body, synced)
    }

    func testPrefersSyncedJacketsFpOverBundled() async throws {
        let synced = Data("{\"version\":\"synced-jackets\"}".utf8)
        let (_, port) = try await runningServer(activeJacketsFp: { synced })

        let (body, response) = try await request(port: port, path: "/ocr/jackets-fp.json")

        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(body, synced)
    }

    func testRejectsOversizedHeaders() async throws {
        let (_, port) = try await runningServer()

        let (_, response) = try await request(
            port: port, path: "/ocr/input", header: ("X-Large", String(repeating: "a", count: 20_000))
        )

        XCTAssertEqual(response.statusCode, 431)
    }

    func testRepeatedStartStopServesOnlyTheCurrentInput() async throws {
        let server = OcrLocalServer(bundle: .main, activeWebCatalog: { nil }, activeJacketsFp: { nil })
        addTeardownBlock { server.stop() }

        for generation in 0..<5 {
            let current = Data("generation-\(generation)".utf8)
            let port = try await server.start(inputImageData: current)
            XCTAssertGreaterThan(port, 0)
            let (body, response) = try await request(port: port, path: "/ocr/input")
            XCTAssertEqual(response.statusCode, 200)
            XCTAssertEqual(body, current)
            server.stop()
            server.stop()
        }
    }

    func testStartingAgainReplacesThePreviousInput() async throws {
        let (server, _) = try await runningServer()
        let current = Data("replacement".utf8)

        let port = try await server.start(inputImageData: current)
        let (body, response) = try await request(port: port, path: "/ocr/input")

        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(body, current)
    }

    func testCancelledStartupCompletesAndAllowsRestart() async throws {
        let server = OcrLocalServer(bundle: .main, activeWebCatalog: { nil }, activeJacketsFp: { nil })
        addTeardownBlock { server.stop() }
        let finished = expectation(description: "Cancelled startup completes")
        let task = Task {
            defer { finished.fulfill() }
            _ = try? await server.start(inputImageData: input)
        }

        task.cancel()
        server.stop()
        await fulfillment(of: [finished], timeout: 5)
        let port = try await server.start(inputImageData: input)
        let (body, response) = try await request(port: port, path: "/ocr/input")
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(body, input)
    }

    func testConcurrentStartsAndStopsCompleteAllPendingStartups() async throws {
        let server = OcrLocalServer(bundle: .main, activeWebCatalog: { nil }, activeJacketsFp: { nil })
        addTeardownBlock { server.stop() }
        let finished = expectation(description: "Every startup returns or throws")
        finished.expectedFulfillmentCount = 12
        let tasks = (0..<12).map { generation in
            Task {
                defer { finished.fulfill() }
                _ = try? await server.start(inputImageData: Data("generation-\(generation)".utf8))
            }
        }

        for _ in 0..<3 {
            await Task.yield()
            server.stop()
        }
        for task in tasks { task.cancel() }
        await fulfillment(of: [finished], timeout: 5)

        let port = try await server.start(inputImageData: input)
        let (body, response) = try await request(port: port, path: "/ocr/input")
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(body, input)
    }

    func testStopClosesAnInFlightConnection() async throws {
        let (server, port) = try await runningServer()
        let endpointPort = try XCTUnwrap(NWEndpoint.Port(rawValue: port))
        let connection = NWConnection(host: "127.0.0.1", port: endpointPort, using: .tcp)
        defer { connection.cancel() }
        let ready = expectation(description: "Loopback connection becomes ready")
        connection.stateUpdateHandler = { state in
            if case .ready = state { ready.fulfill() }
        }
        connection.start(queue: DispatchQueue(label: "OcrLocalServerTests.client"))
        await fulfillment(of: [ready], timeout: 5)
        connection.send(content: Data("GET /ocr/input HTTP/1.1\r\n".utf8), completion: .contentProcessed { _ in })
        let closed = expectation(description: "Stop closes incomplete HTTP request")
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { _, _, complete, error in
            XCTAssertTrue(complete || error != nil)
            closed.fulfill()
        }

        server.stop()

        await fulfillment(of: [closed], timeout: 5)
    }

    func testStopRejectsAConnectionPendingListenerDelivery() async throws {
        let resourceEntered = expectation(description: "Resource handler holds the listener queue")
        let stopped = expectation(description: "Resource handler stops the server before returning")
        let resourceReleased = DispatchSemaphore(value: 0)
        weak var serverToStop: OcrLocalServer?
        let server = OcrLocalServer(bundle: .main, activeWebCatalog: {
            resourceEntered.fulfill()
            guard resourceReleased.wait(timeout: .now() + 5) == .success else {
                XCTFail("Pending connection was not established before releasing the resource handler")
                return nil
            }
            guard let serverToStop else {
                XCTFail("Server was released before the resource handler could stop it")
                return nil
            }
            serverToStop.stop()
            stopped.fulfill()
            return Data("{}".utf8)
        }, activeJacketsFp: { nil })
        serverToStop = server
        defer {
            resourceReleased.signal()
            server.stop()
        }
        let port = try await server.start(inputImageData: input)
        let requestFinished = expectation(description: "Blocked resource request finishes after stop")
        let resourceRequest = Task {
            defer { requestFinished.fulfill() }
            _ = try? await request(port: port, path: "/ocr/web-catalog.json")
        }
        defer { resourceRequest.cancel() }
        await fulfillment(of: [resourceEntered], timeout: 5)

        let endpointPort = try XCTUnwrap(NWEndpoint.Port(rawValue: port))
        let connection = NWConnection(host: "127.0.0.1", port: endpointPort, using: .tcp)
        defer { connection.cancel() }
        let ready = expectation(description: "Second client connects while listener delivery is blocked")
        connection.stateUpdateHandler = { state in
            if case .ready = state { ready.fulfill() }
        }
        connection.start(queue: DispatchQueue(label: "OcrLocalServerTests.pendingClient"))
        await fulfillment(of: [ready], timeout: 5)
        connection.send(content: Data("GET /ocr/input HTTP/1.1\r\n".utf8), completion: .contentProcessed { _ in })
        let closed = expectation(description: "Stop rejects the pending incomplete HTTP request")
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { _, _, complete, error in
            XCTAssertTrue(complete || error != nil)
            closed.fulfill()
        }

        resourceReleased.signal()

        await fulfillment(of: [stopped, closed, requestFinished], timeout: 5)
    }

    private func runningServer(input suppliedInput: Data? = nil,
                               activeWebCatalog: @escaping () -> Data? = { nil },
                               activeJacketsFp: @escaping () -> Data? = { nil }) async throws -> (OcrLocalServer, UInt16) {
        let server = OcrLocalServer(bundle: .main, activeWebCatalog: activeWebCatalog, activeJacketsFp: activeJacketsFp)
        addTeardownBlock { server.stop() }
        return (server, try await server.start(inputImageData: suppliedInput ?? input))
    }

    private func request(port: UInt16, path: String, method: String = "GET",
                         header: (String, String)? = nil) async throws -> (Data, HTTPURLResponse) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 10
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)\(path)")))
        request.httpMethod = method
        if let header { request.setValue(header.1, forHTTPHeaderField: header.0) }
        let (body, response) = try await session.data(for: request)
        return (body, try XCTUnwrap(response as? HTTPURLResponse))
    }
}
