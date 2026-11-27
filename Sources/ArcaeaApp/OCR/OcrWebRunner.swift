import ArcaeaCore
import Foundation
import UIKit
import WebKit

struct OcrRunOutput {
    let reading: OcrReading
    let consoleLines: [String]
    let elapsedMs: Int64
}

struct OcrRunFailure: LocalizedError {
    let message: String
    let debugLog: String
    let consoleLines: [String]
    let elapsedMs: Int64
    var errorDescription: String? { message }
}

@MainActor
final class OcrWebRunner: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    private var server: OcrLocalServer?
    private var webView: WKWebView?
    private var continuation: CheckedContinuation<OcrRunOutput, Error>?
    private var startupTask: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?
    private var sessionID: UUID?
    private var port: UInt16?
    private var invocation = ""
    private var invoked = false
    private var isPolling = false
    private var consoleLines: [String] = []
    private var consoleCharacters = 0
    private var startedAt = Date()
    private var progress: (String) -> Void = { _ in }

    func run(imported: OcrImportedImage, snapshot: CatalogSnapshot, regions: [OcrRegionKind: OcrRegionBox]?,
             theme: String, japanese: Bool, window: UIWindow, progress: @escaping (String) -> Void) async throws -> OcrRunOutput {
        guard continuation == nil else {
            throw OcrRunFailure(message: "已有识别任务正在运行。", debugLog: "", consoleLines: [], elapsedMs: 0)
        }
        try Task.checkCancellation()
        let identifier = UUID()
        let regionsJSON = try regions.map { try jsonString(OcrRegionBox.toJson($0)) }
        let themeJSON = try jsonString(theme)
        let japaneseJSON = japanese ? "true" : "false"
        invocation = regionsJSON.map { "void window.recognizeRegions(\($0), \(japaneseJSON));" }
            ?? "void window.recognize(\(themeJSON), \(japaneseJSON));"
        startedAt = Date()
        consoleLines = []
        consoleCharacters = 0
        invoked = false
        isPolling = false
        self.progress = progress
        sessionID = identifier
        let webCatalog = snapshot.webCatalogData
        let jackets = snapshot.jacketsFpData
        let localServer = OcrLocalServer(bundle: .main, activeWebCatalog: { webCatalog }, activeJacketsFp: { jackets })
        server = localServer
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { pending in
                continuation = pending
                timeoutTask = Task { [weak self] in
                    do { try await Task.sleep(nanoseconds: 180_000_000_000) } catch { return }
                    guard let self, self.sessionID == identifier else { return }
                    self.fail("识别超过 180 秒，请调整选框后重试。")
                }
                startupTask = Task { [weak self, weak window] in
                    do {
                        let data = try await Task.detached(priority: .userInitiated) {
                            let attributes = try imported.fileURL.resourceValues(forKeys: [.fileSizeKey])
                            guard let fileSize = attributes.fileSize, fileSize <= OcrImageNormalizer.maxBytes else {
                                throw OcrImageNormalizer.ImportError.fileTooLarge
                            }
                            let bytes = try Data(contentsOf: imported.fileURL)
                            guard bytes.count <= OcrImageNormalizer.maxBytes else {
                                throw OcrImageNormalizer.ImportError.fileTooLarge
                            }
                            return bytes
                        }.value
                        try Task.checkCancellation()
                        let listeningPort = try await localServer.start(inputImageData: data)
                        try Task.checkCancellation()
                        guard let self, self.sessionID == identifier else {
                            localServer.stop()
                            return
                        }
                        guard let window, window.windowScene?.activationState == .foregroundActive,
                              window.rootViewController != nil else {
                            self.fail("当前窗口尚未准备好，请返回框选页后重试。")
                            return
                        }
                        self.port = listeningPort
                        self.attachWebView(to: window, port: listeningPort)
                    } catch {
                        guard let self, self.sessionID == identifier else { return }
                        if error is CancellationError { self.cancel() }
                        else { self.fail(error.localizedDescription) }
                    }
                }
            }
        } onCancel: { [weak self] in
            Task { @MainActor in
                guard self?.sessionID == identifier else { return }
                self?.cancel()
            }
        }
    }

    func cancel() {
        complete(.failure(CancellationError()))
    }

    private func attachWebView(to window: UIWindow, port: UInt16) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.userContentController.add(self, name: "ocrConsole")
        let script = """
        (() => {
            for (const level of ['log', 'warn', 'error']) {
                const original = console[level].bind(console);
                console[level] = (...values) => {
                    original(...values);
                    try {
                        const text = values.map(value => {
                            if (typeof value === 'string') return value;
                            try { return JSON.stringify(value) ?? String(value); }
                            catch (_) { return String(value); }
                        }).join(' ');
                        window.webkit.messageHandlers.ocrConsole.postMessage({level, text});
                    } catch (_) {}
                };
            }
        })();
        """
        configuration.userContentController.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart,
                                                                      forMainFrameOnly: false))
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: configuration)
        view.alpha = 0.01
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        view.accessibilityElementsHidden = true
        view.navigationDelegate = self
        window.addSubview(view)
        webView = view
        guard let url = URL(string: "http://127.0.0.1:\(port)/ocr/index.html") else {
            fail("无法建立本机识别地址。")
            return
        }
        view.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 180))
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard self.webView === webView, isAllowed(navigationAction.request.url),
              navigationAction.request.httpMethod == "GET" else {
            decisionHandler(.cancel)
            if self.webView === webView { fail("识别页面尝试访问不允许的地址。") }
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        guard self.webView === webView, isAllowed(navigationResponse.response.url) else {
            decisionHandler(.cancel)
            if self.webView === webView { fail("识别页面返回了不允许的地址。") }
            return
        }
        if let response = navigationResponse.response as? HTTPURLResponse, response.statusCode >= 400 {
            decisionHandler(.cancel)
            fail("无法加载本地识别页面（HTTP \(response.statusCode)）。")
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard self.webView === webView, !invoked, let identifier = sessionID else { return }
        invoked = true
        webView.evaluateJavaScript(invocation) { [weak self, weak webView] _, error in
            guard let self, let webView, self.webView === webView, self.sessionID == identifier else { return }
            if let error { self.fail("无法启动识别。\(error.localizedDescription)") }
        }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 250_000_000) } catch { return }
                guard self?.sessionID == identifier else { return }
                self?.pollState(session: identifier)
            }
        }
    }

    private func pollState(session: UUID) {
        guard !isPolling, let webView else { return }
        isPolling = true
        webView.evaluateJavaScript("JSON.stringify(window.ocrState ?? null)") { [weak self, weak webView] value, error in
            guard let self, let webView, self.webView === webView, self.sessionID == session else { return }
            self.isPolling = false
            if let error {
                self.fail("无法读取识别进度。\(error.localizedDescription)")
                return
            }
            do { try self.consume(value) }
            catch { self.fail("无法读取识别结果。\(error.localizedDescription)") }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if self.webView === webView { fail("本地识别页面加载失败。\(error.localizedDescription)") }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if self.webView === webView { fail("本地识别页面无法连接。\(error.localizedDescription)") }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if self.webView === webView { fail("识别引擎已被系统终止，请关闭其他应用后重试。") }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "ocrConsole", let view = webView,
              message.webView === view, message.frameInfo.isMainFrame,
              let body = message.body as? [String: Any], let text = body["text"] as? String,
              consoleCharacters < OcrDiagnostics.maxLogChars else { return }
        let level = body["level"] as? String ?? "log"
        let line = OcrDiagnostics.clampLog("[\(level)] \(text)")
        consoleLines.append(line)
        consoleCharacters += line.utf16.count
    }

    private func consume(_ value: Any?) throws {
        guard let raw = value as? String, let data = raw.data(using: .utf8),
              let state = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? [String: Any] else { return }
        if let result = state["result"] as? [String: Any] {
            let reading = try OcrReading.read(json: result)
            complete(.success(OcrRunOutput(reading: reading, consoleLines: consoleLines, elapsedMs: elapsedMs)))
        } else if let message = state["error"] as? String {
            fail(message, debugLog: state["debugLog"] as? String ?? "")
        } else if let message = state["progress"] as? String {
            progress(message)
        }
    }

    private func isAllowed(_ url: URL?) -> Bool {
        guard let url, let port, url.scheme == "http", url.host == "127.0.0.1", url.port == Int(port),
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else { return false }
        return ["/ocr/index.html", "/ocr/recognize.js", "/ocr/worker.min.js", "/ocr/tesseract-core-lstm.wasm.js",
                "/ocr/eng.traineddata.gz", "/ocr/jpn.traineddata.gz", "/ocr/web-catalog.json",
                "/ocr/jackets-fp.json", "/ocr/input"].contains(url.path)
    }

    private func fail(_ message: String, debugLog: String = "") {
        complete(.failure(OcrRunFailure(message: message, debugLog: debugLog, consoleLines: consoleLines,
                                       elapsedMs: elapsedMs)))
    }

    private var elapsedMs: Int64 { Int64(Date().timeIntervalSince(startedAt) * 1000) }

    private func complete(_ result: Result<OcrRunOutput, Error>) {
        let pending = continuation
        continuation = nil
        sessionID = nil
        startupTask?.cancel()
        timeoutTask?.cancel()
        pollTask?.cancel()
        startupTask = nil
        timeoutTask = nil
        pollTask = nil
        isPolling = false
        let view = webView
        webView = nil
        view?.navigationDelegate = nil
        view?.configuration.userContentController.removeScriptMessageHandler(forName: "ocrConsole")
        view?.configuration.userContentController.removeAllUserScripts()
        view?.stopLoading()
        view?.removeFromSuperview()
        server?.stop()
        server = nil
        port = nil
        invocation = ""
        consoleLines = []
        progress = { _ in }
        pending?.resume(with: result)
    }

    private func jsonString(_ value: Any) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys])
        guard let string = String(data: data, encoding: .utf8) else {
            throw OcrRunFailure(message: "无法编码识别参数。", debugLog: "", consoleLines: [], elapsedMs: 0)
        }
        return string
    }
}
