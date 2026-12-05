public enum Difficulty: String, CaseIterable, Codable, Sendable {
    case pst = "PST"
    case prs = "PRS"
    case ftr = "FTR"
    case etr = "ETR"
    case byd = "BYD"
    case ins = "INS"

    public var label: String {
        switch self {
        case .pst: return "Past"
        case .prs: return "Present"
        case .ftr: return "Future"
        case .etr: return "Eternal"
        case .byd: return "Beyond"
        case .ins: return "Inscribed"
        }
    }

    public var tintHex: UInt32 {
        switch self {
        case .pst: return 0x84D7F4
        case .prs: return 0x9AE3B1
        case .ftr: return 0xC7AFFF
        case .etr: return 0xF3BC9D
        case .byd: return 0xFFA4BF
        case .ins: return 0xEEAAFA
        }
    }

    public var sortOrder: Int {
        switch self {
        case .pst: return 0
        case .prs: return 1
        case .ftr: return 2
        case .etr: return 3
        case .byd: return 4
        case .ins: return 5
        }
    }
}

public struct ChartVariant: Equatable, Sendable {
    public let title: String
    public let artist: String
    public let pack: String

    public init(title: String, artist: String, pack: String) {
        self.title = title
        self.artist = artist
        self.pack = pack
    }
}

public struct Chart: Equatable, Identifiable, Sendable {
    public let id: Int
    public let songId: Int
    public let difficulty: Difficulty
    public let level: String
    public let constant: Double
    public let notes: Int
    public let version: String
    public let variant: ChartVariant?

    public init(
        id: Int,
        songId: Int,
        difficulty: Difficulty,
        level: String,
        constant: Double,
        notes: Int,
        version: String,
        variant: ChartVariant?
    ) {
        self.id = id
        self.songId = songId
        self.difficulty = difficulty
        self.level = level
        self.constant = constant
        self.notes = notes
        self.version = version
        self.variant = variant
    }
}

public struct Song: Equatable, Identifiable, Sendable {
    public let id: Int
    public let title: String
    public let artist: String
    public let pack: String
    public let charts: [Chart]

    public init(id: Int, title: String, artist: String, pack: String, charts: [Chart]) {
        self.id = id
        self.title = title
        self.artist = artist
        self.pack = pack
        self.charts = charts
    }
}

public struct Judgments: Equatable, Sendable {
    public let pure: Int
    public let shinyPure: Int
    public let far: Int
    public let lost: Int

    public var smallPure: Int { pure - shinyPure }

    public init(pure: Int, shinyPure: Int, far: Int, lost: Int) {
        self.pure = pure
        self.shinyPure = shinyPure
        self.far = far
        self.lost = lost
    }
}

public enum ClearType: String, CaseIterable, Codable, Sendable {
    case unknown, trackLost, clear, fullRecall, pureMemory

    public init(cleared: Bool?) {
        switch cleared {
        case true?: self = .clear
        case false?: self = .trackLost
        case nil: self = .unknown
        }
    }

    public var cleared: Bool? {
        switch self {
        case .unknown: return nil
        case .trackLost: return false
        case .clear, .fullRecall, .pureMemory: return true
        }
    }

    public var priority: Int {
        switch self {
        case .unknown: return 0
        case .trackLost: return 1
        case .clear: return 2
        case .fullRecall: return 3
        case .pureMemory: return 4
        }
    }
}

public struct HistoricalClear: Codable, Equatable, Sendable {
    public let clearType: ClearType
    public var score: Int? { nil }
    public var scoreKnown: Bool { false }

    public init(clearType: ClearType) {
        self.clearType = clearType
    }

    public init(from decoder: Decoder) throws {
        guard let clear = try Self(wireValue: PracticeJSON(from: decoder)) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid historical clear"))
        }
        self = clear
    }

    init?(wireValue: PracticeJSON) {
        guard let fields = wireValue.object, fields.count == 3, fields["score"] == .null, fields["scoreKnown"] == .bool(false),
              case let .string(rawType)? = fields["clearType"], let type = ClearType(rawValue: rawType) else { return nil }
        clearType = type
    }

    public func encode(to encoder: Encoder) throws {
        try PracticeJSON.object(["score": .null, "scoreKnown": .bool(false), "clearType": .string(clearType.rawValue)]).encode(to: encoder)
    }

    static func preferred(_ clears: [Int: HistoricalClear], over records: [ScoreRecord]) -> [Int: HistoricalClear] {
        var result = clears.filter { $0.value.clearType != .unknown }
        for record in records {
            if let clear = result[record.chartID], clear.clearType.priority <= record.bestClear.clearType.priority {
                result.removeValue(forKey: record.chartID)
            }
        }
        return result
    }
}

public struct ScorePlay: Codable, Equatable, Sendable {
    public let score: Int
    public let updatedAt: Int64
    public let pure: Int?
    public let shinyPure: Int?
    public let far: Int?
    public let lost: Int?
    public let clearType: ClearType

    public init(score: Int, updatedAt: Int64, pure: Int? = nil, shinyPure: Int? = nil,
                far: Int? = nil, lost: Int? = nil, clearType: ClearType) {
        self.score = score
        self.updatedAt = updatedAt
        self.pure = pure
        self.shinyPure = shinyPure
        self.far = far
        self.lost = lost
        self.clearType = clearType
    }

    public var localScore: LocalScore {
        let judgments: Judgments?
        if let pure, let shinyPure, let far, let lost {
            judgments = Judgments(pure: pure, shinyPure: shinyPure, far: far, lost: lost)
        } else {
            judgments = nil
        }
        return LocalScore(value: score, judgments: judgments, cleared: clearType.cleared, updatedAt: updatedAt)
    }

    var isValid: Bool {
        guard score >= 0, [pure, shinyPure, far, lost].allSatisfy({ ($0 ?? 0) >= 0 }) else { return false }
        if let pure, let shinyPure, shinyPure > pure { return false }
        if clearType == .pureMemory, let far, far > 0 { return false }
        if [.pureMemory, .fullRecall].contains(clearType), let lost, lost > 0 { return false }
        return true
    }

    var hasReachableClear: Bool {
        guard isValid else { return false }
        switch clearType {
        case .trackLost: return lost != 0
        case .pureMemory:
            guard score >= 10_000_000 else { return false }
            let bonus = score - 10_000_000
            return shinyPure.map { $0 == bonus } != false && pure.map { $0 > 0 && $0 >= bonus } != false
        case .fullRecall:
            guard score >= 5_000_000, far != 0 else { return false }
            if let shinyPure, !(5_000_000..<10_000_000).contains(score - shinyPure) { return false }
            if let pure, let far {
                let (notes, overflow) = pure.addingReportingOverflow(far)
                guard !overflow, let judgments = JudgmentRange.from(notes: notes, far: far, lost: 0)?.fromScore(score) else { return false }
                return shinyPure.map { $0 == judgments.shinyPure } != false
            }
            if let pure {
                let (weightedPure, overflow) = pure.multipliedReportingOverflow(by: 5_000_000)
                guard !overflow else { return false }
                let maximumBase = score - (shinyPure ?? 0)
                let firstNotes = max(pure + 1, weightedPure / (maximumBase - 5_000_000 + 1) + 1)
                guard let judgments = JudgmentRange.from(notes: firstNotes, far: firstNotes - pure, lost: 0)?.fromScore(score) else { return false }
                return shinyPure.map { $0 == judgments.shinyPure } != false
            }
            return true
        case .unknown, .clear: return true
        }
    }

    private var judgmentCount: Int {
        [pure, shinyPure, far, lost].compactMap { $0 }.count
    }

    func beatsScore(of other: ScorePlay) -> Bool {
        if score != other.score { return score > other.score }
        if (clearType == .unknown) != (other.clearType == .unknown) { return clearType != .unknown }
        if judgmentCount != other.judgmentCount { return judgmentCount > other.judgmentCount }
        return clearType.priority > other.clearType.priority
    }

    func beatsClear(of other: ScorePlay) -> Bool {
        if clearType != other.clearType { return clearType.priority > other.clearType.priority }
        return beatsScore(of: other)
    }
}

public struct LocalScore: Equatable, Sendable {
    public let value: Int
    public let judgments: Judgments?
    public let cleared: Bool?
    public let updatedAt: Int64

    public init(value: Int, judgments: Judgments?, cleared: Bool?, updatedAt: Int64) {
        self.value = value
        self.judgments = judgments
        self.cleared = cleared
        self.updatedAt = updatedAt
    }
}

public struct RankedScore: Equatable, Identifiable, Sendable {
    public let song: Song
    public let chart: Chart
    public let record: LocalScore
    public let rating: Double

    public var id: Int { chart.id }

    public init(song: Song, chart: Chart, record: LocalScore, rating: Double) {
        self.song = song
        self.chart = chart
        self.record = record
        self.rating = rating
    }
}
