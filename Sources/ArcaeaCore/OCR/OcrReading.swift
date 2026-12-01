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
    public let verification: String
    public let message: String
    public let debugLog: String
    public let evidence: OcrReviewEvidence?

    public init(chart: OcrChart? = nil, score: Int? = nil, pure: Int? = nil, shinyPure: Int? = nil,
                far: Int? = nil, lost: Int? = nil, cleared: Bool? = nil, verification: String,
                message: String = "", debugLog: String = "", evidence: OcrReviewEvidence? = nil) {
        self.chart = chart
        self.score = score
        self.pure = pure
        self.shinyPure = shinyPure
        self.far = far
        self.lost = lost
        self.cleared = cleared
        self.verification = verification
        self.message = message
        self.debugLog = debugLog
        self.evidence = evidence
    }

    public func findLocal(songs: [Song]) -> (song: Song, chart: Chart)? {
        chart?.findLocal(songs: songs)
    }

    public func verifiedScore(localChart: Chart) -> LocalScore? {
        guard evidence?.isSufficient != false, evidence?.reviewFields.isEmpty != false,
              verification == "verified" || verification == "repaired", chart?.notes == localChart.notes,
              let score, let far, let lost,
              let judgments = JudgmentRange.from(notes: localChart.notes, far: far, lost: lost)?.fromScore(score),
              judgments.pure == pure, judgments.shinyPure == shinyPure else { return nil }
        return LocalScore(value: score, judgments: judgments, cleared: cleared,
                          updatedAt: Int64(Date().timeIntervalSince1970 * 1000))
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
        } else { evidence = nil }
        return try OcrReading(chart: chart, score: number(json["score"]), pure: number(json["pure"]),
                              shinyPure: number(json["shinyPure"]), far: number(json["far"]), lost: number(json["lost"]),
                              cleared: cleared, verification: requiredString("verification", in: json),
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
