import ArcaeaCore
@testable import ArcaeaData
import Foundation
import XCTest

final class PracticeSyncAppTests: XCTestCase {
    private var root: URL!
    private var service: String!
    private let account = "practice-tests"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        service = "dev.chartarchive.practice-tests." + UUID().uuidString
    }

    override func tearDownWithError() throws {
        PracticeAppProtocol.server.install { _ in (500, Data()) }
        try KeychainStore().delete(service: service, account: account)
        try FileManager.default.removeItem(at: root)
    }

    @MainActor
    func testFirstStandardSyncPreviewsLocalUploadAndOnlyConfirmsAfterPut() async throws {
        let (app, cloud, chart, webID) = try await fixture()
        try app.setFavorite(chart: chart, favorite: true)
        PracticeAppProtocol.server.install { request in
            if request.httpMethod == "GET" { return (200, self.standard(plans: [:])) }
            XCTAssertEqual(request.url?.path, "/__site/arcaea/v1/profiles/" + self.profileID + "/practice")
            return (200, Data(#"{"revision":1}"#.utf8))
        }
        await cloud.fetchPractice(store: app)
        XCTAssertTrue(try XCTUnwrap(cloud.practicePreview).plan.requiresUpload)
        XCTAssertEqual(cloud.practicePreview?.plan.chartMapping[chart.id], webID)
        XCTAssertNil(try app.readPracticeSyncState(identity: identity).baseline)
        XCTAssertEqual(cloud.practicePendingCount, 1)
        XCTAssertTrue(cloud.canConfirmPractice)
        await cloud.confirmPractice(store: app)
        XCTAssertNil(cloud.practicePreview)
        XCTAssertEqual(cloud.practicePendingCount, 0)
        let reopened = try ScoreStore(databaseURL: databaseURL).readPracticeSyncState(identity: identity)
        XCTAssertEqual(reopened.baseline?.remote.revision, 1)
        XCTAssertEqual(reopened.localPlans[chart.id]?.favorite, true)
        XCTAssertEqual(app.plans, reopened.localPlans)
    }

    @MainActor
    func testReadonlyPullAppliesRemoteButCannotAcknowledgeUnsentLocalPlan() async throws {
        let (app, cloud, chart, webID) = try await fixture(role: "readonly")
        PracticeAppProtocol.server.install { _ in (200, self.standard(plans: [webID: ["favorite": true]])) }
        await cloud.fetchPractice(store: app)
        XCTAssertFalse(try XCTUnwrap(cloud.practicePreview).plan.requiresUpload)
        await cloud.confirmPractice(store: app)
        XCTAssertEqual(app.plans[chart.id]?.favorite, true)
        try app.setTarget(chart: chart, targetGrade: "EX")
        await cloud.fetchPractice(store: app)
        XCTAssertFalse(cloud.canConfirmPractice)
        await cloud.confirmPractice(store: app)
        XCTAssertEqual(try app.readPracticeSyncState(identity: identity).baseline?.remote.revision, 0)
        XCTAssertEqual(cloud.practicePendingCount, 1)
        XCTAssertNotNil(cloud.practiceErrorMessage)
    }

    @MainActor
    func testFailedPutKeepsBaselineAndPreviewForExplicitRetry() async throws {
        let (app, cloud, chart, _) = try await fixture()
        try app.setFavorite(chart: chart, favorite: true)
        PracticeAppProtocol.server.install { request in
            request.httpMethod == "GET" ? (200, self.standard(plans: [:])) : (500, Data())
        }
        await cloud.fetchPractice(store: app)
        await cloud.confirmPractice(store: app)
        XCTAssertNil(try app.readPracticeSyncState(identity: identity).baseline)
        XCTAssertNotNil(cloud.practicePreview)
        XCTAssertTrue(cloud.canConfirmPractice)
        XCTAssertEqual(cloud.practicePendingCount, 1)
        XCTAssertNotNil(cloud.practiceErrorMessage)
    }

    @MainActor
    func testFailedWritebackOfInheritedSnapshotPreservesConfirmedBaseline() async throws {
        let (app, cloud, chart, webID) = try await fixture()
        PracticeAppProtocol.server.install { _ in (200, self.standard(plans: [webID: ["favorite": true]])) }
        await cloud.fetchPractice(store: app)
        await cloud.confirmPractice(store: app)
        let confirmed = try app.readPracticeSyncState(identity: identity)
        PracticeAppProtocol.server.install { request in
            request.httpMethod == "GET" ? (200, self.standard(plans: [:])) : (500, Data())
        }
        await cloud.fetchPractice(store: app)
        XCTAssertTrue(try XCTUnwrap(cloud.practicePreview).plan.requiresUpload)
        await cloud.confirmPractice(store: app)
        XCTAssertEqual(PracticeAppProtocol.server.methods, ["GET", "PUT"])
        XCTAssertNotNil(cloud.practiceErrorMessage)
        let reopened = try ScoreStore(databaseURL: databaseURL).readPracticeSyncState(identity: identity)
        XCTAssertEqual(reopened.baseline, confirmed.baseline)
        XCTAssertEqual(reopened.localPlans, confirmed.localPlans)
        XCTAssertEqual(app.plans[chart.id]?.favorite, true)
    }

    @MainActor
    func testConflictChoiceUsesCapturedFieldsAndPreservesInFlightEdit() async throws {
        let (app, cloud, chart, webID) = try await fixture()
        try app.setTarget(chart: chart, targetGrade: "EX")
        PracticeAppProtocol.server.install { _ in
            (200, self.standard(plans: [webID: ["target": ["kind": "grade", "value": "AA"]]]))
        }
        await cloud.fetchPractice(store: app)
        let conflict = try XCTUnwrap(cloud.practicePreview?.conflicts.first)
        XCTAssertFalse(cloud.canConfirmPractice)
        try app.setFavorite(chart: chart, favorite: true)
        cloud.resolvePracticeConflict(id: conflict.id, choice: .remote)
        XCTAssertTrue(cloud.canConfirmPractice)
        await cloud.confirmPractice(store: app)
        XCTAssertEqual(app.plans[chart.id]?.favorite, true)
        XCTAssertEqual(app.plans[chart.id]?.targetGrade, "AA")
        XCTAssertEqual(cloud.practicePendingCount, 1)
        XCTAssertEqual(try app.readPracticeSyncState(identity: identity).baseline?.localPlans[chart.id]?.favorite, false)
    }

    @MainActor
    func test409RefetchesAndClearsChoicesWithoutRetryingPut() async throws {
        let (app, cloud, chart, webID) = try await fixture()
        try app.setTarget(chart: chart, targetGrade: "EX")
        PracticeAppProtocol.server.install { request in
            if request.httpMethod == "PUT" { return (409, Data()) }
            return (200, self.standard(plans: [webID: ["target": ["kind": "grade", "value": "AA"]]]))
        }
        await cloud.fetchPractice(store: app)
        let conflict = try XCTUnwrap(cloud.practicePreview?.conflicts.first)
        cloud.resolvePracticeConflict(id: conflict.id, choice: .local)
        await cloud.confirmPractice(store: app)
        XCTAssertEqual(cloud.practicePreview?.resolutions.count, 0)
        XCTAssertFalse(cloud.canConfirmPractice)
        XCTAssertNil(try app.readPracticeSyncState(identity: identity).baseline)
        XCTAssertEqual(PracticeAppProtocol.server.methods.filter { $0 == "PUT" }.count, 1)
        XCTAssertEqual(PracticeAppProtocol.server.methods.filter { $0 == "GET" }.count, 2)
    }

    @MainActor
    func test409FailedRefetchRetainsPreviewWithoutReportingSuccessOrAllowingConfirmation() async throws {
        let (app, cloud, chart, webID) = try await fixture()
        try app.setTarget(chart: chart, targetGrade: "EX")
        PracticeAppProtocol.server.install { request in
            if request.httpMethod == "PUT" { return (409, Data()) }
            if PracticeAppProtocol.server.methods.filter({ $0 == "GET" }).count > 1 { return (503, Data()) }
            return (200, self.standard(plans: [webID: ["target": ["kind": "grade", "value": "AA"]]]))
        }
        await cloud.fetchPractice(store: app)
        cloud.resolvePracticeConflict(id: try XCTUnwrap(cloud.practicePreview?.conflicts.first?.id), choice: .local)
        await cloud.confirmPractice(store: app)
        XCTAssertNotNil(cloud.practicePreview)
        XCTAssertEqual(cloud.practicePreview?.resolutions.count, 0)
        XCTAssertTrue(cloud.practiceNeedsFetch)
        XCTAssertFalse(cloud.canConfirmPractice)
        XCTAssertNil(cloud.practiceMessage)
        XCTAssertNotNil(cloud.practiceErrorMessage)
        XCTAssertNil(try app.readPracticeSyncState(identity: identity).baseline)
    }

    @MainActor
    func testBackupRestoreInvalidatesPreviewBeforeUpload() async throws {
        let (app, cloud, chart, _) = try await fixture()
        try app.setFavorite(chart: chart, favorite: true)
        PracticeAppProtocol.server.install { _ in (200, self.standard(plans: [:])) }
        await cloud.fetchPractice(store: app)
        let backup = try app.exportBackup()
        try app.restoreBackup(app.previewBackupRestore(data: backup))
        await cloud.confirmPractice(store: app)
        XCTAssertFalse(cloud.canConfirmPractice)
        XCTAssertNil(try app.readPracticeSyncState(identity: identity).baseline)
        XCTAssertEqual(PracticeAppProtocol.server.methods, ["GET"])
        XCTAssertEqual(app.plans[chart.id]?.favorite, true)
    }

    @MainActor
    func testE2EEInitialEmptyResourceUploadsAtNextPracticeRevision() async throws {
        let (app, cloud, chart, webID) = try await fixture(mode: .e2ee)
        try app.setFavorite(chart: chart, favorite: true)
        PracticeAppProtocol.server.install { request in
            if request.httpMethod == "GET" { return (200, Data(#"{"revision":0,"mode":"e2ee","encrypted":null}"#.utf8)) }
            do {
                let object = try XCTUnwrap(PracticeJSON.read(self.body(request)).object)
                let encrypted = try XCTUnwrap(object["encrypted"])
                let payload = try JSONDecoder().decode(PracticeEncryptedPayload.self, from: encrypted.encoded())
                let plaintext = try CloudCrypto.decryptPractice(key: self.key, profileId: self.profileID, revision: 1, payload: payload)
                XCTAssertEqual(try PracticeJSON.read(plaintext).object?["plans"]?.object?[webID]?.object?["favorite"], .bool(true))
                XCTAssertNil(object["practice"])
            } catch { XCTFail("Unexpected E2EE upload \(error)") }
            return (200, Data(#"{"revision":1}"#.utf8))
        }
        await cloud.fetchPractice(store: app)
        await cloud.confirmPractice(store: app)
        let state = try app.readPracticeSyncState(identity: PracticeSyncIdentity(profileID: profileID, mode: .e2ee))
        XCTAssertEqual(state.baseline?.remote.revision, 1)
        XCTAssertEqual(cloud.practicePendingCount, 0)
    }

    @MainActor
    func testE2EEPullUsesPairedKeyAndAppliesOnlyOnConfirmation() async throws {
        let (app, cloud, chart, webID) = try await fixture(mode: .e2ee)
        let practice = PracticeJSON.object(["schemaVersion": .number(1), "plans": .object([webID: .object(["favorite": .bool(true)])])])
        let payload = try CloudCrypto.encryptPractice(practice.encoded(), key: key, profileId: profileID, revision: 4)
        let envelope = PracticeJSON.object(["revision": .number(4), "mode": .string("e2ee"),
                                            "encrypted": try PracticeJSON.read(JSONEncoder().encode(payload))])
        let data = try envelope.encoded()
        PracticeAppProtocol.server.install { _ in (200, data) }
        await cloud.fetchPractice(store: app)
        XCTAssertNil(app.plans[chart.id])
        XCTAssertFalse(try XCTUnwrap(cloud.practicePreview).plan.requiresUpload)
        await cloud.confirmPractice(store: app)
        XCTAssertEqual(app.plans[chart.id]?.favorite, true)
        XCTAssertEqual(PracticeAppProtocol.server.methods, ["GET"])
        XCTAssertEqual(try app.readPracticeSyncState(identity: PracticeSyncIdentity(profileID: profileID, mode: .e2ee)).baseline?.remote.revision, 4)
    }

    @MainActor
    func testAuthAndRouteFailuresPreserveLocalAndRequirePairingOrRetry() async throws {
        let (app, cloud, chart, _) = try await fixture()
        try app.setFavorite(chart: chart, favorite: true)
        for status in [404, 405, 501, 403, 401] {
            PracticeAppProtocol.server.install { _ in (status, Data()) }
            await cloud.fetchPractice(store: app)
            XCTAssertNotNil(cloud.practiceErrorMessage)
            XCTAssertNil(try app.readPracticeSyncState(identity: identity).baseline)
            XCTAssertEqual(app.plans[chart.id]?.favorite, true)
        }
        XCTAssertTrue(cloud.requiresPairing)
    }

    @MainActor
    func testCancelAndUnbindInvalidatePreviewWithoutRemovingPlans() async throws {
        let (app, cloud, chart, _) = try await fixture()
        try app.setFavorite(chart: chart, favorite: true)
        PracticeAppProtocol.server.install { _ in (200, self.standard(plans: [:])) }
        await cloud.fetchPractice(store: app)
        cloud.cancelPractice()
        await cloud.confirmPractice(store: app)
        XCTAssertNil(try app.readPracticeSyncState(identity: identity).baseline)
        await cloud.fetchPractice(store: app)
        XCTAssertTrue(cloud.unbind())
        XCTAssertNil(cloud.practicePreview)
        await cloud.confirmPractice(store: app)
        XCTAssertEqual(app.plans[chart.id]?.favorite, true)
        XCTAssertNil(try app.readPracticeSyncState(identity: identity).baseline)
    }

    @MainActor
    func testEditWhilePutIsInFlightRemainsPendingAfterAcknowledgment() async throws {
        let (app, cloud, chart, _) = try await fixture()
        try app.setFavorite(chart: chart, favorite: true)
        let (started, gate) = holdPut(fetch: standard(plans: [:]))
        defer { gate.signal() }
        await cloud.fetchPractice(store: app)
        let saving = Task { await cloud.confirmPractice(store: app) }
        await fulfillment(of: [started], timeout: 3)
        try app.setTarget(chart: chart, targetGrade: "EX")
        gate.signal()
        await saving.value
        XCTAssertEqual(app.plans[chart.id]?.targetGrade, "EX")
        XCTAssertEqual(cloud.practicePendingCount, 1)
        let read = try app.readPracticeSyncState(identity: identity)
        XCTAssertEqual(read.baseline?.remote.revision, 1)
        XCTAssertNil(read.baseline?.localPlans[chart.id]?.targetGrade)
    }

    @MainActor
    func testBackupRestoreDuringPutRejectsOldAcknowledgment() async throws {
        let (app, cloud, chart, _) = try await fixture()
        try app.setFavorite(chart: chart, favorite: true)
        let (started, gate) = holdPut(fetch: standard(plans: [:]))
        defer { gate.signal() }
        await cloud.fetchPractice(store: app)
        let saving = Task { await cloud.confirmPractice(store: app) }
        await fulfillment(of: [started], timeout: 3)
        let backup = try app.exportBackup()
        try app.restoreBackup(app.previewBackupRestore(data: backup))
        gate.signal()
        await saving.value
        XCTAssertNil(try app.readPracticeSyncState(identity: identity).baseline)
        XCTAssertTrue(cloud.practiceNeedsFetch)
        XCTAssertFalse(cloud.canConfirmPractice)
        XCTAssertEqual(app.plans[chart.id]?.favorite, true)
    }

    @MainActor
    func testKeyReplacementDuringPutDiscardsOldSessionAcknowledgment() async throws {
        let (app, cloud, chart, _) = try await fixture(mode: .e2ee)
        try app.setFavorite(chart: chart, favorite: true)
        let (started, gate) = holdPut(fetch: Data(#"{"revision":0,"mode":"e2ee","encrypted":null}"#.utf8))
        defer { gate.signal() }
        await cloud.fetchPractice(store: app)
        let saving = Task { await cloud.confirmPractice(store: app) }
        await fulfillment(of: [started], timeout: 3)
        let previous = cloud.sessionID
        let replacementKey = Data(repeating: 1, count: 32).base64EncodedString().replacingOccurrences(of: "=", with: "")
        XCTAssertTrue(cloud.updateKey(replacementKey))
        gate.signal()
        await saving.value
        XCTAssertNotEqual(cloud.sessionID, previous)
        XCTAssertNil(cloud.practicePreview)
        XCTAssertNil(try app.readPracticeSyncState(identity: PracticeSyncIdentity(profileID: profileID, mode: .e2ee)).baseline)
        XCTAssertEqual(app.plans[chart.id]?.favorite, true)
    }

    @MainActor
    func testCancelledFetchCannotPublishLatePreview() async throws {
        let (app, cloud, _, _) = try await fixture()
        let started = expectation(description: "Practice GET started")
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        PracticeAppProtocol.server.install { _ in
            started.fulfill()
            _ = gate.wait(timeout: .now() + 5)
            return (200, self.standard(plans: [:]))
        }
        let fetching = Task { await cloud.fetchPractice(store: app) }
        await fulfillment(of: [started], timeout: 3)
        cloud.cancelPractice()
        gate.signal()
        await fetching.value
        XCTAssertNil(cloud.practicePreview)
        XCTAssertNil(cloud.practiceMessage)
        XCTAssertFalse(cloud.isFetchingPractice)
        XCTAssertNil(try app.readPracticeSyncState(identity: identity).baseline)
    }

    @MainActor
    func testUnmappedLocalPlanRemainsPendingAfterMappedPullAndReopen() async throws {
        let (app, cloud, chart, webID) = try await fixture()
        let disk = try ScoreStore(databaseURL: databaseURL)
        try disk.setFavorite(chartID: 999_999_999, favorite: true, updatedAt: 1)
        try app.refreshLocalState()
        PracticeAppProtocol.server.install { _ in (200, self.standard(plans: [webID: ["favorite": true]])) }
        await cloud.fetchPractice(store: app)
        XCTAssertEqual(cloud.practicePreview?.plan.unmappedLocalCount, 1)
        await cloud.confirmPractice(store: app)
        XCTAssertEqual(app.plans[chart.id]?.favorite, true)
        XCTAssertEqual(app.plans[999_999_999]?.favorite, true)
        XCTAssertEqual(cloud.practicePendingCount, 1)
        let reopened = try ScoreStore(databaseURL: databaseURL).readPracticeSyncState(identity: identity)
        XCTAssertEqual(PracticeSyncPreview.pendingCount(read: reopened), 1)
    }

    private var profileID: String { String(repeating: "a", count: 32) }
    private var key: String { String(repeating: "A", count: 43) }
    private var identity: PracticeSyncIdentity { PracticeSyncIdentity(profileID: profileID, mode: .standard) }
    private var databaseURL: URL { root.appendingPathComponent("scores.db") }

    @MainActor
    private func fixture(role: String = "sync", mode: CloudMode = .standard) async throws -> (AppStore, CloudStore, Chart, String) {
        let session = try CloudSession(api: CloudOrigin.production, profileId: profileID, token: String(repeating: "b", count: 43),
                                       mode: mode, key: mode == .e2ee ? key : nil, role: role)
        try KeychainStore().save(data: JSONEncoder().encode(session), service: service, account: account)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PracticeAppProtocol.self]
        PracticeAppProtocol.server.install { _ in (503, Data()) }
        let cloud = CloudStore(api: CloudApi(sessionConfiguration: configuration), service: service, account: account)
        let app = AppStore(
            catalogRepository: CatalogRepository(baselineDatabaseURL: root.appendingPathComponent("baseline.db"), syncRoot: root.appendingPathComponent("catalog")),
            scoresDatabaseURL: databaseURL,
            coverCache: CoverImageCache(cacheDirectory: root.appendingPathComponent("covers"), session: URLSession(configuration: configuration)),
            catalogSync: CatalogSync(syncRoot: root.appendingPathComponent("catalog"), sessionConfiguration: configuration)
        )
        await app.load()
        await app.catalogCheckTask?.value
        let catalog = try CloudCatalog.read(data: XCTUnwrap(app.snapshot.webCatalogData))
        let mapping = PracticeSync.chartMapping(songs: app.snapshot.songs, catalog: catalog)
        let chart = try XCTUnwrap(app.snapshot.songs.flatMap(\.charts).first { mapping[$0.id] != nil && $0.notes > 0 })
        cloud.restore()
        return (app, cloud, chart, try XCTUnwrap(mapping[chart.id]))
    }

    private func standard(plans: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: ["revision": 0, "practice": ["schemaVersion": 1, "plans": plans]])
    }

    private func holdPut(fetch: Data) -> (XCTestExpectation, DispatchSemaphore) {
        let started = expectation(description: "Practice PUT started")
        let gate = DispatchSemaphore(value: 0)
        PracticeAppProtocol.server.install { request in
            if request.httpMethod == "GET" { return (200, fetch) }
            started.fulfill()
            _ = gate.wait(timeout: .now() + 5)
            return (200, Data(#"{"revision":1}"#.utf8))
        }
        return (started, gate)
    }

    private func body(_ request: URLRequest) -> Data {
        if let data = request.httpBody { return data }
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

private final class PracticeAppProtocol: URLProtocol {
    static let server = Server()

    final class Server: @unchecked Sendable {
        private let lock = NSLock()
        private var handler: (URLRequest) -> (Int, Data) = { _ in (500, Data()) }
        private var requests: [URLRequest] = []

        var methods: [String] {
            lock.lock()
            defer { lock.unlock() }
            return requests.compactMap(\.httpMethod)
        }

        func install(_ handler: @escaping (URLRequest) -> (Int, Data)) {
            lock.lock()
            defer { lock.unlock() }
            self.handler = handler
            requests = []
        }

        func reply(_ request: URLRequest) -> (Int, Data) {
            lock.lock()
            requests.append(request)
            let handler = self.handler
            lock.unlock()
            return handler(request)
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let (status, data) = Self.server.reply(request)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
