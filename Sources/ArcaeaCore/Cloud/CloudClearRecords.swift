import Foundation

struct CloudClearFields: Codable, Equatable, Sendable {
    let highScore: ScorePlay?
    let bestClear: ScorePlay?
    let historicalClear: HistoricalClear?

    var json: PracticeJSON {
        var fields: [String: PracticeJSON] = [:]
        fields["highScore"] = highScore?.clearJSON
        fields["bestClear"] = bestClear?.clearJSON
        if let historicalClear {
            fields["bestClear"] = .object(["score": .null, "scoreKnown": .bool(false),
                                           "clearType": .string(historicalClear.clearType.rawValue)])
        }
        return .object(fields)
    }

    func inheriting(_ previous: Self?) -> Self {
        let hasBest = bestClear != nil || historicalClear != nil
        return Self(highScore: highScore ?? previous?.highScore,
                    bestClear: hasBest ? bestClear : previous?.bestClear,
                    historicalClear: hasBest ? historicalClear : previous?.historicalClear)
    }
}

extension ScorePlay {
    private var scoreFields: [String: PracticeJSON] {
        var fields: [String: PracticeJSON] = ["score": .number(Decimal(score))]
        fields["pure"] = pure.map { .number(Decimal($0)) }
        fields["shinyPure"] = shinyPure.map { .number(Decimal($0)) }
        fields["far"] = far.map { .number(Decimal($0)) }
        fields["lost"] = lost.map { .number(Decimal($0)) }
        return fields
    }

    var manualJSON: PracticeJSON {
        var fields = scoreFields
        fields["cleared"] = clearType.cleared.map(PracticeJSON.bool) ?? .null
        return .object(fields)
    }

    var clearJSON: PracticeJSON {
        var fields = scoreFields
        fields["clearType"] = .string(clearType.rawValue)
        return .object(fields)
    }
}

struct CloudClearSnapshot: Sendable {
    let revision: Int64
    let charts: [String: CloudClearFields?]

    static func read(_ data: Data, session: CloudSession, catalog: CloudCatalog?) throws -> Self {
        let byteLimit = 8 * 1_024 * 1_024
        guard let root = try JSONDecoder().decode(PracticeJSON.self, from: data).object,
              let revision = root["revision"]?.safeInteger else { throw CloudError.invalidResponse }
        let snapshot: PracticeJSON
        switch session.mode {
        case .standard:
            guard root["encrypted"] == nil, root["mode"] == nil || root["mode"] == .string("standard"),
                  let value = root["clearRecords"] else { throw CloudError.invalidResponse }
            if data.count > byteLimit, try value.encoded().count > byteLimit { throw CloudError.responseTooLarge }
            snapshot = value
        case .e2ee:
            guard root["mode"] == .string("e2ee"), root["clearRecords"] == nil, let encrypted = root["encrypted"] else {
                throw CloudError.invalidEncryptedPayload
            }
            if encrypted == .null {
                guard revision == 0 else { throw CloudError.invalidEncryptedPayload }
                return Self(revision: 0, charts: [:])
            }
            guard let key = session.key, let fields = encrypted.object,
                  Set(fields.keys) == ["v", "alg", "iv", "ciphertext"], fields["v"] == .number(1),
                  fields["alg"] == .string("AES-256-GCM"), case let .string(iv)? = fields["iv"],
                  case let .string(ciphertext)? = fields["ciphertext"] else { throw CloudError.invalidEncryptedPayload }
            let payload = PracticeEncryptedPayload(v: 1, alg: "AES-256-GCM", iv: iv, ciphertext: ciphertext)
            let plaintext = try CloudCrypto.decryptClearRecords(key: key, profileId: session.profileId, revision: revision, payload: payload)
            guard plaintext.count <= byteLimit else { throw CloudError.responseTooLarge }
            snapshot = try JSONDecoder().decode(PracticeJSON.self, from: plaintext)
        }
        guard let object = snapshot.object, Set(object.keys) == ["schemaVersion", "charts"], object["schemaVersion"] == .number(1),
              let entries = object["charts"]?.object, entries.count <= 10_000,
              revision != 0 || entries.isEmpty else { throw CloudError.invalidResponse }
        var charts: [String: CloudClearFields?] = [:]
        for (id, entry) in entries {
            guard id.utf8.count == 18, id.hasPrefix("c-"), id.utf8.dropFirst(2).allSatisfy({ "0123456789abcdef".utf8.contains($0) }) else {
                throw CloudError.invalidResponse
            }
            if entry == .null { charts.updateValue(nil, forKey: id); continue }
            guard let fields = entry.object, !fields.isEmpty, Set(fields.keys).isSubset(of: ["highScore", "bestClear"]) else {
                throw CloudError.invalidResponse
            }
            let notes = catalog?.charts[id]?.notes
            let high = try fields["highScore"].map { try play($0, notes: notes) }
            let best = fields["bestClear"]
            if let best, let historical = HistoricalClear(wireValue: best) {
                charts[id] = CloudClearFields(highScore: high, bestClear: nil, historicalClear: historical)
            } else {
                charts[id] = try CloudClearFields(highScore: high, bestClear: best.map { try play($0, notes: notes) }, historicalClear: nil)
            }
        }
        return Self(revision: revision, charts: charts)
    }

    static func play(_ json: PracticeJSON, notes: Int?) throws -> ScorePlay {
        guard let fields = json.object, Set(fields.keys).isSubset(of: ["score", "clearType", "pure", "shinyPure", "far", "lost"]),
              let value = fields["score"]?.safeInteger, case let .string(label)? = fields["clearType"],
              var type = ClearType(rawValue: label) else { throw CloudError.invalidResponse }
        func count(_ name: String) throws -> Int? {
            guard let field = fields[name] else { return nil }
            guard let count = field.safeInteger, count <= 100_000 else { throw CloudError.invalidResponse }
            return Int(count)
        }
        let score = Int(value)
        let pure = try count("pure"), shiny = try count("shinyPure"), far = try count("far"), lost = try count("lost")
        if let pure, let shiny, shiny > pure { throw CloudError.invalidResponse }
        if let notes {
            guard notes >= 0, score - 10_000_000 <= notes, (shiny ?? 0) <= notes,
                  (pure ?? 0) + (far ?? 0) + (lost ?? 0) <= notes else { throw CloudError.invalidResponse }
            if let pure, let far, let lost, notes > 0 {
                guard let range = JudgmentRange.from(notes: notes, far: far, lost: lost), range.pure == pure,
                      shiny.map({ range.fromShinyPure($0) == score }) ?? true else { throw CloudError.invalidResponse }
                if shiny != nil, lost == 0, type == .clear || type == .unknown { type = far == 0 ? .pureMemory : .fullRecall }
            }
        }
        switch type {
        case .pureMemory:
            guard score >= 10_000_000, (far ?? 0) == 0, (lost ?? 0) == 0,
                  notes == nil || pure == nil || pure == notes, shiny == nil || score - 10_000_000 == shiny else { throw CloudError.invalidResponse }
        case .fullRecall:
            guard (lost ?? 0) == 0, far != 0, pure == nil || notes == nil || pure != notes, score >= 5_000_000 else { throw CloudError.invalidResponse }
            if let notes, let maximum = JudgmentRange.from(notes: notes, far: 1, lost: 0)?.scores.upperBound, score > maximum {
                throw CloudError.invalidResponse
            }
        case .trackLost:
            if lost == 0 { throw CloudError.invalidResponse }
        case .clear, .unknown: break
        }
        return ScorePlay(score: score, updatedAt: 0, pure: pure, shinyPure: shiny, far: far, lost: lost, clearType: type)
    }
}
