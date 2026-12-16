import CryptoKit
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

public enum CloudScoreSyncError: LocalizedError {
    case stale
    case unresolved
    case readonly
    case partial(Error)

    public var errorDescription: String? {
        switch self {
        case .stale: return "成绩或通关纪录的版本已改变，请重新审阅。"
        case .unresolved: return "请为每张冲突谱面选择保留的纪录。"
        case .readonly: return "当前配对仅可拉取成绩。"
        case let .partial(error): return "最高分已上传，通关纪录待确认。请重新审阅并同步。\(error.localizedDescription)"
        }
    }
}

public struct CloudScoreRemote: Sendable {
    public let baseline: CloudScoreBaseline
    public let supportsClears: Bool
    private let scores: PracticeJSON
    private let primary: [String: ScorePlay]
    private let receivedClears: [String: CloudClearFields?]?

    public func sameRevisions(as other: Self) -> Bool {
        baseline.revision == other.baseline.revision && supportsClears == other.supportsClears
            && baseline.clearRevision == other.baseline.clearRevision
    }

    private struct Snapshot: Decodable {
        let records: [CloudRecord]
        let overrides: [String: CloudManual?]
    }

    private static func validateScore(_ value: PracticeJSON) throws -> [String: PracticeJSON] {
        guard let fields = value.object, fields["score"]?.safeInteger != nil else { throw CloudError.invalidResponse }
        for name in ["pure", "shinyPure", "far", "lost"] {
            guard let field = fields[name] else { continue }
            guard let count = field.safeInteger, count <= 100_000 else { throw CloudError.invalidResponse }
        }
        if let pure = fields["pure"]?.safeInteger, let shiny = fields["shinyPure"]?.safeInteger, shiny > pure {
            throw CloudError.invalidResponse
        }
        return fields
    }

    init(data: Data, clears: CloudClearSnapshot?, session: CloudSession, catalog: CloudCatalog,
         mapping: [Int: String], previous: CloudScoreBaseline?) throws {
        guard let root = try PracticeJSON.read(data).object, let revision = root["revision"]?.safeInteger else {
            throw CloudError.invalidResponse
        }
        guard revision >= (previous?.revision ?? 0),
              clears == nil || (clears?.revision ?? 0) >= (previous?.clearRevision ?? 0) else { throw CloudScoreSyncError.stale }
        let wire: PracticeJSON
        switch session.mode {
        case .standard:
            guard root["encrypted"] == nil, root["mode"] == nil || root["mode"] == .string("standard"),
                  let value = root["scores"] else { throw CloudError.invalidResponse }
            wire = value
        case .e2ee:
            guard let key = session.key else { throw CloudError.missingKey }
            guard root["mode"] == .string("e2ee"), root["scores"] == nil, let encrypted = root["encrypted"],
                  let fields = encrypted.object, Set(fields.keys) == ["v", "alg", "iv", "ciphertext"],
                  fields["v"] == .number(1), fields["alg"] == .string("AES-256-GCM"),
                  case let .string(iv)? = fields["iv"], case let .string(ciphertext)? = fields["ciphertext"] else {
                throw CloudError.invalidEncryptedPayload
            }
            let plain = try CloudCrypto.decrypt(key: key, revision: revision, iv: iv, ciphertext: ciphertext)
            guard plain.count <= 8 * 1024 * 1024 else { throw CloudError.responseTooLarge }
            wire = try PracticeJSON.read(plain)
        }
        try self.init(wire: wire, revision: revision, clears: clears, catalog: catalog, mapping: mapping, previous: previous)
    }

    private init(wire: PracticeJSON, revision: Int64, clears: CloudClearSnapshot?, catalog: CloudCatalog,
                 mapping: [Int: String], previous: CloudScoreBaseline?) throws {
        guard let object = wire.object, Set(object.keys) == ["schemaVersion", "records", "overrides"],
              object["schemaVersion"] == .number(1), case let .array(rows)? = object["records"],
              let changes = object["overrides"]?.object, rows.count <= 10_000, changes.count <= 10_000 else {
            throw CloudError.invalidResponse
        }
        var rowIDs = Set<String>()
        for row in rows {
            let fields = try Self.validateScore(row)
            guard case let .string(id)? = fields["id"], rowIDs.insert(id).inserted, fields["chartId"] != nil,
                  fields["clearType"] == nil else { throw CloudError.invalidResponse }
        }
        for value in changes.values where value != .null {
            let fields = try Self.validateScore(value)
            guard fields["cleared"] != nil, fields["clearType"] == nil else { throw CloudError.invalidResponse }
        }
        let encoded = try wire.encoded()
        guard encoded.count <= 8 * 1024 * 1024 else { throw CloudError.responseTooLarge }
        let snapshot = try JSONDecoder().decode(Snapshot.self, from: encoded)
        let raw = CloudScores.resolve(charts: catalog.charts, records: snapshot.records, overrides: snapshot.overrides, clearRecords: nil)
        let highs = raw.plays.mapValues(\.highScore)
        var inherited = previous?.clearRecords ?? [:]
        for (id, fields) in clears?.charts ?? [:] {
            inherited.updateValue(fields?.inheriting(inherited[id] ?? nil), forKey: id)
        }
        // A legacy scores-only edit can leave the old winning play in the clear resource.
        var evidence = inherited
        for (id, entry) in inherited {
            guard let entry, let best = entry.bestClear else { continue }
            let old: CloudClearFields? = previous?.clearRecords?[id] ?? nil
            if let high = highs[id], best.score > high.score, best == old?.bestClear || best == entry.highScore {
                evidence[id] = CloudClearFields(highScore: entry.highScore, bestClear: nil, historicalClear: nil)
            } else if highs[id] == nil, previous?.primaryIDs?.contains(id) == true ||
                        (previous?.charts[id]?.deleted == true && old == entry) {
                evidence[id] = nil
            }
        }
        let resolved = CloudScores.resolve(charts: catalog.charts, records: snapshot.records, overrides: snapshot.overrides,
                                           clearRecords: clears == nil && inherited.isEmpty ? nil : evidence)
        var charts: [String: CloudScoreChart] = [:]
        for id in mapping.values {
            let plays = resolved.plays[id]
            if let historical = resolved.historicalClears[id] {
                charts[id] = CloudScoreChart(highScore: plays?.highScore, bestClear: .historical(historical))
            } else if let plays {
                charts[id] = CloudScoreChart(highScore: plays.highScore, bestClear: plays.bestClear.map(CloudBestClear.play))
            } else if let historical = (inherited[id] ?? nil)?.historicalClear, historical.clearType != .unknown {
                // An override can hide imported scores while an independent, scoreless clear remains.
                charts[id] = CloudScoreChart(bestClear: .historical(historical))
            } else if changes[id] == .null || inherited[id] == .some(nil) || previous?.primaryIDs?.contains(id) == true ||
                        previous?.charts[id]?.deleted == true {
                charts[id] = CloudScoreChart()
            }
        }
        var current = CloudScoreBaseline(revision: revision, clearRevision: clears?.revision ?? previous?.clearRevision,
                                         charts: charts, mapping: mapping)
        current.clearRecords = inherited
        current.primaryIDs = Set(highs.keys)
        baseline = current
        scores = wire
        primary = highs
        receivedClears = clears?.charts
        supportsClears = clears != nil
    }

    fileprivate func updates(for plan: CloudScorePlan, catalog: CloudCatalog) throws
        -> (scores: PracticeJSON?, clears: PracticeJSON?, accepted: CloudScoreBaseline) {
        guard var root = scores.object, var overrides = root["overrides"]?.object else { throw CloudError.invalidResponse }
        var records = baseline.clearRecords ?? [:]
        for (id, chart) in plan.charts {
            if let high = chart.highScore {
                if high.manualJSON != primary[id]?.manualJSON { overrides[id] = high.manualJSON }
            } else if primary[id] != nil {
                overrides[id] = .null
            }
            guard supportsClears else { continue }
            if chart.deleted {
                records.updateValue(nil, forKey: id)
                continue
            }
            let notes = catalog.charts[id]?.notes
            func validated(_ play: ScorePlay) throws -> ScorePlay {
                // Older local databases can contain Track Lost with a zero Lost count.
                // Keep the v1 score intact and omit incompatible judgments in the sidecar.
                let value = play.clearType == .trackLost && play.lost == 0
                    ? ScorePlay(score: play.score, updatedAt: 0, clearType: .trackLost) : play
                return try CloudClearSnapshot.play(value.clearJSON, notes: notes)
            }
            let high = try chart.highScore.map(validated)
            var best: ScorePlay?
            var historical: HistoricalClear?
            switch chart.bestClear {
            case let .play(play): best = try validated(play)
            case let .historical(clear): historical = clear
            case nil:
                if let old = records[id] ?? nil, old.bestClear != nil || old.historicalClear != nil { best = high }
            }
            records[id] = CloudClearFields(highScore: high, bestClear: best, historicalClear: historical)
        }
        guard overrides.count <= 10_000, records.count <= 10_000 else { throw CloudError.responseTooLarge }
        // Keep imported row IDs, metadata, unmatched rows and unrecognized chart IDs verbatim.
        root["overrides"] = .object(overrides)
        let updated = PracticeJSON.object(root)
        let changedScores = scores != updated
        let changedClears = supportsClears && records != receivedClears
        let clearJSON = PracticeJSON.object(["schemaVersion": .number(1), "charts": .object(records.mapValues { $0?.json ?? .null })])
        // Reconstruct what another GET would see, including servers with only v1 scores.
        let clears = supportsClears ? CloudClearSnapshot(revision: (baseline.clearRevision ?? 0) + (changedClears ? 1 : 0),
                                                         charts: records) : nil
        let accepted = try Self(wire: updated, revision: baseline.revision + (changedScores ? 1 : 0), clears: clears,
                                catalog: catalog, mapping: baseline.mapping ?? [:], previous: baseline).baseline
        return (changedScores ? updated : nil, changedClears ? clearJSON : nil, accepted)
    }
}

private final class ScoreRedirectGuard: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public actor CloudScoreClient {
    private let transport: URLSession

    public init(configuration: URLSessionConfiguration = .ephemeral) {
        let config = configuration.copy() as! URLSessionConfiguration
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForResource = 30
        transport = URLSession(configuration: config)
    }

    public func fetch(session: CloudSession, catalog: CloudCatalog, mapping: [Int: String],
                      previous: CloudScoreBaseline?) async throws -> CloudScoreRemote {
        let data = try await request("scores", session: session)
        let clears: CloudClearSnapshot?
        do {
            let response = try await request("clear-records", session: session)
            clears = try CloudClearSnapshot.read(response, session: session, catalog: catalog)
        } catch let error as CloudHttpError where error.status == 404 || error.status == 405 {
            clears = nil
        }
        return try CloudScoreRemote(data: data, clears: clears, session: session, catalog: catalog,
                                    mapping: mapping, previous: previous)
    }

    public func publish(_ plan: CloudScorePlan, against remote: CloudScoreRemote, session: CloudSession,
                        catalog: CloudCatalog) async throws -> CloudScoreBaseline {
        guard session.canWritePractice else { throw CloudScoreSyncError.readonly }
        guard plan.unresolved.isEmpty else { throw CloudScoreSyncError.unresolved }
        let updates = try remote.updates(for: plan, catalog: catalog)
        let scoreBody = try updates.scores.map {
            try body($0, field: "scores", revision: remote.baseline.revision, session: session)
        }
        let clearBody = try updates.clears.map {
            try body($0, field: "clearRecords", revision: remote.baseline.clearRevision ?? 0, session: session)
        }
        if let scoreBody {
            try await put("scores", body: scoreBody, expected: updates.accepted.revision, session: session)
        }
        if let clearBody, let expected = updates.accepted.clearRevision {
            do {
                try await put("clear-records", body: clearBody, expected: expected, session: session)
            } catch {
                if scoreBody != nil { throw CloudScoreSyncError.partial(error) }
                throw error
            }
        }
        return updates.accepted
    }

    private func body(_ snapshot: PracticeJSON, field: String, revision: Int64, session: CloudSession) throws -> Data {
        guard revision < PracticeSnapshot.maximumRevision else { throw CloudError.invalidResponse }
        let plaintext = try snapshot.encoded()
        guard plaintext.count <= 8 * 1024 * 1024 else { throw CloudError.responseTooLarge }
        var root: [String: PracticeJSON] = ["revision": .number(Decimal(revision))]
        if session.mode == .standard {
            root[field] = snapshot
        } else {
            guard let key = session.key, CloudCrypto.isValidKey(key),
                  let bytes = Data(base64Encoded: key.replacingOccurrences(of: "-", with: "+")
                    .replacingOccurrences(of: "_", with: "/") + "=") else { throw CloudError.invalidKey }
            let resource = field == "scores" ? "scores" : "clear-records:p\(session.profileId)"
            let aad = Data("truecyt-arcaea-e2ee:v1:\(resource):r\(revision + 1)".utf8)
            let sealed = try AES.GCM.seal(plaintext, using: SymmetricKey(data: bytes), authenticating: aad)
            func base64URL(_ data: Data) -> PracticeJSON {
                .string(data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                    .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: ""))
            }
            root["encrypted"] = .object(["v": .number(1), "alg": .string("AES-256-GCM"),
                                         "iv": base64URL(Data(sealed.nonce)), "ciphertext": base64URL(sealed.ciphertext + sealed.tag)])
        }
        return try PracticeJSON.object(root).encoded()
    }

    private func put(_ endpoint: String, body: Data, expected: Int64, session: CloudSession) async throws {
        let data = try await request(endpoint, session: session, body: body)
        guard try PracticeJSON.read(data).object?["revision"]?.safeInteger == expected else { throw CloudScoreSyncError.stale }
    }

    private func request(_ endpoint: String, session: CloudSession, body: Data? = nil) async throws -> Data {
        guard CloudOrigin.isAllowed(session.api),
              let url = URL(string: "\(session.api)/profiles/\(session.profileId)/\(endpoint)") else { throw CloudError.untrustedOrigin }
        guard transport.configuration.identifier == nil else { throw CloudError.unsupportedSessionConfiguration }
        try Task.checkCancellation()
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.httpMethod = body == nil ? "GET" : "PUT"
        request.httpBody = body
        request.setValue("Bearer \(session.token)", forHTTPHeaderField: "Authorization")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let (bytes, response) = try await transport.bytes(for: request, delegate: ScoreRedirectGuard())
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse, http.url == url else { throw CloudError.invalidResponse }
        guard !(300...399).contains(http.statusCode) else { throw CloudError.redirectRejected }
        let limit = 12 * 1024 * 1024
        guard http.expectedContentLength <= Int64(limit) else { throw CloudError.responseTooLarge }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw CloudError.responseTooLarge }
            data.append(byte)
        }
        try Task.checkCancellation()
        if http.statusCode == 409 { throw CloudScoreSyncError.stale }
        guard (200...299).contains(http.statusCode) else {
            throw CloudHttpError(status: http.statusCode, loginRequired: String(decoding: data, as: UTF8.self).contains("请先登录"),
                                 retryAfter: http.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init), pairing: false)
        }
        return data
    }
}
