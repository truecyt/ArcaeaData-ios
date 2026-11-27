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
