import Foundation

public struct OcrBatchLimits: Equatable, Sendable {
    public let maxItems: Int
    public let maxImageBytes: Int
    public let maxTotalBytes: Int

    public init(maxItems: Int = 20, maxImageBytes: Int = 16 * 1024 * 1024,
                maxTotalBytes: Int = 96 * 1024 * 1024) {
        self.maxItems = maxItems
        self.maxImageBytes = maxImageBytes
        self.maxTotalBytes = maxTotalBytes
    }
}

public enum OcrBatchStatus: String, Codable, Sendable {
    case paused, running, submitting, saved, cancelled
}

public enum OcrBatchItemStatus: String, Codable, Sendable {
    case ready, processing, review, confirmed, skipped, failed, saved
}

public struct OcrBatchItem: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public let sourceDigest: String
    public let imageDigest: String
    public var imagePath: String
    public let sourcePath: String
    public let fileName: String
    public let sourceByteCount: Int
    public let byteCount: Int
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let duplicateOf: UUID?
    public var status: OcrBatchItemStatus
    public var boxes: [OcrRegionKind: OcrRegionBox]
    public var readingJSON: String?
    public var draftJSON: String?
    public var diagnostics: String
    public var error: String?
    public var confirmedRecord: ScoreRecord?
    public var regionsRequireReview: Bool?

    public var regionReviewMessage: String? {
        regionsRequireReview == true ? "框位已调整，请重新识别或对照原图校对后再勾选。" : nil
    }

    public var pausedAfterProcessing: Self {
        guard status == .processing else { return self }
        var paused = self
        paused.status = draftJSON != nil || readingJSON != nil ? .review : .ready
        return paused
    }

    public var reading: OcrReading? {
        get {
            guard let readingJSON,
                  let json = try? JSONSerialization.jsonObject(with: Data(readingJSON.utf8)) as? [String: Any] else { return nil }
            return try? OcrReading.read(json: json)
        }
        set { readingJSON = newValue.flatMap { Self.jsonString($0.toJson()) } }
    }

    public var draft: OcrReturnState? {
        get { OcrReturnState.fromJson(draftJSON) }
        set { draftJSON = newValue.flatMap { Self.jsonString($0.toJson()) } }
    }

    private static func jsonString(_ value: [String: Any]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

public struct OcrBatchSubmission: Codable, Equatable, Sendable {
    public let batchID: UUID
    public let submissionID: UUID?
    public let itemIDs: [UUID]?
    public let records: [ScoreRecord]
    public let contentFingerprint: String

    public var receiptID: UUID { submissionID ?? batchID }
}

public struct OcrBatch: Codable, Equatable, Sendable, Identifiable {
    public let schemaVersion: Int
    public let id: UUID
    public let createdAt: Date
    public var updatedAt: Date
    public var status: OcrBatchStatus
    public var items: [OcrBatchItem]
    public var submission: OcrBatchSubmission?

    public var totalBytes: Int {
        items.filter { $0.duplicateOf == nil }.reduce(0) {
            $0 + $1.byteCount + ($1.sourcePath == $1.imagePath ? 0 : $1.sourceByteCount)
        }
    }
}
