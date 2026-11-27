import Foundation

public enum CatalogOrigin {
    public static let production = "https://covers.truecyt.top/catalog/"
    public static let defaultCoversBase = "https://covers.truecyt.top/low/"

    public static func allowedBase(_ base: String) -> Bool { base == production }

    public static func allowedCoversBase(_ base: String) -> Bool {
        base.hasPrefix("https://covers.truecyt.top/") && base.hasSuffix("/") &&
            !base.contains("?") && !base.contains("#") && !base.contains("\\") &&
            base.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil &&
            URLComponents(string: base)?.url?.host == "covers.truecyt.top"
    }
}

public struct CatalogFileEntry: Decodable, Sendable, Equatable {
    public let path: String
    public let sha256: String
    public let bytes: Int

    fileprivate func validate(limit: Int) throws {
        let filenameCharacters = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-".utf8
        guard !path.isEmpty, path != ".", path != "..", path.utf8.allSatisfy(filenameCharacters.contains),
              sha256.utf8.count == 64, sha256.utf8.allSatisfy("0123456789abcdef".utf8.contains),
              (1...limit).contains(bytes) else {
            throw CatalogSyncError("曲库清单中的文件名、大小或校验值无效。")
        }
    }
}

public struct CatalogManifest: Sendable, Equatable {
    public let schemaVersion: Int
    public let catalogVersion: String
    public let publishedAt: String
    public let coversBaseUrl: String
    public let variants: [Int: Int]
    public let catalogDb: CatalogFileEntry
    public let coverIndex: CatalogFileEntry
    public let webCatalog: CatalogFileEntry
    public let jacketsFp: CatalogFileEntry

    var entries: [CatalogFileEntry] { [catalogDb, coverIndex, webCatalog, jacketsFp] }

    func sameContent(as other: CatalogManifest?) -> Bool {
        guard let other else { return false }
        return catalogVersion == other.catalogVersion && coversBaseUrl == other.coversBaseUrl &&
            variants == other.variants && zip(entries, other.entries).allSatisfy {
                $0.sha256 == $1.sha256 && $0.bytes == $1.bytes
            }
    }
}

public enum CatalogManifestParser {
    static let byteLimit = 256 * 1024

    public static func parse(_ raw: String) throws -> CatalogManifest {
        guard raw.utf8.count <= byteLimit else { throw CatalogSyncError("曲库清单超过大小限制。") }
        let wire = try JSONDecoder().decode(WireManifest.self, from: Data(raw.utf8))
        let version = wire.catalogVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        let covers = wire.coversBaseUrl ?? CatalogOrigin.defaultCoversBase
        guard wire.schemaVersion == 1, (1...128).contains(version.utf16.count), CatalogOrigin.allowedCoversBase(covers) else {
            throw CatalogSyncError("曲库清单版本或曲绘地址无效。")
        }

        var variants: [Int: Int] = [:]
        for (key, base) in wire.variants ?? [:] {
            guard let variant = Int(key), variant > 0, base > 0, variant != base, variants[variant] == nil else {
                throw CatalogSyncError("曲库清单中的异名映射无效。")
            }
            variants[variant] = base
        }
        let files = wire.files
        try files.catalogDb.validate(limit: 16 * 1024 * 1024)
        try files.coverIndex.validate(limit: 2 * 1024 * 1024)
        try files.webCatalog.validate(limit: 8 * 1024 * 1024)
        try files.jacketsFp.validate(limit: 8 * 1024 * 1024)
        return CatalogManifest(schemaVersion: wire.schemaVersion, catalogVersion: version,
                               publishedAt: wire.publishedAt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
                               coversBaseUrl: covers, variants: variants.isEmpty ? SongVariants.defaultMap : variants,
                               catalogDb: files.catalogDb, coverIndex: files.coverIndex,
                               webCatalog: files.webCatalog, jacketsFp: files.jacketsFp)
    }

    private struct WireManifest: Decodable {
        let schemaVersion: Int
        let catalogVersion: String
        let publishedAt: String?
        let coversBaseUrl: String?
        let variants: [String: Int]?
        let files: Files
    }

    private struct Files: Decodable {
        let catalogDb: CatalogFileEntry
        let coverIndex: CatalogFileEntry
        let webCatalog: CatalogFileEntry
        let jacketsFp: CatalogFileEntry
    }
}

struct CatalogSyncError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
