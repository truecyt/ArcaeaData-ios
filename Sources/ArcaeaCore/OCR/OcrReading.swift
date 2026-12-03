import CoreFoundation
import Foundation

public struct OcrChart: Equatable, Sendable {
    public let title: String
    public let pack: String
    public let difficulty: String
    public let notes: Int?
    public let sequence: Int?

    public init(title: String, pack: String, difficulty: String, notes: Int? = nil, sequence: Int? = nil) {
        self.title = title
        self.pack = pack
        self.difficulty = difficulty
        self.notes = notes
        self.sequence = sequence
    }

    public func findLocal(songs: [Song]) -> (song: Song, chart: Chart)? {
        let candidates = songs.flatMap { song in
            song.charts.compactMap { chart -> (song: Song, chart: Chart)? in
                let matchesDifficulty = chart.difficulty.label.caseInsensitiveCompare(difficulty) == .orderedSame
                    || chart.difficulty.rawValue.caseInsensitiveCompare(difficulty) == .orderedSame
                let name = chart.variant?.title ?? song.title
                guard matchesDifficulty, Self.normalize(name) == Self.normalize(title) else { return nil }
                return (song, chart)
            }
        }
        let samePack = candidates.filter { Self.normalize($0.chart.variant?.pack ?? $0.song.pack) == Self.normalize(pack) }
        let pool = samePack.isEmpty ? candidates.filter { $0.chart.notes == notes } : samePack
        if pool.count == 1 { return pool[0] }
        let sameNotes = pool.filter { $0.chart.notes == notes }
        if sameNotes.count == 1 { return sameNotes[0] }
        let sameSequence = pool.filter { $0.chart.id == sequence && $0.chart.notes == notes }
        return sameSequence.count == 1 ? sameSequence[0] : nil
    }

    public func toJson() -> [String: Any] {
        var json: [String: Any] = ["title": title, "pack": pack, "difficulty": difficulty]
        if let notes { json["notes"] = notes }
        if let sequence { json["sequence"] = sequence }
        return json
    }

    fileprivate static func read(json: [String: Any]) throws -> OcrChart {
        try OcrChart(title: OcrReading.requiredString("title", in: json),
                     pack: OcrReading.requiredString("pack", in: json),
                     difficulty: OcrReading.requiredString("difficulty", in: json),
                     notes: OcrReading.number(json["notes"]), sequence: OcrReading.number(json["sequence"]))
    }

    private static func normalize(_ text: String) -> String {
        text.precomposedStringWithCompatibilityMapping
            .lowercased(with: Locale(identifier: "en_US_POSIX"))
            .replacingOccurrences(of: "‘", with: "'")
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public struct OcrReading: Equatable, Sendable {
    public enum ReadError: Error, Equatable {
        case missingOrInvalidField(String)
    }

    public let chart: OcrChart?
    public let score: Int?
    public let pure: Int?
    public let shinyPure: Int?
    public let far: Int?
    public let lost: Int?
    public let cleared: Bool?
    public let clearType: ClearType?
    public let verification: String
    public let message: String
    public let debugLog: String
    public let evidence: OcrReviewEvidence?

    public init(chart: OcrChart? = nil, score: Int? = nil, pure: Int? = nil, shinyPure: Int? = nil,
                far: Int? = nil, lost: Int? = nil, cleared: Bool? = nil, clearType: ClearType? = nil, verification: String,
                message: String = "", debugLog: String = "", evidence: OcrReviewEvidence? = nil) {
        self.chart = chart
        self.score = score
        self.pure = pure
        self.shinyPure = shinyPure
        self.far = far
        self.lost = lost
        self.cleared = cleared ?? clearType?.cleared
        self.clearType = clearType
        self.verification = verification
        self.message = message
        self.debugLog = debugLog
        self.evidence = evidence
    }

    public func findLocal(songs: [Song]) -> (song: Song, chart: Chart)? {
        chart?.findLocal(songs: songs)
    }

    public func verifiedScore(localChart: Chart) -> LocalScore? {
        verifiedScore(localChart: localChart, retainingLegacyFailure: false)
    }

    private func verifiedScore(localChart: Chart, retainingLegacyFailure: Bool) -> LocalScore? {
        guard !conflictingClear || retainingLegacyFailure, evidence?.isSufficient != false, evidence?.reviewFields.isEmpty != false,
              evidence?.blockingIssues?.isEmpty != false,
              verification == "verified" || verification == "repaired", chart?.notes == localChart.notes,
              chart?.sequence == nil || chart?.sequence == localChart.id,
              let score, let far, let lost,
              let judgments = JudgmentRange.from(notes: localChart.notes, far: far, lost: lost)?.fromScore(score),
              judgments.pure == pure, judgments.shinyPure == shinyPure else { return nil }
        return LocalScore(value: score, judgments: judgments, cleared: resolvedClearType(notes: localChart.notes).cleared,
                          updatedAt: Int64(Date().timeIntervalSince1970 * 1000))
    }

    public struct ReviewSummary {
        public let match: (song: Song, chart: Chart)?
        public let play: ScorePlay?
        public var score: LocalScore? { play?.localScore }
        public let issues: [OcrReviewIssue]
        public let systemVerified: Bool
    }

    private var failedWithZeroLost: Bool { lost == 0 && (cleared == false || clearType == .trackLost) }

    private var conflictingClear: Bool {
        if failedWithZeroLost { return true }
        guard let clearType else { return false }
        if clearType.cleared != cleared { return true }
        switch clearType {
        case .pureMemory: return far.map { $0 != 0 } == true || lost.map { $0 != 0 } == true
        case .fullRecall: return far == 0 || lost.map { $0 != 0 } == true
        default: return false
        }
    }

    public func resolvedClearType(notes: Int) -> ClearType {
        if let clearType { return clearType }
        guard cleared != false, chart?.notes == notes, let far, let lost, lost == 0, let score,
              let evidence, evidence.blockingIssues == [], let raw = evidence.observations,
              raw.chartIDs.isEmpty || chart?.sequence.map(raw.chartIDs.contains) == true,
              let verified = JudgmentRange.from(notes: notes, far: far, lost: lost)?.fromScore(score),
              pure.map({ $0 == verified.pure }) != false, shinyPure.map({ $0 == verified.shinyPure }) != false,
              raw.uniquelyConfirms(score: score, judgments: verified, notes: notes) else { return ClearType(cleared: cleared) }
        return far == 0 ? .pureMemory : .fullRecall
    }

    public func reviewSummary(songs: [Song], previouslyConfirmed: ScoreRecord? = nil) -> ReviewSummary {
        let match = findLocal(songs: songs)
        let retainingLegacyFailure = previouslyConfirmed.map { record in
            guard record.hasLegacyZeroLostFailure, clearType == nil, cleared == false, lost == 0 else { return false }
            return record.chartID == match?.chart.id && record.score == score && record.far == far
        } ?? false
        let verified = match.flatMap { verifiedScore(localChart: $0.chart, retainingLegacyFailure: retainingLegacyFailure) }
        var issues = evidence?.blockingIssues ?? []
        if conflictingClear && !retainingLegacyFailure {
            issues.append(.clearConflict)
            if failedWithZeroLost { issues.append(.conflicting(.lost)) }
        }
        var judgments: Judgments?
        if let match {
            if chart?.notes != match.chart.notes { issues.append(.notes) }
            if let sequence = chart?.sequence, sequence != match.chart.id { issues.append(.chartConflict) }
            if let score, let far, let lost {
                judgments = JudgmentRange.from(notes: match.chart.notes, far: far, lost: lost)?.fromScore(score)
                if let judgments {
                    if let pure, judgments.pure != pure { issues.append(.pure) }
                    if let shinyPure, judgments.shinyPure != shinyPure { issues.append(.shinyPure) }
                } else { issues.append(.formula) }
            }
        } else if !issues.contains(.chartConflict) { issues.append(.chart) }
        if score == nil { issues.append(.missing(.score)) }
        if far == nil { issues.append(.missing(.far)) }
        if lost == nil { issues.append(.missing(.lost)) }
        let type = match.map { resolvedClearType(notes: $0.chart.notes) } ?? clearType ?? ClearType(cleared: cleared)
        if type == .unknown, !issues.contains(.clearConflict) { issues.append(.clear) }
        if issues.isEmpty, evidence?.blockingIssues == nil, verified == nil { issues.append(.legacy) }
        var seen = Set<OcrReviewIssue>()
        issues = issues.filter { seen.insert($0).inserted }
        let value: ScorePlay?
        if issues.isEmpty, let score, let judgments {
            value = ScorePlay(score: score, updatedAt: Int64(Date().timeIntervalSince1970 * 1000), pure: judgments.pure,
                shinyPure: judgments.shinyPure, far: judgments.far, lost: judgments.lost, clearType: type)
        } else { value = nil }
        return ReviewSummary(match: match, play: value, issues: issues, systemVerified: value != nil && verified != nil && !retainingLegacyFailure)
    }

    func number(for field: OcrRegionKind) -> Int? {
        switch field {
        case .score: return score
        case .far: return far
        case .lost: return lost
        default: return nil
        }
    }

    public func toJson() -> [String: Any] {
        var json: [String: Any] = ["verification": verification, "message": message]
        if let chart { json["chart"] = chart.toJson() }
        if let score { json["score"] = score }
        if let pure { json["pure"] = pure }
        if let shinyPure { json["shinyPure"] = shinyPure }
        if let far { json["far"] = far }
        if let lost { json["lost"] = lost }
        if let cleared { json["clear"] = cleared ? "cleared" : "failed" }
        if let clearType { json["clearType"] = clearType.rawValue }
        if !debugLog.isEmpty { json["debugLog"] = OcrDiagnostics.clampLog(debugLog) }
        if let evidence, let encoded = try? JSONEncoder().encode(evidence),
           let object = try? JSONSerialization.jsonObject(with: encoded) { json["evidence"] = object }
        return json
    }

    public static func read(json: [String: Any]) throws -> OcrReading {
        let chart = try (json["chart"] as? [String: Any]).map(OcrChart.read(json:))
        let cleared: Bool?
        switch json["clear"] as? String {
        case "cleared": cleared = true
        case "failed": cleared = false
        default: cleared = nil
        }
        let evidence: OcrReviewEvidence?
        if let object = json["evidence"] {
            guard let data = try? JSONSerialization.data(withJSONObject: object),
                  let decoded = try? JSONDecoder().decode(OcrReviewEvidence.self, from: data) else {
                throw ReadError.missingOrInvalidField("evidence")
            }
            evidence = decoded
        } else if let flags = json["reviewFlags"] as? [String] {
            var issues = flags.map { flag -> OcrReviewIssue in
                switch flag {
                case "ambiguous": return .ambiguousNumbers
                case "chart": return .chartConflict
                case "clear": return .clearConflict
                case "pure": return .pure
                case "shinyPure", "smallPure": return .shinyPure
                case "far": return .conflicting(.far)
                case "lost": return .conflicting(.lost)
                default: return .legacy
                }
            }
            let observations = try (json["observations"] as? [String: Any]).map { object in
                try JSONDecoder().decode(OcrFallbackObservations.self, from: JSONSerialization.data(withJSONObject: object))
            }
            if let observations {
                guard [observations.scores, observations.fars, observations.losts, observations.chartIDs].allSatisfy({ $0.count <= 64 }) else {
                    throw ReadError.missingOrInvalidField("observations")
                }
                if observations.chartIDs.count > 1 { issues.append(.ambiguousChart) }
            }
            let checked = ["verified", "repaired"].contains(json["verification"] as? String ?? "")
            evidence = OcrReviewEvidence(engine: "Tesseract WASM", regions: [:], candidates: [], reviewFields: [],
                reasons: issues.map(\.description), isSufficient: checked, blockingIssues: issues, observations: observations)
        } else { evidence = nil }
        return try OcrReading(chart: chart, score: number(json["score"]), pure: number(json["pure"]),
                              shinyPure: number(json["shinyPure"]), far: number(json["far"]), lost: number(json["lost"]),
                              cleared: cleared, clearType: (json["clearType"] as? String).flatMap(ClearType.init(rawValue:)),
                              verification: requiredString("verification", in: json),
                              message: optionalString(json["message"]), debugLog: optionalString(json["debugLog"]), evidence: evidence)
    }

    static func number(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number.intValue
    }

    static func optionalString(_ value: Any?) -> String {
        guard let value, !(value is NSNull) else { return "" }
        if let string = value as? String { return string }
        if let data = try? JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed) {
            return String(decoding: data, as: UTF8.self)
        }
        return String(describing: value)
    }

    fileprivate static func requiredString(_ key: String, in json: [String: Any]) throws -> String {
        guard let value = json[key] as? String else { throw ReadError.missingOrInvalidField(key) }
        return value
    }
}
