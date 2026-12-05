import Foundation

public struct CloudChart: Equatable, Sendable {
    public let id: String
    public let title: String
    public let pack: String
    public let difficulty: String
    public let constant: Double?
    public let notes: Int?
    public let sequence: Int?

    public init(id: String, title: String, pack: String, difficulty: String, constant: Double?, notes: Int?, sequence: Int?) {
        self.id = id
        self.title = title
        self.pack = pack
        self.difficulty = difficulty
        self.constant = constant
        self.notes = notes
        self.sequence = sequence
    }
}

public struct CloudRecord: Decodable, Equatable, Sendable {
    public let chartId: String?
    public var score: Int64 { fields.score }
    fileprivate let fields: CloudManual

    public init(chartId: String?, score: Int64) {
        self.chartId = chartId
        fields = CloudManual(score: score, cleared: true)
    }

    public init(from decoder: Decoder) throws {
        chartId = try decoder.container(keyedBy: CodingKeys.self).decodeIfPresent(String.self, forKey: .chartId)
        fields = try CloudManual(from: decoder)
    }

    private enum CodingKeys: CodingKey { case chartId }
}

public struct CloudManual: Decodable, Equatable, Sendable {
    public let score: Int64
    public let cleared: Bool?
    let pure: Int?
    let shinyPure: Int?
    let far: Int?
    let lost: Int?

    public init(score: Int64, cleared: Bool?) {
        self.score = score
        self.cleared = cleared
        pure = nil
        shinyPure = nil
        far = nil
        lost = nil
    }

    fileprivate func play(notes: Int?, imported: Bool = false) -> ScorePlay {
        let cleared = imported ? true : self.cleared
        var type = ClearType(cleared: cleared)
        if let notes, cleared != false, lost == 0, let far, let pure, let shinyPure,
           let computed = JudgmentRange.from(notes: notes, far: far, lost: 0)?.fromScore(Int(score)),
           computed.pure == pure, computed.shinyPure == shinyPure {
            type = far == 0 ? .pureMemory : .fullRecall
        }
        return ScorePlay(score: Int(score), updatedAt: 0, pure: pure, shinyPure: shinyPure, far: far, lost: lost, clearType: type)
    }
}

public struct CloudEntry: Decodable, Equatable, Sendable {
    public let chartId: String
    public let score: Int64
    public let rating: Double
    public let estimated: Bool

    public init(chartId: String, score: Int64, rating: Double, estimated: Bool) {
        self.chartId = chartId
        self.score = score
        self.rating = rating
        self.estimated = estimated
    }
}

public struct CloudBest: Decodable, Equatable, Sendable {
    public let entries: [CloudEntry]
    public let potential: Double?
    public let calculated: Int
    public let unavailable: Int
    public let unmatched: Int
    public let estimated: Bool

    public init(entries: [CloudEntry], potential: Double?, calculated: Int, unavailable: Int, unmatched: Int, estimated: Bool) {
        self.entries = entries
        self.potential = potential
        self.calculated = calculated
        self.unavailable = unavailable
        self.unmatched = unmatched
        self.estimated = estimated
    }
}

public struct CloudResponse: Equatable, Sendable {
    public let revision: Int64
    public let catalogVersion: String
    public let best: CloudBest
    public let clearRevision: Int64?
    public let plays: [String: CloudChartPlays]
    public let historicalClears: [String: HistoricalClear]
    public let detailNotice: String?

    public init(revision: Int64, catalogVersion: String, best: CloudBest, clearRevision: Int64? = nil,
                plays: [String: CloudChartPlays] = [:], historicalClears: [String: HistoricalClear] = [:], detailNotice: String? = nil) {
        self.revision = revision
        self.catalogVersion = catalogVersion
        self.best = best
        self.clearRevision = clearRevision
        self.plays = plays
        self.historicalClears = historicalClears
        self.detailNotice = detailNotice
    }
}

public struct CloudCatalog: Equatable, Sendable {
    public let version: String
    public let charts: [String: CloudChart]

    public init(version: String, charts: [String: CloudChart]) {
        self.version = version
        self.charts = charts
    }

    public static func read(data: Data) throws -> CloudCatalog {
        do {
            let source = try JSONDecoder().decode(Catalog.self, from: data)
            var charts: [String: CloudChart] = [:]
            for song in source.songs {
                for chart in song.charts {
                    charts[chart.id] = CloudChart(id: chart.id, title: song.title, pack: song.pack, difficulty: chart.difficulty,
                                                   constant: chart.constant, notes: chart.notes, sequence: chart.sequence)
                }
            }
            return CloudCatalog(version: source.version, charts: charts)
        } catch {
            throw CloudError.invalidResponse
        }
    }

    private struct Catalog: Decodable {
        let version: String
        let songs: [Song]
    }

    private struct Song: Decodable {
        let title: String
        let pack: String
        let charts: [Chart]
    }

    private struct Chart: Decodable {
        let id: String
        let difficulty: String
        let constant: Double?
        let notes: Int?
        let sequence: Int?
    }
}

public enum CloudScores {
    public static func calculate(charts: [String: CloudChart], records: [CloudRecord], overrides: [String: CloudManual?]) -> CloudBest {
        resolve(charts: charts, records: records, overrides: overrides, clearRecords: nil).best
    }

    static func resolve(charts: [String: CloudChart], records: [CloudRecord], overrides: [String: CloudManual?],
                        clearRecords resource: [String: CloudClearFields?]?)
        -> (best: CloudBest, plays: [String: CloudChartPlays], historicalClears: [String: HistoricalClear]) {
        let clearRecords = resource ?? [:]
        var imported: [String: CloudChartPlays] = [:]
        var unmatched = 0
        for record in records {
            guard let id = record.chartId, let chart = charts[id] else {
                unmatched += 1
                continue
            }
            let play = record.fields.play(notes: chart.notes, imported: true)
            var prior = imported[id]
            if let previous = prior, fits(previous.highScore, notes: chart.notes) != fits(play, notes: chart.notes) {
                guard fits(play, notes: chart.notes) else { continue }
                prior = nil
            }
            let high = prior.map { play.beatsScore(of: $0.highScore) ? play : $0.highScore } ?? play
            imported[id] = CloudChartPlays(highScore: high, bestClear: bestClear(prior?.bestClear, play))
        }
        var effective: [String: CloudChartPlays] = [:]
        var historicalClears: [String: HistoricalClear] = [:]
        for id in Set(imported.keys).union(overrides.keys).union(clearRecords.keys) {
            if case .some(.none) = overrides[id] { continue }
            let manual = overrides[id] ?? nil
            let raw = imported[id]
            let primary = manual?.play(notes: charts[id]?.notes) ?? raw?.highScore
            let fields = clearRecords[id] ?? nil
            let savedBest = fields?.bestClear
            let historical = fields?.historicalClear
            guard var high = primary ?? savedBest.flatMap({ $0.clearType == .unknown ? nil : $0 }) else {
                if let historical, historical.clearType != .unknown { historicalClears[id] = historical }
                continue
            }
            if let primary, let supplement = fields?.highScore {
                let cleared: Bool? = manual == nil ? true : manual?.cleared
                if supplement.matches(primary, cleared: cleared), supplement.beatsScore(of: high) { high = supplement }
            }
            let hasTombstone = clearRecords[id] != nil && fields == nil
            let useImportedBest = !hasTombstone && historical == nil && (resource != nil || manual == nil)
            let best = bestClear(savedBest ?? (useImportedBest ? raw?.bestClear : nil), high)
            if let best, best.score > high.score { high = best }
            if let historical, historical.clearType.priority > (best?.clearType.priority ?? 0) { historicalClears[id] = historical }
            effective[id] = CloudChartPlays(highScore: high, bestClear: historicalClears[id] == nil ? best : nil)
        }
        var unavailable = 0
        var ranked: [CloudEntry] = []
        for (id, record) in effective {
            let play = record.highScore
            guard let chart = charts[id], let constant = chart.constant, constant.isFinite, fits(play, notes: chart.notes) else {
                unavailable += 1
                continue
            }
            ranked.append(CloudEntry(chartId: id, score: Int64(play.score),
                                     rating: Potential.playRating(constant: constant, score: Int64(play.score), cleared: play.clearType.cleared),
                                     estimated: play.clearType == .unknown || (chart.notes == nil && play.score > 10_000_000)))
        }
        ranked.sort {
            if $0.rating != $1.rating { return $0.rating > $1.rating }
            let firstSequence = charts[$0.chartId]?.sequence ?? Int.max
            let secondSequence = charts[$1.chartId]?.sequence ?? Int.max
            if firstSequence != secondSequence { return firstSequence < secondSequence }
            return $0.chartId < $1.chartId
        }
        let top = Array(ranked.prefix(50))
        let best = CloudBest(entries: top, potential: top.isEmpty ? nil : Potential.estimate(ratings: top.map(\.rating)),
                         calculated: ranked.count, unavailable: unavailable, unmatched: unmatched,
                         estimated: top.count < 50 || unavailable > 0 || unmatched > 0 || ranked.contains(where: \.estimated))
        return (best, effective, historicalClears)
    }

    private static func fits(_ play: ScorePlay, notes: Int?) -> Bool {
        play.score >= 0 && (notes.map { $0 >= 0 && (play.score <= 10_000_000 || play.score - 10_000_000 <= $0) } ?? true)
    }

    private static func bestClear(_ existing: ScorePlay?, _ candidate: ScorePlay) -> ScorePlay? {
        let known = existing.flatMap { $0.clearType == .unknown ? nil : $0 }
        guard candidate.clearType != .unknown else { return known }
        guard let known, !candidate.beatsClear(of: known) else { return candidate }
        return known
    }
}

public struct CloudChartPlays: Equatable, Sendable {
    public let highScore: ScorePlay
    public let bestClear: ScorePlay?
}

private extension ScorePlay {
    func matches(_ primary: ScorePlay, cleared: Bool?) -> Bool {
        guard score == primary.score else { return false }
        if let cleared, let otherClear = clearType.cleared, cleared != otherClear { return false }
        if let pure, let otherPure = primary.pure, pure != otherPure { return false }
        if let shinyPure, let otherShiny = primary.shinyPure, shinyPure != otherShiny { return false }
        if let far, let otherFar = primary.far, far != otherFar { return false }
        if let lost, let otherLost = primary.lost, lost != otherLost { return false }
        return true
    }
}
