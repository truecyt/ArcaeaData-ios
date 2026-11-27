import ArcaeaCore
import CryptoKit
import XCTest

final class CloudCryptoTests: XCTestCase {
    func testAes256GcmDecryptWithExactRevisionAADAndTrailingTag() throws {
        let fixture = try encryptedSnapshot()
        XCTAssertEqual(fixture.key.count, 43)
        XCTAssertFalse(fixture.key.contains("="))
        XCTAssertTrue(CloudCrypto.isValidKey(fixture.key))
        XCTAssertEqual(try CloudCrypto.decrypt(key: fixture.key, revision: 12, iv: fixture.iv,
                                              ciphertext: fixture.ciphertext), fixture.plaintext)
    }

    func testWrongRevisionAADOrTamperedTagFails() throws {
        let fixture = try encryptedSnapshot()
        XCTAssertThrowsError(try CloudCrypto.decrypt(key: fixture.key, revision: 13, iv: fixture.iv,
                                                    ciphertext: fixture.ciphertext))
        var bytes = fixture.sealed
        bytes[bytes.count - 1] ^= 1
        XCTAssertThrowsError(try CloudCrypto.decrypt(key: fixture.key, revision: 12, iv: fixture.iv,
                                                    ciphertext: base64URL(bytes)))
        XCTAssertThrowsError(try CloudCrypto.decrypt(key: fixture.key, revision: 0, iv: fixture.iv,
                                                    ciphertext: fixture.ciphertext))
        XCTAssertThrowsError(try CloudCrypto.decrypt(key: fixture.key, revision: 12,
                                                    iv: base64URL(Data(repeating: 0, count: 11)),
                                                    ciphertext: fixture.ciphertext))
        XCTAssertThrowsError(try CloudCrypto.decrypt(key: fixture.key, revision: 12, iv: fixture.iv,
                                                    ciphertext: base64URL(Data(repeating: 0, count: 15))))
    }

    func testKeyValidationRejectsWrongLengthOrInvalidChars() {
        XCTAssertTrue(CloudCrypto.isValidKey(base64URL(Data(repeating: 255, count: 32))))
        for key in ["", String(repeating: "a", count: 42), String(repeating: "a", count: 44),
                    String(repeating: "a", count: 42) + "=", String(repeating: "+", count: 43),
                    String(repeating: "/", count: 43), String(repeating: " ", count: 43)] {
            XCTAssertFalse(CloudCrypto.isValidKey(key), key)
        }
    }

    private func encryptedSnapshot() throws -> (key: String, iv: String, ciphertext: String, sealed: Data, plaintext: Data) {
        let key = Data((0..<32).map { UInt8($0) })
        let iv = Data((0..<12).map { UInt8($0 + 32) })
        let plaintext = Data(#"{"schemaVersion":1,"records":[{"chartId":"test-ftr","score":9900000}],"overrides":{"test-ftr":null}}"#.utf8)
        let sealed = try AES.GCM.seal(plaintext, using: SymmetricKey(data: key), nonce: AES.GCM.Nonce(data: iv),
                                      authenticating: Data("truecyt-arcaea-e2ee:v1:scores:r12".utf8))
        let bytes = sealed.ciphertext + sealed.tag
        return (base64URL(key), base64URL(iv), base64URL(bytes), bytes, plaintext)
    }

    private func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}
