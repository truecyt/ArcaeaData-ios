import Foundation
import XCTest
@testable import ArcaeaCore

final class PracticeStorageTests: XCTestCase {
    func testOlderFetchAndOlderUploadAcknowledgmentCannotReplaceConfirmedResourceAfterReopen() throws {
        let url = try temporaryURL()
        let store = try ScoreStore(databaseURL: url)
        let initial = try store.readPracticeSyncState(identity: identity)
        let resource = try PracticeSnapshot(revision: 5, practice: PracticeJSON.read(Data(#"{"schemaVersion":1,"extension":"confirmed","plans":{"web":{"favorite":true,"target":{"kind":"score","value":9900000}}}}"#.utf8)))
        let initialPlan = try PracticeSync.plan(snapshot: resource, songs: songs, catalog: catalog, localPlans: initial.localPlans)
        _ = try store.acknowledgePracticeSync(context: initial.context, plan: initialPlan, acceptedRevision: 5)
        let confirmed = try store.readPracticeSyncState(identity: identity)
        let oldResource = try PracticeSnapshot(revision: 4, practice: PracticeJSON.read(Data(#"{"schemaVersion":1,"plans":{"web":{"target":{"kind":"score","value":9800000}}}}"#.utf8)))
        XCTAssertThrowsError(try PracticeSync.plan(snapshot: oldResource, songs: songs, catalog: catalog, localPlans: confirmed.localPlans, baseline: confirmed.baseline))
        let oldEmpty = try PracticeSnapshot(revision: 4, practice: PracticeJSON.read(Data(#"{"schemaVersion":1,"plans":{}}"#.utf8)))
        let bypassedPlan = try PracticeSync.plan(snapshot: oldEmpty, songs: songs, catalog: catalog, localPlans: confirmed.localPlans)
        XCTAssertTrue(bypassedPlan.requiresUpload)
        XCTAssertThrowsError(try store.acknowledgePracticeSync(context: confirmed.context, plan: bypassedPlan, acceptedRevision: 5)) { error in
            XCTAssertEqual(error as? PracticeSyncError, .invalidRevision)
        }
        let reopened = try ScoreStore(databaseURL: url).readPracticeSyncState(identity: identity)
        XCTAssertEqual(reopened.baseline, confirmed.baseline)
        XCTAssertEqual(reopened.localPlans, confirmed.localPlans)
        XCTAssertEqual(reopened.context, confirmed.context)
    }

    func testEqualAndHigherConfirmedResourceRevisionsStillAcknowledge() throws {
        let store = try ScoreStore(databaseURL: temporaryURL())
        for revision in [Int64(5), Int64(5), Int64(6)] {
            let read = try store.readPracticeSyncState(identity: identity)
            let resource = try PracticeSnapshot(revision: revision, practice: PracticeJSON.read(Data(#"{"schemaVersion":1,"plans":{"web":{"favorite":true}}}"#.utf8)))
            let plan = try PracticeSync.plan(snapshot: resource, songs: songs, catalog: catalog, localPlans: read.localPlans, baseline: read.baseline)
            XCTAssertFalse(plan.requiresUpload)
            let accepted = try store.acknowledgePracticeSync(context: read.context, plan: plan, acceptedRevision: revision)
            XCTAssertEqual(accepted.baseline.remote.revision, revision)
            XCTAssertEqual(accepted.plans[1]?.favorite, true)
        }
    }

    func testAcknowledgmentProtectsIndependentInFlightFieldsAndPersistsAcceptedBaseline() throws {
        let url = try temporaryURL()
        let first = try ScoreStore(databaseURL: url)
        let second = try ScoreStore(databaseURL: url)
        let read = try first.readPracticeSyncState(identity: identity)
        let plan = try merge(read, json: #"{"schemaVersion":1,"future":true,"plans":{"web":{"favorite":true,"target":{"kind":"score","value":19000000}},"unknown":{"future":true}}}"#)
        try second.setTarget(chart: chart, grade: "EX", updatedAt: 8)
        let result = try first.acknowledgePracticeSync(context: read.context, plan: plan, acceptedRevision: 1, updatedAt: 9)
        XCTAssertEqual(result.plans[1], ChartPlan(favorite: true, targetGrade: "EX", updatedAt: 9))
        XCTAssertEqual(result.pendingLocalCount, 1)
        let reopened = try ScoreStore(databaseURL: url).readPracticeSyncState(identity: identity)
        XCTAssertEqual(reopened.baseline?.localPlans[1]?.targetScore, 19_000_000)
        XCTAssertEqual(reopened.baseline?.remote.practice.object?["future"], .bool(true))
        XCTAssertNotNil(reopened.baseline?.remote.practice.object?["plans"]?.object?["unknown"])
        XCTAssertThrowsError(try first.acknowledgePracticeSync(context: read.context, plan: plan, acceptedRevision: 1))
    }

    func testUploadAcknowledgmentRequiresExactNextRevisionAndMatchingStart() throws {
        let store = try ScoreStore(databaseURL: temporaryURL())
        try store.setFavorite(chartID: 1, favorite: true, updatedAt: 1)
        let read = try store.readPracticeSyncState(identity: identity)
        let plan = try merge(read, json: #"{"schemaVersion":1,"plans":{}}"#)
        XCTAssertTrue(plan.requiresUpload)
        XCTAssertThrowsError(try store.acknowledgePracticeSync(context: read.context, plan: plan, acceptedRevision: 1))
        XCTAssertNil(try store.readPracticeSyncState(identity: identity).baseline)
        _ = try store.acknowledgePracticeSync(context: read.context, plan: plan, acceptedRevision: 2)
        XCTAssertEqual(try store.readPracticeSyncState(identity: identity).baseline?.remote.revision, 2)
    }

    func testBackupRestoreAndPlanUndoInvalidateEvenEqualAcknowledgmentsWithoutReplacingBaseline() throws {
        let store = try ScoreStore(databaseURL: temporaryURL())
        let initial = try store.readPracticeSyncState(identity: identity)
        let initialPlan = try merge(initial, json: #"{"schemaVersion":1,"plans":{"web":{"favorite":true}}}"#)
        _ = try store.acknowledgePracticeSync(context: initial.context, plan: initialPlan, acceptedRevision: 1)
        let read = try store.readPracticeSyncState(identity: identity)
        let plan = try merge(read, json: #"{"schemaVersion":1,"plans":{"web":{"favorite":false}}}"#)
        let backup = try store.encodeBackup()
        XCTAssertFalse(String(decoding: backup, as: UTF8.self).contains("baseline"))
        try store.restoreBackup(store.previewBackupRestore(data: backup))
        XCTAssertThrowsError(try store.acknowledgePracticeSync(context: read.context, plan: plan, acceptedRevision: 1))
        XCTAssertEqual(try store.readPracticeSyncState(identity: identity).baseline, read.baseline)
        try store.setFavorite(chartID: 2, favorite: true, updatedAt: 2)
        try store.restoreBackup(store.previewBackupRestore(data: backup))
        let afterBackup = try store.readPracticeSyncState(identity: identity)
        let afterPlan = try merge(afterBackup, json: #"{"schemaVersion":1,"plans":{}}"#)
        try store.restore(store.previewRestore(historyID: XCTUnwrap(store.history().first?.id)))
        XCTAssertThrowsError(try store.acknowledgePracticeSync(context: afterBackup.context, plan: afterPlan, acceptedRevision: 1))
    }

    func testAcknowledgmentFailureRollsBackPlansBaselineAndGeneration() throws {
        let url = try temporaryURL()
        let store = try ScoreStore(databaseURL: url)
        let read = try store.readPracticeSyncState(identity: identity)
        let plan = try merge(read, json: #"{"schemaVersion":1,"plans":{"web":{"favorite":true}}}"#)
        let db = try SQLiteDatabase(path: url.path, readOnly: false)
        try db.execute("CREATE TRIGGER fail_baseline BEFORE INSERT ON practice_sync_baselines BEGIN SELECT RAISE(ABORT, 'fixture'); END")
        XCTAssertThrowsError(try store.acknowledgePracticeSync(context: read.context, plan: plan, acceptedRevision: 1))
        XCTAssertTrue(try store.allPlans().isEmpty)
        XCTAssertNil(try store.readPracticeSyncState(identity: identity).baseline)
        try db.execute("DROP TRIGGER fail_baseline")
        _ = try store.acknowledgePracticeSync(context: read.context, plan: plan, acceptedRevision: 1)
    }

    func testPreviouslyUnmappedLocalPlanIsNotConfirmedAndLaterExplicitClearConflicts() throws {
        let store = try ScoreStore(databaseURL: temporaryURL())
        try store.setFavorite(chartID: 1, favorite: true, updatedAt: 1)
        let read = try store.readPracticeSyncState(identity: identity)
        let snapshot = try PracticeSnapshot(revision: 1, practice: PracticeJSON.read(Data(#"{"schemaVersion":1,"plans":{"web":{"favorite":false,"target":null}}}"#.utf8)))
        let unmapped = try PracticeSync.plan(snapshot: snapshot, songs: [], catalog: catalog, localPlans: read.localPlans)
        _ = try store.acknowledgePracticeSync(context: read.context, plan: unmapped, acceptedRevision: 1)
        let next = try store.readPracticeSyncState(identity: identity)
        XCTAssertNil(next.baseline?.localPlans[1])
        XCTAssertEqual(next.localPlans[1]?.favorite, true)
        let mapped = try PracticeSync.plan(snapshot: snapshot, songs: songs, catalog: catalog, localPlans: next.localPlans, baseline: next.baseline)
        XCTAssertEqual(mapped.conflicts.map(\.field), [.favorite])
    }

    func testMappingIdentityChangeDoesNotReuseOldConfirmedChartValues() throws {
        let remote = try PracticeSnapshot(revision: 1, practice: PracticeJSON.read(Data(#"{"schemaVersion":1,"plans":{"replacement":{"favorite":false}}}"#.utf8)))
        let baseline = PracticeSyncBaseline(remote: remote, localPlans: [1: ChartPlan(favorite: true)], chartMapping: [1: "old"])
        let changedCatalog = CloudCatalog(version: "v", charts: ["replacement": CloudChart(id: "replacement", title: "Test", pack: "Pack", difficulty: "FTR", constant: 9, notes: 100, sequence: 1)])
        let plan = try PracticeSync.plan(snapshot: remote, songs: songs, catalog: changedCatalog, localPlans: [1: ChartPlan(favorite: true)], baseline: baseline)
        XCTAssertEqual(plan.conflicts.map(\.field), [.favorite])
    }

    func testFavoriteInFlightEditSurvivesWhileWholeTargetPullApplies() throws {
        let url = try temporaryURL()
        let store = try ScoreStore(databaseURL: url)
        let writer = try ScoreStore(databaseURL: url)
        let read = try store.readPracticeSyncState(identity: identity)
        let plan = try merge(read, json: #"{"schemaVersion":1,"plans":{"web":{"favorite":false,"target":{"kind":"rating","value":20}}}}"#)
        try writer.setFavorite(chartID: 1, favorite: true, updatedAt: 7)
        let result = try store.acknowledgePracticeSync(context: read.context, plan: plan, acceptedRevision: 1, updatedAt: 9)
        XCTAssertEqual(result.plans[1], ChartPlan(favorite: true, targetRating: 20, updatedAt: 9))
        XCTAssertEqual(result.pendingLocalCount, 1)
        XCTAssertEqual(result.baseline.localPlans[1]?.favorite, false)
    }

    func testIdentityIsolationUnresolvedConflictsAndDifferentDatabaseRejectAcknowledgments() throws {
        let store = try ScoreStore(databaseURL: temporaryURL())
        let otherStore = try ScoreStore(databaseURL: temporaryURL())
        let read = try store.readPracticeSyncState(identity: identity)
        let plan = try merge(read, json: #"{"schemaVersion":1,"plans":{"web":{"favorite":true}}}"#)
        XCTAssertThrowsError(try otherStore.acknowledgePracticeSync(context: read.context, plan: plan, acceptedRevision: 1))
        _ = try store.acknowledgePracticeSync(context: read.context, plan: plan, acceptedRevision: 1)
        XCTAssertNil(try store.readPracticeSyncState(identity: PracticeSyncIdentity(profileID: "other", mode: .standard)).baseline)
        XCTAssertNil(try store.readPracticeSyncState(identity: PracticeSyncIdentity(profileID: "profile", mode: .e2ee)).baseline)
        let next = try store.readPracticeSyncState(identity: identity)
        try store.setTarget(chart: chart, score: 9_900_000, updatedAt: 1)
        let edited = try store.readPracticeSyncState(identity: identity)
        let conflict = try merge(edited, json: #"{"schemaVersion":1,"plans":{"web":{"target":{"kind":"grade","value":"EX"}}}}"#)
        XCTAssertFalse(conflict.conflicts.isEmpty)
        XCTAssertThrowsError(try store.acknowledgePracticeSync(context: edited.context, plan: conflict, acceptedRevision: 1))
        XCTAssertEqual(try store.readPracticeSyncState(identity: identity).baseline, next.baseline)
    }

    private var identity: PracticeSyncIdentity { PracticeSyncIdentity(profileID: "profile", mode: .standard) }
    private var chart: Chart { Chart(id: 1, songId: 1, difficulty: .ftr, level: "9", constant: 9, notes: 100, version: "1", variant: nil) }
    private var songs: [Song] { [Song(id: 1, title: "Test", artist: "Artist", pack: "Pack", charts: [chart])] }
    private var catalog: CloudCatalog { CloudCatalog(version: "v", charts: ["web": CloudChart(id: "web", title: "Test", pack: "Pack", difficulty: "FTR", constant: 9, notes: 100, sequence: 1)]) }
    private func merge(_ read: PracticeSyncRead, json: String) throws -> PracticeMergePlan {
        try PracticeSync.plan(snapshot: PracticeSnapshot(revision: 1, practice: PracticeJSON.read(Data(json.utf8))), songs: songs, catalog: catalog, localPlans: read.localPlans, baseline: read.baseline)
    }
    private func temporaryURL() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("scores.db")
    }
}
