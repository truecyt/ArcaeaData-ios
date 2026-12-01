import Foundation

public struct OcrTextCandidate: Equatable, Codable, Sendable {
    public let field: OcrRegionKind
    public let text: String
    public let confidence: Float

    public init(field: OcrRegionKind, text: String, confidence: Float) {
        self.field = field
        self.text = String(text.prefix(256))
        self.confidence = confidence.isFinite ? min(1, max(0, confidence)) : 0
    }
}

public struct OcrReviewEvidence: Equatable, Codable, Sendable {
    public let engine: String
    public let regions: [OcrRegionKind: OcrRegionBox]
    public let candidates: [OcrTextCandidate]
    public let reviewFields: [OcrRegionKind]
    public let reasons: [String]
    public let isSufficient: Bool

    public init(engine: String, regions: [OcrRegionKind: OcrRegionBox], candidates: [OcrTextCandidate],
                reviewFields: [OcrRegionKind], reasons: [String], isSufficient: Bool) {
        self.engine = engine
        self.regions = regions.mapValues { $0.clamped() }
        self.candidates = Array(candidates.prefix(60))
        self.reviewFields = OcrRegionKind.allCases.filter { reviewFields.contains($0) }
        self.reasons = Array(reasons.prefix(8)).map { String($0.prefix(256)) }
        self.isSufficient = isSufficient && reviewFields.isEmpty
    }
}

public enum OcrCandidateFusion {
    public static let reliableConfidence: Float = 0.85
    private static let numericFields: [OcrRegionKind] = [.score, .far, .lost]

    private struct NumericCandidate {
        let value: Int
        let confidence: Float
    }

    public static func resolve(candidates: [OcrTextCandidate], regions: [OcrRegionKind: OcrRegionBox],
                               songs: [Song], cleared: Bool?, debugLog: String = "") -> OcrReading {
        let bounded = Array(candidates.prefix(60))
        let matches = chartCandidates(bounded, songs: songs)
        let selected = matches.first
        let scores = numbers(.score, in: bounded)
        let fars = numbers(.far, in: bounded)
        let losts = numbers(.lost, in: bounded)
        var reviewFields: [OcrRegionKind] = []
        var reasons: [String] = []
        if matches.count != 1 || (selected?.confidence ?? 0) < reliableConfidence {
            reviewFields += [.title, .difficulty]
            reasons.append("曲名或难度证据不足，请确认谱面。")
        }
        var solutions: [(Int, Judgments)] = []
        if matches.count == 1, let selected {
            for score in scores {
                for far in fars {
                    for lost in losts {
                        if let judgments = JudgmentRange.from(notes: selected.chart.notes, far: far.value,
                            lost: lost.value)?.fromScore(score.value) {
                            solutions.append((score.value, judgments))
                        }
                    }
                }
            }
        }
        let solution = solutions.count == 1 ? solutions.first : nil
        if solution == nil {
            reviewFields += numericFields
            reasons.append(solutions.isEmpty ? "分数、Far、Lost 未能通过整数判定公式，请一起校对。"
                : "分数、Far、Lost 存在多个可行组合，请一起校对。")
        }
        let values: [OcrRegionKind: Int?] = [.score: solution?.0 ?? scores.first?.value,
            .far: solution?.1.far ?? fars.first?.value, .lost: solution?.1.lost ?? losts.first?.value]
        for field in numericFields {
            let options = numbers(field, in: bounded)
            let value = values[field] ?? nil
            let strong = options.filter { $0.confidence >= reliableConfidence }
            if !strong.contains(where: { $0.value == value }) {
                reviewFields.append(field)
                reasons.append("\(field.label) 视觉置信度不足，请查看截图局部。")
            } else if strong.contains(where: { $0.value != value }) {
                reviewFields.append(field)
                reasons.append("\(field.label) 存在冲突的视觉候选，请查看截图局部。")
            }
        }
        let evidence = OcrReviewEvidence(engine: "Apple Vision", regions: regions, candidates: bounded,
            reviewFields: reviewFields, reasons: reasons, isSufficient: reviewFields.isEmpty)
        return OcrReading(chart: selected.map { canonical($0.song, $0.chart) }, score: values[.score] ?? nil,
            pure: solution?.1.pure, shinyPure: solution?.1.shinyPure, far: values[.far] ?? nil,
            lost: values[.lost] ?? nil, cleared: cleared, verification: evidence.isSufficient ? "verified" : "partial",
            message: evidence.reasons.joined(separator: "\n"), debugLog: debugLog, evidence: evidence)
    }

    public static func fuse(native: OcrReading, fallback: OcrReading, songs: [Song], automatic: Bool) -> OcrReading {
        guard let nativeEvidence = native.evidence else { return fallback }
        let sameChart = native.findLocal(songs: songs)?.chart.id == fallback.findLocal(songs: songs)?.chart.id
        let base = nativeEvidence.isSufficient && (!automatic || sameChart) ? native : fallback
        var reviewFields: [OcrRegionKind] = []
        var reasons: [String] = []
        let values: [OcrRegionKind: Int?] = [.score: base.score, .far: base.far, .lost: base.lost]
        for field in numericFields {
            let options = numbers(field, in: nativeEvidence.candidates)
            let value = values[field] ?? nil
            let strong = options.filter { $0.confidence >= reliableConfidence }
            if !strong.contains(where: { $0.value == value }) || strong.contains(where: { $0.value != value }) {
                reviewFields.append(field)
            }
            let fallbackValue: Int?
            switch field {
            case .score: fallbackValue = fallback.score
            case .far: fallbackValue = fallback.far
            case .lost: fallbackValue = fallback.lost
            default: fallbackValue = nil
            }
            if nativeEvidence.isSufficient, let fallbackValue, fallbackValue != value {
                reviewFields.append(field)
            }
        }
        let match = base.findLocal(songs: songs)
        let formula = match.flatMap { base.verifiedScore(localChart: $0.chart) }
        if formula == nil {
            reviewFields += numericFields
            reasons.append("分数、Far、Lost 未能共同确认，请一起校对。")
        }
        if match == nil || nativeEvidence.reviewFields.contains(.title)
            || nativeEvidence.reviewFields.contains(.difficulty)
            || (native.chart != nil && !sameChart) {
            reviewFields += [.title, .difficulty]
            reasons.append("曲名或难度候选不一致，请确认谱面。")
        }
        if let nativeClear = native.cleared, let fallbackClear = fallback.cleared, nativeClear != fallbackClear {
            reviewFields += numericFields
            reasons.append("通关状态识别不一致，请在校对页确认通关状态。")
        }
        if !reviewFields.isEmpty {
            reasons.append("识别引擎证据不足或候选冲突，请查看标记字段并手动确认。")
        }
        let evidence = OcrReviewEvidence(engine: "Apple Vision + Tesseract WASM", regions: nativeEvidence.regions,
            candidates: nativeEvidence.candidates, reviewFields: reviewFields, reasons: reasons,
            isSufficient: reviewFields.isEmpty)
        let clear = fallback.cleared ?? native.cleared
        return OcrReading(chart: base.chart, score: base.score, pure: base.pure, shinyPure: base.shinyPure,
            far: base.far, lost: base.lost, cleared: clear, verification: evidence.isSufficient ? "verified" : "partial",
            message: reasons.joined(separator: "\n"),
            debugLog: OcrDiagnostics.clampLog(native.debugLog + "\n[WASM fallback]\n" + fallback.debugLog), evidence: evidence)
    }

    private static func numbers(_ field: OcrRegionKind, in candidates: [OcrTextCandidate]) -> [NumericCandidate] {
        var values: [Int: Float] = [:]
        for candidate in candidates where candidate.field == field {
            let text = candidate.text.precomposedStringWithCompatibilityMapping
                .replacingOccurrences(of: "(?i)\\b(?:far|lost|score)\\b", with: "", options: .regularExpression)
            guard text.allSatisfy({ $0.isASCII && ($0.isNumber || " ,.'’\n\t".contains($0)) }) else { continue }
            let digits = text.filter(\.isNumber)
            guard !digits.isEmpty, digits.count <= 8, let value = Int(digits),
                  field != .score || value <= 10_100_000 else { continue }
            values[value] = max(values[value] ?? 0, candidate.confidence)
        }
        let numericCandidates: [NumericCandidate] = values.map {
            NumericCandidate(value: $0.key, confidence: $0.value)
        }
        let sortedCandidates: [NumericCandidate] = numericCandidates.sorted { first, second in
            if first.confidence == second.confidence {
                return first.value < second.value
            }
            return first.confidence > second.confidence
        }
        return Array(sortedCandidates.prefix(5))
    }

    private static func chartCandidates(_ candidates: [OcrTextCandidate], songs: [Song])
        -> [(song: Song, chart: Chart, confidence: Float)] {
        var matches: [(song: Song, chart: Chart, confidence: Float)] = []
        let titles = candidates.filter { $0.field == .title }
        let difficulties = candidates.filter { $0.field == .difficulty }
        for song in songs {
            for chart in song.charts {
                let name = normalize(chart.variant?.title ?? song.title)
                let titleConfidence = titles.filter { normalize($0.text) == name }.map(\.confidence).max() ?? 0
                let difficultyConfidence = difficulties.filter {
                    let words = $0.text.uppercased().components(separatedBy: CharacterSet.alphanumerics.inverted)
                    return words.contains(chart.difficulty.rawValue) || words.contains(chart.difficulty.label.uppercased())
                }.map(\.confidence).max() ?? 0
                if titleConfidence > 0, difficultyConfidence > 0 {
                    matches.append((song, chart, min(titleConfidence, difficultyConfidence)))
                }
            }
        }
        return Array(matches.sorted { $0.confidence == $1.confidence ? $0.chart.id < $1.chart.id
            : $0.confidence > $1.confidence }.prefix(8))
    }

    private static func canonical(_ song: Song, _ chart: Chart) -> OcrChart {
        OcrChart(title: chart.variant?.title ?? song.title, pack: chart.variant?.pack ?? song.pack,
            difficulty: chart.difficulty.label, notes: chart.notes, sequence: chart.id)
    }

    private static func normalize(_ text: String) -> String {
        text.precomposedStringWithCompatibilityMapping.folding(options: [.caseInsensitive, .diacriticInsensitive],
            locale: Locale(identifier: "en_US_POSIX")).unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
            .map(String.init).joined()
    }
}
