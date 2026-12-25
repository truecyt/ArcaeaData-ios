import CryptoKit
import Foundation

public enum PracticeJSON: Codable, Equatable, Sendable {
    private static let depthLimitKey = CodingUserInfoKey(rawValue: "practiceDepthLimit")!

    case null
    case bool(Bool)
    case number(Decimal)
    case string(String)
    case array([PracticeJSON])
    case object([String: PracticeJSON])

    public var object: [String: PracticeJSON]? {
        guard case let .object(value) = self else { return nil }
        return value
    }

    public init(from decoder: Decoder) throws {
        if let limit = decoder.userInfo[Self.depthLimitKey] as? Int, decoder.codingPath.count > limit {
            throw PracticeSyncError.invalidPayload
        }
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Decimal.self), !value.isNaN { self = .number(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([PracticeJSON].self) { self = .array(value) }
        else { self = .object(try container.decode([String: PracticeJSON].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case let .bool(value): try container.encode(value)
        case let .number(value):
            guard !value.isNaN else { throw PracticeSyncError.invalidPayload }
            try container.encode(value)
        case let .string(value): try container.encode(value)
        case let .array(value): try container.encode(value)
        case let .object(value): try container.encode(value)
        }
    }

    public static func read(_ data: Data) throws -> PracticeJSON {
        try read(data, decoder: JSONDecoder())
    }

    static func readPractice(_ data: Data, enveloped: Bool) throws -> PracticeJSON {
        // JSONDecoder also accepts UTF-16/32. The wire format is UTF-8 only.
        guard !data.contains(0), String(data: data, encoding: .utf8) != nil else { throw PracticeSyncError.invalidPayload }
        let decoder = JSONDecoder()
        decoder.userInfo[depthLimitKey] = PracticeSnapshot.maximumDepth + (enveloped ? 1 : 0)
        return try read(data, decoder: decoder)
    }

    private static func read(_ data: Data, decoder: JSONDecoder) throws -> PracticeJSON {
        do { return try decoder.decode(Self.self, from: data) }
        catch { throw PracticeSyncError.invalidPayload }
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    var safeInteger: Int64? {
        guard case let .number(value) = self, !value.isNaN,
              value >= 0, value <= Decimal(PracticeSnapshot.maximumRevision) else { return nil }
        let integer = NSDecimalNumber(decimal: value).int64Value
        return Decimal(integer) == value ? integer : nil
    }
}

public enum PracticeSyncError: LocalizedError, Equatable, Sendable {
    case invalidPayload
    case invalidRevision
    case modeMismatch
    case unsupported(Int)
    case readonly
    case authorizationRequired
    case revisionConflict
    case unresolvedConflicts

    public var errorDescription: String? {
        switch self {
        case .invalidPayload: return "练习计划格式暂不受支持，原有计划已保留。"
        case .invalidRevision: return "练习计划版本无效，请重新读取。"
        case .modeMismatch: return "练习计划加密模式与档案不一致。"
        case .unsupported: return "网站暂未提供练习计划同步，或该档案已不存在。"
        case .readonly: return "当前配对仅可读取练习计划，请使用有写入权限的配对。"
        case .authorizationRequired: return "设备授权已失效，请重新配对。"
        case .revisionConflict: return "云端练习计划已更新，请重新读取并确认冲突。"
        case .unresolvedConflicts: return "请先选择练习计划冲突的保留内容。"
        }
    }
}

public struct PracticeSnapshot: Codable, Equatable, Sendable {
    public static let maximumRevision: Int64 = 9_007_199_254_740_991
    static let maximumBytes = 2_097_152
    fileprivate static let maximumDepth = 32
    private static let unsafeKeys: Set<String> = ["__proto__", "prototype", "constructor"]
    private static let prototypeNames: Set<String> = [
        "hasOwnProperty", "isPrototypeOf", "propertyIsEnumerable", "toLocaleString", "toString", "valueOf"
    ]
    public let revision: Int64
    public let practice: PracticeJSON

    public init(revision: Int64, practice: PracticeJSON) throws {
        guard (0...Self.maximumRevision).contains(revision) else { throw PracticeSyncError.invalidRevision }
        _ = try Self.validatedData(practice)
        self.revision = revision
        self.practice = practice
    }

    static func validatedData(_ practice: PracticeJSON) throws -> Data {
        guard let root = practice.object, root["schemaVersion"]?.safeInteger == 1,
              let plans = root["plans"]?.object, plans.count <= 10_000 else { throw PracticeSyncError.invalidPayload }
        var remaining = 100_000
        try validateJSON(practice, depth: 0, remaining: &remaining)
        for (id, plan) in plans {
            guard isChartID(id), let fields = plan.object else { throw PracticeSyncError.invalidPayload }
            if let favorite = fields["favorite"] {
                guard case .bool = favorite else { throw PracticeSyncError.invalidPayload }
            }
            if let target = fields["target"] { try validateTarget(target, allowUnknown: true) }
        }
        let data = try practice.encoded()
        guard data.count <= maximumBytes else { throw PracticeSyncError.invalidPayload }
        return data
    }

    private static func validateJSON(_ value: PracticeJSON, depth: Int, remaining: inout Int) throws {
        guard depth <= maximumDepth, remaining > 0 else { throw PracticeSyncError.invalidPayload }
        remaining -= 1
        switch value {
        case let .object(fields):
            for (key, child) in fields {
                guard !unsafeKeys.contains(key) else { throw PracticeSyncError.invalidPayload }
                try validateJSON(child, depth: depth + 1, remaining: &remaining)
            }
        case let .array(items):
            for child in items { try validateJSON(child, depth: depth + 1, remaining: &remaining) }
        case let .number(number) where number.isNaN:
            throw PracticeSyncError.invalidPayload
        default: break
        }
    }

    private static func isChartID(_ id: String) -> Bool {
        guard (1...128).contains(id.utf8.count), !prototypeNames.contains(id) else { return false }
        for (index, byte) in id.utf8.enumerated() {
            switch byte {
            case 48...57, 65...90, 97...122: continue
            default:
                guard index > 0, "._:-".utf8.contains(byte) else { return false }
            }
        }
        return true
    }

    fileprivate static func validateTarget(_ target: PracticeJSON, allowUnknown: Bool = false) throws {
        if target == .null { return }
        guard let fields = target.object else { throw PracticeSyncError.invalidPayload }
        let value = fields["value"]
        switch fields["kind"] {
        case .string("score"):
            guard let score = value?.safeInteger, score <= 20_000_000 else { throw PracticeSyncError.invalidPayload }
        case .string("grade"):
            guard case let .string(grade) = value, ChartPlan.gradeThresholds[grade] != nil else { throw PracticeSyncError.invalidPayload }
        case .string("rating"):
            guard case let .number(rating) = value, !rating.isNaN, rating >= 0, rating <= 20 else { throw PracticeSyncError.invalidPayload }
        default:
            // Future targets can round-trip only while the chart is unmapped.
            guard allowUnknown else { throw PracticeSyncError.invalidPayload }
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(revision: container.decode(Int64.self, forKey: .revision), practice: container.decode(PracticeJSON.self, forKey: .practice))
    }

    private enum CodingKeys: String, CodingKey { case revision, practice }
}

public struct PracticeSyncBaseline: Codable, Equatable, Sendable {
    public let remote: PracticeSnapshot
    public let localPlans: [Int: ChartPlan]
    public let chartMapping: [Int: String]?

    public init(remote: PracticeSnapshot, localPlans: [Int: ChartPlan], chartMapping: [Int: String]? = nil) {
        self.remote = remote
        self.localPlans = localPlans
        self.chartMapping = chartMapping
    }
}

public enum PracticeConflictField: String, Codable, Sendable { case favorite, target }
public enum PracticeConflictChoice: String, Codable, Sendable { case local, remote }

public struct PracticeConflict: Equatable, Identifiable, Sendable {
    public let id: String
    public let chartID: Int
    public let webChartID: String
    public let field: PracticeConflictField
    public let localValue: PracticeJSON
    public let remoteValue: PracticeJSON
}

public struct PracticeMergePlan: Equatable, Sendable {
    public let revision: Int64
    public let startingLocalPlans: [Int: ChartPlan]
    public let mergedLocalPlans: [Int: ChartPlan]
    public let mergedPractice: PracticeJSON
    public let conflicts: [PracticeConflict]
    public let requiresUpload: Bool
    public let unmappedLocalCount: Int
    public let unmappedRemoteCount: Int
    public let chartMapping: [Int: String]
}

public enum PracticeSync {
    public static func chartMapping(songs: [Song], catalog: CloudCatalog) -> [Int: String] {
        var candidates: [Int: [String]] = [:]
        let charts = songs.flatMap(\.charts)
        for web in catalog.charts.values {
            let primary = charts.filter {
                $0.id == web.sequence && ($0.difficulty.rawValue.caseInsensitiveCompare(web.difficulty) == .orderedSame
                    || $0.difficulty.label.caseInsensitiveCompare(web.difficulty) == .orderedSame)
            }
            if primary.count > 1 { continue }
            let chart = primary.first ?? OcrChart(title: web.title, pack: web.pack, difficulty: web.difficulty,
                                                 notes: web.notes, sequence: web.sequence).findLocal(songs: songs)?.chart
            if let chart { candidates[chart.id, default: []].append(web.id) }
        }
        return candidates.compactMapValues { $0.count == 1 ? $0[0] : nil }
    }

    public static func plan(snapshot: PracticeSnapshot, songs: [Song], catalog: CloudCatalog,
                            localPlans: [Int: ChartPlan], baseline: PracticeSyncBaseline? = nil,
                            resolutions: [String: PracticeConflictChoice] = [:]) throws -> PracticeMergePlan {
        guard baseline.map({ snapshot.revision >= $0.remote.revision }) ?? true else {
            throw PracticeSyncError.invalidRevision
        }
        let mapping = chartMapping(songs: songs, catalog: catalog)
        let remote = try completedRemote(snapshot.practice, baseline: baseline?.remote.practice)
        var root = remote.object!
        var remotePlans = root["plans"]!.object!
        var localResult = localPlans
        var conflicts: [PracticeConflict] = []
        for chartID in mapping.keys.sorted() {
            let webID = mapping[chartID]!
            let local = localPlans[chartID] ?? ChartPlan()
            let baseEntry = baseline?.remote.practice.object?["plans"]?.object?[webID]?.object
            let hasConfirmedMapping: Bool
            if let previousMapping = baseline?.chartMapping {
                hasConfirmedMapping = previousMapping[chartID] == webID
            } else if let previous = baseline?.localPlans[chartID], let baseEntry {
                // Legacy baselines lack IDs. A remote-only entry may have just become mappable.
                hasConfirmedMapping = try previous.hasSameSettings(as: localPlan(baseEntry, updatedAt: previous.updatedAt))
            } else {
                hasConfirmedMapping = false
            }
            let localBase = hasConfirmedMapping ? baseline?.localPlans[chartID] ?? ChartPlan() : ChartPlan()
            guard local.isValid, localBase.isValid else { throw PracticeSyncError.invalidPayload }
            let rawEntry = remotePlans[webID]
            if rawEntry == nil && local.isEmpty && localBase.isEmpty { continue }
            guard rawEntry == nil || rawEntry?.object != nil else { throw PracticeSyncError.invalidPayload }
            var entry = rawEntry?.object ?? [:]
            if let target = entry["target"] { try PracticeSnapshot.validateTarget(target) }
            for field in [PracticeConflictField.favorite, .target] {
                let localValue = try value(local, field: field)
                let baseLocalValue = try value(localBase, field: field)
                let providedRemote = entry[field.rawValue]
                let defaultValue: PracticeJSON = field == .favorite ? .bool(false) : .null
                let remoteValue = providedRemote ?? defaultValue
                let localChanged = localValue != baseLocalValue
                let remoteChanged: Bool
                if !hasConfirmedMapping { remoteChanged = providedRemote != nil }
                else if field == .target { remoteChanged = !sameTargetMeaning(remoteValue, baseEntry?[field.rawValue] ?? .null) }
                else { remoteChanged = remoteValue != (baseEntry?[field.rawValue] ?? .bool(false)) }
                let valuesAgree = field == .target ? sameTargetMeaning(localValue, remoteValue) : localValue == remoteValue
                var selected = remoteValue
                if providedRemote == nil || (localChanged && !remoteChanged) { selected = localValue }
                else if localChanged && remoteChanged && !valuesAgree {
                    let fingerprint = try PracticeJSON.array([.string(webID), .string(field.rawValue), localValue, remoteValue]).encoded()
                    let id = SHA256.hash(data: fingerprint).map { String(format: "%02x", $0) }.joined()
                    if let choice = resolutions[id] { selected = choice == .local ? localValue : remoteValue }
                    else {
                        conflicts.append(PracticeConflict(id: id, chartID: chartID, webChartID: webID, field: field, localValue: localValue, remoteValue: remoteValue))
                        selected = localValue
                    }
                }
                let changesRemote = field == .target ? !sameTargetMeaning(selected, remoteValue) : selected != remoteValue
                if changesRemote { entry[field.rawValue] = selected }
            }
            remotePlans[webID] = .object(entry)
            localResult[chartID] = try localPlan(entry, updatedAt: local.updatedAt)
        }
        root["plans"] = .object(remotePlans)
        let merged = PracticeJSON.object(root)
        _ = try PracticeSnapshot.validatedData(merged)
        let mappedIDs = Set(mapping.values)
        return PracticeMergePlan(revision: snapshot.revision, startingLocalPlans: localPlans, mergedLocalPlans: localResult,
            mergedPractice: merged, conflicts: conflicts, requiresUpload: merged != snapshot.practice,
            unmappedLocalCount: localPlans.keys.filter { mapping[$0] == nil }.count,
            unmappedRemoteCount: remotePlans.keys.filter { !mappedIDs.contains($0) }.count, chartMapping: mapping)
    }

    private static func completedRemote(_ incoming: PracticeJSON, baseline: PracticeJSON?) throws -> PracticeJSON {
        guard var root = incoming.object, let incomingPlans = root["plans"]?.object else { throw PracticeSyncError.invalidPayload }
        let oldRoot = baseline?.object ?? [:]
        for (key, value) in oldRoot where root[key] == nil { root[key] = value }
        var plans = oldRoot["plans"]?.object ?? [:]
        for (id, value) in incomingPlans {
            if let fields = value.object, var old = plans[id]?.object {
                let previousTarget = old["target"]
                for (key, field) in fields { old[key] = field }
                if let target = fields["target"], let previousTarget,
                   sameTargetMeaning(target, previousTarget), var preserved = previousTarget.object,
                   let current = target.object {
                    for (key, field) in current { preserved[key] = field }
                    old["target"] = .object(preserved)
                }
                plans[id] = .object(old)
            } else { plans[id] = value }
        }
        root["plans"] = .object(plans)
        return .object(root)
    }

    private static func value(_ plan: ChartPlan, field: PracticeConflictField) throws -> PracticeJSON {
        if field == .favorite { return .bool(plan.favorite) }
        let target: PracticeJSON
        if let score = plan.targetScore { target = .object(["kind": .string("score"), "value": .number(Decimal(score))]) }
        else if let grade = plan.targetGrade { target = .object(["kind": .string("grade"), "value": .string(grade)]) }
        else if let rating = plan.targetRating { target = .object(["kind": .string("rating"), "value": .number(Decimal(rating))]) }
        else { target = .null }
        try PracticeSnapshot.validateTarget(target)
        return target
    }

    private static func sameTargetMeaning(_ left: PracticeJSON, _ right: PracticeJSON) -> Bool {
        guard let left = left.object, let right = right.object else { return left == right }
        return left["kind"] == right["kind"] && left["value"] == right["value"]
    }

    private static func localPlan(_ entry: [String: PracticeJSON], updatedAt: Int64) throws -> ChartPlan {
        guard case let .bool(favorite) = entry["favorite"] ?? .bool(false) else { throw PracticeSyncError.invalidPayload }
        let target = entry["target"]?.object
        let value = target?["value"]
        var score: Int?
        var grade: String?
        var rating: Double?
        switch target?["kind"] {
        case .string("score"): score = value?.safeInteger.map(Int.init)
        case .string("grade"): if case let .string(text) = value { grade = text }
        case .string("rating"): if case let .number(number) = value { rating = NSDecimalNumber(decimal: number).doubleValue }
        default: break
        }
        return ChartPlan(favorite: favorite, targetScore: score, targetGrade: grade, targetRating: rating, updatedAt: updatedAt)
    }
}
