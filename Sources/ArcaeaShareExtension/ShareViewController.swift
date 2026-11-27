import ArcaeaCore
import ImageIO
import UIKit
import UniformTypeIdentifiers

@MainActor
final class ShareViewController: UIViewController {
    private let statusLabel = UILabel()
    private let activityIndicator = UIActivityIndicatorView(style: .medium)
    private let closeButton = UIButton(type: .system)
    private var didStart = false
    private var isFinishing = false
    private var loadProgress: Progress?
    private var importTask: Task<Void, Never>?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        let titleLabel = UILabel()
        titleLabel.text = "导入结算图"
        titleLabel.font = .preferredFont(forTextStyle: .headline)
        titleLabel.textAlignment = .center
        statusLabel.text = "正在读取分享图片…"
        statusLabel.font = .preferredFont(forTextStyle: .body)
        statusLabel.textAlignment = .center
        statusLabel.numberOfLines = 0
        closeButton.setTitle("取消", for: .normal)
        closeButton.addTarget(self, action: #selector(close), for: .touchUpInside)
        let stack = UIStackView(arrangedSubviews: [titleLabel, activityIndicator, statusLabel, closeButton])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 20
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor, constant: -16),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            statusLabel.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        activityIndicator.startAnimating()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !didStart else { return }
        didStart = true
        beginImport()
    }

    private func beginImport() {
        guard let group = SharedGroupResolver.resolveGroupIdentifier(bundle: .main),
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else {
            showMessage("无法访问共享空间。请打开主 App，通过「导入结算图」使用相册、剪贴板或文件导入。")
            return
        }
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? [])
            .flatMap { $0.attachments ?? [] }
            .filter { $0.hasItemConformingToTypeIdentifier(UTType.image.identifier) }
        guard providers.count == 1, let provider = providers.first else {
            showMessage("请每次分享一张结算图片，或打开主 App 从相册导入。")
            return
        }
        let identifier = provider.registeredTypeIdentifiers.first {
            UTType($0)?.conforms(to: .image) == true
        } ?? UTType.image.identifier
        loadProgress = provider.loadFileRepresentation(forTypeIdentifier: identifier) { [weak self] url, error in
            let result: Result<Data, Error>
            do {
                if let error { throw error }
                guard let url else { throw ShareImportError.unreadableImage }
                let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize
                guard let size, size <= OcrImageNormalizer.maxBytes else { throw ShareImportError.fileTooLarge }
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                var data = Data()
                while data.count <= OcrImageNormalizer.maxBytes {
                    let remaining = OcrImageNormalizer.maxBytes + 1 - data.count
                    let chunk = try handle.read(upToCount: min(1024 * 1024, remaining)) ?? Data()
                    if chunk.isEmpty { break }
                    data.append(chunk)
                }
                guard data.count <= OcrImageNormalizer.maxBytes else { throw ShareImportError.fileTooLarge }
                guard !data.isEmpty else { throw ShareImportError.unreadableImage }
                result = .success(data)
            } catch {
                result = .failure(error)
            }
            Task { @MainActor [weak self] in
                guard let self, !self.isFinishing else { return }
                switch result {
                case .success(let data): self.normalizeAndShare(data, container: container)
                case .failure(let error): self.showImportError(error)
                }
            }
        }
    }

    private func normalizeAndShare(_ data: Data, container: URL) {
        statusLabel.text = "正在归正图片…"
        importTask = Task { [weak self] in
            do {
                let jpeg = try await Task.detached(priority: .userInitiated) {
                    try Self.normalizedJPEG(data)
                }.value
                try Task.checkCancellation()
                guard let self, !self.isFinishing else { return }
                let directory = container.resolvingSymlinksInPath().appendingPathComponent("shared-imports", isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard values.isDirectory == true, values.isSymbolicLink != true else { throw ShareImportError.unreadableImage }
                try Self.removeExpiredImports(in: directory)
                let name = "\(UUID().uuidString).jpg"
                try jpeg.write(to: directory.appendingPathComponent(name), options: .atomic)
                var components = URLComponents()
                components.scheme = "arcaeaarchive"
                components.host = "import-shared"
                components.queryItems = [URLQueryItem(name: "file", value: name)]
                guard let url = components.url else { throw ShareImportError.unreadableImage }
                self.openHost(url)
            } catch is CancellationError {
            } catch {
                guard let self, !self.isFinishing else { return }
                self.showImportError(error)
            }
        }
    }

    nonisolated private static func normalizedJPEG(_ data: Data) throws -> Data {
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent("share-normalized", isDirectory: true)
        let imported = try OcrImageNormalizer().importImage(data: data, suggestedName: "shared.jpg", cacheDir: cache, now: Date())
        defer { try? FileManager.default.removeItem(at: imported.fileURL) }
        guard let source = CGImageSourceCreateWithURL(imported.fileURL as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw ShareImportError.unreadableImage }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw ShareImportError.unreadableImage
        }
        let properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.95, kCGImagePropertyOrientation: 1]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw ShareImportError.unreadableImage }
        guard output.length <= OcrImageNormalizer.maxBytes else { throw ShareImportError.fileTooLarge }
        return output as Data
    }

    private static func removeExpiredImports(in directory: URL) throws {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
        let cutoff = Date().addingTimeInterval(-24 * 60 * 60)
        for file in files {
            guard SharedGroupResolver.isValidSharedImportFilename(file.lastPathComponent),
                  let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true,
                  values.isSymbolicLink != true, let modified = values.contentModificationDate, modified < cutoff else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }

    private func openHost(_ url: URL) {
        showMessage("图片已保存。若未自动打开主 App，请关闭分享窗口并手动打开「Arcaea 谱面档案」，会自动进入框选页。")
        let selector = NSSelectorFromString("openURL:options:completionHandler:")
        var responder: UIResponder? = self
        while let current = responder {
            if current.responds(to: selector), let implementation = current.method(for: selector) {
                typealias Completion = @convention(block) (Bool) -> Void
                typealias OpenURL = @convention(c) (AnyObject, Selector, NSURL, NSDictionary, Completion) -> Void
                let open = unsafeBitCast(implementation, to: OpenURL.self)
                let completion: Completion = { [weak self] opened in
                    Task { @MainActor [weak self] in
                        guard opened, let self, !self.isFinishing else { return }
                        self.complete()
                    }
                }
                open(current, selector, url as NSURL, [:] as NSDictionary, completion)
                return
            }
            responder = current.next
        }
    }

    private func showImportError(_ error: Error) {
        if case ShareImportError.fileTooLarge = error {
            showMessage("图片超过 16 MB，请压缩或裁剪后重新分享，或打开主 App 从相册导入。")
        } else if case OcrImageNormalizer.ImportError.fileTooLarge = error {
            showMessage("图片超过 16 MB，请压缩或裁剪后重新分享，或打开主 App 从相册导入。")
        } else {
            showMessage("无法读取或归正这张图片。请打开主 App，通过「导入结算图」使用相册、剪贴板或文件导入。")
        }
    }

    private func showMessage(_ message: String) {
        activityIndicator.stopAnimating()
        statusLabel.text = message
        closeButton.setTitle("关闭", for: .normal)
    }

    @objc private func close() {
        loadProgress?.cancel()
        importTask?.cancel()
        complete()
    }

    private func complete() {
        guard !isFinishing else { return }
        isFinishing = true
        extensionContext?.completeRequest(returningItems: nil)
    }
}

private enum ShareImportError: Error {
    case fileTooLarge
    case unreadableImage
}
