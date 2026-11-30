import ArcaeaCore
import Foundation

struct PracticeSyncChange: Identifiable {
    let chartID: Int
    let field: PracticeConflictField
    let before: PracticeJSON
    let after: PracticeJSON
    var id: String { "\(chartID)-\(field.rawValue)" }
}

struct PracticeSyncPreview {
    let read: PracticeSyncRead
    let snapshot: PracticeSnapshot
    let songs: [Song]
    let catalog: CloudCatalog
    let conflicts: [PracticeConflict]
    private(set) var resolutions: [String: PracticeConflictChoice] = [:]
    private(set) var plan: PracticeMergePlan

    init(read: PracticeSyncRead, snapshot: PracticeSnapshot, songs: [Song], catalog: CloudCatalog) throws {
        self.read = read
        self.snapshot = snapshot
        self.songs = songs
        self.catalog = catalog
        let merged = try PracticeSync.plan(snapshot: snapshot, songs: songs, catalog: catalog,
                                          localPlans: read.localPlans, baseline: read.baseline)
        plan = merged
        conflicts = merged.conflicts
    }

    mutating func resolve(id: String, choice: PracticeConflictChoice) throws {
        guard conflicts.contains(where: { $0.id == id }) else { return }
        var selected = resolutions
        selected[id] = choice
        let merged = try PracticeSync.plan(snapshot: snapshot, songs: songs, catalog: catalog,
                                          localPlans: read.localPlans, baseline: read.baseline, resolutions: selected)
        resolutions = selected
        plan = merged
    }

    var localChanges: [PracticeSyncChange] {
        let ids = Set(plan.startingLocalPlans.keys).union(plan.mergedLocalPlans.keys).sorted()
        return ids.flatMap { chartID in
            changes(chartID: chartID, before: Self.fields(plan.startingLocalPlans[chartID]),
                    after: Self.fields(plan.mergedLocalPlans[chartID]))
        }
    }

    var uploadChanges: [PracticeSyncChange] {
        let incoming = snapshot.practice.object?["plans"]?.object ?? [:]
        let outgoing = plan.mergedPractice.object?["plans"]?.object ?? [:]
        return plan.chartMapping.keys.sorted().flatMap { chartID -> [PracticeSyncChange] in
            guard let webID = plan.chartMapping[chartID] else { return [] }
            return changes(chartID: chartID, before: incoming[webID]?.object ?? [:], after: outgoing[webID]?.object ?? [:])
        }
    }

    func title(chartID: Int) -> String {
        for song in songs {
            if let chart = song.charts.first(where: { $0.id == chartID }) {
                return "\(chart.displayTitle(in: song)) · \(chart.difficultyLabel) · #\(chartID)"
            }
        }
        return "未收录谱面 #\(chartID)"
    }

    static func pendingCount(read: PracticeSyncRead, mapping: [Int: String]? = nil) -> Int {
        let baseline = read.baseline
        let baselinePlans = baseline?.localPlans ?? [:]
        return Set(read.localPlans.keys).union(baselinePlans.keys).filter { chartID in
            var confirmed = baseline?.localPlans[chartID]
            if let mapping, let oldMapping = baseline?.chartMapping, oldMapping[chartID] != mapping[chartID] {
                confirmed = nil
            }
            return fields(read.localPlans[chartID]) != fields(confirmed)
        }.count
    }

    static func valueText(_ value: PracticeJSON, field: PracticeConflictField) -> String {
        if field == .favorite {
            if value == .bool(true) { return "已收藏" }
            if value == .bool(false) { return "未收藏" }
        }
        if value == .null { return "无目标" }
        return (try? String(decoding: value.encoded(), as: UTF8.self)) ?? "无法显示"
    }

    private func changes(chartID: Int, before: [String: PracticeJSON], after: [String: PracticeJSON]) -> [PracticeSyncChange] {
        [PracticeConflictField.favorite, .target].compactMap { field in
            let defaultValue: PracticeJSON = field == .favorite ? .bool(false) : .null
            let old = before[field.rawValue] ?? defaultValue
            let new = after[field.rawValue] ?? defaultValue
            guard old != new else { return nil }
            return PracticeSyncChange(chartID: chartID, field: field, before: old, after: new)
        }
    }

    private static func fields(_ plan: ChartPlan?) -> [String: PracticeJSON] {
        let plan = plan ?? ChartPlan()
        let target: PracticeJSON
        if let score = plan.targetScore {
            target = .object(["kind": .string("score"), "value": .number(Decimal(score))])
        } else if let grade = plan.targetGrade {
            target = .object(["kind": .string("grade"), "value": .string(grade)])
        } else if let rating = plan.targetRating {
            target = .object(["kind": .string("rating"), "value": .number(Decimal(rating))])
        } else { target = .null }
        return ["favorite": .bool(plan.favorite), "target": target]
    }
}
