import CryptoKit
import Darwin
import Foundation

/// Readers hold the same lock as activation until every member of their snapshot has been read.
struct CatalogPackageStore {
    private static let lock = NSLock()
    let root: URL
    var staging: URL { root.appendingPathComponent("staging", isDirectory: true) }
    private var blobs: URL { root.appendingPathComponent("blobs", isDirectory: true) }
    private var activeFile: URL { root.appendingPathComponent("active-manifest.json") }

    struct Contents {
        let snapshot: CatalogSnapshot
        let webCatalog: Data
        let jacketsFp: Data
    }

    struct Active {
        let manifest: CatalogManifest
        let manifestHash: String
        let contents: Contents
    }

    func prepare() throws {
        for directory in [root, blobs, staging] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try FilePaths.excludeFromBackup(directory)
        }
        for item in try FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil) {
            try FileManager.default.removeItem(at: item)
        }
    }

    func blob(_ entry: CatalogFileEntry) -> URL { blobs.appendingPathComponent(entry.sha256) }

    func readActive() -> Active? {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        do {
            let size = try activeFile.resourceValues(forKeys: [.fileSizeKey]).fileSize
            guard let size, (1...CatalogManifestParser.byteLimit).contains(size) else { return nil }
            let data = try Data(contentsOf: activeFile)
            guard let raw = String(data: data, encoding: .utf8) else { return nil }
            let manifest = try CatalogManifestParser.parse(raw)
            guard manifest.entries.allSatisfy({ verifies(blob($0), against: $0) }) else { return nil }
            let contents = try readContents(of: manifest, locate: blob)
            return Active(manifest: manifest, manifestHash: Self.hash(data), contents: contents)
        } catch {
            return nil
        }
    }

    func verifies(_ url: URL, against entry: CatalogFileEntry) -> Bool {
        do {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true, values.fileSize == entry.bytes else { return false }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            var digest = SHA256()
            var count = 0
            while let chunk = try file.read(upToCount: 64 * 1024), !chunk.isEmpty {
                count += chunk.count
                guard count <= entry.bytes else { return false }
                digest.update(data: chunk)
            }
            return count == entry.bytes && Self.hex(digest.finalize()) == entry.sha256
        } catch {
            return false
        }
    }

    func readContents(of manifest: CatalogManifest, locate: (CatalogFileEntry) -> URL) throws -> Contents {
        let songs = try CatalogDatabase.verifiedSongs(from: locate(manifest.catalogDb), variants: manifest.variants)
        let index = try String(contentsOf: locate(manifest.coverIndex), encoding: .utf8)
        let covers = try CoverIndex.read(lines: index.components(separatedBy: .newlines), baseUrl: manifest.coversBaseUrl)
        let web = try Data(contentsOf: locate(manifest.webCatalog))
        guard let object = try JSONSerialization.jsonObject(with: web) as? [String: Any],
              let version = object["version"] as? String, !version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let webSongs = object["songs"] as? [Any], !webSongs.isEmpty else {
            throw CatalogSyncError("网页曲库的版本或曲目列表无效。")
        }
        let fingerprints = try Data(contentsOf: locate(manifest.jacketsFp))
        _ = try JSONSerialization.jsonObject(with: fingerprints)
        let snapshot = CatalogSnapshot(songs: songs, covers: covers, version: manifest.catalogVersion,
                                       synced: true, publishedAt: manifest.publishedAt.isEmpty ? nil : manifest.publishedAt,
                                       webCatalogData: web, jacketsFpData: fingerprints)
        return Contents(snapshot: snapshot, webCatalog: web, jacketsFp: fingerprints)
    }

    func activate(_ manifest: CatalogManifest, raw: Data, staged: [String: URL], previous: CatalogManifest?) throws {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        for (hash, source) in staged {
            // Same-volume rename also repairs a damaged blob without exposing a partially written file.
            let target = blobs.appendingPathComponent(hash)
            guard rename(source.path, target.path) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }
        try raw.write(to: activeFile, options: .atomic)
        // The root already excludes all descendants. Preserve the flag on each new manifest inode too.
        try? FilePaths.excludeFromBackup(activeFile)
        // A repair can leave the preceding generation on disk without a readable active package.
        // The next upgrade from a healthy generation can prune these blobs safely.
        guard let previous else { return }
        let keep = Set((manifest.entries + previous.entries).map(\.sha256))
        if let files = try? FileManager.default.contentsOfDirectory(at: blobs, includingPropertiesForKeys: nil) {
            for file in files where !keep.contains(file.lastPathComponent) {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    static func hash(_ data: Data) -> String { hex(SHA256.hash(data: data)) }

    static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}
