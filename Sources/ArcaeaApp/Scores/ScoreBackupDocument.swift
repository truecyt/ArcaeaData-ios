import ArcaeaCore
import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct ScoreBackupDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let data: Data

    init(data: Data) throws {
        guard data.count <= ScoreBackup.maximumBytes else { throw ScoreStore.StoreError.backupTooLarge }
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw ScoreStore.StoreError.invalidBackup }
        try self.init(data: data)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }

    static func readBounded(from url: URL) throws -> Data {
        try Task.checkCancellation()
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let limit = ScoreBackup.maximumBytes + 1
        var data = Data()
        while data.count < limit {
            try Task.checkCancellation()
            let chunk = try handle.read(upToCount: min(64 * 1_024, limit - data.count)) ?? Data()
            if chunk.isEmpty { break }
            data.append(chunk)
        }
        try Task.checkCancellation()
        guard data.count <= ScoreBackup.maximumBytes else { throw ScoreStore.StoreError.backupTooLarge }
        return data
    }
}
