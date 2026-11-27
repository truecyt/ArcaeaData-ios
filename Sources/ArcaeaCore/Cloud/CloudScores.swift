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
    public let score: Int64

    public init(chartId: String?, score: Int64) {
        self.chartId = chartId
        self.score = score
    }
}

public struct CloudManual: Decodable, Equatable, Sendable {
    public let score: Int64
    public let cleared: Bool?

    public init(score: Int64, cleared: Bool?) {
        self.score = score
        self.cleared = cleared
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

    public init(revision: Int64, catalogVersion: String, best: CloudBest) {
        self.revision = revision
        self.catalogVersion = catalogVersion
        self.best = best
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
        var effective: [String: CloudManual] = [:]
        var unmatched = 0
        for record in records {
            guard let id = record.chartId, charts[id] != nil else {
                unmatched += 1
                continue
            }
            if effective[id] == nil || record.score > effective[id]!.score {
                effective[id] = CloudManual(score: record.score, cleared: true)
            }
        }
        for (id, manual) in overrides {
            if let manual {
                effective[id] = manual
            } else {
                effective.removeValue(forKey: id)
            }
        }
        var unavailable = 0
        var ranked: [CloudEntry] = []
        for (id, play) in effective {
            guard let chart = charts[id], let constant = chart.constant, constant.isFinite, play.score >= 0,
                  chart.notes.map({ $0 >= 0 && (play.score <= 10_000_000 || play.score - 10_000_000 <= Int64($0)) }) ?? true else {
                unavailable += 1
                continue
            }
            ranked.append(CloudEntry(chartId: id, score: play.score,
                                     rating: Potential.playRating(constant: constant, score: play.score, cleared: play.cleared),
                                     estimated: play.cleared == nil || (chart.notes == nil && play.score > 10_000_000)))
        }
        ranked.sort {
            if $0.rating != $1.rating { return $0.rating > $1.rating }
            let firstSequence = charts[$0.chartId]?.sequence ?? Int.max
            let secondSequence = charts[$1.chartId]?.sequence ?? Int.max
            if firstSequence != secondSequence { return firstSequence < secondSequence }
            return $0.chartId < $1.chartId
        }
        let top = Array(ranked.prefix(50))
        return CloudBest(entries: top, potential: top.isEmpty ? nil : Potential.estimate(ratings: top.map(\.rating)),
                         calculated: ranked.count, unavailable: unavailable, unmatched: unmatched,
                         estimated: top.count < 50 || unavailable > 0 || unmatched > 0 || ranked.contains(where: \.estimated))
    }
}
