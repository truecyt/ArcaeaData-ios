import ArcaeaCore
import Photos
import SwiftUI
import UIKit

@MainActor
final class OcrFlowCoordinator: ObservableObject {
    struct ScoreEditorIdentity: Hashable {
        let batchID: UUID?
        let itemID: UUID?
        let chartID: Int
    }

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
        didSet {
            if importPicker != nil {
                captureSelection()
                isImportPickerPresented = true
            }
        }
    }
    @Published private(set) var isImportPickerPresented = false
    @Published var showsFileImporter = false {
        didSet { if showsFileImporter { captureSelection() } }
    }
    @Published private(set) var imported: OcrImportedImage? {
        didSet { fieldPreview = nil }
    }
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
    @Published var resultState: OcrReturnState? {
        didSet { reviewID = UUID() }
    }
    private(set) var reviewID = UUID()
    @Published private(set) var returnState: OcrReturnState?
    @Published private(set) var diagnostics = ""
    @Published var showsOriginal = false
    @Published var showsDiagnostics = false
    @Published var fieldPreview: OcrFieldPreviewRequest?
    @Published private(set) var isExporting = false
    @Published var notice: String?
    @Published private(set) var batch: OcrBatch? {
        didSet {
            if batch?.id != oldValue?.id { rowReviews.removeAll() }
            else if let batch, rowReviews.count > batch.items.count {
                let ids = Set(batch.items.map(\.id))
                rowReviews = rowReviews.filter { ids.contains($0.key) }
            }
        }
    }
    @Published private(set) var activeBatchItemID: UUID? {
        didSet { fieldPreview = nil }
    }
    @Published private(set) var isBatchBusy = false
    @Published private(set) var batchProgress: OcrBatchProgress?
    @Published private(set) var batchQueueNeedsRetry = false
    typealias BatchRecognizer = @MainActor (OcrImportedImage, @escaping (String) -> Void) async throws -> OcrRunOutput
    private let batchRecognizer: BatchRecognizer?
    private var queueTask: Task<Void, Never>?
    private var queueID: UUID?
    private var pendingQueueResult: (batchID: UUID, previous: OcrBatchItem, result: OcrBatchItem)?
    private var rowReviews: [UUID: (item: OcrBatchItem, review: OcrBatchRowReview)] = [:]
    private var reviewCharts: [Int: Chart] = [:]
    @Published var restoreBatchItemID: UUID?
    @Published var showsBatchList = true
    private var batchSession: OcrBatchSession?
    private let batchRoot: URL
    private var batchWrites: Task<Void, Error>?
    private var batchGeneration = UUID()
    private var applyingBatchItem = false
    private var batchWriteError: Error?
    private var editingBatchItem: OcrBatchItem?
    private var isStagingBatchItem = false
    private var returnsToOverview = false
    private var selectionContext: (session: UUID?, batch: UUID?, generation: UUID)?

    var batchEditable: Bool { batch?.status == .paused || batch?.status == .running }
    var batchSelectionLimit: Int { max(1, 20 - (batchEditable ? (batch?.items.count ?? 0) : 0)) }

    private(set) var sessionSnapshot = CatalogSnapshot.empty
    private let store: AppStore
    private let defaults: UserDefaults
    private let runner = OcrWebRunner()
    private var sessionID: UUID?
    private var recognitionID: UUID?
    private var isDismissing = false
    private var pendingSharedImport: (data: Data, name: String)?
    private var importTask: Task<Void, Never>?
    private var uiImageEncodingID: UUID?
    private var recognitionTask: Task<Void, Never>?
    private var exportTask: Task<Void, Never>?
    private weak var presentationWindow: UIWindow?

    var importSessionID: UUID? { sessionID }

    init(store: AppStore, defaults: UserDefaults = .standard, batchRoot: URL = FilePaths.ocrBatchesRoot,
         batchRecognizer: BatchRecognizer? = nil) {
        self.store = store
        self.defaults = defaults
        self.batchRoot = batchRoot
        self.batchRecognizer = batchRecognizer
        japanese = defaults.object(forKey: "ocr.enableJapanese") as? Bool ?? true
        theme = defaults.string(forKey: "ocr.theme").flatMap(Theme.init(rawValue:)) ?? .auto
    }

    func beginImport() {
        guard store.catalogState == .ready, store.scoresState == .ready else { return }
        if isPresented || isDismissing { return }
        sessionID = UUID()
        showsBatchList = true
        sessionSnapshot = store.snapshot
        reviewCharts = Dictionary(uniqueKeysWithValues: sessionSnapshot.songs.flatMap(\.charts).map { ($0.id, $0) })
        rowReviews.removeAll()
        store.isInOcrFlow = true
        isPresented = true
        enqueueBatchWrite { [weak self] in
            guard let self else { return }
            let session = try self.durableBatchSession()
            self.batch = try await session.load()
            try self.store.refreshLocalState()
        }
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
        guard isPresented, batchProgress == nil, let identifier = sessionID else { return }
        guard !isBatchBusy, batchProgress == nil, !isImporting, activeBatchItemID == nil else { return }
        guard data.count <= OcrImageNormalizer.maxBytes else {
            notice = "图片超过 16 MB，请压缩或裁剪后重试。"
            return
        }
        importTask?.cancel()
        fieldPreview = nil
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
        guard isPresented, batchProgress == nil, let identifier = sessionID else { return }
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
                    let data = try OcrBoundedFile.read(url, maximumBytes: OcrImageNormalizer.maxBytes)
                    guard data.count <= OcrImageNormalizer.maxBytes else {
                        throw OcrImageNormalizer.ImportError.fileTooLarge
                    }
                    return data
                }.value
                try Task.checkCancellation()
                guard let self, self.sessionID == identifier else { return }
                self.importTask = nil
                self.isImporting = false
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

    private func captureSelection() {
        selectionContext = (sessionID, batch?.id, batchGeneration)
    }

    func selectionIsCurrent(session: UUID?) -> Bool {
        guard let context = selectionContext else { return false }
        return session != nil && context.session == session && context.session == sessionID &&
            context.batch == batch?.id && context.generation == batchGeneration
    }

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
        guard isPresented, let identifier = sessionID, !isBatchBusy, batchProgress == nil, !isImporting, activeBatchItemID == nil else { return }
        let scaledWidth = image.size.width * image.scale
        let scaledHeight = image.size.height * image.scale
        guard scaledWidth.isFinite, scaledHeight.isFinite,
              scaledWidth > 0, scaledHeight > 0,
              scaledWidth <= CGFloat(OcrImageNormalizer.maxPixelEdge),
              scaledHeight <= CGFloat(OcrImageNormalizer.maxPixelEdge) else {
            notice = OcrImageNormalizer.ImportError.tooManyPixels.localizedDescription
            return
        }
        let pixelWidth = image.cgImage?.width ?? Int(image.size.width * image.scale)
        let pixelHeight = image.cgImage?.height ?? Int(image.size.height * image.scale)
        do { try Self.validateImageDimensions(width: pixelWidth, height: pixelHeight) }
        catch { notice = error.localizedDescription; return }
        let swapsAxes: Bool
        switch image.imageOrientation {
        case .left, .leftMirrored, .right, .rightMirrored: swapsAxes = true
        default: swapsAxes = false
        }
        let size = CGSize(width: CGFloat(swapsAxes ? pixelHeight : pixelWidth),
                          height: CGFloat(swapsAxes ? pixelWidth : pixelHeight))
        let generation = batchGeneration
        let batchID = batch?.id
        let itemID = activeBatchItemID
        let encodingID = UUID()
        importTask?.cancel()
        uiImageEncodingID = encodingID
        fieldPreview = nil
        isImporting = true
        importTask = Task { [weak self] in
            do {
                let data = try await OcrUIKitImageEncoder.encode(image, size: size)
                try Task.checkCancellation()
                guard let self, self.sessionID == identifier, self.uiImageEncodingID == encodingID else { return }
                self.uiImageEncodingID = nil
                self.isImporting = false
                self.importTask = nil
                guard self.batchGeneration == generation, self.batch?.id == batchID,
                      self.activeBatchItemID == itemID else { return }
                self.importImage(data: data, suggestedName: suggestedName)
            } catch {
                guard let self, self.sessionID == identifier, self.uiImageEncodingID == encodingID,
                      !Task.isCancelled else { return }
                self.uiImageEncodingID = nil
                self.isImporting = false
                self.importTask = nil
                guard self.batchGeneration == generation, self.batch?.id == batchID,
                      self.activeBatchItemID == itemID else { return }
                self.notice = error.localizedDescription
            }
        }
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
        fieldPreview = nil
        returnState = state
        resultState = nil
        persistBatchItem(draft: state)
    }

    func leaveEditor() {
        guard !isRecognizing else { return }
        if activeBatchItemID != nil {
            runBatchAction { try await self.returnToBatchList() }
            return
        }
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
        fieldPreview = nil
        guard let window = presentationWindow, window.windowScene?.activationState == .foregroundActive else {
            resultState = .failure(message: "当前窗口尚未准备好，请返回框选页后重试。")
            return
        }
        defaults.set(japanese, forKey: "ocr.enableJapanese")
        defaults.set(theme.rawValue, forKey: "ocr.theme")
        let snapshot = sessionSnapshot
        let recognition = UUID()
        let batchIdentifier = batch?.id
        let itemIdentifier = activeBatchItemID
        let generation = batchGeneration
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
                try await self.waitForBatchWrites()
                if self.activeBatchItemID != nil {
                    try await self.persistCurrentBatchItem(status: .processing)
                }
                guard self.recognitionID == recognition, !Task.isCancelled else { return }
                let output = try await OcrRecognitionPipeline.run(imported: imported, snapshot: snapshot, regions: regions,
                                                       theme: selectedTheme, japanese: enableJapanese, window: window,
                                                       runner: self.runner) { [weak self] in
                    if self?.recognitionID == recognition { self?.progress = $0 }
                }
                guard self.sessionID == identifier, self.recognitionID == recognition, !Task.isCancelled,
                      self.batch?.id == batchIdentifier, self.activeBatchItemID == itemIdentifier,
                      self.batchGeneration == generation else { return }
                self.diagnostics = self.buildDiagnostics(imported: imported, mode: regions == nil ? "auto" : "region",
                                                        theme: selectedTheme, japanese: enableJapanese, elapsedMs: output.elapsedMs,
                                                        outcome: output.reading.verification, log: output.reading.debugLog,
                                                        console: output.consoleLines, reading: output.reading)
                self.isRecognizing = false
                self.recognitionID = nil
                self.recognitionTask = nil
                self.resultState = .review(reading: output.reading)
                self.persistBatchItem(draft: .review(reading: output.reading), reading: output.reading, status: .review)
            } catch is CancellationError {
                guard self.sessionID == identifier, self.recognitionID == recognition,
                      self.batch?.id == batchIdentifier, self.activeBatchItemID == itemIdentifier,
                      self.batchGeneration == generation else { return }
                self.isRecognizing = false
                self.recognitionID = nil
                self.recognitionTask = nil
            } catch {
                guard self.sessionID == identifier, self.recognitionID == recognition, !Task.isCancelled,
                      self.batch?.id == batchIdentifier, self.activeBatchItemID == itemIdentifier,
                      self.batchGeneration == generation else { return }
                let failure = error as? OcrRunFailure
                self.diagnostics = self.buildDiagnostics(imported: imported, mode: regions == nil ? "auto" : "region",
                                                        theme: selectedTheme, japanese: enableJapanese, elapsedMs: failure?.elapsedMs ?? 0,
                                                        outcome: "error", log: failure?.debugLog ?? error.localizedDescription,
                                                        console: failure?.consoleLines ?? [], reading: nil)
                self.isRecognizing = false
                self.recognitionID = nil
                self.recognitionTask = nil
                self.resultState = .failure(message: error.localizedDescription)
                self.persistBatchItem(status: .failed, error: error.localizedDescription)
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
        persistBatchItem(draft: resultState)
    }

    func scoreEditorIdentity(chartID: Int) -> ScoreEditorIdentity {
        ScoreEditorIdentity(batchID: activeBatchItemID == nil ? nil : batch?.id,
                            itemID: activeBatchItemID, chartID: chartID)
    }

    func scoreEditorActions(chartId: Int, reading: OcrReading?, reviewTitle: String?) -> OcrScoreEditorActions {
        let identifier = sessionID
        let batchID = batch?.id
        let itemID = activeBatchItemID
        let fileURL = imported?.fileURL
        var actions = OcrScoreEditorActions(
            showOriginal: { [weak self] _ in self?.showsOriginal = true },
            exportOriginal: { [weak self] _ in self?.exportOriginal() },
            editRegions: { [weak self] draft in
                self?.editRegions(returningTo: draft.returnState(chartId: chartId, reading: reading, reviewTitle: reviewTitle))
            },
            showDiagnostics: { [weak self] _ in self?.showsDiagnostics = true },
            cancel: { [weak self] draft in
                self?.persistBatchItem(draft: draft.returnState(chartId: chartId, reading: reading, reviewTitle: reviewTitle))
                self?.resultState = reading.map { .review(reading: $0) } ?? .failure(message: "已取消手动录分，可重新选择谱面。")
            },
            saved: { [weak self] in self?.finish() }
        )
        if let itemID = activeBatchItemID, let batchID = batch?.id {
            actions = OcrScoreEditorActions(showOriginal: actions.showOriginal, exportOriginal: actions.exportOriginal,
                editRegions: actions.editRegions, showDiagnostics: actions.showDiagnostics, cancel: actions.cancel,
                saved: {})
            actions.draftChanged = { [weak self] draft in
                guard let self, self.activeBatchItemID == itemID, self.batch?.id == batchID else { return }
                self.persistBatchItem(draft: draft.returnState(chartId: chartId, reading: reading, reviewTitle: reviewTitle))
            }
            actions.stage = { [weak self] value, draft in
                guard let self, self.activeBatchItemID == itemID, self.batch?.id == batchID else {
                    throw OcrBatchStore.Failure.invalidItem
                }
                try await self.stageBatchScore(chartID: chartId, value: value,
                    draft: draft.returnState(chartId: chartId, reading: reading, reviewTitle: reviewTitle))
            }
        }
        actions.evidence = reading?.evidence
        actions.showField = { [weak self] field, draft in
            guard let self, self.sessionID == identifier, self.batch?.id == batchID,
                  self.activeBatchItemID == itemID, self.imported?.fileURL == fileURL else { return }
            self.persistBatchItem(draft: draft.returnState(chartId: chartId, reading: reading, reviewTitle: reviewTitle))
            self.showFieldPreview(field, reading: reading)
        }
        return actions
    }

    func showFieldPreview(_ field: OcrRegionKind, reading: OcrReading?) {
        guard let sessionID else { return }
        guard let imported else {
            notice = "原图暂不可用，请从批次清单重选原图后再查看局部。"
            return
        }
        let nativeBox = reading?.evidence?.regions[field]
        guard let box = nativeBox ?? boxes[field] else { return }
        fieldPreview = OcrFieldPreviewRequest(sessionID: sessionID, batchID: batch?.id,
            itemID: activeBatchItemID, fileURL: imported.fileURL, field: field,
            box: box.clamped(), usesNativeRegion: nativeBox != nil)
    }

    func confirmSummary(_ reading: OcrReading, reviewID: UUID) {
        guard isPresented, sessionID != nil, !isBatchBusy, !isRecognizing, !isImporting, !isExporting,
              self.reviewID == reviewID, resultState == .review(reading: reading) else { return }
        let summary = reading.reviewSummary(songs: sessionSnapshot.songs)
        guard let match = summary.match, let score = summary.score else {
            notice = summary.issues.map(\.description).joined(separator: "\n")
            return
        }
        do {
            if activeBatchItemID != nil {
                runBatchAction {
                    guard self.reviewID == reviewID else { return }
                    try await self.stageBatchScore(chartID: match.chart.id, value: score,
                        draft: .review(reading: reading), expectedReview: reviewID)
                }
                return
            }
            try store.saveScore(chart: match.chart, score: score.value, judgments: score.judgments, cleared: score.cleared, source: .ocr)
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
        if (activeBatchItemID != nil || batchProgress != nil), batchEditable, !isBatchBusy {
            runBatchAction { try await self.pauseBatch(dismiss: true) }
            return
        }
        guard !isBatchBusy, !isImporting || uiImageEncodingID != nil else { return }
        if isPresented { isDismissing = true }
        cancelRecognition()
        importTask?.cancel()
        exportTask?.cancel()
        importTask = nil
        uiImageEncodingID = nil
        exportTask = nil
        sessionID = nil
        selectionContext = nil
        importPicker = nil
        showsFileImporter = false
        isImportPickerPresented = false
        resultState = nil
        returnState = nil
        showsOriginal = false
        showsDiagnostics = false
        fieldPreview = nil
        isImporting = false
        isExporting = false
        notice = nil
        imported = nil
        displayImage = nil
        boxes = [:]
        diagnostics = ""
        presentationWindow = nil
        sessionSnapshot = .empty
        reviewCharts.removeAll()
        rowReviews.removeAll()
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
        if activeBatchItemID != nil {
            if !applyingBatchItem { persistBatchItem() }
            return
        }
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

    static func validateImageDimensions(width: Int, height: Int) throws {
        guard width > 0, height > 0, width <= OcrImageNormalizer.maxPixelEdge,
              height <= OcrImageNormalizer.maxPixelEdge,
              width <= OcrImageNormalizer.maxPixelCount / height else {
            throw OcrImageNormalizer.ImportError.tooManyPixels
        }
    }

    private func durableBatchSession() throws -> OcrBatchSession {
        if let batchSession { return batchSession }
        let session = try OcrBatchSession(root: batchRoot, databaseURL: store.scoresDatabaseURL)
        batchSession = session
        return session
    }

    func enqueueBatchWrite(_ operation: @escaping @MainActor () async throws -> Void) {
        let previous = batchWrites
        batchWrites = Task { @MainActor [weak self] in
            _ = try? await previous?.value
            do {
                try await operation()
                self?.batchWriteError = nil
            } catch {
                self?.batchWriteError = error
                self?.notice = error.localizedDescription
                throw error
            }
        }
    }

    func waitForBatchWrites() async throws {
        try await batchWrites?.value
        if let batchWriteError { throw batchWriteError }
    }

    func runBatchAction(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !isBatchBusy, !isImporting, !isExporting else { return }
        isBatchBusy = true
        Task { @MainActor in
            defer { self.isBatchBusy = false }
            do { try await operation() }
            catch {
                self.notice = error.localizedDescription
                if let session = self.batchSession, let accepted = try? await session.load() { self.batch = accepted }
                try? self.store.refreshLocalState()
            }
        }
    }

    func appendBatchData(_ data: Data, name: String) async throws {
        try await waitForBatchWrites()
        guard batchProgress == nil, activeBatchItemID == nil, !isRecognizing else { throw OcrBatchStore.Failure.invalidItem }
        batch = try await durableBatchSession().append(data: data, name: name)
        showsBatchList = true
    }

    func appendBatchFiles(_ urls: [URL], suggestedName: String? = nil) async throws {
        try await waitForBatchWrites()
        guard batchProgress == nil, activeBatchItemID == nil else { throw OcrBatchStore.Failure.invalidItem }
        let service = try durableBatchSession()
        let remaining = batchSelectionLimit
        defer { restoreBatchItemID = nil }
        var errors: [String] = []
        for url in urls.prefix(remaining) {
            do {
                if let id = restoreBatchItemID {
                    batch = try await service.restore(id, file: url)
                    restoreBatchItemID = nil
                    break
                }
                batch = try await service.append(file: url, name: suggestedName)
            } catch { errors.append("\(suggestedName ?? url.lastPathComponent) · \(error.localizedDescription)") }
        }
        if urls.count > remaining { errors.append("超过本批剩余名额的图片未加入。") }
        if !errors.isEmpty { notice = errors.joined(separator: "\n") }
        showsBatchList = true
    }

    func importProviders(_ providers: [NSItemProvider], forceBatch: Bool = false) {
        guard !isImporting, !isBatchBusy, batchProgress == nil, activeBatchItemID == nil, let sessionID else { return }
        importPicker = nil
        isImporting = true
        let generation = batchGeneration
        importTask = Task { @MainActor in
            var handedToSingleImport = false
            defer {
                if !handedToSingleImport {
                    self.isImporting = false
                    self.importTask = nil
                }
            }
            do { try await self.waitForBatchWrites() }
            catch { self.notice = error.localizedDescription; return }
            let remaining = self.batchSelectionLimit
            var expectedBatchID = self.batch?.id
            let single = providers.count == 1 && !forceBatch && !self.batchEditable && self.batch?.status != .submitting
            var errors: [String] = []
            for provider in providers.prefix(remaining) {
                guard self.sessionID == sessionID, self.batchGeneration == generation,
                      self.batch?.id == expectedBatchID, !Task.isCancelled else { return }
                do {
                    let temporary = try await OcrProviderFileReader().read(provider)
                    defer { try? FileManager.default.removeItem(at: temporary) }
                    guard self.sessionID == sessionID, self.batchGeneration == generation,
                          self.batch?.id == expectedBatchID, !Task.isCancelled else { return }
                    if single {
                        let data = try await Task.detached(priority: .userInitiated) {
                            try OcrBoundedFile.read(temporary, maximumBytes: OcrImageNormalizer.maxBytes)
                        }.value
                        guard self.sessionID == sessionID, self.batchGeneration == generation,
                              self.batch?.id == expectedBatchID, !Task.isCancelled else { return }
                        handedToSingleImport = true
                        self.isImporting = false
                        self.importTask = nil
                        self.importImage(data: data, suggestedName: provider.suggestedName ?? temporary.lastPathComponent)
                        return
                    }
                    try await self.appendBatchFiles([temporary], suggestedName: provider.suggestedName)
                    expectedBatchID = self.batch?.id
                    if let notice = self.notice { errors.append(notice); self.notice = nil }
                } catch {
                    errors.append("\(provider.suggestedName ?? "图片") · \(error.localizedDescription)")
                    if (error as? URLError)?.code == .timedOut {
                        errors.append("读取超时，尚未读取的图片可重新追加。")
                        break
                    }
                }
            }
            if providers.count > remaining { errors.append("超过本批剩余名额的图片未加入。") }
            if !errors.isEmpty { self.notice = errors.joined(separator: "\n") }
        }
    }

    func openBatchItem(_ id: UUID, preservingResultPresentation: Bool = false, returningToOverview: Bool = false) async throws {
        try await waitForBatchWrites()
        guard batchEditable, batchProgress == nil, let item = batch?.items.first(where: { $0.id == id }),
              item.duplicateOf == nil, item.status != .saved else { throw OcrBatchStore.Failure.invalidItem }
        let nextResult = returningToOverview ? nil : item.draft ?? item.reading.map { OcrReturnState.review(reading: $0) }
        cancelRecognition()
        releaseBatchImage(keepingResultPresentation: preservingResultPresentation && nextResult != nil)
        let service = try durableBatchSession()
        if !returningToOverview { try await beginBatchEditor(item, result: nextResult, returningToOverview: false) }
        let image: OcrImportedImage?
        if returningToOverview { image = try? await service.image(id) }
        else { image = try await service.image(id) }
        let display = await Task.detached(priority: .userInitiated) {
            image.flatMap { OcrImageNormalizer().decodeDisplayCGImage(from: $0.fileURL) }
        }.value
        guard let image, let display else {
            if returningToOverview {
                showsBatchList = true
                let message = "本机图片缺失或无法读取，请在本张操作中重选相同原图。"
                notice = message
                if batch?.status == .running {
                    do { batch = try await service.running(false) }
                    catch { notice = "\(message)\n批次暂停状态未能保存。\(error.localizedDescription)" }
                }
            } else {
                resultState = item.draft ?? item.reading.map { .review(reading: $0) } ?? .failure(message: "图片缺失，请从批次清单重选原图或移除。")
            }
            return
        }
        if returningToOverview { try await beginBatchEditor(item, result: nil, returningToOverview: true) }
        imported = image
        displayImage = UIImage(cgImage: display)
        restoreViewport()
        resultState = nextResult
    }

    private func beginBatchEditor(_ item: OcrBatchItem, result: OcrReturnState?, returningToOverview: Bool) async throws {
        batch = try await durableBatchSession().running(true)
        returnsToOverview = returningToOverview
        activeBatchItemID = item.id
        editingBatchItem = item
        resultState = result
        diagnostics = item.diagnostics
        applyingBatchItem = true
        boxes = item.boxes
        applyingBatchItem = false
        if item.status == .confirmed && !returningToOverview {
            batch = try await durableBatchSession().retry(item.id)
            editingBatchItem = batch?.items.first { $0.id == item.id }
        }
    }

    private func persistBatchItem(draft: OcrReturnState? = nil, reading: OcrReading? = nil,
                                  status: OcrBatchItemStatus? = nil, error: String? = nil) {
        guard !applyingBatchItem, !isStagingBatchItem, batchEditable, var item = editingBatchItem,
              item.id == activeBatchItemID else { return }
        if reading != nil { item.regionsRequireReview = nil }
        else if boxes != item.boxes, item.readingJSON != nil || item.draft?.embeddedReading != nil || item.confirmedRecord != nil {
            item.regionsRequireReview = true
            item.status = .review
            item.confirmedRecord = nil
        }
        if returnsToOverview, item.confirmedRecord != nil,
           boxes != item.boxes || (draft != nil && draft != item.draft) || reading != nil || status == .processing {
            item.status = .review
            item.confirmedRecord = nil
        }
        item.boxes = boxes
        item.diagnostics = diagnostics
        if let draft { item.draft = draft }
        if let reading { item.reading = reading }
        if let status { item.status = status }
        item.error = error ?? item.regionReviewMessage
        editingBatchItem = item
        let acceptedItem = item
        let generation = batchGeneration
        enqueueBatchWrite { [weak self] in
            guard let self, self.batchGeneration == generation else { return }
            self.batch = try await self.durableBatchSession().save(acceptedItem)
        }
    }

    private func persistCurrentBatchItem(status: OcrBatchItemStatus? = nil) async throws {
        persistBatchItem(status: status)
        try await waitForBatchWrites()
    }

    func stageBatchScore(chartID: Int, value: LocalScore, draft: OcrReturnState?, expectedReview: UUID? = nil) async throws {
        guard !isStagingBatchItem else { throw OcrBatchStore.Failure.invalidItem }
        if editingBatchItem?.regionsRequireReview == true {
            guard case .editScore? = draft else { throw OcrBatchStore.Failure.invalidItem }
        }
        if returnsToOverview || editingBatchItem?.regionsRequireReview == true {
            guard let chart = reviewCharts[chartID] else { throw OcrBatchRowReview.RowError(issue: .chart) }
            _ = try OcrBatchRowReview.validatedRecord(ScoreDraft(record: value, notes: chart.notes), chart: chart)
        }
        let itemID = activeBatchItemID
        let controlsBusy = !isBatchBusy
        if controlsBusy { isBatchBusy = true }
        persistBatchItem(draft: draft)
        isStagingBatchItem = true
        defer {
            isStagingBatchItem = false
            if controlsBusy { isBatchBusy = false }
        }
        try await waitForBatchWrites()
        guard batchEditable, !isExporting, var item = editingBatchItem, item.id == itemID, itemID == activeBatchItemID,
              expectedReview == nil || reviewID == expectedReview else {
            throw OcrBatchStore.Failure.invalidItem
        }
        item.boxes = boxes
        item.diagnostics = diagnostics
        if let draft { item.draft = draft }
        item.status = .confirmed
        item.error = nil
        item.regionsRequireReview = nil
        item.confirmedRecord = ScoreRecord(chartID: chartID, score: value.value,
            updatedAt: item.confirmedRecord?.updatedAt ?? value.updatedAt,
            pure: value.judgments?.pure, shinyPure: value.judgments?.shinyPure,
            far: value.judgments?.far, lost: value.judgments?.lost, cleared: value.cleared)
        batch = try await durableBatchSession().save(item)
        if returnsToOverview {
            batch = try await durableBatchSession().running(false)
            releaseBatchImage()
        } else if let next = batch?.items.first(where: { $0.status == .ready || $0.status == .review }) {
            try await openBatchItem(next.id, preservingResultPresentation: true)
        } else {
            releaseBatchImage()
        }
    }

    private func releaseBatchImage(keepingResultPresentation: Bool = false) {
        applyingBatchItem = true
        returnsToOverview = false
        activeBatchItemID = nil
        editingBatchItem = nil
        imported = nil
        displayImage = nil
        if !keepingResultPresentation { resultState = nil }
        returnState = nil
        boxes = [:]
        diagnostics = ""
        showsOriginal = false
        showsDiagnostics = false
        applyingBatchItem = false
    }

    func returnToBatchList() async throws {
        cancelRecognition()
        try await persistCurrentBatchItem()
        batch = try await durableBatchSession().running(false)
        releaseBatchImage()
    }

    func pauseBatch(dismiss: Bool) async throws {
        if !dismiss || queueTask != nil || activeBatchItemID != nil {
            await stopBatchQueue()
            try await returnToBatchList()
        } else {
            try await waitForBatchWrites()
        }
        if dismiss {
            isBatchBusy = false
            finish()
        }
    }

    func backgroundBatch() {
        guard batchEditable, !isBatchBusy, !isImporting, !isExporting else { return }
        let background = UIApplication.shared.beginBackgroundTask(withName: "保存结算图批次", expirationHandler: nil)
        runBatchAction {
            defer {
                if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
            }
            try await self.pauseBatch(dismiss: false)
        }
    }

    func changeBatchItem(_ id: UUID, action: String) async throws {
        guard batchProgress == nil else { throw OcrBatchStore.Failure.invalidItem }
        cancelRecognition()
        try await waitForBatchWrites()
        let service = try durableBatchSession()
        switch action {
        case "retry": batch = try await service.retry(id)
        case "remove": batch = try await service.remove(id)
        default: batch = try await service.skip(id)
        }
        if pendingQueueResult?.previous.id == id { pendingQueueResult = nil }
        if activeBatchItemID == id { releaseBatchImage() }
    }

    func cancelBatch() async throws {
        await stopBatchQueue()
        _ = try? await batchWrites?.value
        cancelRecognition()
        batchGeneration = UUID()
        batch = try await durableBatchSession().cancel()
        batchWrites = nil
        batchWriteError = nil
        pendingQueueResult = nil
        batchQueueNeedsRetry = false
        releaseBatchImage()
    }

    func resumeBatchReview() async throws {
        try await waitForBatchWrites()
        batch = try await durableBatchSession().resumeReview()
    }

    func batchReview(_ item: OcrBatchItem) -> OcrBatchRowReview {
        if let cached = rowReviews[item.id], cached.item == item { return cached.review }
        let review = OcrBatchRowReview(item: item, songs: sessionSnapshot.songs, charts: reviewCharts)
        rowReviews[item.id] = (item, review)
        return review
    }

    func batchImageURL(batchID: UUID, itemID: UUID) async throws -> URL {
        guard isPresented, batch?.id == batchID, batch?.status != .saved, batch?.status != .cancelled,
              batch?.items.contains(where: { $0.id == itemID }) == true else { throw OcrBatchStore.Failure.invalidItem }
        let url = try await durableBatchSession().image(itemID).fileURL
        guard isPresented, batch?.id == batchID, !Task.isCancelled else { throw CancellationError() }
        return url
    }

    private func requireReviewRow(_ item: OcrBatchItem, in batchID: UUID) throws {
        guard isPresented, batchEditable, batch?.id == batchID, batch?.items.contains(item) == true,
              batchProgress == nil, activeBatchItemID == nil, item.duplicateOf == nil, item.status != .saved,
              item.status != .skipped, item.status != .processing else { throw OcrBatchStore.Failure.invalidItem }
    }

    func selectBatchRow(batchID: UUID, item: OcrBatchItem, selected: Bool, approveWeak: Bool = false) async throws {
        try requireReviewRow(item, in: batchID)
        let review = batchReview(item)
        if selected {
            guard review.record != nil, review.kind == .systemVerified || review.kind == .approved || (approveWeak && review.kind == .needsApproval) else {
                throw OcrBatchStore.Failure.invalidItem
            }
        }
        batch = try await durableBatchSession().select(batchID: batchID, itemID: item.id, selected: selected,
            record: selected ? review.record : nil, expecting: item)
    }

    func selectVerifiedBatchRows(batchID: UUID, items: [OcrBatchItem]) async throws {
        guard batch?.id == batchID, batchProgress == nil else { throw OcrBatchStore.Failure.invalidItem }
        for item in items where batchReview(item).canBulkSelect {
            try await selectBatchRow(batchID: batchID, item: item, selected: true)
        }
    }

    func batchDraftIssue(chartID: Int?, draft: ScoreDraft) -> String? {
        let chart = chartID.flatMap { reviewCharts[$0] }
        let input = normalizedDraft(draft, chart: chart)
        return OcrBatchRowReview.draftIssues(input, chart: chart).first?.description
    }

    private func normalizedDraft(_ draft: ScoreDraft, chart: Chart?) -> ScoreDraft {
        ScoreDraft(returnState: draft.returnState(chartId: chart?.id ?? -1, reading: nil, reviewTitle: nil), notes: chart?.notes ?? 0)
    }

    func editBatchRow(batchID: UUID, item: OcrBatchItem, chartID: Int?, draft: ScoreDraft, approve: Bool = false) async throws {
        try requireReviewRow(item, in: batchID)
        let chart = chartID.flatMap { reviewCharts[$0] }
        let input = normalizedDraft(draft, chart: chart)
        let state = input.returnState(chartId: chart?.id ?? -1, reading: nil, reviewTitle: nil)
        let service = try durableBatchSession()
        let approval: Result<ScoreRecord, Error>? = approve ? Result {
            guard let chart else { throw OcrBatchRowReview.RowError(issue: .chart) }
            return try OcrBatchRowReview.validatedRecord(input, chart: chart)
        } : nil
        var edited = item
        if edited.readingJSON == nil { edited.reading = item.draft?.embeddedReading }
        edited.draft = state
        edited.confirmedRecord = nil
        edited.status = .review
        edited.error = nil
        if case .success? = approval { edited.regionsRequireReview = nil }
        if edited != item { batch = try await service.save(edited, replacing: item, batchID: batchID) }
        guard let approval else { return }
        let record = try approval.get()
        batch = try await service.select(batchID: batchID, itemID: item.id, selected: true, record: record, expecting: edited)
    }

    func saveBatchSelection(batchID: UUID, items: [OcrBatchItem]) async throws {
        try await waitForBatchWrites()
        guard isPresented, let current = batch, current.id == batchID, !items.isEmpty, activeBatchItemID == nil,
              batchProgress == nil, !isRecognizing, !isImporting, !isExporting else { throw OcrBatchStore.Failure.invalidItem }
        let ids = Set(items.map(\.id))
        let existing = current.items.filter { ids.contains($0.id) }
        guard ids.count == items.count, existing.count == items.count else { throw OcrBatchStore.Failure.invalidItem }
        if existing.allSatisfy({ $0.status == .saved }) { return }
        guard items.allSatisfy({ current.items.contains($0) && batchReview($0).isSelected }) else { throw OcrBatchStore.Failure.invalidItem }
        do {
            batch = try await durableBatchSession().confirm(batchID: batchID, itemIDs: ids, songs: sessionSnapshot.songs, expecting: items)
            try store.refreshLocalState()
        } catch {
            try? store.refreshLocalState()
            throw error
        }
    }

    func startBatchRecognition(batchID: UUID, retry: OcrBatchItem? = nil) {
        guard isPresented, let sessionID, batch?.id == batchID, batchEditable, queueTask == nil,
              !isBatchBusy, !isImporting, !isRecognizing, !isExporting, activeBatchItemID == nil, imported == nil else { return }
        if let retry, batch?.items.contains(retry) != true || retry.duplicateOf != nil || retry.status == .saved { return }
        guard batchRecognizer != nil || presentationWindow?.windowScene?.activationState == .foregroundActive else {
            notice = "当前窗口尚未准备好，请回到批次清单重试。"
            return
        }
        let token = UUID()
        queueID = token
        batchProgress = OcrBatchProgress(completed: 0, total: 0, itemID: nil, stage: "正在读取清单…")
        queueTask = Task { @MainActor in
            defer { self.queueTask = nil; self.queueID = nil; self.batchProgress = nil }
            do {
                try await self.waitForBatchWrites()
                let service = try self.durableBatchSession()
                try self.checkQueue(token)
                self.batch = try await service.running(false)
                try self.checkQueue(token)
                if let pending = self.pendingQueueResult {
                    let expected = pending.previous.pausedAfterProcessing
                    if pending.batchID == batchID, pending.previous.id != retry?.id, self.batch?.items.contains(expected) == true {
                        self.batch = try await service.save(pending.result, replacing: expected, batchID: batchID)
                    }
                    self.pendingQueueResult = nil
                }
                try self.checkQueue(token)
                self.batchQueueNeedsRetry = false
                let ids: [UUID]
                if let retry {
                    guard self.batch?.items.contains(retry.pausedAfterProcessing) == true else { return }
                    self.batch = try await service.retry(retry.id)
                    ids = [retry.id]
                } else {
                    ids = self.batch?.items.filter { $0.status == .ready && $0.draftJSON == nil && $0.readingJSON == nil }.map(\.id) ?? []
                }
                try self.checkQueue(token)
                guard !ids.isEmpty else { return }
                self.batch = try await service.running(true)
                for (index, id) in ids.enumerated() {
                    try self.checkQueue(token)
                    self.batchProgress = OcrBatchProgress(completed: index, total: ids.count, itemID: id, stage: "正在准备图片…")
                    try await self.processQueueRow(id, service: service, batchID: batchID, token: token)
                }
                try self.checkQueue(token)
                self.batch = try await service.running(false)
            } catch {
                guard self.queueID == token, self.sessionID == sessionID else { return }
                self.batchQueueNeedsRetry = true
                self.notice = "批次已暂停。\(error.localizedDescription)"
                if let service = self.batchSession, let paused = try? await service.running(false) { self.batch = paused }
            }
        }
    }

    func waitForBatchRecognition() async { await queueTask?.value }

    private func checkQueue(_ token: UUID) throws {
        guard queueID == token, !Task.isCancelled else { throw CancellationError() }
    }

    private func stopBatchQueue() async {
        guard let task = queueTask else { return }
        queueID = nil
        task.cancel()
        runner.cancel()
        batchProgress?.stage = "正在暂停…"
        await task.value
    }

    private func processQueueRow(_ id: UUID, service: OcrBatchSession, batchID: UUID, token: UUID) async throws {
        guard let original = batch?.items.first(where: { $0.id == id && $0.status == .ready }) else {
            throw OcrBatchStore.Failure.invalidItem
        }
        var processing = original
        processing.status = .processing
        batch = try await service.save(processing, replacing: original, batchID: batchID)
        try checkQueue(token)
        let image = try await service.image(id)
        try checkQueue(token)
        let onProgress: (String) -> Void = { [weak self] stage in
            guard let self, self.queueID == token, self.batchProgress?.itemID == id else { return }
            self.batchProgress?.stage = stage
        }
        let window = presentationWindow
        guard batchRecognizer != nil || window?.windowScene?.activationState == .foregroundActive else {
            throw OcrRunFailure(message: "窗口已离开前台，回到清单后可继续。", debugLog: "", consoleLines: [], elapsedMs: 0)
        }
        var result = processing
        do {
            guard FileManager.default.fileExists(atPath: image.fileURL.path) else { throw URLError(.fileDoesNotExist) }
            let output: OcrRunOutput
            if let batchRecognizer {
                output = try await batchRecognizer(image, onProgress)
            } else if let window {
                output = try await OcrRecognitionPipeline.run(imported: image, snapshot: sessionSnapshot, regions: nil,
                    theme: theme.rawValue, japanese: japanese, window: window, runner: runner, progress: onProgress)
            } else { throw CancellationError() }
            try checkQueue(token)
            let reading = output.reading
            result.diagnostics = buildDiagnostics(imported: image, mode: "auto", theme: theme.rawValue, japanese: japanese,
                elapsedMs: output.elapsedMs, outcome: reading.verification, log: reading.debugLog, console: output.consoleLines, reading: reading)
            result.reading = OcrReading(chart: reading.chart, score: reading.score, pure: reading.pure, shinyPure: reading.shinyPure,
                far: reading.far, lost: reading.lost, cleared: reading.cleared, verification: reading.verification,
                message: reading.message, evidence: reading.evidence)
            result.draft = nil
            result.status = .review
            result.error = nil
            result.regionsRequireReview = nil
        } catch {
            try checkQueue(token)
            if error is CancellationError { throw error }
            let failure = error as? OcrRunFailure
            result.error = String(decoding: error.localizedDescription.utf8.prefix(4_093), as: UTF8.self)
            result.diagnostics = buildDiagnostics(imported: image, mode: "auto", theme: theme.rawValue, japanese: japanese,
                elapsedMs: failure?.elapsedMs ?? 0, outcome: "error", log: failure?.debugLog ?? error.localizedDescription,
                console: failure?.consoleLines ?? [], reading: nil)
            result.status = .failed
        }
        try checkQueue(token)
        do { batch = try await service.save(result, replacing: processing, batchID: batchID) }
        catch {
            pendingQueueResult = (batchID, processing, result)
            throw error
        }
        try checkQueue(token)
        batchProgress?.completed += 1
    }

    func confirmBatch() async throws {
        try await waitForBatchWrites()
        guard activeBatchItemID == nil, batchProgress == nil, !isRecognizing, !isImporting, !isExporting else { throw OcrBatchStore.Failure.invalidItem }
        do {
            batch = try await durableBatchSession().confirm(songs: sessionSnapshot.songs)
            try store.refreshLocalState()
        } catch {
            try? store.refreshLocalState()
            throw error
        }
    }
}
