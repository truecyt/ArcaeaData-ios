import CryptoKit
import Foundation
import XCTest
@testable import ArcaeaCore

final class PracticeSyncTests: XCTestCase {
    private let profile = "0123456789abcdef0123456789abcdef"
    private let key = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"

    func testIndependentAndroidPracticeVectorAndResourceBinding() throws {
        let encrypted = PracticeEncryptedPayload(v: 1, alg: "AES-256-GCM", iv: "DA0ODxAREhMUFRYX",
            ciphertext: "49wauxcTkTJhTzqm-ORIxW8ywcyGEVrE6IDAm5ndu1gM1fj3BOP8DZCldtmUbw")
        let plaintext = try CloudCrypto.decryptPractice(key: key, profileId: profile, revision: 7, payload: encrypted)
        XCTAssertEqual(String(decoding: plaintext, as: UTF8.self), #"{"schemaVersion":1,"plans":{}}"#)
        XCTAssertThrowsError(try CloudCrypto.decryptPractice(key: key, profileId: profile, revision: 8, payload: encrypted))
        XCTAssertThrowsError(try CloudCrypto.decryptPractice(key: key, profileId: String(repeating: "0", count: 32), revision: 7, payload: encrypted))
        XCTAssertThrowsError(try CloudCrypto.decrypt(key: key, revision: 7, iv: encrypted.iv, ciphertext: encrypted.ciphertext))
        let generated = try CloudCrypto.encryptPractice(plaintext, key: key, profileId: profile, revision: 1)
        XCTAssertEqual(try CloudCrypto.decryptPractice(key: key, profileId: profile, revision: 1, payload: generated), plaintext)
    }

    func testJSONPreservesBooleanNumberNullArraysAndExtensions() throws {
        let json = try PracticeJSON.read(Data(#"{"b":true,"n":1,"array":[null,{"future":"yes"}]}"#.utf8))
        XCTAssertNotEqual(json.object?["b"], json.object?["n"])
        XCTAssertEqual(try PracticeJSON.read(json.encoded()), json)
        XCTAssertThrowsError(try PracticeJSON.number(.nan).encoded())
        let large = try PracticeJSON.read(Data(#"{"n":9007199254740993}"#.utf8))
        XCTAssertEqual(String(decoding: try large.encoded(), as: UTF8.self), #"{"n":9007199254740993}"#)
    }

    func testFirstEqualTargetsKeepRemoteExtensionsWithoutConflict() throws {
        let remote = try snapshot(#"{"schemaVersion":1,"plans":{"web":{"target":{"kind":"score","value":9900000,"createdAt":123}}}}"#)
        let plan = try merge(remote, [1: ChartPlan(targetScore: 9_900_000)])
        XCTAssertTrue(plan.conflicts.isEmpty)
        XCTAssertEqual(plan.mergedPractice.object?["plans"]?.object?["web"]?.object?["target"]?.object?["createdAt"], .number(123))
    }

    func testFirstPullPreservesAbsentFieldsWithoutRequiringUpload() throws {
        let entries: [(String, Bool, Int?)] = [
            (#"{"favorite":true,"extension":{"retain":true}}"#, true, nil),
            (#"{"target":{"kind":"score","value":9900000,"createdAt":123}}"#, false, 9_900_000),
            (#"{}"#, false, nil),
        ]
        for (entry, favorite, score) in entries {
            let remote = try snapshot("{\"schemaVersion\":1,\"plans\":{\"web\":\(entry)}}")
            for local in [[Int: ChartPlan](), [1: ChartPlan()]] {
                let plan = try merge(remote, local)
                XCTAssertTrue(plan.conflicts.isEmpty)
                XCTAssertFalse(plan.requiresUpload)
                XCTAssertEqual(plan.mergedPractice, remote.practice)
                XCTAssertEqual(plan.mergedLocalPlans[1]?.favorite, favorite)
                XCTAssertEqual(plan.mergedLocalPlans[1]?.targetScore, score)
            }
        }
    }

    func testInitialExplicitClearConflictsAndFingerprintChangesWithValues() throws {
        let snapshot = try snapshot(#"{"schemaVersion":1,"plans":{"web":{"favorite":false,"target":null}}}"#)
        let local = [1: ChartPlan(favorite: true, targetScore: 9_900_000)]
        let plan = try merge(snapshot, local)
        XCTAssertEqual(plan.conflicts.count, 2)
        let choices = Dictionary(uniqueKeysWithValues: plan.conflicts.map { ($0.id, PracticeConflictChoice.local) })
        let resolved = try merge(snapshot, local, resolutions: choices)
        XCTAssertTrue(resolved.conflicts.isEmpty)
        XCTAssertEqual(resolved.mergedLocalPlans[1]?.targetScore, 9_900_000)
        let changed = try merge(snapshot, [1: ChartPlan(favorite: true, targetGrade: "EX")], resolutions: choices)
        XCTAssertEqual(changed.conflicts.count, 1)
        XCTAssertTrue(changed.requiresUpload)
    }

    func testFirstMissingFieldsRetainLocalAndUnknownRemoteJSON() throws {
        let snapshot = try snapshot(#"{"schemaVersion":1,"future":[1,true],"plans":{"web":{"extra":2},"unknown":{"favorite":false,"target":{"kind":"future","value":[]}}}}"#)
        let plan = try merge(snapshot, [1: ChartPlan(favorite: true, targetGrade: "EX+")])
        XCTAssertTrue(plan.conflicts.isEmpty)
        XCTAssertEqual(plan.mergedLocalPlans[1]?.targetGrade, "EX+")
        XCTAssertEqual(plan.mergedPractice.object?["future"], .array([.number(1), .bool(true)]))
        XCTAssertEqual(plan.mergedPractice.object?["plans"]?.object?["unknown"], snapshot.practice.object?["plans"]?.object?["unknown"])
        XCTAssertEqual(plan.unmappedRemoteCount, 1)
    }

    func testIndependentFieldsAndPartialOmissionUseConfirmedBaselines() throws {
        let base = try snapshot(#"{"schemaVersion":1,"plans":{"web":{"favorite":false,"target":{"kind":"score","value":9800000,"note":"retain"},"extension":true}}}"#)
        let baseline = PracticeSyncBaseline(remote: base, localPlans: [1: ChartPlan(targetScore: 9_800_000)])
        let remote = try snapshot(#"{"schemaVersion":1,"plans":{"web":{"target":{"kind":"grade","value":"EX+","note":"new"}}}}"#, revision: 2)
        let plan = try merge(remote, [1: ChartPlan(favorite: true, targetScore: 9_800_000)], baseline: baseline)
        XCTAssertTrue(plan.conflicts.isEmpty)
        XCTAssertEqual(plan.mergedLocalPlans[1]?.favorite, true)
        XCTAssertEqual(plan.mergedLocalPlans[1]?.targetGrade, "EX+")
        XCTAssertEqual(plan.mergedPractice.object?["plans"]?.object?["web"]?.object?["extension"], .bool(true))
        let omitted = try merge(try snapshot(#"{"schemaVersion":1,"plans":{}}"#, revision: 3), baseline.localPlans, baseline: baseline)
        XCTAssertEqual(omitted.mergedLocalPlans[1]?.targetScore, 9_800_000)
        XCTAssertTrue(omitted.requiresUpload)
        XCTAssertEqual(omitted.mergedPractice, base.practice)
    }

    func testConfirmedRevisionCannotMoveBackwardButEqualAndNewerRevisionsRemainValid() throws {
        let base = try snapshot(#"{"schemaVersion":1,"plans":{"web":{"target":{"kind":"score","value":9900000}}}}"#, revision: 5)
        let baseline = PracticeSyncBaseline(remote: base, localPlans: [1: ChartPlan(targetScore: 9_900_000)])
        let json = #"{"schemaVersion":1,"plans":{"web":{"target":{"kind":"score","value":9800000}}}}"#
        XCTAssertThrowsError(try merge(snapshot(json, revision: 4), baseline.localPlans, baseline: baseline)) { error in
            XCTAssertEqual(error as? PracticeSyncError, .invalidRevision)
        }
        for revision in [Int64(5), Int64(6)] {
            let plan = try merge(snapshot(json, revision: revision), baseline.localPlans, baseline: baseline)
            XCTAssertEqual(plan.revision, revision)
            XCTAssertEqual(plan.mergedLocalPlans[1]?.targetScore, 9_800_000)
        }
    }

    func testBaselineRootExtensionsAndUnknownPlansRequireCompleteWriteback() throws {
        let base = try snapshot(#"{"schemaVersion":1,"extension":{"keep":true},"plans":{"web":{"favorite":true,"metadata":[1,2]},"unknown":{"target":{"kind":"future","value":[]},"future":true}}}"#, revision: 5)
        let baseline = PracticeSyncBaseline(remote: base, localPlans: [1: ChartPlan(favorite: true)])
        let sparse = try snapshot(#"{"schemaVersion":1,"plans":{}}"#, revision: 6)
        let plan = try merge(sparse, baseline.localPlans, baseline: baseline)
        XCTAssertTrue(plan.requiresUpload)
        XCTAssertTrue(plan.conflicts.isEmpty)
        XCTAssertEqual(plan.mergedPractice, base.practice)
        XCTAssertEqual(plan.unmappedRemoteCount, 1)
    }

    func testConfirmedMissingFavoriteAndExplicitFalseShareTheSameSemanticBaseline() throws {
        let base = try snapshot(#"{"schemaVersion":1,"plans":{"web":{}}}"#, revision: 5)
        let baseline = PracticeSyncBaseline(remote: base, localPlans: [1: ChartPlan()])
        let remote = try snapshot(#"{"schemaVersion":1,"plans":{"web":{"favorite":false}}}"#, revision: 6)
        let local = [1: ChartPlan(favorite: true)]
        let plan = try merge(remote, local, baseline: baseline)
        XCTAssertTrue(plan.conflicts.isEmpty)
        XCTAssertTrue(plan.requiresUpload)
        XCTAssertEqual(plan.mergedLocalPlans[1]?.favorite, true)
        XCTAssertEqual(plan.mergedPractice.object?["plans"]?.object?["web"]?.object?["favorite"], .bool(true))
        XCTAssertEqual(try merge(remote, local).conflicts.map(\.field), [.favorite])
    }

    func testEqualTargetInheritsMissingExtensionsAndExplicitNewFieldsWin() throws {
        let base = try snapshot(#"{"schemaVersion":1,"plans":{"web":{"target":{"kind":"score","value":9900000,"note":"old","extra":{"v":1}}}}}"#, revision: 5)
        let baseline = PracticeSyncBaseline(remote: base, localPlans: [1: ChartPlan(targetScore: 9_900_000)])
        let remote = try snapshot(#"{"schemaVersion":1,"plans":{"web":{"target":{"kind":"score","value":9900000,"note":"new"}}}}"#, revision: 6)
        let plan = try merge(remote, baseline.localPlans, baseline: baseline)
        let target = plan.mergedPractice.object?["plans"]?.object?["web"]?.object?["target"]?.object
        XCTAssertTrue(plan.conflicts.isEmpty)
        XCTAssertTrue(plan.requiresUpload)
        XCTAssertEqual(target?["note"], .string("new"))
        XCTAssertEqual(target?["extra"], .object(["v": .number(1)]))
        let changedTargets = [#"{"kind":"score","value":9800000}"#, #"{"kind":"grade","value":"EX"}"#, "null"]
        for changed in changedTargets {
            let next = try snapshot("{\"schemaVersion\":1,\"plans\":{\"web\":{\"target\":\(changed)}}}", revision: 6)
            let replaced = try merge(next, baseline.localPlans, baseline: baseline)
            XCTAssertEqual(replaced.mergedPractice.object?["plans"]?.object?["web"]?.object?["target"], try PracticeJSON.read(Data(changed.utf8)))
            XCTAssertFalse(replaced.requiresUpload)
        }
    }

    func testTargetExtensionOnlyChangesKeepLocalSemanticEditsAndTombstonesPersist() throws {
        let base = try snapshot(#"{"schemaVersion":1,"plans":{"web":{"favorite":true,"target":{"kind":"score","value":9800000,"note":"old"}}}}"#)
        let remote = try snapshot(#"{"schemaVersion":1,"plans":{"web":{"target":{"kind":"score","value":9800000,"note":"new"}}}}"#, revision: 2)
        let baseline = PracticeSyncBaseline(remote: base, localPlans: [1: ChartPlan(favorite: true, targetScore: 9_800_000)])
        let collision = try merge(remote, [1: ChartPlan(favorite: true, targetGrade: "EX")], baseline: baseline)
        XCTAssertTrue(collision.conflicts.isEmpty)
        XCTAssertEqual(collision.mergedLocalPlans[1]?.targetGrade, "EX")
        let extensionOnly = try merge(remote, baseline.localPlans, baseline: baseline)
        XCTAssertTrue(extensionOnly.conflicts.isEmpty)
        XCTAssertEqual(extensionOnly.mergedPractice.object?["plans"]?.object?["web"]?.object?["target"]?.object?["note"], .string("new"))
        let clear = try merge(base, [:], baseline: baseline)
        XCTAssertTrue(clear.requiresUpload)
        XCTAssertEqual(clear.mergedPractice.object?["plans"]?.object?["web"]?.object?["favorite"], .bool(false))
        XCTAssertEqual(clear.mergedPractice.object?["plans"]?.object?["web"]?.object?["target"], .null)
    }

    func testKnownMalformedValuesRejectWhileRevisionBoundsAreStrict() throws {
        for entry in ["null", "[]", #"{"favorite":1}"#, #"{"favorite":"future"}"#, #"{"target":[]}"#,
                      #"{"target":{"kind":"score","value":true}}"#, #"{"target":{"kind":"score"}}"#,
                      #"{"target":{"kind":"score","value":1.5}}"#, #"{"target":{"kind":"grade","value":"S"}}"#,
                      #"{"target":{"kind":"rating","value":21}}"#] {
            for id in ["web", "unmapped"] {
                XCTAssertThrowsError(try snapshot("{\"schemaVersion\":1,\"plans\":{\"\(id)\":\(entry)}}"))
            }
        }
        let future = try snapshot(#"{"schemaVersion":1,"plans":{"web":{"target":{"kind":"future","value":1}}}}"#)
        XCTAssertThrowsError(try merge(future, [:]))
        for revision in [Int64(-1), 9_007_199_254_740_992] {
            XCTAssertThrowsError(try PracticeSnapshot(revision: revision, practice: .object(["schemaVersion": .number(1), "plans": .object([:])])))
        }
    }

    func testNewMappingConflictsWithInheritedTargetUntilResolved() throws {
        let old = try snapshot(#"{"schemaVersion":1,"plans":{"web":{"target":{"kind":"grade","value":"AA","note":"keep"}}}}"#)
        let incoming = try snapshot(#"{"schemaVersion":1,"plans":{}}"#, revision: 2)
        let local = [1: ChartPlan(targetGrade: "EX")]
        for baseline in [
            PracticeSyncBaseline(remote: old, localPlans: [:]),
            PracticeSyncBaseline(remote: old, localPlans: [1: ChartPlan(targetScore: 9_600_000)]),
            PracticeSyncBaseline(remote: old, localPlans: [:], chartMapping: [:]),
            PracticeSyncBaseline(remote: old, localPlans: local, chartMapping: [1: "old"])
        ] {
            let plan = try merge(incoming, local, baseline: baseline)
            XCTAssertEqual(plan.conflicts.map(\.field), [.target])
            let id = try XCTUnwrap(plan.conflicts.first?.id)
            XCTAssertThrowsError(try PracticeWire.encodeUpload(plan, session: session(.e2ee)))
            let remote = try merge(incoming, local, baseline: baseline, resolutions: [id: .remote])
            XCTAssertTrue(remote.conflicts.isEmpty)
            XCTAssertEqual(remote.mergedPractice, old.practice)
            XCTAssertEqual(remote.mergedLocalPlans[1]?.targetGrade, "AA")
            let kept = try merge(incoming, local, baseline: baseline, resolutions: [id: .local])
            XCTAssertTrue(kept.conflicts.isEmpty)
            XCTAssertEqual(kept.mergedLocalPlans[1]?.targetGrade, "EX")
        }
    }

    func testChartIDsAndReservedKeysIncludeUnmappedPlansAndNestedExtensions() throws {
        func withID(_ id: String) throws -> PracticeSnapshot {
            try PracticeSnapshot(revision: 0, practice: .object([
                "schemaVersion": .number(1), "plans": .object([id: .object([:])])
            ]))
        }
        for id in ["0", "A1._:-", String(repeating: "x", count: 128)] {
            XCTAssertNoThrow(try withID(id))
        }
        for id in ["", ".abc", "-x", "_x", ":x", "a/b", "a b", "a\n", "a谱", String(repeating: "a", count: 129),
                   "constructor", "prototype", "__proto__", "toString", "valueOf", "hasOwnProperty",
                   "isPrototypeOf", "propertyIsEnumerable", "toLocaleString"] {
            XCTAssertThrowsError(try withID(id), id)
        }
        for key in ["__proto__", "prototype", "constructor"] {
            XCTAssertThrowsError(try snapshot(#"{"schemaVersion":1,"plans":{},"\#(key)":null}"#))
            XCTAssertThrowsError(try snapshot(#"{"schemaVersion":1,"plans":{"other":{"target":{"extras":[{"\#(key)":1}]}}}}"#))
        }
    }

    func testDepthAndNodesCountValuesFromRootIncludingExtensions() throws {
        func withExtension(_ value: PracticeJSON) throws -> PracticeSnapshot {
            try PracticeSnapshot(revision: 0, practice: .object([
                "schemaVersion": .number(1), "plans": .object([:]), "future": value
            ]))
        }
        var nested = PracticeJSON.null
        for _ in 0..<31 { nested = .array([nested]) }
        let deepest = try withExtension(nested)
        let standard = try session(.standard)
        let envelope = try PracticeJSON.object(["revision": .number(0), "practice": deepest.practice]).encoded()
        XCTAssertEqual(try PracticeWire.decodeFetch(envelope, session: standard), deepest)
        XCTAssertThrowsError(try withExtension(.object(["child": nested])))
        let excessive = String(repeating: "[", count: 300) + "null" + String(repeating: "]", count: 300)
        let response = #"{"revision":0,"practice":{"schemaVersion":1,"plans":{},"future":\#(excessive)}}"#
        XCTAssertThrowsError(try PracticeWire.decodeFetch(Data(response.utf8), session: standard))

        // Root, version, plans and the array itself account for four nodes.
        let full = try withExtension(.array(Array(repeating: .null, count: 99_996)))
        XCTAssertThrowsError(try withExtension(.array(Array(repeating: .null, count: 99_997))))
        XCTAssertThrowsError(try merge(full, [1: ChartPlan(favorite: true)]))
    }

    func testPlanLimitIncludesInheritedAndNewlyMappedEntries() throws {
        var plans = Dictionary(uniqueKeysWithValues: (0..<10_000).map { ("c-\($0)", PracticeJSON.object([:])) })
        func resource() throws -> PracticeSnapshot {
            try PracticeSnapshot(revision: 1, practice: .object(["schemaVersion": .number(1), "plans": .object(plans)]))
        }
        let full = try resource()
        XCTAssertThrowsError(try merge(full, [1: ChartPlan(favorite: true)]))
        let extra = try snapshot(#"{"schemaVersion":1,"plans":{"other":{}}}"#, revision: 2)
        XCTAssertThrowsError(try merge(extra, [:], baseline: PracticeSyncBaseline(remote: full, localPlans: [:])))
        plans["other"] = .object([:])
        XCTAssertThrowsError(try resource())
    }

    func testUTF8LimitExcludesEnvelopeAndIsRecheckedAfterMergeAndBeforeEncryption() throws {
        func practice(_ text: String) -> PracticeJSON {
            .object(["schemaVersion": .number(1), "plans": .object([:]), "text": .string(text)])
        }
        let room = 2_097_152 - (try practice("").encoded().count)
        let text = String(repeating: "谱", count: room / 3) + String(repeating: "x", count: room % 3)
        let full = practice(text)
        let tooLarge = practice(text + "x")
        let standard = try session(.standard)
        func fetch(_ value: PracticeJSON) throws -> PracticeSnapshot {
            let data = try PracticeJSON.object(["revision": .number(1), "practice": value]).encoded()
            return try PracticeWire.decodeFetch(data, session: standard)
        }
        let received = try fetch(full)
        XCTAssertEqual(try received.practice.encoded().count, 2_097_152)
        XCTAssertThrowsError(try fetch(tooLarge))
        XCTAssertThrowsError(try merge(received, [1: ChartPlan(favorite: true)]))
        let invalid = PracticeMergePlan(revision: 1, startingLocalPlans: [:], mergedLocalPlans: [:],
            mergedPractice: tooLarge, conflicts: [], requiresUpload: true, unmappedLocalCount: 0,
            unmappedRemoteCount: 0, chartMapping: [:])
        for mode in [CloudMode.standard, .e2ee] {
            XCTAssertThrowsError(try PracticeWire.encodeUpload(invalid, session: session(mode))) { error in
                XCTAssertEqual(error as? PracticeSyncError, .invalidPayload)
            }
        }
    }

    func testEncryptedFetchChecksRawByteLimitUTF8AndDecryptedExtensions() throws {
        let encrypted = try session(.e2ee)
        func fetch(_ plaintext: Data) throws -> PracticeSnapshot {
            let payload = try CloudCrypto.encryptPractice(plaintext, key: key, profileId: profile, revision: 1)
            let data = try PracticeJSON.object([
                "revision": .number(1), "mode": .string("e2ee"),
                "encrypted": PracticeJSON.read(JSONEncoder().encode(payload))
            ]).encoded()
            return try PracticeWire.decodeFetch(data, session: encrypted)
        }
        let empty = #"{"schemaVersion":1,"plans":{}}"#
        let full = Data(empty.utf8) + Data(repeating: 32, count: 2_097_152 - empty.utf8.count)
        XCTAssertEqual(try fetch(full), try snapshot(empty))
        for plaintext in [
            full + Data([32]),
            try XCTUnwrap(empty.data(using: .utf16LittleEndian)),
            Data(#"{"schemaVersion":1,"plans":{},"more":[{"constructor":true}]}"#.utf8)
        ] {
            XCTAssertThrowsError(try fetch(plaintext)) { error in
                XCTAssertEqual(error as? PracticeSyncError, .invalidPayload)
            }
        }
    }

    func testMappingRejectsDifficultyMismatchAndAmbiguity() throws {
        let wrong = CloudCatalog(version: "v", charts: ["bad": CloudChart(id: "bad", title: "Other", pack: "Other", difficulty: "BYD", constant: 10, notes: 100, sequence: 1)])
        XCTAssertTrue(PracticeSync.chartMapping(songs: songs, catalog: wrong).isEmpty)
        let ambiguous = CloudCatalog(version: "v", charts: ["a": webChart("a"), "b": webChart("b")])
        XCTAssertTrue(PracticeSync.chartMapping(songs: songs, catalog: ambiguous).isEmpty)
        let fallback = CloudCatalog(version: "v", charts: ["fallback": CloudChart(id: "fallback", title: "Test", pack: "Pack", difficulty: "FTR", constant: 10, notes: 100, sequence: nil)])
        XCTAssertEqual(PracticeSync.chartMapping(songs: songs, catalog: fallback), [1: "fallback"])
    }

    func testLegacySessionDefaultsReadonlyAndPreservesRoleWhenReplacingKey() throws {
        let data = Data("{\"api\":\"\(CloudOrigin.production)\",\"profileId\":\"\(profile)\",\"token\":\"\(String(repeating: "A", count: 43))\",\"mode\":\"e2ee\"}".utf8)
        let legacy = try JSONDecoder().decode(CloudSession.self, from: data)
        XCTAssertEqual(legacy.role, "readonly")
        XCTAssertFalse(legacy.canWritePractice)
        for role in ["owner", "editor", "sync"] {
            let session = try CloudSession(api: CloudOrigin.production, profileId: profile, token: String(repeating: "A", count: 43), mode: .e2ee, key: key, role: role)
            XCTAssertTrue(try session.withKey(key).canWritePractice)
            XCTAssertEqual(try JSONDecoder().decode(CloudSession.self, from: JSONEncoder().encode(session)).role, role)
        }
    }

    func testWireRejectsModesUnsafeRevisionsAndNoninitialNullEncryption() throws {
        let standard = try session(.standard)
        let encrypted = try session(.e2ee)
        let empty = try PracticeWire.decodeFetch(Data(#"{"revision":0,"mode":"e2ee","encrypted":null}"#.utf8), session: encrypted)
        XCTAssertEqual(empty.revision, 0)
        XCTAssertEqual(empty.practice.object?["plans"], .object([:]))
        for json in [#"{"revision":1,"mode":"e2ee","encrypted":null}"#,
                     #"{"revision":0,"practice":{"schemaVersion":1,"plans":{}}}"#,
                     #"{"revision":true,"mode":"e2ee","encrypted":null}"#,
                     #"{"revision":9007199254740992,"mode":"e2ee","encrypted":null}"#] {
            XCTAssertThrowsError(try PracticeWire.decodeFetch(Data(json.utf8), session: encrypted))
        }
        XCTAssertThrowsError(try PracticeWire.decodeFetch(Data(#"{"revision":0,"mode":"e2ee","encrypted":null}"#.utf8), session: standard))
        XCTAssertThrowsError(try PracticeWire.decodeFetch(Data(#"{"revision":0,"practice":{"schemaVersion":true,"plans":{}}}"#.utf8), session: standard))
        XCTAssertThrowsError(try PracticeWire.decodeSaved(Data(#"{"revision":2}"#.utf8), requestedRevision: 0))
        XCTAssertThrowsError(try PracticeWire.decodeSaved(Data(#"{"revision":true}"#.utf8), requestedRevision: 0))
        XCTAssertEqual(try PracticeWire.decodeSaved(Data(#"{"revision":9007199254740991}"#.utf8), requestedRevision: 9_007_199_254_740_990), 9_007_199_254_740_991)
    }

    func testEncryptedUploadAuthenticatesNextRevisionAndPreservesPlans() throws {
        let empty = try snapshot(#"{"schemaVersion":1,"plans":{}}"#, revision: 0)
        let plan = try merge(empty, [1: ChartPlan(favorite: true)])
        let upload = try PracticeJSON.read(PracticeWire.encodeUpload(plan, session: session(.e2ee)))
        XCTAssertEqual(upload.object?["revision"], .number(0))
        var response = upload.object!
        response["revision"] = .number(1)
        response["mode"] = .string("e2ee")
        let fetched = try PracticeWire.decodeFetch(PracticeJSON.object(response).encoded(), session: session(.e2ee))
        XCTAssertEqual(fetched.practice, plan.mergedPractice)
        response["revision"] = .number(2)
        XCTAssertThrowsError(try PracticeWire.decodeFetch(PracticeJSON.object(response).encoded(), session: session(.e2ee)))
        let maxed = try merge(try snapshot(#"{"schemaVersion":1,"plans":{}}"#, revision: PracticeSnapshot.maximumRevision), [1: ChartPlan(favorite: true)])
        XCTAssertThrowsError(try PracticeWire.encodeUpload(maxed, session: session(.standard)))
    }

    private func session(_ mode: CloudMode) throws -> CloudSession {
        try CloudSession(api: CloudOrigin.production, profileId: profile, token: String(repeating: "A", count: 43), mode: mode, key: mode == .e2ee ? key : nil, role: "sync")
    }

    private var songs: [Song] {
        [Song(id: 1, title: "Test", artist: "Artist", pack: "Pack", charts: [Chart(id: 1, songId: 1, difficulty: .ftr, level: "10", constant: 10, notes: 100, version: "1", variant: nil)])]
    }

    private func webChart(_ id: String) -> CloudChart {
        CloudChart(id: id, title: "Test", pack: "Pack", difficulty: "FTR", constant: 10, notes: 100, sequence: 1)
    }

    private func snapshot(_ json: String, revision: Int64 = 1) throws -> PracticeSnapshot {
        try PracticeSnapshot(revision: revision, practice: PracticeJSON.read(Data(json.utf8)))
    }

    private func merge(_ snapshot: PracticeSnapshot, _ local: [Int: ChartPlan], baseline: PracticeSyncBaseline? = nil,
                       resolutions: [String: PracticeConflictChoice] = [:]) throws -> PracticeMergePlan {
        try PracticeSync.plan(snapshot: snapshot, songs: songs, catalog: CloudCatalog(version: "v", charts: ["web": webChart("web")]), localPlans: local, baseline: baseline, resolutions: resolutions)
    }
}
