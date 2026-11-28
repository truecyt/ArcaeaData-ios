import ArcaeaCore
import Photos
import SwiftUI
import UIKit

@MainActor
final class OcrFlowCoordinator: ObservableObject {
    enum ImportPicker: String, Identifiable {
        case photos, camera
        var id: String { rawValue }
    }

    enum Theme: String, CaseIterable, Identifiable {
        case auto, standard = "default", arknights
        var id: String { rawValue }
        var label: String {
            switch self {
            case .auto: return "自动判断"
            case .standard: return "默认主题"
            case .arknights: return "明日方舟主题"
            }
        }
    }

    @Published var isPresented = false
    @Published var importPicker: ImportPicker? {
        didSet { if importPicker != nil { isImportPickerPresented = true } }
    }
    @Published private(set) var isImportPickerPresented = false
    @Published var showsFileImporter = false
    @Published private(set) var imported: OcrImportedImage?
    @Published private(set) var displayImage: UIImage?
    @Published var selectedRegion: OcrRegionKind = .score
    @Published var zoom: Float = 1
    @Published private(set) var resetID = 0
    @Published var boxes: [OcrRegionKind: OcrRegionBox] = [:] {
        didSet { persistBoxes() }
    }
    @Published var japanese = true
    @Published var theme: Theme = .auto
    @Published private(set) var isImporting = false
    @Published private(set) var isRecognizing = false
    @Published private(set) var progress = ""
    @Published var resultState: OcrReturnState?
    @Published private(set) var returnState: OcrReturnState?
    @Published private(set) var diagnostics = ""
    @Published var showsOriginal = false
    @Published var showsDiagnostics = false
    @Published private(set) var isExporting = false
    @Published var notice: String?

    private(set) var sessionSnapshot = CatalogSnapshot.empty
    private let store: AppStore
    private let defaults: UserDefaults
    private let runner = OcrWebRunner()
    private var sessionID: UUID?
    private var recognitionID: UUID?
    private var isDismissing = false
    private var pendingSharedImport: (data: Data, name: String)?
    private var importTask: Task<Void, Never>?
    private var recognitionTask: Task<Void, Never>?
    private var exportTask: Task<Void, Never>?
    private weak var presentationWindow: UIWindow?

    var importSessionID: UUID? { sessionID }

    init(store: AppStore, defaults: UserDefaults = .standard) {
        self.store = store
        self.defaults = defaults
        japanese = defaults.object(forKey: "ocr.enableJapanese") as? Bool ?? true
        theme = defaults.string(forKey: "ocr.theme").flatMap(Theme.init(rawValue:)) ?? .auto
    }

    func beginImport() {
        guard store.catalogState == .ready, store.scoresState == .ready else { return }
        if isPresented || isDismissing { return }
        sessionID = UUID()
        sessionSnapshot = store.snapshot
        store.isInOcrFlow = true
        isPresented = true
    }

    func importSharedImage(data: Data, suggestedName: String) {
        guard data.count <= OcrImageNormalizer.maxBytes else {
            notice = "图片超过 16 MB，请压缩或裁剪后重试。"
            return
        }
        pendingSharedImport = (data, suggestedName)
        if isPresented { notice = "已接收分享图片，结束当前导入后打开。" }
        resumePendingImportIfReady()
    }

    func resumePendingImportIfReady() {
        guard !isPresented, !isDismissing, store.catalogState == .ready, store.scoresState == .ready,
              let pending = pendingSharedImport else { return }
        pendingSharedImport = nil
        beginImport()
        importImage(data: pending.data, suggestedName: pending.name)
    }

    func importImage(data: Data, suggestedName: String) {
        guard isPresented, let identifier = sessionID else { return }
        guard data.count <= OcrImageNormalizer.maxBytes else {
            notice = "图片超过 16 MB，请压缩或裁剪后重试。"
            return
        }
        importTask?.cancel()
        importPicker = nil
        resultState = nil
        returnState = nil
        isImporting = true
        importTask = Task { [weak self] in
            do {
                let imported = try await Task.detached(priority: .userInitiated) {
                    try OcrImageNormalizer().importImage(data: data, suggestedName: suggestedName,
                                                        cacheDir: FilePaths.ocrImportsCacheDir, now: Date())
                }.value
                try Task.checkCancellation()
                let display = await Task.detached(priority: .userInitiated) {
                    OcrImageNormalizer().decodeDisplayCGImage(from: imported.fileURL)
                }.value
                try Task.checkCancellation()
                guard let self, self.sessionID == identifier else { return }
                guard let display else {
                    self.notice = "无法读取图片预览，请重新导入。"
                    self.isImporting = false
                    return
                }
                self.imported = imported
                self.displayImage = UIImage(cgImage: display)
                self.boxes = self.restoreBoxes(for: imported)
                self.selectedRegion = .score
                self.zoom = 1
                self.resetID += 1
                self.diagnostics = ""
                self.notice = nil
                self.isImporting = false
                self.importTask = nil
            } catch {
                guard let self, self.sessionID == identifier, !Task.isCancelled else { return }
                self.isImporting = false
                self.notice = error.localizedDescription
                self.importTask = nil
            }
        }
    }

    func importFile(_ url: URL) {
        guard isPresented, let identifier = sessionID else { return }
        importTask?.cancel()
        isImporting = true
        importTask = Task { [weak self] in
            do {
                let data = try await Task.detached(priority: .userInitiated) {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize
                    guard let size, size <= OcrImageNormalizer.maxBytes else {
                        throw OcrImageNormalizer.ImportError.fileTooLarge
                    }
                    let data = try Data(contentsOf: url)
                    guard data.count <= OcrImageNormalizer.maxBytes else {
                        throw OcrImageNormalizer.ImportError.fileTooLarge
                    }
                    return data
                }.value
                try Task.checkCancellation()
                guard let self, self.sessionID == identifier else { return }
                self.importTask = nil
                self.importImage(data: data, suggestedName: url.lastPathComponent)
            } catch {
                guard let self, self.sessionID == identifier, !Task.isCancelled else { return }
                self.isImporting = false
                self.notice = error.localizedDescription
                self.importTask = nil
            }
        }
    }

    func pickerReadStarted(session: UUID?) {
        guard session == sessionID, session != nil else { return }
        importPicker = nil
        isImporting = true
    }

    func importPickerDidDismiss() { isImportPickerPresented = false }

    func pickerReadFinished(_ result: Result<(Data, String), Error>, session: UUID?) {
        guard session == sessionID, session != nil else { return }
        switch result {
        case let .success((data, name)):
            isImporting = false
            importImage(data: data, suggestedName: name)
        case let .failure(error):
            isImporting = false
            notice = error.localizedDescription
        }
    }

    func importClipboard() {
        let pasteboard = UIPasteboard.general
        guard let image = pasteboard.images?.first else {
            notice = pasteboard.hasStrings
                ? "剪贴板里只有文字，没有结算图片。请在游戏分享菜单中点复制后重试，或先把图片保存到相册。"
                : "剪贴板中没有图片。请在游戏分享菜单中点复制后重试，或从相册导入。"
            return
        }
        importUIKitImage(image, suggestedName: "clipboard.jpg")
    }

    func importUIKitImage(_ image: UIImage, suggestedName: String) {
        let pixelWidth = image.cgImage?.width ?? Int(image.size.width * image.scale)
        let pixelHeight = image.cgImage?.height ?? Int(image.size.height * image.scale)
        guard pixelWidth > 0, pixelHeight > 0 else {
            notice = "无法读取图片。"
            return
        }
        let swapsAxes: Bool
        switch image.imageOrientation {
        case .left, .leftMirrored, .right, .rightMirrored: swapsAxes = true
        default: swapsAxes = false
        }
        let size = CGSize(width: CGFloat(swapsAxes ? pixelHeight : pixelWidth),
                          height: CGFloat(swapsAxes ? pixelWidth : pixelHeight))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let upright = UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        guard let data = upright.jpegData(compressionQuality: 0.95) else {
            notice = "无法编码图片。"
            return
        }
        importImage(data: data, suggestedName: suggestedName)
    }

    func setPresentationWindow(_ window: UIWindow?) {
        if let window { presentationWindow = window }
    }

    func resetBoxes() {
        guard let imported else { return }
        boxes = OcrRegionBox.defaultBoxes(width: imported.pixelWidth, height: imported.pixelHeight)
        restoreViewport()
    }

    func restoreViewport() {
        zoom = 1
        resetID += 1
    }

    func openOptions() {
        resultState = .options
    }

    func editRegions(returningTo state: OcrReturnState) {
        returnState = state
        resultState = nil
    }

    func leaveEditor() {
        guard !isRecognizing else { return }
        if let state = returnState {
            returnState = nil
            resultState = state
        } else {
            finish()
        }
    }

    func recognizeRegions() { recognize(regions: boxes) }
    func recognizeAutomatically() { recognize(regions: nil) }

    private func recognize(regions: [OcrRegionKind: OcrRegionBox]?) {
        guard !isRecognizing, let imported, let identifier = sessionID else { return }
        guard let window = presentationWindow, window.windowScene?.activationState == .foregroundActive else {
            resultState = .failure(message: "当前窗口尚未准备好，请返回框选页后重试。")
            return
        }
        defaults.set(japanese, forKey: "ocr.enableJapanese")
        defaults.set(theme.rawValue, forKey: "ocr.theme")
        let snapshot = sessionSnapshot
        let recognition = UUID()
        recognitionID = recognition
        let enableJapanese = japanese
        let selectedTheme = theme.rawValue
        resultState = nil
        returnState = nil
        isRecognizing = true
        progress = "正在准备本地识别…"
        recognitionTask = Task { [weak self] in
            guard let self else { return }
            do {
                let output = try await self.runner.run(imported: imported, snapshot: snapshot, regions: regions,
                                                       theme: selectedTheme, japanese: enableJapanese, window: window) { [weak self] in
                    if self?.recognitionID == recognition { self?.progress = $0 }
                }
                guard self.sessionID == identifier, self.recognitionID == recognition, !Task.isCancelled else { return }
                self.diagnostics = self.buildDiagnostics(imported: imported, mode: regions == nil ? "auto" : "region",
                                                        theme: selectedTheme, japanese: enableJapanese, elapsedMs: output.elapsedMs,
                                                        outcome: output.reading.verification, log: output.reading.debugLog,
                                                        console: output.consoleLines, reading: output.reading)
                self.isRecognizing = false
                self.recognitionID = nil
                self.recognitionTask = nil
                self.resultState = .review(reading: output.reading)
            } catch is CancellationError {
                guard self.sessionID == identifier, self.recognitionID == recognition else { return }
                self.isRecognizing = false
                self.recognitionID = nil
                self.recognitionTask = nil
            } catch {
                guard self.sessionID == identifier, self.recognitionID == recognition, !Task.isCancelled else { return }
                let failure = error as? OcrRunFailure
                self.diagnostics = self.buildDiagnostics(imported: imported, mode: regions == nil ? "auto" : "region",
                                                        theme: selectedTheme, japanese: enableJapanese, elapsedMs: failure?.elapsedMs ?? 0,
                                                        outcome: "error", log: failure?.debugLog ?? error.localizedDescription,
                                                        console: failure?.consoleLines ?? [], reading: nil)
                self.isRecognizing = false
                self.recognitionID = nil
                self.recognitionTask = nil
                self.resultState = .failure(message: error.localizedDescription)
            }
        }
    }

    func cancelRecognition() {
        recognitionID = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        runner.cancel()
        isRecognizing = false
        progress = ""
    }

    func matched(_ reading: OcrReading) -> (song: Song, chart: Chart)? {
        reading.findLocal(songs: sessionSnapshot.songs)
    }

    func editScore(song: Song, chart: Chart, reading: OcrReading?, reviewTitle: String? = nil) {
        let draft = ScoreDraft(reading: reading, notes: chart.notes)
        resultState = draft.returnState(chartId: chart.id, reading: reading, reviewTitle: reviewTitle)
    }

    func scoreEditorActions(chartId: Int, reading: OcrReading?, reviewTitle: String?) -> OcrScoreEditorActions {
        OcrScoreEditorActions(
            showOriginal: { [weak self] _ in self?.showsOriginal = true },
            exportOriginal: { [weak self] _ in self?.exportOriginal() },
            editRegions: { [weak self] draft in
                self?.editRegions(returningTo: draft.returnState(chartId: chartId, reading: reading, reviewTitle: reviewTitle))
            },
            showDiagnostics: { [weak self] _ in self?.showsDiagnostics = true },
            cancel: { [weak self] _ in
                self?.resultState = reading.map { .review(reading: $0) } ?? .failure(message: "已取消手动录分，可重新选择谱面。")
            },
            saved: { [weak self] in self?.finish() }
        )
    }

    func saveVerified(_ reading: OcrReading) {
        guard let match = matched(reading), let verified = reading.verifiedScore(localChart: match.chart) else {
            notice = "成绩尚未通过复核，请手动校对后保存。"
            return
        }
        do {
            try store.saveScore(chart: match.chart, score: verified.value, judgments: verified.judgments, cleared: verified.cleared, source: .ocr)
            finish()
        } catch {
            notice = error.localizedDescription
        }
    }

    func exportOriginal() {
        guard let imported, !isExporting else { return }
        isExporting = true
        let identifier = sessionID
        exportTask = Task { [weak self] in
            let permission = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard let self, self.sessionID == identifier, !Task.isCancelled else { return }
            guard permission == .authorized || permission == .limited else {
                self.isExporting = false
                self.notice = "请在系统设置中允许添加照片后重试。"
                return
            }
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    PHAssetCreationRequest.forAsset().addResource(with: .photo, fileURL: imported.fileURL, options: nil)
                }
                guard self.sessionID == identifier else { return }
                self.notice = "原图已保存到相册。"
            } catch {
                guard self.sessionID == identifier else { return }
                self.notice = "保存失败。\(error.localizedDescription)"
            }
            self.isExporting = false
            self.exportTask = nil
        }
    }

    func finish() {
        if isPresented { isDismissing = true }
        cancelRecognition()
        importTask?.cancel()
        exportTask?.cancel()
        importTask = nil
        exportTask = nil
        sessionID = nil
        importPicker = nil
        showsFileImporter = false
        isImportPickerPresented = false
        resultState = nil
        returnState = nil
        showsOriginal = false
        showsDiagnostics = false
        isImporting = false
        isExporting = false
        notice = nil
        imported = nil
        displayImage = nil
        boxes = [:]
        diagnostics = ""
        presentationWindow = nil
        sessionSnapshot = .empty
        isPresented = false
        store.isInOcrFlow = false
    }

    func presentationDidDismiss() {
        if sessionID != nil { finish() }
        isDismissing = false
        DispatchQueue.main.async { [weak self] in self?.resumePendingImportIfReady() }
    }

    private func restoreBoxes(for image: OcrImportedImage) -> [OcrRegionKind: OcrRegionBox] {
        let initial = OcrRegionBox.defaultBoxes(width: image.pixelWidth, height: image.pixelHeight)
        guard let data = defaults.data(forKey: boxKey(image)),
              let saved = try? JSONDecoder().decode([String: OcrRegionBox].self, from: data) else { return initial }
        return Dictionary(uniqueKeysWithValues: OcrRegionKind.allCases.map { kind in
            (kind, (saved[kind.rawValue] ?? initial[kind]!).clamped())
        })
    }

    private func persistBoxes() {
        guard let imported, boxes.count == OcrRegionKind.allCases.count else { return }
        let saved = Dictionary(uniqueKeysWithValues: boxes.map { ($0.key.rawValue, $0.value.clamped()) })
        if let data = try? JSONEncoder().encode(saved) { defaults.set(data, forKey: boxKey(imported)) }
    }

    private func boxKey(_ image: OcrImportedImage) -> String {
        "ocr.regions." + OcrRegionBox.aspectRatioBucket(width: image.pixelWidth, height: image.pixelHeight)
    }

    private func buildDiagnostics(imported: OcrImportedImage, mode: String, theme: String, japanese: Bool,
                                  elapsedMs: Int64, outcome: String, log: String, console: [String], reading: OcrReading?) -> String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let base = OcrDiagnostics.buildReport(appVersion: version, osVersion: UIDevice.current.systemVersion,
                                              deviceModel: UIDevice.current.model, mode: mode, theme: theme,
                                              japanese: japanese, fileName: imported.fileName, fileBytes: Int64(imported.byteCount),
                                              dimensions: (imported.pixelWidth, imported.pixelHeight), elapsedMs: elapsedMs,
                                              outcome: outcome, jsLog: log, consoleLines: console)
        guard let reading else { return base }
        let match = matched(reading)
        return OcrDiagnostics.appendLocalMapping(baseLog: base, catalogVersion: sessionSnapshot.version,
                                                catalogSynced: sessionSnapshot.synced, reading: reading, matched: match,
                                                verified: match.flatMap { reading.verifiedScore(localChart: $0.chart) })
    }
}
