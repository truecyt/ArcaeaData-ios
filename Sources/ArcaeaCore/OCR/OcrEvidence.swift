import Foundation

public enum OcrReviewIssue: Hashable, Codable, Sendable {
    case chart, chartConflict, ambiguousChart, notes, ambiguousNumbers, formula, pure, shinyPure, clear, clearConflict
    case missing(OcrRegionKind), conflicting(OcrRegionKind), invalidCount(OcrRegionKind), legacy

    public var description: String {
        switch self {
        case .chart: return "当前曲库无法唯一匹配曲名和难度，请选择谱面。"
        case .chartConflict: return "谱面候选不一致，请核对曲名、难度和谱面编号。"
        case .ambiguousChart: return "多个谱面同样符合截图读数，请核对曲名和难度。"
        case .notes: return "识别物量与本地谱面不一致，请核对谱面。"
        case .ambiguousNumbers: return "分数、Far、Lost 有多组可行组合，请对照原图选择。"
        case .formula: return "分数、Far、Lost 与谱面物量不满足判定公式，请一起核对。"
        case .pure: return "Pure 与谱面物量、Far、Lost 不一致，请核对判定。"
        case .shinyPure: return "大 Pure 与分数、Far、Lost 不一致，请核对判定。"
        case .clear: return "未识别出通关状态，请核对结算标签。"
        case .clearConflict: return "通关标签或对应判定不一致，请对照原图核对通关、Far 和 Lost。"
        case let .missing(field): return "未识别出\(field.label)，请补填。"
        case let .conflicting(field): return "\(field.label) 有冲突的读数，请查看截图局部。"
        case let .invalidCount(field): return "\(field.label) 须为 0 至谱面物量之间的整数。"
        case .legacy: return "此结果缺少可区分冲突的识别记录，请手动校对或重新识别。"
        }
    }
}

public struct OcrFallbackObservations: Equatable, Codable, Sendable {
    let scores: [Int]
    let fars: [Int]
    let losts: [Int]
    let pure: Int?
    let shinyPure: Int?
    let chartIDs: [Int]
    let truncated: Bool?

    func uniquelyConfirms(score: Int, judgments: Judgments, notes: Int) -> Bool {
        guard truncated != true, pure == judgments.pure, shinyPure == judgments.shinyPure,
              [scores, fars, losts].allSatisfy({ (1...64).contains($0.count) }),
              scores.count * fars.count * losts.count <= 32_768 else { return false }
        let solutions = OcrCandidateFusion.solutions(notes: notes, scores: Array(Set(scores)), fars: Array(Set(fars)),
            losts: Array(Set(losts)), observations: self)
        return solutions.count == 1 && solutions.first?.0 == score && solutions.first?.1 == judgments
    }

    func numbers(_ field: OcrRegionKind) -> [Int] {
        switch field {
        case .score: return scores
        case .far: return fars
        case .lost: return losts
        default: return []
        }
    }
}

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
    public let blockingIssues: [OcrReviewIssue]?
    let observations: OcrFallbackObservations?

    public init(engine: String, regions: [OcrRegionKind: OcrRegionBox], candidates: [OcrTextCandidate],
                reviewFields: [OcrRegionKind], reasons: [String], isSufficient: Bool, blockingIssues: [OcrReviewIssue]? = nil,
                observations: OcrFallbackObservations? = nil) {
        self.engine = engine
        self.regions = regions.mapValues { $0.clamped() }
        self.candidates = Array(candidates.prefix(60))
        self.reviewFields = OcrRegionKind.allCases.filter { reviewFields.contains($0) }
        self.reasons = Array(reasons.prefix(8)).map { String($0.prefix(256)) }
        self.blockingIssues = blockingIssues.map { issues in
            var seen = Set<OcrReviewIssue>()
            return issues.filter { seen.insert($0).inserted }
        }
        self.isSufficient = isSufficient && reviewFields.isEmpty && blockingIssues?.isEmpty != false
        self.observations = observations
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
                               songs: [Song], cleared: Bool?, clearType: ClearType? = nil, clearConflict: Bool = false, debugLog: String = "") -> OcrReading {
        let bounded = Array(candidates.prefix(60))
        let matches = chartCandidates(bounded, songs: songs)
        let selected = matches.first
        let scores = numbers(.score, in: bounded)
        let fars = numbers(.far, in: bounded)
        let losts = numbers(.lost, in: bounded)
        var reviewFields: [OcrRegionKind] = []
        var reasons: [String] = []
        var issues: [OcrReviewIssue] = clearConflict ? [.clearConflict] : []
        if matches.count > 1 { issues.append(.chartConflict) }
        if matches.count != 1 || (selected?.confidence ?? 0) < reliableConfidence {
            reviewFields += [.title, .difficulty]
            reasons.append("曲名或难度证据不足，请确认谱面。")
        }
        let solutions = matches.count == 1 ? Self.solutions(notes: selected?.chart.notes, scores: scores.map(\.value),
            fars: fars.map(\.value), losts: losts.map(\.value)) : []
        let solution = solutions.count == 1 ? solutions.first : nil
        if solutions.count > 1 { issues.append(.ambiguousNumbers) }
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
            if strong.contains(where: { $0.value != value }) { issues.append(.conflicting(field)) }
            if !strong.contains(where: { $0.value == value }) {
                reviewFields.append(field)
                reasons.append("\(field.label) 视觉置信度不足，请查看截图局部。")
            } else if strong.contains(where: { $0.value != value }) {
                reviewFields.append(field)
                reasons.append("\(field.label) 存在冲突的视觉候选，请查看截图局部。")
            }
        }
        let evidence = OcrReviewEvidence(engine: "Apple Vision", regions: regions, candidates: bounded,
            reviewFields: reviewFields, reasons: reasons, isSufficient: reviewFields.isEmpty, blockingIssues: issues)
        return OcrReading(chart: selected.map { canonical($0.song, $0.chart) }, score: values[.score] ?? nil,
            pure: solution?.1.pure, shinyPure: solution?.1.shinyPure, far: values[.far] ?? nil,
            lost: values[.lost] ?? nil, cleared: cleared, clearType: clearType, verification: evidence.isSufficient ? "verified" : "partial",
            message: evidence.reasons.joined(separator: "\n"), debugLog: debugLog, evidence: evidence)
    }

    public static func fuse(native: OcrReading, fallback: OcrReading, songs: [Song], automatic: Bool) -> OcrReading {
        guard let nativeEvidence = native.evidence else { return fallback }
        let nativeChart = native.findLocal(songs: songs)?.chart
        let fallbackChart = fallback.findLocal(songs: songs)?.chart
        let raw = fallback.evidence?.observations
        let alternativeIDs = Set(raw?.chartIDs ?? [])
        let resolved: OcrChart?
        if alternativeIDs.count > 1, nativeEvidence.blockingIssues?.contains(.chartConflict) == false {
            if let nativeChart, alternativeIDs.contains(nativeChart.id), !nativeEvidence.reviewFields.contains(.title),
               !nativeEvidence.reviewFields.contains(.difficulty) { resolved = native.chart }
            else { resolved = disambiguate(alternativeIDs, using: nativeEvidence.candidates, songs: songs) }
        } else { resolved = nil }
        let sameChart = nativeChart != nil && nativeChart?.id == fallbackChart?.id
        let useNative = nativeEvidence.isSufficient && (!automatic || sameChart || fallback.chart == nil)
        let base = useNative ? native : fallback
        let other = useNative ? fallback : native
        let selectedChart = resolved ?? base.chart ?? other.chart
        let chart = resolved?.findLocal(songs: songs)?.chart ?? (useNative ? nativeChart : fallbackChart ?? nativeChart)
        func observed(_ field: OcrRegionKind) -> Int? { base.number(for: field) ?? other.number(for: field) }
        var issues = nativeEvidence.blockingIssues ?? (nativeEvidence.isSufficient ? [] : [.legacy])
        issues += fallback.evidence?.blockingIssues ?? []
        if resolved != nil { issues.removeAll { $0 == .ambiguousChart } }
        func options(_ field: OcrRegionKind) -> [Int] {
            var values = Set(numbers(field, in: nativeEvidence.candidates).map(\.value))
            values.formUnion(raw?.numbers(field) ?? [])
            if let fallbackValue = fallback.number(for: field) { values.insert(fallbackValue) }
            return Array(values)
        }
        let scores = options(.score), fars = options(.far), losts = options(.lost)
        let exceedsLimit = raw?.truncated == true || scores.count * fars.count * losts.count > 32_768
        let viable = exceedsLimit ? [] : solutions(notes: chart?.notes, scores: scores, fars: fars, losts: losts, observations: raw)
        if exceedsLimit || viable.count > 1 { issues.append(.ambiguousNumbers) }
        if viable.count == 1, let unique = viable.first, raw?.pure != nil || raw?.shinyPure != nil,
           unique.0 == observed(.score), unique.1.far == observed(.far), unique.1.lost == observed(.lost) {
            issues.removeAll { $0 == .ambiguousNumbers }
        }
        var reviewFields = nativeEvidence.reviewFields.filter { $0 == .title || $0 == .difficulty }
        if fallback.chart == nil, native.chart != nil, !reviewFields.isEmpty { issues.append(.chartConflict) }
        if let fallbackClaim = fallback.chart {
            if fallbackChart == nil || (nativeChart != nil && !sameChart && resolved == nil && !nativeEvidence.reviewFields.contains(.title)) ||
                (fallbackClaim.sequence != nil && fallbackClaim.sequence != fallbackChart?.id) {
                issues.append(.chartConflict)
            }
            if let fallbackChart, fallbackClaim.notes != fallbackChart.notes { issues.append(.notes) }
            if let reference = resolved?.findLocal(songs: songs)?.chart ?? fallbackChart,
               contradictsChart(reference, title: resolved?.title ?? fallbackClaim.title,
                   candidates: nativeEvidence.candidates, songs: songs) { issues.append(.chartConflict) }
        }
        if fallback.verification == "mismatch" { issues.append(.formula) }
        if !["verified", "repaired", "partial", "mismatch"].contains(fallback.verification) { issues.append(.legacy) }
        if fallback.verification == "partial", fallback.evidence?.blockingIssues == nil,
           fallback.score != nil, fallback.far != nil, fallback.lost != nil {
            issues.append(fallback.message.contains("多组") ? .ambiguousNumbers : .legacy)
        }
        for field in numericFields {
            let value = observed(field)
            let strong = numbers(field, in: nativeEvidence.candidates).filter { $0.confidence >= reliableConfidence }
            let conflicting = strong.contains { $0.value != value && value != nil } ||
                (useNative && fallback.number(for: field).map { $0 != value } == true)
            if conflicting { issues.append(.conflicting(field)) }
            if conflicting || !strong.contains(where: { $0.value == value }) {
                reviewFields.append(field)
            }
        }
        let comparableJudgments = useNative || numericFields.allSatisfy { field in
            native.number(for: field).map { $0 == observed(field) } ?? true
        }
        if let chart, let score = observed(.score), let far = observed(.far), let lost = observed(.lost),
           let judgments = JudgmentRange.from(notes: chart.notes, far: far, lost: lost)?.fromScore(score) {
            if let pure = raw?.pure, judgments.pure != pure { issues.append(.pure) }
            if let shiny = raw?.shinyPure, judgments.shinyPure != shiny { issues.append(.shinyPure) }
            if comparableJudgments {
                if let pure = other.pure, judgments.pure != pure { issues.append(.pure) }
                if let shiny = other.shinyPure, judgments.shinyPure != shiny { issues.append(.shinyPure) }
            }
        }
        if let nativeClear = native.cleared, let fallbackClear = fallback.cleared, nativeClear != fallbackClear {
            issues.append(.clearConflict)
        }
        if let nativeType = native.clearType, let fallbackType = fallback.clearType, nativeType != fallbackType {
            issues.append(.clearConflict)
        }
        let machineChecked = nativeEvidence.isSufficient && chart.flatMap { base.verifiedScore(localChart: $0) } != nil
        var seen = Set<OcrReviewIssue>()
        issues = issues.filter { seen.insert($0).inserted }
        let evidence = OcrReviewEvidence(engine: "Apple Vision + Tesseract WASM", regions: nativeEvidence.regions,
            candidates: nativeEvidence.candidates, reviewFields: reviewFields, reasons: issues.map(\.description),
            isSufficient: machineChecked, blockingIssues: issues, observations: raw)
        let clear = fallback.cleared ?? native.cleared
        return OcrReading(chart: selectedChart, score: observed(.score), pure: base.pure, shinyPure: base.shinyPure,
            far: observed(.far), lost: observed(.lost), cleared: clear, clearType: base.clearType ?? other.clearType,
            verification: evidence.isSufficient ? "verified" : "partial",
            debugLog: OcrDiagnostics.clampLog(native.debugLog + "\n[WASM fallback]\n" + fallback.debugLog), evidence: evidence)
    }

    private static func disambiguate(_ ids: Set<Int>, using candidates: [OcrTextCandidate], songs: [Song]) -> OcrChart? {
        let pool = songs.flatMap { song in song.charts.filter { ids.contains($0.id) }.map { canonical(song, $0) } }
        guard pool.count == ids.count else { return nil }
        let strong = candidates.filter { $0.confidence >= reliableConfidence }
        let titles = Set(strong.filter { $0.field == .title }.map { normalize($0.text) })
            .intersection(pool.map { normalize($0.title) })
        let words = Set(strong.filter { $0.field == .difficulty }.flatMap {
            $0.text.uppercased().components(separatedBy: CharacterSet.alphanumerics.inverted)
        })
        let difficulties = Difficulty.allCases.filter { words.contains($0.rawValue) || words.contains($0.label.uppercased()) }.map(\.label)
        let remaining = pool.filter { (titles.isEmpty || titles.contains(normalize($0.title))) &&
            (difficulties.isEmpty || difficulties.contains($0.difficulty)) }
        return remaining.count == 1 ? remaining.first : nil
    }

    fileprivate static func solutions(notes: Int?, scores: [Int], fars: [Int], losts: [Int],
                                  observations: OcrFallbackObservations? = nil) -> [(Int, Judgments)] {
        guard let notes else { return [] }
        var viable: [(Int, Judgments)] = []
        for far in fars {
            for lost in losts {
                guard let range = JudgmentRange.from(notes: notes, far: far, lost: lost) else { continue }
                for score in scores {
                    if let judgments = range.fromScore(score) {
                        if let pure = observations?.pure, pure != judgments.pure { continue }
                        if let shiny = observations?.shinyPure, shiny != judgments.shinyPure { continue }
                        viable.append((score, judgments))
                        if viable.count == 2 { return viable }
                    }
                }
            }
        }
        return viable
    }

    private static func contradictsChart(_ chart: Chart, title: String, candidates: [OcrTextCandidate], songs: [Song]) -> Bool {
        let expectedTitle = normalize(title)
        for candidate in candidates where candidate.confidence >= reliableConfidence {
            if candidate.field == .difficulty {
                let words = candidate.text.uppercased().components(separatedBy: CharacterSet.alphanumerics.inverted)
                if Difficulty.allCases.contains(where: { $0 != chart.difficulty &&
                    (words.contains($0.rawValue) || words.contains($0.label.uppercased())) }) { return true }
            } else if candidate.field == .title {
                let other = normalize(candidate.text)
                if other != expectedTitle, songs.contains(where: { song in
                    song.charts.contains { normalize($0.variant?.title ?? song.title) == other }
                }) { return true }
            }
        }
        return false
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
        return sortedCandidates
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
