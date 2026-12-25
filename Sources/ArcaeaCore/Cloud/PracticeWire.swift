import Foundation

public struct PracticeEncryptedPayload: Codable, Equatable, Sendable {
    public let v: Int
    public let alg: String
    public let iv: String
    public let ciphertext: String

    public init(v: Int, alg: String, iv: String, ciphertext: String) {
        self.v = v
        self.alg = alg
        self.iv = iv
        self.ciphertext = ciphertext
    }
}

public enum PracticeWire {
    public static func decodeFetch(_ data: Data, session: CloudSession) throws -> PracticeSnapshot {
        guard let root = try PracticeJSON.readPractice(data, enveloped: true).object, let revision = root["revision"]?.safeInteger else {
            throw PracticeSyncError.invalidRevision
        }
        if session.mode == .standard {
            guard root["encrypted"] == nil, root["mode"] == nil || root["mode"] == .string("standard"),
                  let practice = root["practice"] else { throw PracticeSyncError.modeMismatch }
            return try PracticeSnapshot(revision: revision, practice: practice)
        }
        guard root["mode"] == .string("e2ee"), root["practice"] == nil, let encrypted = root["encrypted"] else {
            throw PracticeSyncError.modeMismatch
        }
        if encrypted == .null {
            guard revision == 0 else { throw PracticeSyncError.invalidPayload }
            return try PracticeSnapshot(revision: 0, practice: .object(["schemaVersion": .number(1), "plans": .object([:])]))
        }
        guard let key = session.key else { throw CloudError.missingKey }
        let payload: PracticeEncryptedPayload
        do { payload = try JSONDecoder().decode(PracticeEncryptedPayload.self, from: encrypted.encoded()) }
        catch { throw PracticeSyncError.invalidPayload }
        // Unpadded base64url of the plaintext plus the 16-byte GCM tag.
        let maximumCiphertextLength = ((PracticeSnapshot.maximumBytes + 16) * 4 + 2) / 3
        guard payload.ciphertext.utf8.count <= maximumCiphertextLength else { throw PracticeSyncError.invalidPayload }
        let plaintext = try CloudCrypto.decryptPractice(key: key, profileId: session.profileId, revision: revision, payload: payload)
        guard plaintext.count <= PracticeSnapshot.maximumBytes else { throw PracticeSyncError.invalidPayload }
        return try PracticeSnapshot(revision: revision, practice: PracticeJSON.readPractice(plaintext, enveloped: false))
    }

    public static func encodeUpload(_ plan: PracticeMergePlan, session: CloudSession) throws -> Data {
        guard plan.conflicts.isEmpty else { throw PracticeSyncError.unresolvedConflicts }
        guard plan.revision >= 0, plan.revision < PracticeSnapshot.maximumRevision else { throw PracticeSyncError.invalidRevision }
        let plaintext = try PracticeSnapshot.validatedData(plan.mergedPractice)
        var body: [String: PracticeJSON] = ["revision": .number(Decimal(plan.revision))]
        if session.mode == .standard { body["practice"] = plan.mergedPractice }
        else {
            guard let key = session.key else { throw CloudError.missingKey }
            let encrypted = try CloudCrypto.encryptPractice(plaintext, key: key, profileId: session.profileId, revision: plan.revision + 1)
            body["encrypted"] = try PracticeJSON.read(JSONEncoder().encode(encrypted))
        }
        return try PracticeJSON.object(body).encoded()
    }

    public static func decodeSaved(_ data: Data, requestedRevision: Int64) throws -> Int64 {
        guard requestedRevision >= 0, requestedRevision < PracticeSnapshot.maximumRevision,
              let saved = try PracticeJSON.readPractice(data, enveloped: true).object?["revision"]?.safeInteger,
              saved == requestedRevision + 1 else { throw PracticeSyncError.invalidRevision }
        return saved
    }
}
