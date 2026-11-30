import Foundation

public enum CloudMode: String, Codable, Equatable, Sendable {
    case standard
    case e2ee
}

public struct CloudPairing: Equatable, Sendable {
    public let api: String
    public let code: String
    public let key: String?

    public static func parse(text: String, key: String) throws -> CloudPairing {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let qr: PairingCode?
        if input.hasPrefix("{") {
            guard let decoded = try? JSONDecoder().decode(PairingCode.self, from: Data(input.utf8)), decoded.v == 1 else {
                throw CloudError.invalidPairing
            }
            qr = decoded
        } else {
            qr = nil
        }
        let api = qr?.api ?? CloudOrigin.production
        guard CloudOrigin.isAllowed(api) else { throw CloudError.untrustedOrigin }
        let code = (qr?.code ?? input).trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "").uppercased(with: Locale(identifier: "en_US_POSIX"))
        let alphabet = "0123456789ABCDEFGHJKMNPQRSTVWXYZ".utf8
        guard code.utf8.count == 10, code.utf8.allSatisfy({ alphabet.contains($0) }) else { throw CloudError.invalidPairing }
        let suppliedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let selectedKey = suppliedKey.isEmpty ? qr?.key : suppliedKey
        let nonemptyKey = selectedKey.flatMap { $0.isEmpty ? nil : $0 }
        guard nonemptyKey.map(CloudCrypto.isValidKey) ?? true else { throw CloudError.invalidKey }
        return CloudPairing(api: api, code: code, key: nonemptyKey)
    }

    private struct PairingCode: Decodable {
        let v: Int
        let api: String
        let mode: CloudMode
        let code: String
        let key: String?
    }
}

public struct CloudSession: Codable, Equatable, Sendable {
    public let api: String
    public let profileId: String
    public let token: String
    public let mode: CloudMode
    public let key: String?

    public let role: String
    public var canWritePractice: Bool { ["owner", "editor", "sync"].contains(role) }

    public init(api: String, profileId: String, token: String, mode: CloudMode, key: String?, role: String = "readonly") throws {
        guard CloudOrigin.isAllowed(api) else { throw CloudError.untrustedOrigin }
        let hexadecimal = "0123456789abcdef".utf8
        guard profileId.utf8.count == 32, profileId.utf8.allSatisfy({ hexadecimal.contains($0) }),
              token.utf8.count == 43, CloudCrypto.isBase64URL(token),
              key.map({ mode == .e2ee && CloudCrypto.isValidKey($0) }) ?? true else { throw CloudError.invalidSession }
        self.api = api
        self.profileId = profileId
        self.token = token
        self.mode = mode
        self.key = key
        self.role = role
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(api: values.decode(String.self, forKey: .api),
                      profileId: values.decode(String.self, forKey: .profileId),
                      token: values.decode(String.self, forKey: .token),
                      mode: values.decode(CloudMode.self, forKey: .mode),
                      key: values.decodeIfPresent(String.self, forKey: .key),
                      role: values.decodeIfPresent(String.self, forKey: .role) ?? "readonly")
    }

    public func withKey(_ key: String) throws -> CloudSession {
        try CloudSession(api: api, profileId: profileId, token: token, mode: mode, key: key, role: role)
    }

    private enum CodingKeys: String, CodingKey {
        case api, profileId, token, mode, key, role
    }
}
