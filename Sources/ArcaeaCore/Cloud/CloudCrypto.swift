import CryptoKit
import Foundation

public enum CloudCrypto {
    public static func encryptPractice(_ plaintext: Data, key: String, profileId: String, revision: Int64) throws -> PracticeEncryptedPayload {
        guard isValidKey(key) else { throw CloudError.invalidKey }
        let aad = try practiceAAD(profileId: profileId, revision: revision)
        let sealed = try AES.GCM.seal(plaintext, using: SymmetricKey(data: decodeBase64URL(key)), authenticating: aad)
        return PracticeEncryptedPayload(v: 1, alg: "AES-256-GCM", iv: encodeBase64URL(Data(sealed.nonce)),
                                        ciphertext: encodeBase64URL(sealed.ciphertext + sealed.tag))
    }

    public static func decryptPractice(key: String, profileId: String, revision: Int64, payload: PracticeEncryptedPayload) throws -> Data {
        try open(payload, key: key, aad: practiceAAD(profileId: profileId, revision: revision))
    }

    static func decryptClearRecords(key: String, profileId: String, revision: Int64, payload: PracticeEncryptedPayload) throws -> Data {
        guard (1...PracticeSnapshot.maximumRevision).contains(revision) else { throw CloudError.invalidEncryptedPayload }
        let aad = Data("truecyt-arcaea-e2ee:v1:clear-records:p\(profileId):r\(revision)".utf8)
        return try open(payload, key: key, aad: aad)
    }

    private static func open(_ payload: PracticeEncryptedPayload, key: String, aad: Data) throws -> Data {
        guard isValidKey(key) else { throw CloudError.invalidKey }
        guard payload.v == 1, payload.alg == "AES-256-GCM" else { throw CloudError.invalidEncryptedPayload }
        let nonce = try decodeBase64URL(payload.iv)
        let sealed = try decodeBase64URL(payload.ciphertext)
        guard nonce.count == 12, sealed.count >= 16 else { throw CloudError.invalidEncryptedPayload }
        do {
            let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonce), ciphertext: sealed.dropLast(16), tag: sealed.suffix(16))
            return try AES.GCM.open(box, using: SymmetricKey(data: decodeBase64URL(key)), authenticating: aad)
        } catch { throw CloudError.decryptionFailed }
    }

    private static func practiceAAD(profileId: String, revision: Int64) throws -> Data {
        guard profileId.utf8.count == 32, profileId.utf8.allSatisfy({ "0123456789abcdef".utf8.contains($0) }),
              revision >= 1, revision <= PracticeSnapshot.maximumRevision else { throw PracticeSyncError.invalidRevision }
        return Data("truecyt-arcaea-e2ee:v1:practice:p\(profileId):r\(revision)".utf8)
    }

    private static func encodeBase64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func isValidKey(_ key: String) -> Bool {
        key.utf8.count == 43 && (try? decodeBase64URL(key).count) == 32
    }

    public static func decrypt(key: String, revision: Int64, iv: String, ciphertext: String) throws -> Data {
        guard isValidKey(key) else { throw CloudError.invalidKey }
        guard revision >= 1 else { throw CloudError.invalidEncryptedPayload }
        let nonce = try decodeBase64URL(iv)
        let sealed = try decodeBase64URL(ciphertext)
        guard nonce.count == 12, sealed.count >= 16 else { throw CloudError.invalidEncryptedPayload }
        do {
            let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonce), ciphertext: sealed.dropLast(16), tag: sealed.suffix(16))
            let aad = Data("truecyt-arcaea-e2ee:v1:scores:r\(revision)".utf8)
            return try AES.GCM.open(box, using: SymmetricKey(data: decodeBase64URL(key)), authenticating: aad)
        } catch {
            throw CloudError.decryptionFailed
        }
    }

    static func isBase64URL(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }

    private static func decodeBase64URL(_ value: String) throws -> Data {
        guard isBase64URL(value), value.utf8.count % 4 != 1 else { throw CloudError.invalidEncryptedPayload }
        let base64 = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padding = String(repeating: "=", count: (4 - value.utf8.count % 4) % 4)
        guard let decoded = Data(base64Encoded: base64 + padding) else { throw CloudError.invalidEncryptedPayload }
        return decoded
    }
}
