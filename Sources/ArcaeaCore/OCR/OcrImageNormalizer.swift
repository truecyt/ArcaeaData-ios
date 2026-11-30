import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public struct OcrImportedImage: Equatable, Sendable {
    public let fileURL: URL
    public let fileName: String
    public let byteCount: Int
    public let pixelWidth: Int
    public let pixelHeight: Int

    public init(fileURL: URL, fileName: String, byteCount: Int, pixelWidth: Int, pixelHeight: Int) {
        self.fileURL = fileURL
        self.fileName = fileName
        self.byteCount = byteCount
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }
}

public struct OcrImageNormalizer: Sendable {
    public static let maxBytes = 16 * 1024 * 1024
    public static let maxDisplayEdge = 2400
    public static let maxPixelCount = 24_000_000
    public static let maxPixelEdge = 16_384

    public enum ImportError: LocalizedError {
        case fileTooLarge
        case invalidImage
        case encodingFailed
        case tooManyPixels

        public var errorDescription: String? {
            switch self {
            case .fileTooLarge: return "The image exceeds the 16 MB import limit."
            case .invalidImage: return "The selected file is not a complete, supported image."
            case .encodingFailed: return "The image could not be normalized for recognition."
            case .tooManyPixels: return "The image exceeds the 24 megapixel or 16384 pixel edge import limit."
            }
        }
    }

    public init() {}

    public func importImage(data: Data, suggestedName: String, cacheDir: URL, now: Date,
                            removeExpired: Bool = true) throws -> OcrImportedImage {
        guard data.count <= Self.maxBytes else { throw ImportError.fileTooLarge }
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        try? FilePaths.excludeFromBackup(cacheDir)
        if removeExpired { try removeExpiredFiles(in: cacheDir, now: now) }

        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions),
              CGImageSourceGetStatus(source) == .statusComplete, CGImageSourceGetCount(source) > 0,
              let imageType = CGImageSourceGetType(source),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0 else { throw ImportError.invalidImage }
        guard width <= Self.maxPixelEdge, height <= Self.maxPixelEdge,
              width <= Self.maxPixelCount / height else { throw ImportError.tooManyPixels }

        let sourceType = imageType as String
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let swapsDimensions = (5...8).contains(orientation)
        let pixelWidth = swapsDimensions ? height : width
        let pixelHeight = swapsDimensions ? width : height
        var output = data
        var suffix = sourceType == UTType.png.identifier ? "png" : "jpg"

        if orientation != 1 || (sourceType != UTType.jpeg.identifier && sourceType != UTType.png.identifier) {
            let options = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(width, height),
                kCGImageSourceShouldCacheImmediately: true
            ] as CFDictionary
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options),
                  image.width == pixelWidth, image.height == pixelHeight,
                  CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { throw ImportError.invalidImage }
            let alpha = image.alphaInfo
            let hasAlpha = alpha == .first || alpha == .last || alpha == .premultipliedFirst || alpha == .premultipliedLast
            let usePNG = sourceType == UTType.png.identifier || hasAlpha
            suffix = usePNG ? "png" : "jpg"
            output = try encode(image, type: usePNG ? UTType.png.identifier : UTType.jpeg.identifier)
        } else {
            guard CGImageSourceCreateImageAtIndex(source, 0, sourceOptions) != nil,
                  CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { throw ImportError.invalidImage }
        }

        guard output.count <= Self.maxBytes else { throw ImportError.fileTooLarge }
        let filename = safeFilename(suggestedName, suffix: suffix)
        let file = cacheDir.appendingPathComponent("\(UUID().uuidString)-\(filename)", isDirectory: false)
        do {
            try output.write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
        return OcrImportedImage(
            fileURL: file, fileName: filename, byteCount: output.count,
            pixelWidth: pixelWidth, pixelHeight: pixelHeight
        )
    }

    public func decodeDisplayCGImage(from url: URL, maxEdge: Int = 2400) -> CGImage? {
        guard maxEdge > 0,
              let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetStatus(source) == .statusComplete else { return nil }
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: min(maxEdge, Self.maxDisplayEdge),
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options)
    }

    private func encode(_ image: CGImage, type: String) throws -> Data {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output as CFMutableData, type as CFString, 1, nil) else {
            throw ImportError.encodingFailed
        }
        var properties: [CFString: Any] = [kCGImagePropertyOrientation: 1]
        if type == UTType.jpeg.identifier { properties[kCGImageDestinationLossyCompressionQuality] = 0.95 }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw ImportError.encodingFailed }
        return output as Data
    }

    private func safeFilename(_ suggestedName: String, suffix: String) -> String {
        let basename = (suggestedName.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent
        let stem = (basename as NSString).deletingPathExtension
        let invalid = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/\\:"))
        let cleaned = stem.components(separatedBy: invalid).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        var name = String(cleaned.prefix(80))
        while name.utf8.count > 160 { name.removeLast() }
        if name.isEmpty { name = "image" }
        return "\(name).\(suffix)"
    }

    private func removeExpiredFiles(in directory: URL, now: Date) throws {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]
        let files = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: Array(keys), options: []
        )
        let cutoff = now.addingTimeInterval(-24 * 60 * 60)
        for file in files {
            guard let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true,
                  values.isSymbolicLink != true, let modified = values.contentModificationDate,
                  modified < cutoff else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }
}
