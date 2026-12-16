import ArcaeaCore
import CryptoKit
import Foundation
import Security
import XCTest

final class CloudScoresAndApiTests: XCTestCase {
    private let profileID = String(repeating: "a", count: 32)
    private let token = String(repeating: "b", count: 43)
    private let key = String(repeating: "A", count: 43)

    override func tearDown() {
        CloudMockURLProtocol.server.install { _ in CloudReply(500) }
        super.tearDown()
    }

    func testPairingParseHandlesCodeAndQrJsonAndRejectsLoopback() throws {
        let code = try CloudPairing.parse(text: "  abcd-efghjk  ", key: "")
        XCTAssertEqual(code.api, "https://truecyt.top/__site/arcaea/v1")
        XCTAssertEqual(code.code, "ABCDEFGHJK")
        XCTAssertNil(code.key)
        let qr = #"{"v":1,"api":"https://truecyt.top/__site/arcaea/v1","mode":"e2ee","code":"abcd-efghjk","key":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"}"#
        XCTAssertEqual(try CloudPairing.parse(text: qr, key: "").key, key)
        XCTAssertEqual(try CloudPairing.parse(text: qr, key: token).key, token)
        for origin in ["http://127.0.0.1:4173/__site/arcaea/v1", "https://truecyt.top/__site/arcaea/v1/",
                       "https://truecyt.top.evil.test/__site/arcaea/v1", "https://truecyt.top/__site/arcaea/v1?x=1"] {
            XCTAssertFalse(CloudOrigin.isAllowed(origin))
            XCTAssertThrowsError(try CloudPairing.parse(text: qr.replacingOccurrences(of: CloudOrigin.production, with: origin), key: ""))
        }
        for invalid in ["I", "L", "O", "U"] {
            XCTAssertThrowsError(try CloudPairing.parse(text: "ABCDEFGHJ" + invalid, key: ""))
        }
        XCTAssertThrowsError(try CloudPairing.parse(text: qr.replacingOccurrences(of: "\"v\":1", with: "\"v\":2"), key: ""))
        XCTAssertThrowsError(try CloudPairing.parse(text: "abcd-efghjk", key: "bad-key"))
    }

    func testCloudSessionDecodingValidatesKeychainPayloads() throws {
        let session = try makeSession(mode: .e2ee)
        let data = try JSONEncoder().encode(session)
        XCTAssertEqual(try JSONDecoder().decode(CloudSession.self, from: data), session)
        let valid: [String: Any] = ["api": CloudOrigin.production, "profileId": profileID, "token": token,
                                    "mode": "e2ee", "key": key]
        for change in [["api": "http://127.0.0.1:4173/__site/arcaea/v1"], ["profileId": "../other"],
                       ["profileId": String(repeating: "A", count: 32)], ["token": "invalid"],
                       ["mode": "unknown"], ["key": "invalid"], ["mode": "standard"]] {
            let invalid = valid.merging(change) { _, new in new }
            XCTAssertThrowsError(try JSONDecoder().decode(CloudSession.self, from: JSONSerialization.data(withJSONObject: invalid)))
        }
    }

    func testCloudScoresMergesMaxRecordAppliesOverridesAndNullDeletes() throws {
        var charts: [String: CloudChart] = [:]
        var records: [CloudRecord] = []
        for index in 0..<52 {
            let id = String(format: "chart-%02d", index)
            charts[id] = chart(id, sequence: index / 2)
            records.append(CloudRecord(chartId: id, score: 9_800_000))
        }
        records.append(CloudRecord(chartId: "chart-00", score: 9_900_000))
        records.append(CloudRecord(chartId: nil, score: 9_900_000))
        records.append(CloudRecord(chartId: "unknown", score: 9_900_000))
        charts["no-constant"] = chart("no-constant", constant: nil)
        charts["invalid-score"] = chart("invalid-score")
        charts["negative"] = chart("negative")
        charts["no-notes"] = chart("no-notes", notes: nil)
        records.append(CloudRecord(chartId: "no-constant", score: 9_900_000))
        records.append(CloudRecord(chartId: "invalid-score", score: 10_000_101))
        records.append(CloudRecord(chartId: "negative", score: -1))
        records.append(CloudRecord(chartId: "no-notes", score: 10_000_001))
        var overrides: [String: CloudManual?] = ["chart-00": CloudManual(score: 9_500_000, cleared: nil)]
        overrides.updateValue(nil, forKey: "chart-01")
        let best = CloudScores.calculate(charts: charts, records: records, overrides: overrides)
        XCTAssertEqual(best.entries.count, 50)
        XCTAssertEqual(best.entries.first?.chartId, "no-notes")
        XCTAssertEqual(best.entries.first?.rating, 12.2)
        XCTAssertEqual(Array(best.entries.dropFirst().prefix(3)).map(\.chartId), ["chart-02", "chart-03", "chart-04"])
        XCTAssertFalse(best.entries.contains { $0.chartId == "chart-01" || $0.chartId == "chart-00" })
        XCTAssertEqual(best.calculated, 52)
        XCTAssertEqual(best.unavailable, 3)
        XCTAssertEqual(best.unmatched, 2)
        XCTAssertEqual(try XCTUnwrap(best.potential), 11.233333333333333, accuracy: 0.000000001)
        XCTAssertTrue(best.estimated)
        let overridden = CloudScores.calculate(charts: charts, records: [CloudRecord(chartId: "chart-00", score: 10_000_000)],
                                               overrides: ["chart-00": CloudManual(score: 9_500_000, cleared: nil)])
        XCTAssertEqual(overridden.entries.first?.score, 9_500_000)
        XCTAssertEqual(overridden.entries.first?.rating, 10)
        XCTAssertEqual(overridden.entries.first?.estimated, true)
        let empty = CloudScores.calculate(charts: charts, records: [], overrides: [:])
        XCTAssertNil(empty.potential)
        XCTAssertTrue(empty.estimated)
    }

    func testCloudCatalogReadsWebCatalogAndRejectsMalformedValues() throws {
        let catalog = try makeCatalog()
        XCTAssertEqual(catalog.version, "test-v1")
        XCTAssertEqual(catalog.charts["chart-a"]?.title, "Test Song")
        XCTAssertEqual(catalog.charts["chart-a"]?.sequence, 1)
        XCTAssertEqual(catalog.charts["chart-b"]?.notes, nil)
        XCTAssertThrowsError(try CloudCatalog.read(data: Data(#"{"version":"v1","songs":[{}]}"#.utf8)))
        let bundledURL = try XCTUnwrap(Bundle.main.url(forResource: "web-catalog", withExtension: "json", subdirectory: "Catalog"))
        let bundled = try CloudCatalog.read(data: Data(contentsOf: bundledURL))
        XCTAssertFalse(bundled.charts.isEmpty)
        XCTAssertEqual(bundled.charts["c-f211988d2d070809"]?.title, "Sayonara Hatsukoi")
        XCTAssertEqual(bundled.charts["c-f211988d2d070809"]?.notes, 666)
    }

    func testCloudScoresTracksEstimatedRecordsOutsideTop50AndUnknownOverrides() {
        var charts: [String: CloudChart] = [:]
        var records: [CloudRecord] = []
        for index in 0..<50 {
            let id = "chart-\(index)"
            charts[id] = chart(id)
            records.append(CloudRecord(chartId: id, score: 10_000_000))
        }
        let complete = CloudScores.calculate(charts: charts, records: records, overrides: [:])
        XCTAssertFalse(complete.estimated)
        XCTAssertEqual(complete.potential ?? 0, 12.2, accuracy: 0.000000001)
        charts["lower"] = chart("lower")
        let estimated = CloudScores.calculate(charts: charts, records: records,
                                              overrides: ["lower": CloudManual(score: 9_500_000, cleared: nil)])
        XCTAssertEqual(estimated.calculated, 51)
        XCTAssertFalse(estimated.entries.contains(where: \.estimated))
        XCTAssertTrue(estimated.estimated)
        let unknown = CloudScores.calculate(charts: charts, records: [],
                                            overrides: ["absent": CloudManual(score: 9_500_000, cleared: false),
                                                        "lower": CloudManual(score: 9_500_000, cleared: false)])
        XCTAssertEqual(unknown.unavailable, 1)
        XCTAssertEqual(unknown.unmatched, 0)
        XCTAssertEqual(unknown.entries.first?.rating, 10)
        XCTAssertEqual(unknown.entries.first?.estimated, false)
    }

    func testKeychainStoreSavesReplacesLoadsAndDeletesSession() throws {
        let store = KeychainStore()
        let service = "dev.chartarchive.arcaea.cloud.tests." + UUID().uuidString
        let account = "session"
        defer { try? store.delete(service: service, account: account) }
        XCTAssertNil(try store.load(service: service, account: account))
        let original = try JSONEncoder().encode(makeSession(mode: .e2ee))
        try store.save(data: original, service: service, account: account)
        XCTAssertEqual(try store.load(service: service, account: account), original)
        let updated = try JSONEncoder().encode(makeSession())
        try store.save(data: updated, service: service, account: account)
        XCTAssertEqual(try store.load(service: service, account: account), updated)
        var attributes: CFTypeRef?
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                     kSecAttrAccount as String: account, kSecReturnAttributes as String: true]
        XCTAssertEqual(SecItemCopyMatching(query as CFDictionary, &attributes), errSecSuccess)
        let result = attributes as? [String: Any]
        XCTAssertEqual(result?[kSecAttrAccessible as String] as? String, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        try store.delete(service: service, account: account)
        XCTAssertNil(try store.load(service: service, account: account))
        XCTAssertNoThrow(try store.delete(service: service, account: account))
    }

    func testCloudApiRedeemStandardE2eeAndErrorMappings() async throws {
        let api = makeAPI()
        CloudMockURLProtocol.server.install { request in
            XCTAssertEqual(request.url?.absoluteString, CloudOrigin.production + "/pairings/redeem")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            let body = try? JSONSerialization.jsonObject(with: self.body(of: request)) as? [String: String]
            XCTAssertEqual(body, ["code": "ABCDEFGHJK", "name": "Arcaea iOS"])
            return CloudReply(200, json: ["profileId": self.profileID, "token": self.token])
        }
        let paired = try await api.pair(CloudPairing.parse(text: "abcd-efghjk", key: ""))
        XCTAssertEqual(paired.mode, .standard)
        XCTAssertNil(paired.key)
        CloudMockURLProtocol.server.install { _ in
            CloudReply(200, json: ["profileId": self.profileID, "token": self.token, "mode": "e2ee"])
        }
        let privateSession = try await api.pair(CloudPairing.parse(text: "abcd-efghjk", key: key))
        XCTAssertEqual(privateSession.key, key)
        let catalog = try makeCatalog()
        CloudMockURLProtocol.server.install { request in
            if request.url?.lastPathComponent == "clear-records" { return CloudReply(404) }
            XCTAssertEqual(request.url?.absoluteString, CloudOrigin.production + "/profiles/" + self.profileID + "/b50")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + self.token)
            XCTAssertEqual(request.httpMethod, "GET")
            return CloudReply(200, json: ["revision": 12, "catalogVersion": "server-v2", "b50": [
                "entries": [["chartId": "chart-a", "score": 9_900_000, "rating": 11.7, "estimated": false]],
                "potential": 0.39, "calculated": 1, "unavailable": 0, "unmatched": 0, "estimated": true]])
        }
        let standard = try await api.fetchBest(session: paired, catalog: catalog)
        XCTAssertEqual(standard.catalogVersion, "server-v2")
        XCTAssertEqual(standard.best.entries.first?.rating, 11.7)
        XCTAssertEqual(standard.best.potential, 0.39)
        XCTAssertNotNil(standard.detailNotice)
        XCTAssertNil(standard.clearRevision)
        CloudMockURLProtocol.server.install { request in
            if request.url?.lastPathComponent == "clear-records" { return CloudReply(405) }
            return CloudReply(200, json: ["revision": 0, "catalogVersion": "server-v2", "b50": [
                "entries": [], "potential": NSNull(), "calculated": 0, "unavailable": 0, "unmatched": 0, "estimated": true]])
        }
        let initial = try await api.fetchBest(session: paired, catalog: catalog)
        XCTAssertEqual(initial.revision, 0)
        XCTAssertNil(initial.best.potential)
        let snapshot = Data(#"{"schemaVersion":1,"records":[{"chartId":"chart-a","score":9900000},{"chartId":"chart-b","score":10000000}],"overrides":{"chart-a":null,"chart-b":{"score":9500000,"cleared":null}}}"#.utf8)
        let encrypted = try encrypt(snapshot)
        CloudMockURLProtocol.server.install { request in
            if request.url?.lastPathComponent == "clear-records" { return CloudReply(404) }
            XCTAssertEqual(request.url?.absoluteString, CloudOrigin.production + "/profiles/" + self.profileID + "/scores")
            return CloudReply(200, json: ["mode": "e2ee", "revision": 12, "encrypted": encrypted])
        }
        let privateBest = try await api.fetchBest(session: makeSession(mode: .e2ee), catalog: catalog)
        XCTAssertEqual(privateBest.revision, 12)
        XCTAssertEqual(privateBest.catalogVersion, "test-v1")
        XCTAssertEqual(privateBest.best.entries.map(\.chartId), ["chart-b"])
        XCTAssertEqual(privateBest.best.entries.first?.score, 9_500_000)
        XCTAssertEqual(privateBest.best.entries.first?.rating, 10)
        XCTAssertEqual(privateBest.best.entries.first?.estimated, true)
        let errors: [(Int, [String: Any], [String: String], Bool, String)] = [
            (401, ["error": "请先登录后重试"], [:], true, "网站入口目前要求登录，暂时无法从 App 访问。"),
            (401, ["error": "expired"], [:], false, "设备授权已失效，请重新配对。"),
            (404, [:], [:], false, "找不到该成绩档案。"),
            (409, [:], [:], false, "服务端无法为该档案返回 Best 50。"),
            (429, [:], ["Retry-After": "7"], false, "请求过多，请在 7 秒后重试。")]
        for (status, json, headers, loginRequired, message) in errors {
            CloudMockURLProtocol.server.install { _ in CloudReply(status, json: json, headers: headers) }
            do {
                _ = try await api.fetchBest(session: paired, catalog: catalog)
                XCTFail("Expected HTTP \(status)")
            } catch let error as CloudHttpError {
                XCTAssertEqual(error.status, status)
                XCTAssertEqual(error.loginRequired, loginRequired)
                XCTAssertEqual(error.authorizationExpired, status == 401 && !loginRequired)
                XCTAssertEqual(error.localizedDescription, message)
                XCTAssertEqual(error.retryAfter, status == 429 ? 7 : nil)
            }
        }
        for (status, message) in [(401, "网站拒绝了配对请求（401）。"), (404, "配对码无效、已使用或已过期。"),
                                  (403, "网站拒绝了此请求（403）。")] {
            CloudMockURLProtocol.server.install { _ in CloudReply(status) }
            do {
                _ = try await api.pair(CloudPairing.parse(text: "abcd-efghjk", key: ""))
                XCTFail("Expected pairing HTTP \(status)")
            } catch let error as CloudHttpError {
                XCTAssertEqual(error.localizedDescription, message)
            }
        }
        for callback in [false, true] {
            CloudMockURLProtocol.server.install { _ in
                CloudReply(302, headers: ["Location": "https://example.org/"], redirects: callback)
            }
            do {
                _ = try await api.fetchBest(session: paired, catalog: catalog)
                XCTFail("Expected redirect rejection")
            } catch let error as CloudError {
                XCTAssertEqual(error, .redirectRejected)
            }
            XCTAssertEqual(CloudMockURLProtocol.server.requests.count, 1)
        }
    }

    func testCloudApiCancellationStopsAnUnfinishedResponse() async throws {
        let started = expectation(description: "Cloud request started")
        let stopped = expectation(description: "Cloud request cancelled")
        CloudMockURLProtocol.server.install { _ in
            started.fulfill()
            return CloudReply(200, finishes: false)
        }
        CloudMockURLProtocol.server.observeStops { stopped.fulfill() }
        let api = makeAPI()
        let session = try makeSession()
        let catalog = try makeCatalog()
        let fetch = Task { try await api.fetchBest(session: session, catalog: catalog) }
        await fulfillment(of: [started], timeout: 3)
        fetch.cancel()
        do {
            _ = try await fetch.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
        }
        await fulfillment(of: [stopped], timeout: 3)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await api.fetchBest(session: session, catalog: catalog)
        }
        do {
            _ = try await cancelled.value
            XCTFail("Expected cancellation before transfer")
        } catch is CancellationError {
        }
        XCTAssertEqual(CloudMockURLProtocol.server.requests.count, 1)
    }

    func testCloudApiRejectsMissingKeyUnsupportedEncryptionAndSnapshotSchema() async throws {
        let api = makeAPI()
        let catalog = try makeCatalog()
        let noKey = try CloudSession(api: CloudOrigin.production, profileId: profileID, token: token, mode: .e2ee, key: nil)
        CloudMockURLProtocol.server.install { _ in CloudReply(500) }
        do {
            _ = try await api.fetchBest(session: noKey, catalog: catalog)
            XCTFail("Expected missing key rejection")
        } catch let error as CloudError {
            XCTAssertEqual(error, .missingKey)
        }
        XCTAssertTrue(CloudMockURLProtocol.server.requests.isEmpty)
        let valid = try encrypt(Data(#"{"schemaVersion":1,"records":[],"overrides":{}}"#.utf8))
        var wrongVersion = valid
        wrongVersion["v"] = 2
        var wrongAlgorithm = valid
        wrongAlgorithm["alg"] = "AES-128-GCM"
        let wrongSchema = try encrypt(Data(#"{"schemaVersion":2,"records":[],"overrides":{}}"#.utf8))
        for encrypted in [wrongVersion, wrongAlgorithm, wrongSchema] {
            CloudMockURLProtocol.server.install { _ in
                CloudReply(200, json: ["mode": "e2ee", "revision": 12, "encrypted": encrypted])
            }
            do {
                _ = try await api.fetchBest(session: makeSession(mode: .e2ee), catalog: catalog)
                XCTFail("Expected encrypted payload rejection")
            } catch let error as CloudError {
                XCTAssertEqual(error, .invalidEncryptedPayload)
            }
        }
    }

    func testCloudApiTimesOutResponseStartupWithinEightSeconds() async throws {
        let started = Date()
        CloudMockURLProtocol.server.install { _ in CloudReply(200, sendsResponse: false, finishes: false) }
        do {
            _ = try await makeAPI().fetchBest(session: makeSession(), catalog: makeCatalog())
            XCTFail("Expected startup timeout")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut)
        }
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 7.5)
        XCTAssertLessThan(Date().timeIntervalSince(started), 11.5)
    }

    func testCloudApiTimesOutReadInactivityAfterTwelveSeconds() async throws {
        let started = Date()
        CloudMockURLProtocol.server.install { _ in
            CloudReply(200, data: Data("{".utf8), headers: ["Content-Type": "application/json"], finishes: false)
        }
        do {
            _ = try await makeAPI().fetchBest(session: makeSession(), catalog: makeCatalog())
            XCTFail("Expected read inactivity timeout")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut)
        }
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 11.5)
        XCTAssertLessThan(Date().timeIntervalSince(started), 16)
    }

    func testCloudApiBoundsStreamedResponseAndRejectsInvalidSessionResponse() async throws {
        let api = makeAPI()
        let catalog = try makeCatalog()
        CloudMockURLProtocol.server.install { _ in CloudReply(200, data: Data(repeating: 32, count: 12 * 1024 * 1024 + 1)) }
        do {
            _ = try await api.fetchBest(session: makeSession(), catalog: catalog)
            XCTFail("Expected response size rejection")
        } catch let error as CloudError {
            XCTAssertEqual(error, .responseTooLarge)
        }
        CloudMockURLProtocol.server.install { _ in
            CloudReply(200, headers: ["Content-Length": String(12 * 1024 * 1024 + 1)])
        }
        do {
            _ = try await api.fetchBest(session: makeSession(), catalog: catalog)
            XCTFail("Expected declared response size rejection")
        } catch let error as CloudError {
            XCTAssertEqual(error, .responseTooLarge)
        }
        CloudMockURLProtocol.server.install { _ in CloudReply(200, json: ["profileId": "../bad", "token": self.token]) }
        do {
            _ = try await api.pair(CloudPairing.parse(text: "abcd-efghjk", key: ""))
            XCTFail("Expected invalid session rejection")
        } catch let error as CloudError {
            XCTAssertEqual(error, .invalidSession)
        }
    }

    private func makeAPI() -> CloudApi {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CloudMockURLProtocol.self]
        return CloudApi(sessionConfiguration: configuration)
    }

    private let auxesia = "c-d0ef03466419f6a4"
    private var high: [String: Any] {
        ["score": 9_980_950, "pure": 997, "shinyPure": 950, "far": 2, "lost": 1, "clearType": "clear"]
    }
    private var recall: [String: Any] {
        ["score": 9_970_950, "pure": 994, "shinyPure": 950, "far": 6, "lost": 0, "clearType": "fullRecall"]
    }

    func testStandardClearRecordsKeepIndependentPlaysAndRejectStaleHighScoreEvidence() async throws {
        let api = makeAPI()
        let session = try makeSession()
        let catalog = CloudCatalog(version: "catalog", charts: [auxesia: chart(auxesia, notes: 1_000)])
        func fetch(primary: [String: Any], supplement: [String: Any], scoreRevision: Int = 12,
                   deviceCatalog: CloudCatalog? = nil) async throws -> CloudResponse {
            CloudMockURLProtocol.server.install { request in
                XCTAssertEqual(request.httpMethod, "GET")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + self.token)
                switch request.url?.lastPathComponent {
                case "b50":
                    let rating = Potential.playRating(constant: 10, score: 9_980_950, cleared: primary["cleared"] as? Bool)
                    return CloudReply(200, json: ["revision": 12, "catalogVersion": "catalog", "b50": ["calculated": 1,
                        "entries": [["chartId": self.auxesia, "score": 9_980_950, "rating": rating, "estimated": false]],
                        "unavailable": 0, "unmatched": 0, "estimated": true]])
                case "scores": return CloudReply(200, json: ["revision": scoreRevision, "scores": ["schemaVersion": 1,
                        "records": [], "overrides": [self.auxesia: primary]]])
                case "clear-records": return CloudReply(200, json: ["revision": 3, "clearRecords": ["schemaVersion": 1,
                        "charts": [self.auxesia: ["highScore": supplement, "bestClear": self.recall]]]])
                default: return CloudReply(500)
                }
            }
            return try await api.fetchBest(session: session, catalog: deviceCatalog ?? catalog)
        }
        let primary = high.filter { $0.key != "clearType" }.merging(["cleared": true]) { first, _ in first }
        let read = try await fetch(primary: primary, supplement: high)
        let detail = try XCTUnwrap(read.plays[auxesia])
        XCTAssertEqual(read.clearRevision, 3)
        XCTAssertEqual(read.revision, 12)
        XCTAssertEqual(detail.highScore, ScorePlay(score: 9_980_950, updatedAt: 0, pure: 997, shinyPure: 950, far: 2, lost: 1, clearType: .clear))
        XCTAssertEqual(detail.bestClear, ScorePlay(score: 9_970_950, updatedAt: 0, pure: 994, shinyPure: 950, far: 6, lost: 0, clearType: .fullRecall))
        let enriched = try await fetch(primary: ["score": 9_980_950, "cleared": true, "shinyPure": 950], supplement: high)
        XCTAssertEqual(enriched.plays[auxesia], detail)
        let conflict = try await fetch(primary: ["score": 9_980_950, "cleared": true, "pure": 996], supplement: high)
        XCTAssertEqual(conflict.plays[auxesia]?.highScore.pure, 996)
        XCTAssertNil(conflict.plays[auxesia]?.highScore.far)
        let failed = try await fetch(primary: ["score": 9_980_950, "cleared": false], supplement: high)
        XCTAssertEqual(failed.plays[auxesia]?.highScore.clearType, .trackLost)
        XCTAssertEqual(failed.plays[auxesia]?.bestClear?.clearType, .fullRecall)
        let inferred = try await fetch(primary: ["score": 9_980_950, "cleared": true], supplement: [
            "score": 9_980_950, "clearType": "unknown", "pure": 996, "shinyPure": 950, "far": 4, "lost": 0])
        XCTAssertEqual(inferred.plays[auxesia]?.highScore.clearType, .fullRecall)
        let stale = try await fetch(primary: primary, supplement: high, scoreRevision: 13)
        XCTAssertTrue(stale.plays.isEmpty)
        XCTAssertNotNil(stale.detailNotice)
        let oldCatalog = CloudCatalog(version: "old", charts: [auxesia: chart(auxesia, notes: 999)])
        let newer = try await fetch(primary: primary, supplement: high, deviceCatalog: oldCatalog)
        XCTAssertEqual(newer.best, read.best)
        XCTAssertEqual(newer.catalogVersion, "catalog")
        XCTAssertTrue(newer.plays.isEmpty)
        XCTAssertTrue(newer.detailNotice?.contains("曲库版本") == true)
    }

    func testClearRecordAuthorizationAndMalformedResponsesAreNotLegacyFallbacks() async throws {
        let api = makeAPI(), catalog = try makeCatalog(), session = try makeSession()
        let excessive: [String: Any] = ["score": 9_970_950, "clearType": "fullRecall", "far": 100_001]
        let conflicting: [String: Any] = ["score": 9_970_950, "clearType": "trackLost", "lost": 0]
        let cases: [(Int, Any)] = [(401, NSNull()), (403, NSNull()), (200, NSNull()), (200, excessive), (200, conflicting)]
        for (status, bestClear) in cases {
            CloudMockURLProtocol.server.install { request in
                switch request.url?.lastPathComponent {
                case "b50": return CloudReply(200, json: ["revision": 12, "catalogVersion": "newer", "b50": [
                    "entries": [], "calculated": 0, "unavailable": 0, "unmatched": 0, "estimated": true]])
                case "clear-records": return CloudReply(status, json: ["revision": 1, "clearRecords": ["schemaVersion": 1,
                    "charts": [self.auxesia: ["bestClear": bestClear]]]])
                default: return CloudReply(500)
                }
            }
            do { _ = try await api.fetchBest(session: session, catalog: catalog); XCTFail("Expected invalid resource or access denial") }
            catch let error as CloudHttpError { XCTAssertEqual(error.status, status) }
            catch let error as CloudError { XCTAssertEqual(status, 200); XCTAssertEqual(error, .invalidResponse) }
        }
    }

    func testStandardAndEncryptedHistoricalClearsKeepTheirUnknownScore() async throws {
        let only = "c-0000000000000001", deleted = "c-0000000000000002"
        let catalog = CloudCatalog(version: "catalog", charts: [auxesia: chart(auxesia, notes: 1_000), only: chart(only)])
        let primary: [String: Any] = ["score": 9_980_950, "cleared": false]
        let scores: [String: Any] = ["schemaVersion": 1, "records": [], "overrides": [auxesia: primary, deleted: NSNull()] as [String: Any]]
        let historical: [String: Any] = ["score": NSNull(), "scoreKnown": false, "clearType": "fullRecall"]
        let entry = ["bestClear": historical]
        let snapshot: [String: Any] = ["schemaVersion": 1, "charts": [auxesia: entry, only: entry, deleted: entry]]
        let scoreBlob = try encrypt(JSONSerialization.data(withJSONObject: scores))
        let websiteClearBlob: [String: Any] = ["v": 1, "alg": "AES-256-GCM", "iv": "AGoUr1KfIQDI2hXr", "ciphertext":
            "NKIYx0PpP5ySu3YG5UgjoumRsbW8bEm9gW8F4nW_N0S08zVT-mrgTpwFCFXuwkh9ytxG6_qhguLYMBV_uiWTm8Dw2hA9UKJfTaYPu6FtyCfyX89HN7K45Xe2pALSVIdHvlEmIB83pN0-AYQnLfrU6QdzMYHQLl-D00-rPnonPMba_gdKjQn9C1bDSU_6Fc92tJSn-iM_YBwVcVcGIRIEqPcBG6Fgo_heLavQAVj-7lzzq9gww3k5YUTKmtXoCyvyIy40yGDG8-M_6870pW5sCteyESnrJwq9mcHwYSaEahhUW2qBm3x9CP6MwfpcibMID85QAB_BDeiuAUfM4aBs_-cwVzCkOJkQpbihrWfHxUgICTysji43Ph0GyAGQjj65BxCikz_MkmWhuI4B6ilp6V-ORLljjM5lGnbsI0iWyDXQLi4-dIn1tg"]
        for mode in [CloudMode.standard, .e2ee] {
            CloudMockURLProtocol.server.install { request in
                switch request.url?.lastPathComponent {
                case "scores":
                    return mode == .standard ? CloudReply(200, json: ["revision": 12, "scores": scores])
                        : CloudReply(200, json: ["revision": 12, "mode": "e2ee", "encrypted": scoreBlob])
                case "clear-records":
                    return mode == .standard ? CloudReply(200, json: ["revision": 4, "clearRecords": snapshot])
                        : CloudReply(200, json: ["revision": 4, "mode": "e2ee", "encrypted": websiteClearBlob])
                case "b50":
                    let rating = Potential.playRating(constant: 10, score: 9_980_950, cleared: false)
                    return CloudReply(200, json: ["revision": 12, "catalogVersion": "catalog", "b50": ["calculated": 1,
                        "entries": [["chartId": self.auxesia, "score": 9_980_950, "rating": rating, "estimated": false]],
                        "unavailable": 0, "unmatched": 0, "estimated": true]])
                default: return CloudReply(500)
                }
            }
            let response = try await makeAPI().fetchBest(session: makeSession(mode: mode), catalog: catalog)
            XCTAssertEqual(response.clearRevision, 4)
            XCTAssertEqual(response.best.entries.map(\.chartId), [auxesia])
            XCTAssertEqual(response.plays[auxesia]?.highScore.clearType, .trackLost)
            XCTAssertNil(response.plays[auxesia]?.bestClear)
            XCTAssertEqual(response.historicalClears[auxesia]?.clearType, .fullRecall)
            XCTAssertEqual(response.historicalClears[only]?.scoreKnown, false)
            XCTAssertNil(response.historicalClears[only]?.score)
            XCTAssertNil(response.plays[only])
            XCTAssertNil(response.historicalClears[deleted])
        }
    }

    func testScoreUnknownWireShapeIsExclusiveToBestClear() async throws {
        let valid: [String: Any] = ["score": NSNull(), "scoreKnown": false, "clearType": "pureMemory"]
        let malformed: [[String: Any]] = [
            ["highScore": valid], ["bestClear": valid.filter { $0.key != "score" }],
            ["bestClear": valid.filter { $0.key != "scoreKnown" }], ["bestClear": valid.merging(["far": 0]) { _, new in new }],
            ["bestClear": valid.merging(["score": 0]) { _, new in new }], ["bestClear": valid.merging(["scoreKnown": true]) { _, new in new }]
        ]
        for entry in malformed {
            CloudMockURLProtocol.server.install { request in
                if request.url?.lastPathComponent == "b50" {
                    return CloudReply(200, json: ["revision": 2, "catalogVersion": "test-v1", "b50": [
                        "entries": [], "calculated": 0, "unavailable": 0, "unmatched": 0, "estimated": true]])
                }
                return CloudReply(200, json: ["revision": 1, "clearRecords": ["schemaVersion": 1, "charts": [self.auxesia: entry]]])
            }
            do { _ = try await makeAPI().fetchBest(session: makeSession(), catalog: makeCatalog()); XCTFail("Expected invalid clear record") }
            catch let error as CloudError { XCTAssertEqual(error, .invalidResponse) }
            XCTAssertEqual(CloudMockURLProtocol.server.requests.compactMap { $0.url?.lastPathComponent }, ["b50", "clear-records"])
        }
    }

    func testEncryptedClearRecordsUseWebsiteVectorIndependentRevisionAndV1Deletion() async throws {
        let vectorProfile = "0123456789abcdef0123456789abcdef"
        let vectorKey = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"
        let cipher = "PCCleK2Ar3rbJOX42IYWT7nnqxaTEz4OTBTHv2ZLY59lIMuan_ImrkKQTtTusUkMzGMbrzK_xLJs9EVrfcHPldJPpRWhtARbJW2SXta6PsQa6aUHFxEHEY2YvPZak9Xoqop7yoYxvWj7PgSLcUINXckPC8WalVDoKN1t9LfWQizdM3LkjuXncWSOO9Uf4H2_GtaBUEZl0CbpPppVwKnLnfD47HDLxfVHkFPkz--spNjxq6tQ39ID2Ufl4qEEqduhdi_rlmH_-utHI6GDmHvgvdVS2gVVadSIIeToomNyts9zD_bJh1IhH2RrmmTaYghzkqPECOBNpY0Z12JrwTwBYCVNjcSa_A"
        let payload: [String: Any] = ["v": 1, "alg": "AES-256-GCM", "iv": "AAECAwQFBgcICQoL", "ciphertext": cipher]
        let api = makeAPI()
        let catalog = CloudCatalog(version: "catalog", charts: [auxesia: chart(auxesia, notes: 1_000)])
        func read(primary: [String: Any], recordRows: [[String: Any]] = [], clearRevision: Int = 1, encrypted: Any,
                  profile: String = "0123456789abcdef0123456789abcdef") async throws -> CloudResponse {
            let v1 = try encrypt(JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "records": recordRows, "overrides": primary]),
                                 keyBytes: Data(0..<32))
            let session = try CloudSession(api: CloudOrigin.production, profileId: profile, token: token, mode: .e2ee, key: vectorKey)
            CloudMockURLProtocol.server.install { request in
                XCTAssertEqual(request.httpMethod, "GET")
                switch request.url?.lastPathComponent {
                case "scores": return CloudReply(200, json: ["revision": 12, "mode": "e2ee", "encrypted": v1])
                case "clear-records": return CloudReply(200, json: ["revision": clearRevision, "mode": "e2ee", "encrypted": encrypted])
                default: return CloudReply(500)
                }
            }
            return try await api.fetchBest(session: session, catalog: catalog)
        }
        let primaries: [[String: Any]] = [[:], [auxesia: ["score": 9_920_000, "cleared": true]]]
        for primary in primaries {
            let read = try await read(primary: primary, encrypted: payload)
            XCTAssertEqual(read.clearRevision, 1)
            XCTAssertEqual(read.best.entries.first?.score, 9_970_950)
            XCTAssertEqual(read.plays[auxesia]?.highScore.lost, 0)
            XCTAssertEqual(read.plays[auxesia]?.bestClear?.far, 6)
        }
        let deleted = try await read(primary: [auxesia: NSNull()], encrypted: payload)
        XCTAssertTrue(deleted.best.entries.isEmpty)
        let rows = [high, recall].map { $0.filter { $0.key != "clearType" }.merging(["chartId": auxesia]) { first, _ in first } }
        for records in [rows, Array(rows.reversed())] {
            let initial = try await read(primary: [:], recordRows: records, clearRevision: 0, encrypted: NSNull())
            XCTAssertEqual(initial.clearRevision, 0)
            XCTAssertEqual(initial.plays[auxesia]?.highScore.score, 9_980_950)
            XCTAssertEqual(initial.plays[auxesia]?.bestClear?.clearType, .fullRecall)
        }
        for (profile, revision, blob) in [(profileID, 1, payload as Any), (vectorProfile, 2, payload as Any), (vectorProfile, 1, NSNull() as Any)] {
            do { _ = try await read(primary: [:], clearRevision: revision, encrypted: blob, profile: profile); XCTFail("Expected invalid clear resource") }
            catch let error as CloudError { XCTAssertEqual(error, blob is NSNull ? .invalidEncryptedPayload : .decryptionFailed) }
        }
    }

    private func scoreChart(_ score: Int, type: ClearType = .clear, best: Int? = nil) -> CloudScoreChart {
        let high = ScorePlay(score: score, updatedAt: 123, clearType: type)
        return CloudScoreChart(highScore: high, bestClear: best.map {
            .play(ScorePlay(score: $0, updatedAt: 456, clearType: .fullRecall))
        })
    }

    func testScoreMergeUnionsExclusiveChartsAndAdvancesBothWinners() throws {
        let base = CloudScoreBaseline(revision: 10, clearRevision: 3, charts: ["both": scoreChart(9_600_000)])
        let local = ["left": scoreChart(8_800_000), "both": scoreChart(9_800_000, best: 9_700_000)]
        let remote = ["right": scoreChart(9_300_000), "both": scoreChart(9_900_000)]
        let plan = CloudScoreMerge.merge(local: local, remote: remote, baseline: base)
        XCTAssertTrue(plan.conflicts.isEmpty)
        XCTAssertEqual(plan.charts["left"], local["left"])
        XCTAssertEqual(plan.charts["right"], remote["right"])
        XCTAssertEqual(plan.charts["both"], scoreChart(9_900_000, best: 9_700_000))
        XCTAssertEqual(plan.localChanges, 2)
        XCTAssertEqual(plan.remoteChanges, 2)
        let encoded = try JSONEncoder().encode(base)
        XCTAssertEqual(try JSONDecoder().decode(CloudScoreBaseline.self, from: encoded), base)
    }

    func testScoreMergeOneSidedCorrectionAndDeletionAndIndependentChoices() {
        let old = scoreChart(9_700_000)
        let base = CloudScoreBaseline(revision: 1, charts: ["a": old, "b": old, "c": old, "d": old])
        let local = ["a": scoreChart(9_500_000), "c": old, "d": old]
        let remote = ["a": scoreChart(9_800_000), "b": scoreChart(9_900_000), "c": scoreChart(9_400_000)]
        let plan = CloudScoreMerge.merge(local: local, remote: remote, baseline: base, choices: ["a": .local, "b": .remote])
        XCTAssertEqual(plan.conflicts.map(\.chartId), ["a", "b"])
        XCTAssertTrue(plan.conflicts.first?.fields.contains(.highScore) == true)
        XCTAssertTrue(plan.conflicts.last?.fields.contains(.deletion) == true)
        XCTAssertEqual(plan.charts["a"], local["a"])
        XCTAssertEqual(plan.charts["b"], remote["b"])
        XCTAssertEqual(plan.charts["c"], remote["c"])
        XCTAssertEqual(plan.charts["d"], CloudScoreChart())
        let inverse = CloudScoreMerge.merge(local: local, remote: remote, baseline: base, choices: ["a": .remote, "b": .local])
        XCTAssertEqual(inverse.charts["a"], remote["a"])
        XCTAssertEqual(inverse.charts["b"], CloudScoreChart())
    }

    func testBestClearOnlyCorrectionsExposeBothSidesAndPreserveHighScore() throws {
        let base = CloudScoreBaseline(revision: 4, clearRevision: 2, charts: ["a": scoreChart(9_980_000, best: 9_950_000)])
        let left = scoreChart(9_980_000, best: 9_900_000)
        let right = scoreChart(9_980_000, best: 9_925_000)
        for choice in [CloudScoreChoice.local, .remote] {
            let plan = CloudScoreMerge.merge(local: ["a": left], remote: ["a": right], baseline: base, choices: ["a": choice])
            let conflict = try XCTUnwrap(plan.conflicts.first)
            XCTAssertEqual(conflict.fields, [.bestClear])
            XCTAssertEqual(conflict.localClear, left.bestClear)
            XCTAssertEqual(conflict.remoteClear, right.bestClear)
            XCTAssertEqual(plan.charts["a"], choice == .local ? left : right)
        }
        let deletion = CloudScoreMerge.merge(local: [:], remote: ["a": right], baseline: base, choices: ["a": .local])
        XCTAssertEqual(deletion.conflicts.first?.fields, [.deletion, .highScore, .bestClear])
        XCTAssertEqual(deletion.charts["a"], CloudScoreChart())
    }

    func testUnresolvedChartBlocksLocalWriteAndResolvedMergePreservesDeviceMetadata() throws {
        let high = ScorePlay(score: 9_980_000, updatedAt: 17, clearType: .clear)
        let best = ScorePlay(score: 9_900_000, updatedAt: 12, clearType: .fullRecall)
        let first = ScoreRecord(chartID: 1, highScore: high, bestClear: best)
        let second = ScoreRecord(chartID: 2, highScore: high, bestClear: best)
        let historical = HistoricalClear(clearType: .pureMemory)
        let backup = ScoreBackup(scores: [first, second], plans: [], historicalClears: [2: historical])
        let mapping = [1: "a", 2: "b"]
        let local = CloudScoreMerge.localCharts(backup: backup, mapping: mapping)
        var remote = local
        remote["a"] = scoreChart(9_980_000, best: 9_925_000)
        var prior = local
        prior["a"] = scoreChart(9_980_000, best: 9_950_000)
        let base = CloudScoreBaseline(revision: 1, charts: prior)
        let pending = CloudScoreMerge.merge(local: local, remote: remote, baseline: base)
        XCTAssertEqual(pending.unresolved, ["a"])
        XCTAssertThrowsError(try pending.applying(to: backup, mapping: mapping, timestamp: 50))
        let plan = CloudScoreMerge.merge(local: local, remote: remote, baseline: base, choices: ["a": .remote])
        let result = try plan.applying(to: backup, mapping: mapping, timestamp: 50)
        XCTAssertEqual(result.scores.first?.highScore, high)
        XCTAssertEqual(result.scores.first?.bestClear.updatedAt, 50)
        XCTAssertEqual(result.scores.last, second)
        XCTAssertEqual(result.historicalClears, backup.historicalClears)
    }

    func testHistoricalClearConflictRoundTripsThroughLocalBackupWithoutInventingScores() throws {
        let old = HistoricalClear(clearType: .pureMemory)
        let left = HistoricalClear(clearType: .fullRecall)
        let right = HistoricalClear(clearType: .clear)
        let backup = ScoreBackup(scores: [ScoreRecord(chartID: 2, score: 8_000_000, updatedAt: 42)],
                                 plans: [], historicalClears: [1: left])
        let local = CloudScoreMerge.localCharts(backup: backup, mapping: [1: "a"])
        let base = CloudScoreBaseline(revision: 7, charts: ["a": CloudScoreChart(bestClear: .historical(old))])
        let plan = CloudScoreMerge.merge(local: local, remote: ["a": CloudScoreChart(bestClear: .historical(right))],
                                         baseline: base, choices: ["a": .remote])
        let conflict = try XCTUnwrap(plan.conflicts.first)
        XCTAssertEqual(conflict.fields, [.bestClear])
        XCTAssertEqual(conflict.localClear, .historical(left))
        XCTAssertEqual(conflict.remoteClear, .historical(right))
        let applied = try plan.applying(to: backup, mapping: [1: "a"], timestamp: 50)
        XCTAssertEqual(applied.historicalClears, [1: right])
        XCTAssertEqual(applied.scores, backup.scores)
    }

    func testMissingScoreBaselineAndChangedMappingNeverInferLocalDeletion() {
        let local = ["a": scoreChart(9_900_000), "b": scoreChart(9_000_000)]
        let remote = ["a": scoreChart(9_950_000), "c": scoreChart(8_000_000)]
        let initial = CloudScoreMerge.merge(local: local, remote: remote, choices: ["a": .local])
        XCTAssertEqual(initial.conflicts.map(\.chartId), ["a"])
        XCTAssertEqual(initial.charts, ["a": local["a"]!, "b": local["b"]!, "c": remote["c"]!])
        let previous = CloudScoreBaseline(revision: 1, charts: remote, mapping: [3: "c"])
        let changed = CloudScoreMerge.merge(local: [:], remote: remote, baseline: previous, mapping: [4: "c"])
        XCTAssertEqual(changed.charts, ["c": remote["c"]!])
        let tombstone = CloudScoreMerge.merge(local: local, remote: ["a": CloudScoreChart()])
        XCTAssertTrue(tombstone.conflicts.first?.fields.contains(.deletion) == true)
    }

    func testSameScoreCompatibleJudgmentsCombineAndConflictingDetailsNeedReview() {
        let left = CloudScoreChart(highScore: ScorePlay(score: 9_800_000, updatedAt: 5, pure: 980, clearType: .clear))
        let right = CloudScoreChart(highScore: ScorePlay(score: 9_800_000, updatedAt: 1, lost: 20, clearType: .unknown))
        let plan = CloudScoreMerge.merge(local: ["a": left], remote: ["a": right])
        XCTAssertTrue(plan.conflicts.isEmpty)
        XCTAssertEqual(plan.charts["a"]?.highScore, ScorePlay(score: 9_800_000, updatedAt: 0, pure: 980, lost: 20, clearType: .clear))
        let other = CloudScoreChart(highScore: ScorePlay(score: 9_800_000, updatedAt: 5, pure: 979, clearType: .clear))
        XCTAssertEqual(CloudScoreMerge.merge(local: ["a": left], remote: ["a": other]).conflicts.map(\.chartId), ["a"])
    }

    private func makeScoreClient() -> CloudScoreClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CloudMockURLProtocol.self]
        return CloudScoreClient(configuration: config)
    }

    func testScorePublishPreservesImportedRowsAndUsesIndependentRevisions() async throws {
        let client = makeScoreClient()
        let id = "c-0123456789abcdef"
        let session = try CloudSession(api: CloudOrigin.production, profileId: profileID, token: token, mode: .standard, key: nil, role: "sync")
        let catalog = CloudCatalog(version: "1", charts: [id: chart(id, notes: 1000)])
        let row: [String: Any] = ["id": "r-1", "song": "Song", "pack": "Pack", "difficulty": "Future", "chartId": id, "score": 9_980_000]
        let scores: [String: Any] = ["schemaVersion": 1, "records": [row], "overrides": ["unmapped": NSNull()]]
        let high: [String: Any] = ["score": 9_980_000, "clearType": "clear"]
        let best: [String: Any] = ["score": 9_925_000, "clearType": "fullRecall"]
        let clear: [String: Any] = ["schemaVersion": 1, "charts": [id: ["highScore": high, "bestClear": best]]]
        func fetch(_ revision: Int) async throws -> CloudScoreRemote {
            CloudMockURLProtocol.server.install { request in
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + self.token)
                return request.url?.lastPathComponent == "scores"
                    ? CloudReply(200, json: ["revision": 6, "scores": scores])
                    : CloudReply(200, json: ["revision": revision, "clearRecords": clear])
            }
            return try await client.fetch(session: session, catalog: catalog, mapping: [1: id], previous: nil)
        }
        let remote = try await fetch(2)
        let changed = try await fetch(3)
        XCTAssertFalse(remote.sameRevisions(as: changed))
        let base = CloudScoreBaseline(revision: 6, clearRevision: 1, charts: [id: scoreChart(9_980_000, best: 9_950_000)])
        let plan = CloudScoreMerge.merge(local: [id: scoreChart(9_980_000, best: 9_900_000)], remote: remote.baseline.charts,
                                         baseline: base, choices: [id: .local])
        CloudMockURLProtocol.server.install { request in
            XCTAssertEqual(request.httpMethod, "PUT")
            XCTAssertEqual(request.url?.lastPathComponent, "clear-records")
            let data = try? JSONSerialization.jsonObject(with: self.body(of: request)) as? [String: Any]
            XCTAssertEqual(data?["revision"] as? Int, 2)
            let resource = data?["clearRecords"] as? [String: Any]
            let charts = resource?["charts"] as? [String: [String: [String: Any]]]
            XCTAssertEqual(charts?[id]?["bestClear"]?["score"] as? Int, 9_900_000)
            return CloudReply(200, json: ["revision": 3])
        }
        let saved = try await client.publish(plan, against: remote, session: session, catalog: catalog)
        XCTAssertEqual(saved.revision, 6)
        XCTAssertEqual(saved.clearRevision, 3)
        XCTAssertEqual(CloudMockURLProtocol.server.requests.count, 1)
        let deletion = CloudScoreMerge.merge(local: [:], remote: remote.baseline.charts, baseline: remote.baseline)
        CloudMockURLProtocol.server.install { request in
            let data = try? JSONSerialization.jsonObject(with: self.body(of: request)) as? [String: Any]
            if request.url?.lastPathComponent == "scores" {
                let resource = data?["scores"] as? [String: Any]
                XCTAssertEqual((resource?["records"] as? [[String: Any]])?.first?["id"] as? String, "r-1")
                let overrides = resource?["overrides"] as? [String: Any]
                XCTAssertTrue(overrides?[id] is NSNull)
                XCTAssertTrue(overrides?["unmapped"] is NSNull)
                return CloudReply(200, json: ["revision": 7])
            }
            let resource = data?["clearRecords"] as? [String: Any]
            XCTAssertTrue((resource?["charts"] as? [String: Any])?[id] is NSNull)
            return CloudReply(409)
        }
        do {
            _ = try await client.publish(deletion, against: remote, session: session, catalog: catalog)
            XCTFail("Expected partial write")
        } catch let CloudScoreSyncError.partial(cause) {
            guard case CloudScoreSyncError.stale = cause else { return XCTFail("Expected revision conflict") }
        }
    }

    func testLegacyScoreOnlySyncKeepsUnsyncedClearAndBestOnlyPullIsStable() async throws {
        let client = makeScoreClient()
        let id = "c-0123456789abcdef"
        let catalog = CloudCatalog(version: "1", charts: [id: chart(id, notes: 1000)])
        let session = try CloudSession(api: CloudOrigin.production, profileId: profileID, token: token, mode: .standard, key: nil, role: "sync")
        let primary: [String: Any] = ["score": 9_980_000, "cleared": true]
        let scores: [String: Any] = ["schemaVersion": 1, "records": [], "overrides": [id: primary]]
        CloudMockURLProtocol.server.install { request in
            XCTAssertEqual(request.httpMethod, "GET")
            return request.url?.lastPathComponent == "scores" ? CloudReply(200, json: ["revision": 1, "scores": scores]) : CloudReply(404)
        }
        let first = try await client.fetch(session: session, catalog: catalog, mapping: [1: id], previous: nil)
        let local = [id: scoreChart(9_980_000, best: 9_900_000)]
        let plan = CloudScoreMerge.merge(local: local, remote: first.baseline.charts)
        let saved = try await client.publish(plan, against: first, session: session, catalog: catalog)
        XCTAssertNil(saved.clearRevision)
        XCTAssertEqual(saved.charts, first.baseline.charts)
        let next = try await client.fetch(session: session, catalog: catalog, mapping: [1: id], previous: saved)
        XCTAssertEqual(CloudScoreMerge.merge(local: local, remote: next.baseline.charts, baseline: saved).charts, local)

        CloudMockURLProtocol.server.install { request in
            if request.url?.lastPathComponent == "scores" {
                return CloudReply(200, json: ["revision": 1, "scores": ["schemaVersion": 1, "records": [], "overrides": [:]]])
            }
            let best: [String: Any] = ["score": 9_900_000, "clearType": "fullRecall"]
            return CloudReply(200, json: ["revision": 1, "clearRecords": ["schemaVersion": 1, "charts": [id: ["bestClear": best]]]])
        }
        let initial = try await client.fetch(session: session, catalog: catalog, mapping: [1: id], previous: nil)
        let restored = try JSONDecoder().decode(CloudScoreBaseline.self, from: JSONEncoder().encode(initial.baseline))
        let repeated = try await client.fetch(session: session, catalog: catalog, mapping: [1: id], previous: restored)
        XCTAssertEqual(repeated.baseline.charts[id], scoreChart(9_900_000, type: .fullRecall))
    }

    func testEncryptedScoreAndClearUploadsBindSeparateNextRevisions() async throws {
        let client = makeScoreClient()
        let id = "c-0123456789abcdef"
        let catalog = CloudCatalog(version: "1", charts: [id: chart(id, notes: 1000)])
        let session = try CloudSession(api: CloudOrigin.production, profileId: profileID, token: token, mode: .e2ee, key: key, role: "editor")
        let encrypted = try encrypt(Data(#"{"schemaVersion":1,"records":[],"overrides":{}}"#.utf8))
        CloudMockURLProtocol.server.install { request in
            if request.url?.lastPathComponent == "scores" {
                return CloudReply(200, json: ["mode": "e2ee", "revision": 12, "encrypted": encrypted])
            }
            return CloudReply(200, json: ["mode": "e2ee", "revision": 0, "encrypted": NSNull()])
        }
        let remote = try await client.fetch(session: session, catalog: catalog, mapping: [1: id], previous: nil)
        let plan = CloudScoreMerge.merge(local: [id: scoreChart(9_980_000, type: .unknown, best: 9_900_000)], remote: remote.baseline.charts)
        CloudMockURLProtocol.server.install { request in
            let primary = request.url?.lastPathComponent == "scores"
            do {
                let root = try XCTUnwrap(PracticeJSON.read(self.body(of: request)).object)
                XCTAssertEqual(Set(root.keys), ["revision", "encrypted"])
                XCTAssertEqual(root["revision"], .number(primary ? 12 : 0))
                let blob = try XCTUnwrap(root["encrypted"])
                let payload = try JSONDecoder().decode(PracticeEncryptedPayload.self, from: blob.encoded())
                if primary {
                    let data = try CloudCrypto.decrypt(key: self.key, revision: 13, iv: payload.iv, ciphertext: payload.ciphertext)
                    let fields = try PracticeJSON.read(data).object?["overrides"]?.object?[id]?.object
                    XCTAssertEqual(fields?["cleared"], .null)
                    XCTAssertEqual(fields?["score"], .number(9_980_000))
                } else {
                    let nonce = try self.decodeURL(payload.iv)
                    let sealed = try self.decodeURL(payload.ciphertext)
                    let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonce), ciphertext: sealed.dropLast(16), tag: sealed.suffix(16))
                    let aad = Data("truecyt-arcaea-e2ee:v1:clear-records:p\(self.profileID):r1".utf8)
                    let data = try AES.GCM.open(box, using: SymmetricKey(data: Data(repeating: 0, count: 32)), authenticating: aad)
                    let fields = try PracticeJSON.read(data).object?["charts"]?.object?[id]?.object
                    XCTAssertEqual(fields?["bestClear"]?.object?["score"], .number(9_900_000))
                }
            } catch { XCTFail("Invalid encrypted score upload \(error)") }
            return CloudReply(200, json: ["revision": primary ? 13 : 1])
        }
        let saved = try await client.publish(plan, against: remote, session: session, catalog: catalog)
        XCTAssertEqual(saved.revision, 13)
        XCTAssertEqual(saved.clearRevision, 1)
        XCTAssertEqual(CloudMockURLProtocol.server.requests.count, 2)
    }

    private func decodeURL(_ value: String) throws -> Data {
        let string = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return try XCTUnwrap(Data(base64Encoded: string + String(repeating: "=", count: (4 - string.count % 4) % 4)))
    }

    func testPracticeUsesSharedGetPutAndExactRevisionWithoutTouchingBest() async throws {
        let api = makeAPI()
        let session = try CloudSession(api: CloudOrigin.production, profileId: profileID, token: token, mode: .standard, key: nil, role: "sync")
        CloudMockURLProtocol.server.install { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + self.token)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-store")
            XCTAssertEqual(request.url?.path, "/__site/arcaea/v1/profiles/" + self.profileID + "/practice")
            return CloudReply(200, json: ["revision": 0, "practice": ["schemaVersion": 1, "plans": [:]]])
        }
        let snapshot = try await api.fetchPractice(session: session)
        let plan = try PracticeSync.plan(snapshot: snapshot, songs: [], catalog: CloudCatalog(version: "v", charts: [:]), localPlans: [:])
        CloudMockURLProtocol.server.install { request in
            XCTAssertEqual(request.httpMethod, "PUT")
            let json = try? JSONSerialization.jsonObject(with: self.body(of: request)) as? [String: Any]
            XCTAssertEqual(json?["revision"] as? Int, 0)
            XCTAssertNotNil(json?["practice"])
            return CloudReply(200, json: ["revision": 1])
        }
        let saved = try await api.uploadPractice(session: session, plan: plan)
        XCTAssertEqual(saved, 1)
        CloudMockURLProtocol.server.install { _ in CloudReply(200, json: ["revision": 3]) }
        do { _ = try await api.uploadPractice(session: session, plan: plan); XCTFail("Expected exact CAS confirmation") }
        catch let error as PracticeSyncError { XCTAssertEqual(error, .invalidRevision) }
        CloudMockURLProtocol.server.install { _ in CloudReply(500) }
        do { _ = try await api.uploadPractice(session: makeSession(), plan: plan); XCTFail("Expected readonly") }
        catch let error as PracticeSyncError { XCTAssertEqual(error, .readonly) }
        XCTAssertTrue(CloudMockURLProtocol.server.requests.isEmpty)
    }

    func testPracticeTypedHTTPFailuresForReadsAndWrites() async throws {
        let api = makeAPI()
        let session = try CloudSession(api: CloudOrigin.production, profileId: profileID, token: token, mode: .standard, key: nil, role: "editor")
        let snapshot = try PracticeSnapshot(revision: 0, practice: .object(["schemaVersion": .number(1), "plans": .object([:])]))
        let plan = try PracticeSync.plan(snapshot: snapshot, songs: [], catalog: CloudCatalog(version: "v", charts: [:]), localPlans: [:])
        let cases: [(Int, PracticeSyncError)] = [(401, .authorizationRequired), (403, .readonly), (404, .unsupported(404)),
            (405, .unsupported(405)), (501, .unsupported(501)), (409, .revisionConflict)]
        for (status, expected) in cases {
            for writing in [false, true] {
                CloudMockURLProtocol.server.install { _ in CloudReply(status) }
                do {
                    if writing { _ = try await api.uploadPractice(session: session, plan: plan) }
                    else { _ = try await api.fetchPractice(session: session) }
                    XCTFail("Expected typed practice failure")
                } catch let error as PracticeSyncError { XCTAssertEqual(error, expected) }
                XCTAssertEqual(CloudMockURLProtocol.server.requests.count, 1)
            }
        }
        for writing in [false, true] {
            CloudMockURLProtocol.server.install { _ in CloudReply(503) }
            do {
                if writing { _ = try await api.uploadPractice(session: session, plan: plan) }
                else { _ = try await api.fetchPractice(session: session) }
                XCTFail("Expected server failure")
            } catch let error as CloudHttpError { XCTAssertEqual(error.status, 503) }
        }
    }

    func testPracticeE2eeTransportUsesProfileAndNextRevisionAAD() async throws {
        let api = makeAPI()
        CloudMockURLProtocol.server.install { _ in
            CloudReply(200, json: ["profileId": self.profileID, "token": self.token, "mode": "e2ee", "role": "sync"])
        }
        let session = try await api.pair(CloudPairing.parse(text: "ABCDEFGHJK", key: key))
        XCTAssertEqual(session.role, "sync")
        XCTAssertTrue(session.canWritePractice)
        CloudMockURLProtocol.server.install { _ in CloudReply(200, json: ["revision": 0, "mode": "e2ee", "encrypted": NSNull()]) }
        let snapshot = try await api.fetchPractice(session: session)
        let plan = try PracticeSync.plan(snapshot: snapshot, songs: [], catalog: CloudCatalog(version: "v", charts: [:]), localPlans: [:])
        CloudMockURLProtocol.server.install { request in
            XCTAssertEqual(request.httpMethod, "PUT")
            do {
                let root = try PracticeJSON.read(self.body(of: request)).object!
                XCTAssertNil(root["practice"])
                let payload = try JSONDecoder().decode(PracticeEncryptedPayload.self, from: root["encrypted"]!.encoded())
                let plaintext = try CloudCrypto.decryptPractice(key: self.key, profileId: self.profileID, revision: 1, payload: payload)
                XCTAssertEqual(try PracticeJSON.read(plaintext).object?["plans"], .object([:]))
                XCTAssertThrowsError(try CloudCrypto.decryptPractice(key: self.key, profileId: self.profileID, revision: 2, payload: payload))
            } catch { XCTFail("Invalid encrypted upload \(error)") }
            return CloudReply(200, json: ["revision": 1])
        }
        let revision = try await api.uploadPractice(session: session, plan: plan)
        XCTAssertEqual(revision, 1)
    }

    func testPracticeSharesRedirectAndResponseSizeProtection() async throws {
        let api = makeAPI()
        for reply in [CloudReply(302, headers: ["Location": "https://example.org/"]),
                      CloudReply(200, headers: ["Content-Length": String(12 * 1024 * 1024 + 1)])] {
            CloudMockURLProtocol.server.install { _ in reply }
            do { _ = try await api.fetchPractice(session: makeSession()); XCTFail("Expected transport rejection") }
            catch let error as CloudError { XCTAssertEqual(error, reply.status == 302 ? .redirectRejected : .responseTooLarge) }
            XCTAssertEqual(CloudMockURLProtocol.server.requests.count, 1)
        }
        let started = expectation(description: "Practice started")
        CloudMockURLProtocol.server.install { _ in started.fulfill(); return CloudReply(200, finishes: false) }
        let session = try makeSession()
        let task = Task { try await api.fetchPractice(session: session) }
        await fulfillment(of: [started], timeout: 3)
        task.cancel()
        do { _ = try await task.value; XCTFail("Expected cancellation") } catch is CancellationError {}
    }

    private func makeSession(mode: CloudMode = .standard) throws -> CloudSession {
        try CloudSession(api: CloudOrigin.production, profileId: profileID, token: token,
                         mode: mode, key: mode == .e2ee ? key : nil)
    }

    private func chart(_ id: String, constant: Double? = 10, notes: Int? = 100, sequence: Int? = nil) -> CloudChart {
        CloudChart(id: id, title: "Test", pack: "Pack", difficulty: "FTR", constant: constant, notes: notes, sequence: sequence)
    }

    private func makeCatalog() throws -> CloudCatalog {
        try CloudCatalog.read(data: Data(#"{"version":"test-v1","songs":[{"title":"Test Song","pack":"Pack","charts":[{"id":"chart-a","difficulty":"FTR","constant":10,"notes":100,"sequence":1},{"id":"chart-b","difficulty":"BYD","constant":10,"notes":null,"sequence":null}]}]}"#.utf8))
    }

    private func encrypt(_ plaintext: Data, keyBytes: Data = Data(repeating: 0, count: 32)) throws -> [String: Any] {
        let iv = Data(repeating: 1, count: 12)
        let sealed = try AES.GCM.seal(plaintext, using: SymmetricKey(data: keyBytes),
                                      nonce: AES.GCM.Nonce(data: iv),
                                      authenticating: Data("truecyt-arcaea-e2ee:v1:scores:r12".utf8))
        return ["v": 1, "alg": "AES-256-GCM", "iv": base64URL(iv), "ciphertext": base64URL(sealed.ciphertext + sealed.tag)]
    }

    private func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private func body(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        return data
    }
}

private struct CloudReply {
    let status: Int
    let data: Data
    let headers: [String: String]
    let finishes: Bool
    let redirects: Bool
    let sendsResponse: Bool

    init(_ status: Int, data: Data = Data(), headers: [String: String] = [:], sendsResponse: Bool = true,
         finishes: Bool = true, redirects: Bool = false) {
        self.status = status
        self.data = data
        self.headers = headers
        self.finishes = finishes
        self.redirects = redirects
        self.sendsResponse = sendsResponse
    }

    init(_ status: Int, json: [String: Any], headers: [String: String] = [:]) {
        self.init(status, data: try! JSONSerialization.data(withJSONObject: json), headers: headers)
    }
}

private final class CloudMockURLProtocol: URLProtocol {
    static let server = Server()

    final class Server: @unchecked Sendable {
        private let lock = NSLock()
        private var received: [URLRequest] = []
        private var handler: (URLRequest) -> CloudReply = { _ in CloudReply(500) }
        private var onStop: (() -> Void)?

        var requests: [URLRequest] {
            lock.lock()
            defer { lock.unlock() }
            return received
        }

        func install(_ handler: @escaping (URLRequest) -> CloudReply) {
            lock.lock()
            defer { lock.unlock() }
            received = []
            self.handler = handler
            onStop = nil
        }

        func observeStops(_ handler: @escaping () -> Void) {
            lock.lock()
            defer { lock.unlock() }
            onStop = handler
        }

        func didStop() {
            lock.lock()
            let handler = onStop
            onStop = nil
            lock.unlock()
            handler?()
        }

        func reply(to request: URLRequest) -> CloudReply {
            lock.lock()
            received.append(request)
            let handler = self.handler
            lock.unlock()
            return handler(request)
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let reply = Self.server.reply(to: request)
        guard reply.sendsResponse else { return }
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)!
        if reply.redirects {
            let redirected = URLRequest(url: URL(string: reply.headers["Location"]!)!)
            client?.urlProtocol(self, wasRedirectedTo: redirected, redirectResponse: response)
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let chunkSize = 64 * 1024
        for offset in stride(from: 0, to: reply.data.count, by: chunkSize) {
            client?.urlProtocol(self, didLoad: reply.data.subdata(in: offset..<min(offset + chunkSize, reply.data.count)))
        }
        if reply.finishes { client?.urlProtocolDidFinishLoading(self) }
    }

    override func stopLoading() { Self.server.didStop() }
}
