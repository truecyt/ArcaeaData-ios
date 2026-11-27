import Foundation

public enum CloudOrigin {
    public static let production = "https://truecyt.top/__site/arcaea/v1"

    public static func isAllowed(_ url: String) -> Bool {
        url == production
    }
}

public enum CloudError: LocalizedError, Equatable, Sendable {
    case untrustedOrigin
    case invalidPairing
    case invalidSession
    case invalidKey
    case missingKey
    case invalidEncryptedPayload
    case decryptionFailed
    case invalidResponse
    case responseTooLarge
    case redirectRejected
    case unsupportedSessionConfiguration

    public var errorDescription: String? {
        switch self {
        case .untrustedOrigin: return "配对内容指向了未受信任的地址。"
        case .invalidPairing: return "请输入网页生成的 10 位配对码或有效的 v1 配对二维码。"
        case .invalidSession: return "设备配对凭据格式无效，请重新配对。"
        case .invalidKey: return "解密密钥应为 43 位。"
        case .missingKey: return "请提供该档案的解密密钥。"
        case .invalidEncryptedPayload: return "加密成绩数据格式无效。"
        case .decryptionFailed: return "成绩解密失败，请检查解密密钥。"
        case .invalidResponse: return "网页成绩数据格式无效。"
        case .responseTooLarge: return "网页成绩数据超出大小限制。"
        case .redirectRejected: return "网页成绩请求不允许重定向。"
        case .unsupportedSessionConfiguration: return "网页成绩需要前台网络会话。"
        }
    }
}
