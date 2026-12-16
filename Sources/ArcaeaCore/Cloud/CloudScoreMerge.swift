import Foundation

public enum CloudScoreChoice: String, Sendable { case local, remote }
public enum CloudScoreField: Hashable, Sendable { case highScore, bestClear, deletion }

public enum CloudBestClear: Codable, Equatable, Sendable {
    case play(ScorePlay)
    case historical(HistoricalClear)

    var type: ClearType {
        switch self {
        case let .play(play): return play.clearType
        case let .historical(clear): return clear.clearType
        }
    }

    func beats(_ other: Self) -> Bool {
        if type != other.type { return type.priority > other.type.priority }
        guard case let .play(play) = self else { return false }
        guard case let .play(previous) = other else { return true }
        return play.beatsClear(of: previous)
    }
}

extension ScorePlay {
    // Timestamps are device metadata and never participate in sync equality.
    func dated(_ timestamp: Int64) -> ScorePlay {
        ScorePlay(score: score, updatedAt: timestamp, pure: pure, shinyPure: shinyPure,
                  far: far, lost: lost, clearType: clearType)
    }
}

public struct CloudScoreChart: Codable, Equatable, Sendable {
    public let highScore: ScorePlay?
    public let bestClear: CloudBestClear?
    public var deleted: Bool { highScore == nil && bestClear == nil }

    public init(highScore: ScorePlay? = nil, bestClear: CloudBestClear? = nil) {
        let high = highScore?.dated(0)
        self.highScore = high
        var best = bestClear
        if case let .play(play) = best { best = .play(play.dated(0)) }
        if best?.type == .unknown { best = nil }
        if let high, high.clearType != .unknown, best?.beats(.play(high)) != true {
            best = .play(high)
        }
        self.bestClear = best
    }
}

public struct CloudScoreBaseline: Codable, Equatable, Sendable {
    public let revision: Int64
    public let clearRevision: Int64?
    public let charts: [String: CloudScoreChart]
    public let mapping: [Int: String]?
    // The clear endpoint is a patch. Keep its actual fields separate from inferred plays.
    var clearRecords: [String: CloudClearFields?]?
    var primaryIDs: Set<String>?

    public init(revision: Int64, clearRevision: Int64? = nil, charts: [String: CloudScoreChart], mapping: [Int: String]? = nil) {
        self.revision = revision
        self.clearRevision = clearRevision
        self.charts = charts
        self.mapping = mapping
    }
}

public struct CloudScoreConflict: Equatable, Identifiable, Sendable {
    public var id: String { chartId }
    public let chartId: String
    public let fields: Set<CloudScoreField>
    public let local: CloudScoreChart
    public let remote: CloudScoreChart
    public var localClear: CloudBestClear? { local.bestClear }
    public var remoteClear: CloudBestClear? { remote.bestClear }
}

public struct CloudScorePlan: Sendable {
    public let charts: [String: CloudScoreChart]
    public let conflicts: [CloudScoreConflict]
    public let unresolved: Set<String>
    public let localChanges: Int
    public let remoteChanges: Int

    public func applying(to backup: ScoreBackup, mapping: [Int: String], timestamp: Int64) throws -> ScoreBackup {
        guard unresolved.isEmpty else { throw CloudScoreSyncError.unresolved }
        try backup.validate()
        let local = CloudScoreMerge.localCharts(backup: backup, mapping: mapping)
        var records = Dictionary(uniqueKeysWithValues: backup.scores.map { ($0.chartID, $0) })
        var historical = backup.historicalClears
        for (id, webID) in mapping {
            guard let chart = charts[webID], chart != local[webID] else { continue }
            let old = records[id]
            func stamp(_ play: ScorePlay) -> ScorePlay {
                if let old {
                    if old.highScore.dated(0) == play { return old.highScore }
                    if old.bestClear.dated(0) == play { return old.bestClear }
                }
                return play.dated(timestamp)
            }
            historical[id] = nil
            var alternate: ScorePlay?
            switch chart.bestClear {
            case let .historical(clear):
                historical[id] = clear
                if let high = chart.highScore, let other = old?.alternateClear,
                   other.score <= high.score, other.beatsClear(of: high), other.clearType.priority < clear.clearType.priority {
                    alternate = other
                }
            case let .play(play): alternate = stamp(play)
            case nil: break
            }
            records[id] = chart.highScore.map { ScoreRecord(chartID: id, highScore: stamp($0), bestClear: alternate) }
        }
        let result = ScoreBackup(scores: records.values.sorted { $0.chartID < $1.chartID }, plans: backup.plans,
                                 historicalClears: historical)
        try result.validate()
        return result
    }
}

public enum CloudScoreMerge {
    public static func localCharts(backup: ScoreBackup, mapping: [Int: String]) -> [String: CloudScoreChart] {
        var charts: [String: CloudScoreChart] = [:]
        for record in backup.scores {
            guard let id = mapping[record.chartID] else { continue }
            charts[id] = CloudScoreChart(highScore: record.highScore, bestClear: .play(record.bestClear))
        }
        for (chartID, clear) in backup.historicalClears {
            guard let id = mapping[chartID] else { continue }
            charts[id] = CloudScoreChart(highScore: charts[id]?.highScore, bestClear: .historical(clear))
        }
        return charts
    }

    public static func merge(local: [String: CloudScoreChart], remote: [String: CloudScoreChart],
                             baseline: CloudScoreBaseline? = nil, choices: [String: CloudScoreChoice] = [:],
                             catalog: CloudCatalog? = nil, mapping: [Int: String]? = nil) -> CloudScorePlan {
        var result: [String: CloudScoreChart] = [:]
        var conflicts: [CloudScoreConflict] = []
        var localChanges = 0, remoteChanges = 0
        let prior = baseline?.charts ?? [:]
        let mapped = mapping.map { Set($0.values) }
        let confirmed: Set<String>? = mapping.map { current in
            Set(current.compactMap { key, value in
                baseline?.mapping == nil || baseline?.mapping?[key] == value ? value : nil
            })
        }
        for id in Set(local.keys).union(remote.keys).union(prior.keys).sorted() {
            guard mapped?.contains(id) != false else { continue }
            let hasBase = baseline != nil && confirmed?.contains(id) != false
            let base = hasBase ? prior[id] : nil
            // Missing rows mean deletion only for previously synchronized charts.
            let left = local[id] ?? (base == nil ? nil : CloudScoreChart())
            let right = remote[id] ?? (base == nil ? nil : CloudScoreChart())
            if left == right { result[id] = left; continue }
            if left == base {
                result[id] = right
                if right?.deleted == false || left?.deleted == false { remoteChanges += 1 }
                continue
            }
            if right == base {
                result[id] = left
                if left?.deleted == false || right?.deleted == false { localChanges += 1 }
                continue
            }
            guard let left, let right else { continue }
            let chosen = choices[id] == .local ? left : right
            var fields = Set<CloudScoreField>()
            let value: CloudScoreChart
            let removedHigh = base?.highScore != nil && (left.highScore == nil) != (right.highScore == nil)
            if left.deleted || right.deleted || removedHigh {
                fields.insert(.deletion)
                if left.highScore != nil || right.highScore != nil { fields.insert(.highScore) }
                if left.bestClear != nil || right.bestClear != nil { fields.insert(.bestClear) }
                value = chosen
            } else {
                let high = mergeHigh(left.highScore, right.highScore, base?.highScore, hasBase: hasBase,
                                     notes: catalog?.charts[id]?.notes, choice: chosen.highScore, fields: &fields)
                var best = mergeClear(left.bestClear, right.bestClear, base?.bestClear, choice: chosen.bestClear, fields: &fields)
                // A rejected/corrected high must not return via its mirror in bestClear.
                if let high, case let .play(play) = best, play != high, play.score >= high.score,
                   play.score > high.score || play == left.highScore || play == right.highScore {
                    best = nil
                    for source in fields.contains(.highScore) ? [chosen] : [left, right] {
                        guard let other = source.bestClear else { continue }
                        if case let .play(candidate) = other, candidate == source.highScore || candidate.score > high.score { continue }
                        if best?.beats(other) != true { best = other }
                    }
                }
                value = CloudScoreChart(highScore: high, bestClear: best)
            }
            result[id] = value
            if fields.isEmpty {
                if value != right { localChanges += 1 }
                if value != left { remoteChanges += 1 }
            } else {
                conflicts.append(CloudScoreConflict(chartId: id, fields: fields, local: left, remote: right))
            }
        }
        let unresolved = Set(conflicts.map(\.chartId)).subtracting(choices.keys)
        return CloudScorePlan(charts: result, conflicts: conflicts, unresolved: unresolved,
                              localChanges: localChanges, remoteChanges: remoteChanges)
    }

    private static func mergeHigh(_ left: ScorePlay?, _ right: ScorePlay?, _ base: ScorePlay?, hasBase: Bool,
                                  notes: Int?, choice: ScorePlay?, fields: inout Set<CloudScoreField>) -> ScorePlay? {
        if left == right || right == base { return left }
        if left == base { return right }
        guard let left, let right else {
            fields.formUnion([.deletion, .highScore])
            return choice
        }
        if advances(left, from: base), advances(right, from: base) {
            if left.score != right.score, hasBase { return left.score > right.score ? left : right }
            if left.score == right.score, compatible(left, right) {
                let combined = ScorePlay(score: left.score, updatedAt: 0, pure: left.pure ?? right.pure,
                                         shinyPure: left.shinyPure ?? right.shinyPure, far: left.far ?? right.far,
                                         lost: left.lost ?? right.lost,
                                         clearType: left.clearType.priority > right.clearType.priority ? left.clearType : right.clearType)
                if let validated = try? CloudClearSnapshot.play(combined.clearJSON, notes: notes) { return validated }
            }
        }
        fields.insert(.highScore)
        return choice
    }

    private static func compatible(_ a: ScorePlay, _ b: ScorePlay) -> Bool {
        func agrees(_ x: Int?, _ y: Int?) -> Bool { x == nil || y == nil || x == y }
        return (a.clearType.cleared == nil || b.clearType.cleared == nil || a.clearType.cleared == b.clearType.cleared)
            && agrees(a.pure, b.pure) && agrees(a.shinyPure, b.shinyPure) && agrees(a.far, b.far) && agrees(a.lost, b.lost)
    }

    private static func advances(_ play: ScorePlay, from base: ScorePlay?) -> Bool {
        guard let base else { return true }
        if play.score != base.score { return play.score > base.score }
        return (base.clearType == .unknown || play.clearType.priority >= base.clearType.priority)
            && compatible(play, base) && (base.pure == nil || play.pure != nil) && (base.shinyPure == nil || play.shinyPure != nil)
            && (base.far == nil || play.far != nil) && (base.lost == nil || play.lost != nil)
    }

    private static func mergeClear(_ left: CloudBestClear?, _ right: CloudBestClear?, _ base: CloudBestClear?,
                                   choice: CloudBestClear?, fields: inout Set<CloudScoreField>) -> CloudBestClear? {
        if left == right || right == base { return left }
        if left == base { return right }
        // Clear patches omit unknown slots. Only a chart tombstone explicitly deletes them.
        guard let left, let right else { return left ?? right }
        if let base, !left.beats(base) || !right.beats(base) {
            fields.insert(.bestClear)
            return choice
        }
        return left.beats(right) ? left : right
    }
}
