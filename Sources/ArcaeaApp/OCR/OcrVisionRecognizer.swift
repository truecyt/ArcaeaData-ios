import ArcaeaCore
import CoreGraphics
import CoreImage
import Foundation
import Vision

private let ocrVisionWorker = DispatchQueue(label: "dev.chartarchive.arcaea.vision", qos: .userInitiated)

struct OcrVisionRecognizer {
    struct NumericRowObservation {
        let text: String
        let confidence: Float
        let bounds: CGRect
    }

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
            var evidenceRegions = regions
            var logs = ["[Apple Vision] accurate revision=\(probe.revision) languages=\(Array(Set(languages)).sorted().joined(separator: ","))"]
            for field in OcrRegionKind.allCases {
                try operation.checkCancellation()
                guard let box = regions[field] else { continue }
                let found: [OcrTextCandidate] = try autoreleasepool {
                    guard let crop = Self.boundedCrop(image, box: box) else { return [] }
                    var originalResults: [OcrTextCandidate] = []
                    var additionalResults: [OcrTextCandidate] = []
                    let numeric = field == .score || field == .far || field == .lost
                    let contextual = field == .far || field == .lost
                    let contextBox = Self.contextualBox(box)
                    let contextCrop = contextual ? Self.boundedCrop(image, box: contextBox) : nil
                    let valueMinX = CGFloat((box.clamped().x - contextBox.x) / contextBox.w)
                    let variants: [(name: String, contrast: Bool, contextual: Bool)] = [
                        ("accurate-color", false, false),
                        ("accurate-contrast", true, false),
                        ("context-color", false, true),
                        ("context-contrast", true, true)
                    ]
                    let variantCount = contextual ? 4 : (numeric ? 2 : 1)
                    for variant in variants.prefix(variantCount) {
                        try operation.checkCancellation()
                        guard let source = variant.contextual ? contextCrop : crop else { continue }
                        let input: CGImage
                        if variant.contrast {
                            let filtered = CIImage(cgImage: source).applyingFilter("CIColorControls",
                                parameters: [kCIInputSaturationKey: 0, kCIInputContrastKey: 1.8])
                            guard let contrast = context.createCGImage(filtered, from: filtered.extent) else { continue }
                            input = contrast
                        } else { input = source }
                        let request = VNRecognizeTextRequest()
                        request.recognitionLevel = .accurate
                        request.recognitionLanguages = numeric ? ["en-US"] : Array(Set(languages)).sorted()
                        request.usesLanguageCorrection = !numeric
                        request.automaticallyDetectsLanguage = false
                        request.minimumTextHeight = 0.01
                        if field == .title { request.customWords = words }
                        let requestStart = Date()
                        try operation.perform(request, image: input)
                        let observations = Array((request.results ?? []).prefix(6))
                        if numeric {
                            let details: [String] = observations.enumerated().flatMap { index, observation in
                                let bounds = observation.boundingBox
                                let position = String(format: "%.2f,%.2f,%.2f,%.2f", bounds.minX,
                                    bounds.minY, bounds.width, bounds.height)
                                return observation.topCandidates(3).map { candidate in
                                    let label = Self.judgmentLabel(candidate.string).map { "label-\($0):" } ?? ""
                                    return "o\(index)[\(position)]=" + label + Self.numericDiagnostic(candidate.string, field: field)
                                        + "@\(String(format: "%.2f", candidate.confidence))"
                                }
                            }
                            let elapsed = Int(Date().timeIntervalSince(requestStart) * 1000)
                            logs.append("numeric field=\(field.rawValue) pass=\(variant.name) revision=\(request.revision) size=\(input.width)x\(input.height) observations=\(observations.count) elapsedMs=\(elapsed) \(details.joined(separator: ","))")
                        }
                        if variant.contextual {
                            let rowObservations = observations.flatMap { observation in
                                observation.topCandidates(3).map { candidate in
                                    NumericRowObservation(text: candidate.string, confidence: candidate.confidence,
                                        bounds: observation.boundingBox)
                                }
                            }
                            let associated = Self.contextualCandidates(field: field, observations: rowObservations,
                                valueMinX: valueMinX)
                            additionalResults += associated
                            if !associated.isEmpty { evidenceRegions[field] = contextBox }
                            let values = associated.map { "\($0.text)@\(String(format: "%.2f", $0.confidence))" }
                                .joined(separator: ",")
                            let labels = Array(Set(rowObservations.compactMap { Self.judgmentLabel($0.text) }))
                                .sorted().joined(separator: ",")
                            logs.append("context field=\(field.rawValue) labels=\(labels) associated=\(associated.count) valueMinX=\(String(format: "%.2f", valueMinX)) \(values)")
                        } else {
                            for observation in observations {
                                for candidate in observation.topCandidates(3) {
                                    originalResults.append(OcrTextCandidate(field: field, text: candidate.string,
                                        confidence: candidate.confidence))
                                }
                            }
                        }
                        let lines = observations.compactMap { $0.topCandidates(1).first }
                        if field == .title, lines.count > 1 {
                            originalResults.append(OcrTextCandidate(field: field,
                                text: lines.map(\.string).joined(separator: " "),
                                confidence: lines.map(\.confidence).min() ?? 0))
                        }
                    }
                    var retained = Self.rankedCandidates(originalResults)
                    for candidate in Self.rankedCandidates(additionalResults) {
                        if let index = retained.firstIndex(where: { $0.text == candidate.text }) {
                            if candidate.confidence > retained[index].confidence { retained[index] = candidate }
                        } else if retained.count < 12 { retained.append(candidate) }
                    }
                    return retained
                }
                candidates += found
                let numeric = field == .score || field == .far || field == .lost
                let safeCandidates = found.map { candidate in
                    let value = numeric ? Self.numericDiagnostic(candidate.text, field: field) : "text"
                    return "\(value)@\(String(format: "%.2f", candidate.confidence))"
                }.joined(separator: ",")
                logs.append("\(field.rawValue) candidates=\(found.count) \(safeCandidates)")
            }
            try operation.checkCancellation()
            let clear = try autoreleasepool { try Self.readClear(image: image, score: regions[.score],
                operation: operation) }
            logs.append("elapsed=\(Int(Date().timeIntervalSince(start) * 1000))ms clear=\(clear.value?.rawValue ?? "unknown")")
            return OcrCandidateFusion.resolve(candidates: candidates, regions: evidenceRegions, songs: snapshot.songs,
                cleared: clear.value?.cleared, clearType: clear.value, clearConflict: clear.conflicting, debugLog: OcrDiagnostics.clampLog(logs.joined(separator: "\n")))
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

    static func contextualBox(_ box: OcrRegionBox) -> OcrRegionBox {
        let selected = box.clamped()
        let left = max(0, selected.x - selected.w)
        return OcrRegionBox(x: left, y: selected.y, w: selected.x + selected.w - left, h: selected.h)
    }

    static func contextualCandidates(field: OcrRegionKind, observations: [NumericRowObservation],
                                     valueMinX: CGFloat) -> [OcrTextCandidate] {
        guard field == .far || field == .lost else { return [] }
        let expected = field.rawValue.uppercased()
        let bounded = Array(observations.prefix(18))
        if bounded.contains(where: { observation in
            guard let label = judgmentLabel(observation.text) else { return false }
            return label != expected
        }) { return [] }
        let labels = bounded.filter {
            $0.text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() == expected
                && $0.bounds.maxX <= valueMinX + 0.05
        }
        var values: [OcrTextCandidate] = []
        for observation in bounded {
            let text = observation.text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            if judgmentLabel(text) == expected, observation.bounds.minX < valueMinX,
               observation.bounds.maxX > valueMinX,
               let number = rowValue(String(text.dropFirst(expected.count)).trimmingCharacters(in: .whitespaces)) {
                values.append(OcrTextCandidate(field: field, text: String(number), confidence: observation.confidence))
            }
            guard let number = rowValue(text), observation.bounds.midX >= valueMinX else { continue }
            for label in labels where observation.bounds.minX >= label.bounds.maxX {
                let overlap = min(label.bounds.maxY, observation.bounds.maxY)
                    - max(label.bounds.minY, observation.bounds.minY)
                guard overlap >= min(label.bounds.height, observation.bounds.height) * 0.5 else { continue }
                values.append(OcrTextCandidate(field: field, text: String(number),
                    confidence: min(label.confidence, observation.confidence)))
            }
        }
        return rankedCandidates(values)
    }

    private static func rowValue(_ text: String) -> Int? {
        guard !text.isEmpty, text.count <= 8, text.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return Int(text)
    }

    private static func judgmentLabel(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard let range = text.range(of: "^(PURE|FAR|LOST)(?=\\s|[0-9]|$)", options: .regularExpression) else { return nil }
        return String(text[range])
    }

    private static func rankedCandidates(_ candidates: [OcrTextCandidate]) -> [OcrTextCandidate] {
        var best: [String: OcrTextCandidate] = [:]
        for candidate in candidates where candidate.confidence >= 0.15 {
            if candidate.confidence > (best[candidate.text]?.confidence ?? -1) { best[candidate.text] = candidate }
        }
        return Array(best.values.sorted {
            $0.confidence == $1.confidence ? $0.text < $1.text : $0.confidence > $1.confidence
        }.prefix(12))
    }

    private static func numericDiagnostic(_ raw: String, field: OcrRegionKind) -> String {
        let text = raw.precomposedStringWithCompatibilityMapping
            .replacingOccurrences(of: "(?i)\\b(?:far|lost|score)\\b", with: "", options: .regularExpression)
        let separators = " ,.'’\n\t"
        if text.allSatisfy({ $0.isASCII && ($0.isNumber || separators.contains($0)) }) {
            let digits = text.filter(\.isNumber)
            guard !digits.isEmpty else { return "rejected:no-digits" }
            guard digits.count <= 8, let value = Int(digits) else { return "rejected:digit-count" }
            guard field != .score || value <= 10_100_000 else { return "rejected:score-range" }
            return "number:\(value)"
        }
        if text.allSatisfy({ $0.isASCII && ($0.isNumber || "Il|Oo".contains($0) || separators.contains($0)) }) {
            let pattern = text.filter { !separators.contains($0) }
            return "rejected:glyph-\(String(pattern.prefix(16)))"
        }
        return "rejected:non-numeric(chars=\(text.count))"
    }

    private static func readClear(image: CGImage, score: OcrRegionBox?, operation: OcrVisionOperation<OcrReading>) throws -> (value: ClearType?, conflicting: Bool) {
        guard let score else { return (nil, false) }
        let box = OcrRegionBox(x: score.x - score.w * 0.1, y: score.y - score.h * 1.1,
            w: score.w * 1.2, h: score.h * 0.9)
        guard let crop = boundedCrop(image, box: box) else { return (nil, false) }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["en-US"]
        request.usesLanguageCorrection = false
        try operation.perform(request, image: crop)
        let text = (request.results ?? []).prefix(6).compactMap { $0.topCandidates(1).first }
            .filter { $0.confidence >= OcrCandidateFusion.reliableConfidence }.map(\.string)
            .joined(separator: " ").uppercased()
        let labels: [(ClearType, String)] = [(.pureMemory, #"\bPURE\s*MEMORY\b"#), (.fullRecall, #"\bFULL\s*RECALL\b"#),
            (.clear, #"\b(?:TRACK\s*COMPLETE|(?:EASY|HARD)\s*CLEAR)\b"#), (.trackLost, #"\bTRACK\s*(?:LOST|FAILED)\b"#)]
        let matches = labels.filter { text.range(of: $0.1, options: .regularExpression) != nil }
        return (matches.count == 1 ? matches.first?.0 : nil, matches.count > 1)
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
