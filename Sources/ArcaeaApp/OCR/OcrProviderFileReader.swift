import ArcaeaCore
import Foundation
import UniformTypeIdentifiers

final class OcrProviderFileReader: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    private var continuation: CheckedContinuation<URL, Error>?
    private var timeout: DispatchWorkItem?
    private var progress: Progress?
    private let timeoutInterval: TimeInterval

    init(timeoutInterval: TimeInterval = 30) {
        self.timeoutInterval = timeoutInterval
    }

    func read(_ provider: NSItemProvider) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let timer = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.finish(.failure(URLError(.timedOut)))
            }
            lock.lock()
            self.continuation = continuation
            timeout = timer
            lock.unlock()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeoutInterval, execute: timer)
            let type = provider.registeredTypeIdentifiers.first {
                UTType($0)?.conforms(to: .image) == true
            } ?? UTType.image.identifier
            let pendingProgress = provider.loadFileRepresentation(forTypeIdentifier: type) { [self] url, error in
                lock.lock()
                let expired = completed
                lock.unlock()
                guard !expired else { return }
                do {
                    if let error { throw error }
                    guard let url else { throw OcrImageNormalizer.ImportError.invalidImage }
                    let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                        .appendingPathExtension(url.pathExtension)
                    let data = try OcrBoundedFile.read(url, maximumBytes: OcrImageNormalizer.maxBytes)
                    try data.write(to: temporary, options: .atomic)
                    if !finish(.success(temporary)) { try? FileManager.default.removeItem(at: temporary) }
                } catch { finish(.failure(error)) }
            }
            lock.lock()
            let alreadyCompleted = completed
            if !alreadyCompleted { progress = pendingProgress }
            lock.unlock()
            if alreadyCompleted { pendingProgress.cancel() }
        }
    }

    @discardableResult
    private func finish(_ result: Result<URL, Error>) -> Bool {
        lock.lock()
        guard !completed else { lock.unlock(); return false }
        completed = true
        let pending = continuation
        continuation = nil
        let timer = timeout
        timeout = nil
        let pendingProgress = progress
        progress = nil
        lock.unlock()
        timer?.cancel()
        if case .failure = result { pendingProgress?.cancel() }
        pending?.resume(with: result)
        return true
    }
}
