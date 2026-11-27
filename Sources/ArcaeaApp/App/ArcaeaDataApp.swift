import ArcaeaCore
import SwiftUI

/// Entry point for the ArcaeaData iOS application.
@main
@MainActor
struct ArcaeaDataApp: App {
    @StateObject private var store: AppStore
    @StateObject private var ocr: OcrFlowCoordinator
#if ENABLE_SHARE_EXTENSION
    @Environment(\.scenePhase) private var scenePhase
    @State private var sharedImportError: String?
#endif

    init() {
        let store = AppStore()
        _store = StateObject(wrappedValue: store)
        _ocr = StateObject(wrappedValue: OcrFlowCoordinator(store: store))
    }

    var body: some Scene {
        WindowGroup {
            MainTabView()
                .environmentObject(store)
                .environmentObject(ocr)
                .preferredColorScheme(.dark)
                .tint(Ink.color(Ink.primary))
                .task {
#if ENABLE_SHARE_EXTENSION
                    consumePendingSharedImport()
#endif
                    await store.load()
                    ocr.resumePendingImportIfReady()
                }
                .onChange(of: store.catalogState) { _ in ocr.resumePendingImportIfReady() }
                .onChange(of: store.scoresState) { _ in ocr.resumePendingImportIfReady() }
#if ENABLE_SHARE_EXTENSION
                .onOpenURL(perform: handleSharedImportURL)
                .onChange(of: scenePhase) { phase in
                    if phase == .active { consumePendingSharedImport() }
                }
                .alert("无法导入分享图片", isPresented: Binding(
                    get: { sharedImportError != nil },
                    set: { if !$0 { sharedImportError = nil } }
                )) {
                    Button("好", role: .cancel) { sharedImportError = nil }
                } message: {
                    Text(sharedImportError ?? "")
                }
#endif
                .fullScreenCover(isPresented: $ocr.isPresented, onDismiss: ocr.presentationDidDismiss) {
                    OcrFlowHost(coordinator: ocr)
                        .environmentObject(store)
                        .preferredColorScheme(.dark)
                }
        }
    }

#if ENABLE_SHARE_EXTENSION
    private func handleSharedImportURL(_ url: URL) {
        guard url.scheme?.lowercased() == "arcaeaarchive" else { return }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.host?.lowercased() == "import-shared", components.path.isEmpty,
              components.user == nil, components.password == nil, components.port == nil, components.fragment == nil,
              let items = components.queryItems, items.count == 1, items[0].name == "file",
              let filename = items[0].value, SharedGroupResolver.isValidSharedImportFilename(filename),
              (filename as NSString).pathExtension.lowercased() == "jpg" else {
            sharedImportError = "分享链接无效，请重新分享一张结算图片。"
            return
        }
        guard let directory = sharedImportDirectory() else {
            sharedImportError = "无法访问共享图片，请通过「导入结算图」使用相册、剪贴板或文件导入。"
            return
        }
        let file = directory.appendingPathComponent(filename, isDirectory: false)
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            try consumeSharedImport(file, in: directory)
        } catch {
            sharedImportError = error.localizedDescription
        }
    }

    private func consumePendingSharedImport() {
        guard let directory = sharedImportDirectory() else { return }
        do {
            let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
            let cutoff = Date().addingTimeInterval(-24 * 60 * 60)
            var pending: [(url: URL, modified: Date)] = []
            for file in files {
                guard SharedGroupResolver.isValidSharedImportFilename(file.lastPathComponent),
                      file.pathExtension.lowercased() == "jpg",
                      let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true,
                      values.isSymbolicLink != true, let modified = values.contentModificationDate else { continue }
                if modified < cutoff {
                    try? FileManager.default.removeItem(at: file)
                } else {
                    pending.append((file, modified))
                }
            }
            pending.sort { $0.modified > $1.modified }
            guard let latest = pending.first else { return }
            try consumeSharedImport(latest.url, in: directory)
            for older in pending.dropFirst() { try? FileManager.default.removeItem(at: older.url) }
        } catch {
            sharedImportError = error.localizedDescription
        }
    }

    private func sharedImportDirectory() -> URL? {
        guard let group = SharedGroupResolver.resolveGroupIdentifier(bundle: .main),
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else { return nil }
        let directory = container.resolvingSymlinksInPath().appendingPathComponent("shared-imports", isDirectory: true)
        guard let values = try? directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              values.isDirectory == true, values.isSymbolicLink != true else { return nil }
        return directory
    }

    private func consumeSharedImport(_ file: URL, in directory: URL) throws {
        guard SharedGroupResolver.isValidSharedImportFilename(file.lastPathComponent),
              file.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL,
              file.resolvingSymlinksInPath().standardizedFileURL == file.standardizedFileURL else {
            throw SharedImportError.invalidFile
        }
        let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw SharedImportError.invalidFile }
        defer { try? FileManager.default.removeItem(at: file) }
        guard let modified = values.contentModificationDate,
              modified >= Date().addingTimeInterval(-24 * 60 * 60) else { throw SharedImportError.expired }
        guard let size = values.fileSize, size <= OcrImageNormalizer.maxBytes else { throw SharedImportError.fileTooLarge }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var data = Data()
        while data.count <= OcrImageNormalizer.maxBytes {
            let remaining = OcrImageNormalizer.maxBytes + 1 - data.count
            let chunk = try handle.read(upToCount: min(1024 * 1024, remaining)) ?? Data()
            if chunk.isEmpty { break }
            data.append(chunk)
        }
        guard data.count <= OcrImageNormalizer.maxBytes else { throw SharedImportError.fileTooLarge }
        guard !data.isEmpty else { throw SharedImportError.invalidFile }
        ocr.importSharedImage(data: data, suggestedName: file.lastPathComponent)
    }
#endif
}

#if ENABLE_SHARE_EXTENSION
private enum SharedImportError: LocalizedError {
    case invalidFile
    case expired
    case fileTooLarge

    var errorDescription: String? {
        switch self {
        case .invalidFile: return "无法读取分享图片，请重新分享或从相册导入。"
        case .expired: return "分享图片已超过 24 小时，请重新分享或从相册导入。"
        case .fileTooLarge: return "图片超过 16 MB，请压缩或裁剪后重试。"
        }
    }
}
#endif
