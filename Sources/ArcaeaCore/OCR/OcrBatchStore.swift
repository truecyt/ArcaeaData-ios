import CryptoKit
import Foundation

public final class OcrBatchStore {
    public static let maximumManifestBytes = 2 * 1024 * 1024
    public static let maximumJSONBytes = 64 * 1024

    public enum Failure: LocalizedError {
        case invalidManifest
        case noActiveBatch
        case activeBatchExists
        case itemLimit
        case totalLimit
        case frozen
        case invalidItem
        case receiptMismatch
        case unsafePath

        public var errorDescription: String? {
            switch self {
            case .invalidManifest: return "批次清单损坏或超过限制，请保留文件后重新导入。"
            case .noActiveBatch: return "当前没有可处理的批次。"
            case .activeBatchExists: return "请先完成或取消当前批次。"
            case .itemLimit: return "每批最多导入 20 张图片。"
            case .totalLimit: return "批次原图及识别图片总量超过 96 MiB。"
            case .frozen: return "批次已冻结或结束，请先核对保存结果。"
            case .invalidItem: return "图片状态或校对内容无效，请重试或重新校对。"
            case .receiptMismatch: return "成绩保存凭据与本批次内容不一致，已停止重放。"
            case .unsafePath: return "批次文件路径无效。"
            }
        }
    }

    public let root: URL
    public let limits: OcrBatchLimits
    private var current: OcrBatch?

    public init(root: URL = FilePaths.ocrBatchesRoot, limits: OcrBatchLimits = .init()) throws {
        guard (1...20).contains(limits.maxItems), (1...OcrImageNormalizer.maxBytes).contains(limits.maxImageBytes),
              (1...(96 * 1024 * 1024)).contains(limits.maxTotalBytes) else { throw Failure.invalidManifest }
        let standardized = root.standardizedFileURL
        if FileManager.default.fileExists(atPath: standardized.path) {
            guard try standardized.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
                throw Failure.unsafePath
            }
        }
        try FileManager.default.createDirectory(at: standardized, withIntermediateDirectories: true)
        self.root = standardized.resolvingSymlinksInPath()
        self.limits = limits
        try FilePaths.excludeFromBackup(self.root)
    }

    public func load() throws -> OcrBatch? {
        if let current { return current }
        let manifest = try rootFile("active.json")
        guard FileManager.default.fileExists(atPath: manifest.path) else { return nil }
        let bytes = try OcrBoundedFile.read(manifest, maximumBytes: Self.maximumManifestBytes)
        var batch = try JSONDecoder().decode(OcrBatch.self, from: bytes)
        try validate(batch)
        if batch.status == .paused || batch.status == .running {
            for index in batch.items.indices where batch.items[index].duplicateOf == nil && batch.items[index].status != .saved {
                let item = batch.items[index]
                let filesValid = try imageFilesValid(item, batchID: batch.id)
                if !filesValid {
                    batch.items[index].status = .failed
                    batch.items[index].confirmedRecord = nil
                    batch.items[index].error = "本机图片缺失或已损坏，请重新选择原图或跳过。"
                } else if item.status == .processing {
                    batch.items[index] = item.pausedAfterProcessing
                }
            }
            if batch.status == .running { batch.status = .paused }
        }
        try persist(batch)
        if batch.status == .saved || batch.status == .cancelled {
            try removeImages(batchID: batch.id)
        } else {
            try removeUnreferencedFiles(batch)
        }
        return current
    }

    @discardableResult
    public func create(now: Date = Date()) throws -> OcrBatch {
        if let existing = try load() {
            guard existing.status == .saved || existing.status == .cancelled else { throw Failure.activeBatchExists }
            try removeImages(batchID: existing.id)
        }
        let batch = OcrBatch(schemaVersion: 1, id: UUID(), createdAt: now, updatedAt: now,
                             status: .paused, items: [], submission: nil)
        try persist(batch)
        return batch
    }

    @discardableResult
    public func append(fileURL: URL, suggestedName: String? = nil, now: Date = Date()) throws -> OcrBatch {
        try append(data: OcrBoundedFile.read(fileURL, maximumBytes: limits.maxImageBytes),
                   suggestedName: suggestedName ?? fileURL.lastPathComponent, now: now)
    }

    @discardableResult
    public func append(data: Data, suggestedName: String, now: Date = Date()) throws -> OcrBatch {
        try autoreleasepool {
            var batch = try editable()
            guard batch.items.count < limits.maxItems else { throw Failure.itemLimit }
            guard data.count <= limits.maxImageBytes else { throw OcrImageNormalizer.ImportError.fileTooLarge }
            let digest = Self.digest(data)
            if let duplicate = batch.items.first(where: { $0.sourceDigest == digest && $0.duplicateOf == nil }) {
                batch.items.append(OcrBatchItem(
                    id: UUID(), sourceDigest: digest, imageDigest: duplicate.imageDigest,
                    imagePath: duplicate.imagePath, sourcePath: duplicate.sourcePath, fileName: duplicate.fileName,
                    sourceByteCount: duplicate.sourceByteCount, byteCount: duplicate.byteCount,
                    pixelWidth: duplicate.pixelWidth, pixelHeight: duplicate.pixelHeight, duplicateOf: duplicate.id,
                    status: .skipped, boxes: duplicate.boxes, readingJSON: nil, draftJSON: nil,
                    diagnostics: "", error: "重复图片，已跳过。", confirmedRecord: nil
                ))
                batch.updatedAt = now
                try persist(batch)
                return batch
            }
            guard data.count <= limits.maxTotalBytes - batch.totalBytes else { throw Failure.totalLimit }
            let directory = try batchDirectory(batch.id, create: true)
            let imported = try OcrImageNormalizer().importImage(
                data: data, suggestedName: suggestedName, cacheDir: directory, now: now, removeExpired: false
            )
            var createdFiles = [imported.fileURL]
            do {
                let normalized = try OcrBoundedFile.read(imported.fileURL, maximumBytes: limits.maxImageBytes)
                let normalizedDigest = Self.digest(normalized)
                let sourcePath: String
                if digest == normalizedDigest {
                    sourcePath = imported.fileURL.lastPathComponent
                } else {
                    sourcePath = "\(UUID().uuidString).source"
                    let source = try batchFile(sourcePath, batchID: batch.id)
                    createdFiles.append(source)
                    try data.write(to: source, options: .atomic)
                }
                batch.items.append(OcrBatchItem(
                    id: UUID(), sourceDigest: digest, imageDigest: normalizedDigest,
                    imagePath: imported.fileURL.lastPathComponent, sourcePath: sourcePath, fileName: imported.fileName,
                    sourceByteCount: data.count, byteCount: imported.byteCount, pixelWidth: imported.pixelWidth,
                    pixelHeight: imported.pixelHeight, duplicateOf: nil, status: .ready,
                    boxes: OcrRegionBox.defaultBoxes(width: imported.pixelWidth, height: imported.pixelHeight),
                    readingJSON: nil, draftJSON: nil, diagnostics: "", error: nil, confirmedRecord: nil
                ))
                guard batch.totalBytes <= limits.maxTotalBytes else { throw Failure.totalLimit }
                batch.updatedAt = now
                try persist(batch)
                return batch
            } catch {
                for file in createdFiles { try? FileManager.default.removeItem(at: file) }
                throw error
            }
        }
    }

    @discardableResult
    public func saveItem(_ item: OcrBatchItem, now: Date = Date()) throws -> OcrBatch {
        var batch = try editable()
        guard let index = batch.items.firstIndex(where: { $0.id == item.id }) else { throw Failure.invalidItem }
        let previous = batch.items[index]
        if item.status == .confirmed, item.confirmedRecord != previous.confirmedRecord,
           item.confirmedRecord?.hasValidExplicitPlays == false { throw Failure.invalidItem }
        guard previous.status != .saved, item.imagePath == previous.imagePath, item.sourcePath == previous.sourcePath,
              item.sourceDigest == previous.sourceDigest, item.imageDigest == previous.imageDigest,
              item.fileName == previous.fileName, item.sourceByteCount == previous.sourceByteCount,
              item.byteCount == previous.byteCount, item.pixelWidth == previous.pixelWidth,
              item.pixelHeight == previous.pixelHeight, item.duplicateOf == previous.duplicateOf,
              item.status != .saved, item.duplicateOf == nil || item.status == .skipped else { throw Failure.invalidItem }
        guard item.status != .processing || !batch.items.contains(where: { $0.id != item.id && $0.status == .processing }) else {
            throw Failure.invalidItem
        }
        batch.items[index] = item
        batch.items[index].diagnostics = OcrDiagnostics.clampLog(item.diagnostics)
        batch.items[index].boxes = item.boxes.mapValues { $0.clamped() }
        let edited = item.draftJSON != previous.draftJSON || item.readingJSON != previous.readingJSON ||
            batch.items[index].boxes != previous.boxes
        if previous.status == .confirmed && item.status == .confirmed && edited && item.confirmedRecord == previous.confirmedRecord {
            batch.items[index].status = .review
            batch.items[index].confirmedRecord = nil
        } else if item.status != .confirmed && (item.status != .review || edited || item.confirmedRecord != previous.confirmedRecord) {
            batch.items[index].confirmedRecord = nil
        }
        batch.updatedAt = now
        if item.status == .skipped { return try persistAfterDiscard(batch) }
        try persist(batch)
        return batch
    }

    @discardableResult
    public func select(batchID: UUID, itemID: UUID, selected: Bool, record: ScoreRecord? = nil) throws -> OcrBatch {
        var batch = try editable()
        guard batch.id == batchID, let index = batch.items.firstIndex(where: { $0.id == itemID }),
              batch.items[index].status == .confirmed || batch.items[index].status == .review else { throw Failure.invalidItem }
        if selected {
            guard batch.items[index].regionsRequireReview != true,
                  let accepted = record ?? batch.items[index].confirmedRecord, accepted.hasValidExplicitPlays else { throw Failure.invalidItem }
            batch.items[index].confirmedRecord = accepted
        }
        batch.items[index].status = selected ? .confirmed : .review
        batch.updatedAt = Date()
        try persist(batch)
        return batch
    }

    @discardableResult
    public func setRunning(_ running: Bool, now: Date = Date()) throws -> OcrBatch {
        var batch = try editable()
        batch.status = running ? .running : .paused
        if !running {
            for index in batch.items.indices where batch.items[index].status == .processing {
                batch.items[index] = batch.items[index].pausedAfterProcessing
            }
        }
        batch.updatedAt = now
        try persist(batch)
        return batch
    }

    @discardableResult
    public func retry(itemID: UUID) throws -> OcrBatch {
        var batch = try editable()
        guard let index = batch.items.firstIndex(where: { $0.id == itemID }), batch.items[index].duplicateOf == nil,
              batch.items[index].status != .processing, batch.items[index].status != .saved else { throw Failure.invalidItem }
        guard try imageFilesValid(batch.items[index], batchID: batch.id) else { throw Failure.invalidItem }
        batch.items[index].status = .ready
        batch.items[index].error = nil
        batch.items[index].confirmedRecord = nil
        batch.updatedAt = Date()
        try persist(batch)
        return batch
    }

    @discardableResult
    public func skip(itemID: UUID) throws -> OcrBatch {
        var batch = try editable()
        guard let index = batch.items.firstIndex(where: { $0.id == itemID }), batch.items[index].status != .saved else {
            throw Failure.invalidItem
        }
        batch.items[index].status = .skipped
        batch.items[index].confirmedRecord = nil
        batch.updatedAt = Date()
        return try persistAfterDiscard(batch)
    }

    public func imageURL(itemID: UUID) throws -> URL {
        guard let batch = try load(), let item = batch.items.first(where: { $0.id == itemID }) else {
            throw Failure.invalidItem
        }
        return try batchFile(item.imagePath, batchID: batch.id)
    }

    @discardableResult
    public func remove(itemID: UUID) throws -> OcrBatch {
        var batch = try editable()
        guard let item = batch.items.first(where: { $0.id == itemID }), item.status != .processing, item.status != .saved else {
            throw Failure.invalidItem
        }
        batch.items.removeAll { $0.id == itemID || $0.duplicateOf == itemID }
        batch.updatedAt = Date()
        return try persistAfterDiscard(batch)
    }

    private func persistAfterDiscard(_ updated: OcrBatch) throws -> OcrBatch {
        var batch = updated
        if batch.items.contains(where: { $0.status == .saved }) && batch.items.allSatisfy({ $0.status == .saved || $0.status == .skipped }) {
            batch.status = .saved
        }
        try persist(batch)
        if batch.status == .saved { try removeImages(batchID: batch.id) }
        else { try removeUnreferencedFiles(batch) }
        return batch
    }

    public func importedImage(itemID: UUID) throws -> OcrImportedImage {
        guard let batch = try load(), let item = batch.items.first(where: { $0.id == itemID }) else {
            throw Failure.invalidItem
        }
        return try OcrImportedImage(fileURL: batchFile(item.imagePath, batchID: batch.id), fileName: item.fileName,
                                   byteCount: item.byteCount, pixelWidth: item.pixelWidth, pixelHeight: item.pixelHeight)
    }

    @discardableResult
    public func restoreImage(itemID: UUID, data: Data, now: Date = Date()) throws -> OcrBatch {
        try autoreleasepool {
            var batch = try editable()
            guard let index = batch.items.firstIndex(where: { $0.id == itemID }),
                  batch.items[index].duplicateOf == nil, batch.items[index].status != .processing, batch.items[index].status != .saved,
                  data.count <= limits.maxImageBytes, Self.digest(data) == batch.items[index].sourceDigest else {
                throw Failure.invalidItem
            }
            let previous = batch.items[index]
            let directory = try batchDirectory(batch.id, create: true)
            let imported = try OcrImageNormalizer().importImage(data: data, suggestedName: previous.fileName,
                                                               cacheDir: directory, now: now, removeExpired: false)
            var created = [imported.fileURL]
            do {
                let normalized = try OcrBoundedFile.read(imported.fileURL, maximumBytes: limits.maxImageBytes)
                let normalizedDigest = Self.digest(normalized)
                let sourcePath: String
                if normalizedDigest == previous.sourceDigest {
                    sourcePath = imported.fileURL.lastPathComponent
                } else {
                    sourcePath = "\(UUID().uuidString).source"
                    let source = try batchFile(sourcePath, batchID: batch.id)
                    created.append(source)
                    try data.write(to: source, options: .atomic)
                }
                let replacement = OcrBatchItem(
                    id: previous.id, sourceDigest: previous.sourceDigest, imageDigest: normalizedDigest,
                    imagePath: imported.fileURL.lastPathComponent, sourcePath: sourcePath, fileName: imported.fileName,
                    sourceByteCount: data.count, byteCount: imported.byteCount, pixelWidth: imported.pixelWidth,
                    pixelHeight: imported.pixelHeight, duplicateOf: nil, status: previous.draft != nil || previous.reading != nil ? .review : .ready,
                    boxes: previous.boxes, readingJSON: previous.readingJSON, draftJSON: previous.draftJSON,
                    diagnostics: previous.diagnostics, error: previous.regionReviewMessage, confirmedRecord: nil,
                    regionsRequireReview: previous.regionsRequireReview
                )
                batch.items[index] = replacement
                for duplicateIndex in batch.items.indices where batch.items[duplicateIndex].duplicateOf == previous.id {
                    let duplicate = batch.items[duplicateIndex]
                    batch.items[duplicateIndex] = OcrBatchItem(
                        id: duplicate.id, sourceDigest: replacement.sourceDigest, imageDigest: replacement.imageDigest,
                        imagePath: replacement.imagePath, sourcePath: replacement.sourcePath, fileName: replacement.fileName,
                        sourceByteCount: replacement.sourceByteCount, byteCount: replacement.byteCount,
                        pixelWidth: replacement.pixelWidth, pixelHeight: replacement.pixelHeight, duplicateOf: previous.id,
                        status: .skipped, boxes: duplicate.boxes, readingJSON: nil, draftJSON: nil,
                        diagnostics: duplicate.diagnostics, error: duplicate.error, confirmedRecord: nil
                    )
                }
                batch.updatedAt = now
                try persist(batch)
            } catch {
                for file in created { try? FileManager.default.removeItem(at: file) }
                throw error
            }
            try removeUnreferencedFiles(batch)
            return batch
        }
    }

    public func freezeConfirmation() throws -> OcrBatchSubmission {
        let batch = try editable()
        guard batch.items.allSatisfy({ $0.status == .confirmed || $0.status == .skipped || $0.status == .saved }) else {
            throw Failure.invalidItem
        }
        let items = batch.items.filter { $0.status == .confirmed }
        return try freeze(batch, items: items, legacyReceipt: !batch.items.contains { $0.status == .saved })
    }

    public func freezeConfirmation(batchID: UUID, itemIDs: Set<UUID>) throws -> OcrBatchSubmission {
        let batch = try editable()
        let items = batch.items.filter { itemIDs.contains($0.id) }
        guard batch.id == batchID, !itemIDs.isEmpty, items.count == itemIDs.count,
              items.allSatisfy({ $0.status == .confirmed }), !batch.items.contains(where: { $0.status == .processing }) else {
            throw Failure.invalidItem
        }
        return try freeze(batch, items: items, legacyReceipt: false)
    }

    private func freeze(_ currentBatch: OcrBatch, items: [OcrBatchItem], legacyReceipt: Bool) throws -> OcrBatchSubmission {
        var batch = currentBatch
        let records = items.compactMap(\.confirmedRecord)
        guard records.count == items.count else { throw Failure.invalidItem }
        let submission = try OcrBatchSubmission(batchID: batch.id, submissionID: legacyReceipt ? nil : UUID(),
                                               itemIDs: legacyReceipt ? nil : items.map(\.id), records: records,
                                               contentFingerprint: ScoreStore.batchFingerprint(records: records))
        batch.submission = submission
        batch.status = .submitting
        batch.updatedAt = Date()
        try persist(batch)
        return submission
    }

    @discardableResult
    public func reconcileReceipt(scoreStore: ScoreStore) throws -> Bool {
        guard var batch = try load() else { return false }
        guard let receipt = try scoreStore.batchReceipt(id: batch.submission?.receiptID ?? batch.id) else { return false }
        guard let submission = batch.submission, receipt.contentFingerprint == submission.contentFingerprint else {
            throw Failure.receiptMismatch
        }
        if batch.status == .saved {
            try removeImages(batchID: batch.id)
            return true
        }
        let ids = submission.itemIDs.map { Set($0) }
        for index in batch.items.indices where batch.items[index].status == .confirmed && (ids?.contains(batch.items[index].id) ?? true) {
            batch.items[index].status = .saved
        }
        let finished = batch.items.allSatisfy { $0.status == .saved || $0.status == .skipped }
        batch.status = finished ? .saved : .paused
        if !finished { batch.submission = nil }
        batch.updatedAt = Date()
        try persist(batch)
        if finished { try removeImages(batchID: batch.id) }
        return true
    }

    @discardableResult
    public func resumeReview(scoreStore: ScoreStore) throws -> OcrBatch {
        guard var batch = try load(), batch.status == .submitting, let submission = batch.submission else { throw Failure.frozen }
        guard try scoreStore.batchReceipt(id: submission.receiptID) == nil else {
            _ = try reconcileReceipt(scoreStore: scoreStore)
            throw Failure.frozen
        }
        batch.status = .paused
        batch.submission = nil
        for index in batch.items.indices where batch.items[index].duplicateOf == nil && batch.items[index].status != .saved {
            if try !imageFilesValid(batch.items[index], batchID: batch.id) {
                batch.items[index].status = .failed
                batch.items[index].confirmedRecord = nil
                batch.items[index].error = "本机图片缺失或已损坏，请重新选择原图或跳过。"
            }
        }
        batch.updatedAt = Date()
        try persist(batch)
        return batch
    }

    @discardableResult
    public func cancel() throws -> OcrBatch {
        var batch = try editable()
        batch.status = .cancelled
        batch.updatedAt = Date()
        try persist(batch)
        try removeImages(batchID: batch.id)
        return batch
    }

    private func editable() throws -> OcrBatch {
        guard let batch = try load() else { throw Failure.noActiveBatch }
        guard batch.status == .paused || batch.status == .running, batch.submission == nil else { throw Failure.frozen }
        return batch
    }

    private func persist(_ batch: OcrBatch) throws {
        try validate(batch)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(batch)
        guard bytes.count <= Self.maximumManifestBytes else { throw Failure.invalidManifest }
        try bytes.write(to: rootFile("active.json"), options: .atomic)
        current = batch
    }

    private func validate(_ batch: OcrBatch) throws {
        guard batch.schemaVersion == 1, batch.items.count <= limits.maxItems,
              Set(batch.items.map(\.id)).count == batch.items.count,
              batch.createdAt.timeIntervalSince1970.isFinite, batch.updatedAt.timeIntervalSince1970.isFinite else {
            throw Failure.invalidManifest
        }
        for item in batch.items {
            guard item.byteCount > 0, item.byteCount <= limits.maxImageBytes,
                  item.sourceByteCount > 0, item.sourceByteCount <= limits.maxImageBytes,
                  (1...OcrImageNormalizer.maxPixelEdge).contains(item.pixelWidth),
                  (1...OcrImageNormalizer.maxPixelEdge).contains(item.pixelHeight),
                  item.pixelWidth <= OcrImageNormalizer.maxPixelCount / item.pixelHeight,
                  Self.isDigest(item.sourceDigest), Self.isDigest(item.imageDigest), item.fileName.utf8.count <= 256,
                  item.diagnostics.utf16.count <= OcrDiagnostics.maxLogChars, (item.error?.utf8.count ?? 0) <= 4096,
                  item.boxes.count == OcrRegionKind.allCases.count,
                  item.boxes.values.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.w.isFinite && $0.h.isFinite && $0 == $0.clamped() }),
                  (item.readingJSON?.utf8.count ?? 0) <= Self.maximumJSONBytes,
                  (item.draftJSON?.utf8.count ?? 0) <= Self.maximumJSONBytes,
                  item.readingJSON == nil || item.reading != nil, item.draftJSON == nil || item.draft != nil,
                  (item.status != .confirmed && item.status != .saved) || item.confirmedRecord != nil,
                  item.confirmedRecord?.isValid != false else { throw Failure.invalidManifest }
            _ = try batchFile(item.imagePath, batchID: batch.id)
            _ = try batchFile(item.sourcePath, batchID: batch.id)
            if let duplicateID = item.duplicateOf {
                guard item.status == .skipped,
                      let original = batch.items.first(where: { $0.id == duplicateID && $0.duplicateOf == nil }),
                      original.sourceDigest == item.sourceDigest, original.imagePath == item.imagePath,
                      original.sourcePath == item.sourcePath, original.byteCount == item.byteCount,
                      original.sourceByteCount == item.sourceByteCount else { throw Failure.invalidManifest }
            }
        }
        guard batch.totalBytes <= limits.maxTotalBytes,
              batch.items.filter({ $0.status == .processing }).count <= 1 else { throw Failure.invalidManifest }
        if batch.status == .saved, !batch.items.allSatisfy({ $0.status == .saved || $0.status == .skipped }) {
            throw Failure.invalidManifest
        }
        if let submission = batch.submission {
            guard batch.status == .submitting || batch.status == .saved, submission.batchID == batch.id else {
                throw Failure.invalidManifest
            }
            let status: OcrBatchItemStatus = batch.status == .saved ? .saved : .confirmed
            let rows: [OcrBatchItem]
            if let ids = submission.itemIDs {
                let selected = Set(ids)
                rows = batch.items.filter { selected.contains($0.id) }
                guard submission.submissionID != nil, submission.receiptID != batch.id, !ids.isEmpty,
                      rows.map(\.id) == ids, rows.allSatisfy({ $0.status == status }) else { throw Failure.invalidManifest }
            } else {
                guard submission.submissionID == nil, batch.items.allSatisfy({ $0.status == status || $0.status == .skipped }) else {
                    throw Failure.invalidManifest
                }
                rows = batch.items.filter { $0.status == status }
            }
            guard rows.count == submission.records.count, rows.compactMap(\.confirmedRecord) == submission.records,
                  submission.contentFingerprint == (try ScoreStore.batchFingerprint(records: submission.records)) else {
                throw Failure.invalidManifest
            }
        } else if batch.status == .submitting || (batch.status == .saved && !batch.items.contains { $0.status == .saved }) {
            throw Failure.invalidManifest
        }
    }

    private func imageFilesValid(_ item: OcrBatchItem, batchID: UUID) throws -> Bool {
        try autoreleasepool {
            for (path, count, digest) in [(item.imagePath, item.byteCount, item.imageDigest),
                                           (item.sourcePath, item.sourceByteCount, item.sourceDigest)] {
                let file = try batchFile(path, batchID: batchID)
                guard FileManager.default.fileExists(atPath: file.path),
                      let data = try? OcrBoundedFile.read(file, maximumBytes: limits.maxImageBytes),
                      data.count == count, Self.digest(data) == digest else { return false }
            }
            return true
        }
    }

    private func batchDirectory(_ id: UUID, create: Bool = false) throws -> URL {
        let directory = try rootFile(id.uuidString)
        if let attributes = try? FileManager.default.attributesOfItem(atPath: directory.path) {
            guard attributes[.type] as? FileAttributeType == .typeDirectory else { throw Failure.unsafePath }
        } else if create {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        }
        return directory
    }

    private func batchFile(_ filename: String, batchID: UUID) throws -> URL {
        let directory = try batchDirectory(batchID)
        return try checkedFile(filename, in: directory)
    }

    private func rootFile(_ filename: String) throws -> URL {
        try checkedFile(filename, in: root)
    }

    private func checkedFile(_ filename: String, in directory: URL) throws -> URL {
        for parent in [root, directory] {
            if let attributes = try? FileManager.default.attributesOfItem(atPath: parent.path) {
                guard attributes[.type] as? FileAttributeType == .typeDirectory else { throw Failure.unsafePath }
            }
        }
        guard !filename.isEmpty, filename.utf8.count <= 255,
              filename != ".", filename != "..", !filename.contains("/"), !filename.contains("\\"),
              !filename.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw Failure.unsafePath
        }
        let file = directory.appendingPathComponent(filename).standardizedFileURL
        guard file.path.hasPrefix(root.path + "/"),
              file.deletingLastPathComponent().path == directory.standardizedFileURL.path else { throw Failure.unsafePath }
        if let attributes = try? FileManager.default.attributesOfItem(atPath: file.path) {
            guard attributes[.type] as? FileAttributeType != .typeSymbolicLink else { throw Failure.unsafePath }
        }
        return file
    }

    private func removeImages(batchID: UUID) throws {
        let directory = try batchDirectory(batchID)
        if FileManager.default.fileExists(atPath: directory.path) { try FileManager.default.removeItem(at: directory) }
    }

    private func removeUnreferencedFiles(_ batch: OcrBatch) throws {
        let directory = try batchDirectory(batch.id)
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        let referenced = Set(batch.items.flatMap { [$0.imagePath, $0.sourcePath] })
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]) {
            guard !referenced.contains(file.lastPathComponent) else { continue }
            let checked = try batchFile(file.lastPathComponent, batchID: batch.id)
            let values = try checked.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else { throw Failure.unsafePath }
            try FileManager.default.removeItem(at: checked)
        }
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func isDigest(_ string: String) -> Bool {
        string.utf8.count == 64 && string.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}
