import ArcaeaCore
import CoreGraphics
import CoreImage
import Foundation
import Vision

private let ocrVisionWorker = DispatchQueue(label: "dev.chartarchive.arcaea.vision", qos: .userInitiated)

struct OcrVisionRecognizer {
    enum Failure: LocalizedError, Equatable {
        case timedOut
        case decoding
        case unsupportedLanguage

        var errorDescription: String? {
            switch self {
            case .timedOut: return "原生识别超过 18 秒，已停止并尝试备用引擎。"
            case .decoding: return "原生识别未能解码图片。"
            case .unsupportedLanguage: return "设备未提供支持的原生识别语言。"
            }
        }
    }

    func run(imported: OcrImportedImage, snapshot: CatalogSnapshot,
             regions: [OcrRegionKind: OcrRegionBox], japanese: Bool) async throws -> OcrReading {
        let operation = OcrVisionOperation<OcrReading>()
        return try await operation.run(timeout: 18) { operation in
            let start = Date()
            try operation.checkCancellation()
            guard let image = OcrImageNormalizer().decodeDisplayCGImage(from: imported.fileURL) else {
                throw Failure.decoding
            }
            let probe = VNRecognizeTextRequest()
            probe.recognitionLevel = .accurate
            let supported = try probe.supportedRecognitionLanguages()
            let languages = ["en-US", japanese ? "ja-JP" : "en-US"].filter { supported.contains($0) }
            guard languages.contains("en-US") else { throw Failure.unsupportedLanguage }
            let words = Array(Set(snapshot.songs.flatMap { song in
                [song.title] + song.charts.compactMap { $0.variant?.title }
            }.filter { !$0.isEmpty && $0.count <= 64 }).sorted().prefix(1024))
            let context = CIContext(options: [.cacheIntermediates: false])
            var candidates: [OcrTextCandidate] = []
            var logs = ["[Apple Vision] accurate revision=\(probe.revision) languages=\(Array(Set(languages)).sorted().joined(separator: ","))"]
            for field in OcrRegionKind.allCases {
                try operation.checkCancellation()
                guard let box = regions[field] else { continue }
                let found: [OcrTextCandidate] = try autoreleasepool {
                    guard let crop = Self.boundedCrop(image, box: box) else { return [] }
                    var results: [OcrTextCandidate] = []
                    let numeric = field == .score || field == .far || field == .lost
                    for variant in 0..<(numeric ? 2 : 1) {
                        try operation.checkCancellation()
                        let input: CGImage
                        if variant == 1 {
                            let filtered = CIImage(cgImage: crop).applyingFilter("CIColorControls",
                                parameters: [kCIInputSaturationKey: 0, kCIInputContrastKey: 1.8])
                            guard let contrast = context.createCGImage(filtered, from: filtered.extent) else { continue }
                            input = contrast
                        } else { input = crop }
                        let request = VNRecognizeTextRequest()
                        request.recognitionLevel = .accurate
                        request.recognitionLanguages = numeric ? ["en-US"] : Array(Set(languages)).sorted()
                        request.usesLanguageCorrection = !numeric
                        request.automaticallyDetectsLanguage = false
                        request.minimumTextHeight = 0.01
                        if field == .title { request.customWords = words }
                        try operation.perform(request, image: input)
                        let observations = Array((request.results ?? []).prefix(6))
                        for observation in observations {
                            for candidate in observation.topCandidates(3) {
                                results.append(OcrTextCandidate(field: field, text: candidate.string,
                                    confidence: candidate.confidence))
                            }
                        }
                        let lines = observations.compactMap { $0.topCandidates(1).first }
                        if field == .title, lines.count > 1 {
                            results.append(OcrTextCandidate(field: field,
                                text: lines.map(\.string).joined(separator: " "),
                                confidence: lines.map(\.confidence).min() ?? 0))
                        }
                    }
                    var best: [String: OcrTextCandidate] = [:]
                    for candidate in results where candidate.confidence >= 0.15 {
                        if candidate.confidence > (best[candidate.text]?.confidence ?? -1) { best[candidate.text] = candidate }
                    }
                    return Array(best.values.sorted {
                        $0.confidence == $1.confidence ? $0.text < $1.text : $0.confidence > $1.confidence
                    }.prefix(12))
                }
                candidates += found
                let numeric = field == .score || field == .far || field == .lost
                let safeCandidates = found.prefix(5).map { candidate in
                    let digits = candidate.text.filter { $0.isASCII && $0.isNumber }
                    return "\(numeric && !digits.isEmpty ? String(digits.prefix(8)) : "text")@\(String(format: "%.2f", candidate.confidence))"
                }.joined(separator: ",")
                logs.append("\(field.rawValue) candidates=\(found.count) \(safeCandidates)")
            }
            try operation.checkCancellation()
            let cleared = try autoreleasepool { try Self.readClear(image: image, score: regions[.score],
                operation: operation) }
            logs.append("elapsed=\(Int(Date().timeIntervalSince(start) * 1000))ms clear=\(cleared.map(String.init) ?? "unknown")")
            return OcrCandidateFusion.resolve(candidates: candidates, regions: regions, songs: snapshot.songs,
                cleared: cleared, debugLog: logs.joined(separator: "\n"))
        }
    }

    static func boundedCrop(_ image: CGImage, box: OcrRegionBox) -> CGImage? {
        let normalized = box.clamped()
        let rect = CGRect(x: CGFloat(normalized.x) * CGFloat(image.width), y: CGFloat(normalized.y) * CGFloat(image.height),
            width: CGFloat(normalized.w) * CGFloat(image.width), height: CGFloat(normalized.h) * CGFloat(image.height))
            .integral.intersection(CGRect(x: 0, y: 0, width: CGFloat(image.width), height: CGFloat(image.height)))
        guard !rect.isEmpty, let crop = image.cropping(to: rect) else { return nil }
        let scale = min(1, 1280 / CGFloat(max(crop.width, crop.height)))
        guard scale < 1 else { return crop }
        let width = max(1, Int((CGFloat(crop.width) * scale).rounded(.down)))
        let height = max(1, Int((CGFloat(crop.height) * scale).rounded(.down)))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(crop, in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
        return context.makeImage()
    }

    private static func readClear(image: CGImage, score: OcrRegionBox?, operation: OcrVisionOperation<OcrReading>) throws -> Bool? {
        guard let score else { return nil }
        let box = OcrRegionBox(x: score.x - score.w * 0.1, y: score.y - score.h * 1.1,
            w: score.w * 1.2, h: score.h * 0.9)
        guard let crop = boundedCrop(image, box: box) else { return nil }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["en-US"]
        request.usesLanguageCorrection = false
        try operation.perform(request, image: crop)
        let text = (request.results ?? []).prefix(6).compactMap { $0.topCandidates(1).first }
            .filter { $0.confidence >= OcrCandidateFusion.reliableConfidence }.map(\.string)
            .joined(separator: " ").uppercased()
        let positive = ["TRACK COMPLETE", "FULL RECALL", "PURE MEMORY"].contains { text.contains($0) }
        let negative = ["TRACK LOST", "TRACK FAILED"].contains { text.contains($0) }
        return positive == negative ? nil : positive
    }
}

final class OcrVisionOperation<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?
    private var request: VNRequest?
    private var completed = false
    private var completionError: Error?
    private var timer: DispatchWorkItem?

    func run(timeout: TimeInterval, work: @escaping (OcrVisionOperation<Value>) throws -> Value) async throws -> Value {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { pending in
                lock.lock()
                if completed {
                    let error = completionError ?? CancellationError()
                    lock.unlock()
                    pending.resume(throwing: error)
                    return
                }
                continuation = pending
                let deadline = DispatchWorkItem { [weak self] in self?.finish(.failure(OcrVisionRecognizer.Failure.timedOut)) }
                timer = deadline
                lock.unlock()
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout, execute: deadline)
                ocrVisionWorker.async {
                    let result = Result {
                        try self.checkCancellation()
                        return try autoreleasepool { try work(self) }
                    }
                    self.finish(result)
                }
            }
        } onCancel: {
            self.finish(.failure(CancellationError()))
        }
    }

    func checkCancellation() throws {
        lock.lock()
        let stopped = completed
        let error = completionError
        lock.unlock()
        if stopped { throw error ?? CancellationError() }
    }

    func perform(_ next: VNRequest, image: CGImage) throws {
        lock.lock()
        if completed {
            let error = completionError ?? CancellationError()
            lock.unlock()
            throw error
        }
        request = next
        lock.unlock()
        defer {
            lock.lock()
            request = nil
            lock.unlock()
        }
        try checkCancellation()
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([next])
        try checkCancellation()
    }

    private func finish(_ result: Result<Value, Error>) {
        lock.lock()
        guard !completed else { lock.unlock(); return }
        completed = true
        if case .failure(let error) = result { completionError = error }
        let pending = continuation
        let active = request
        let deadline = timer
        continuation = nil
        request = nil
        timer = nil
        lock.unlock()
        deadline?.cancel()
        active?.cancel()
        pending?.resume(with: result)
    }
}
