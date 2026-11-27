import CryptoKit
import Foundation

public enum CloudCrypto {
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
