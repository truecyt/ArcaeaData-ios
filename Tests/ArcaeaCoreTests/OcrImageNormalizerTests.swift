import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import ArcaeaCore

final class OcrImageNormalizerTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testRejectsFilesOver16MB() throws {
        let directory = try temporaryDirectory()
        let data = Data(repeating: 0, count: 16 * 1024 * 1024 + 1)

        XCTAssertThrowsError(try OcrImageNormalizer().importImage(
            data: data, suggestedName: "oversized.jpg", cacheDir: directory, now: now
        ))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    func testExifRotatedImageNormalizedToUpright() throws {
        let directory = try temporaryDirectory()
        let data = try imageData(width: 40, height: 20, orientation: 6)
        let imported = try OcrImageNormalizer().importImage(
            data: data, suggestedName: "rotated.jpg", cacheDir: directory, now: now
        )

        XCTAssertEqual(imported.pixelWidth, 20)
        XCTAssertEqual(imported.pixelHeight, 40)
        let output = try Data(contentsOf: imported.fileURL)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(output as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertEqual(image.width, 20)
        XCTAssertEqual(image.height, 40)
        XCTAssertEqual((properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue, 1)
        XCTAssertEqual(imported.byteCount, output.count)
        XCTAssertEqual(imported.fileURL.pathExtension, "jpg")
    }

    func testDecodeDisplayCappedAt2400px() throws {
        let directory = try temporaryDirectory()
        let data = try imageData(width: 4800, height: 2400)
        let normalizer = OcrImageNormalizer()
        let imported = try normalizer.importImage(
            data: data, suggestedName: "large.jpg", cacheDir: directory, now: now
        )

        XCTAssertEqual(imported.pixelWidth, 4800)
        XCTAssertEqual(imported.pixelHeight, 2400)
        let display = try XCTUnwrap(normalizer.decodeDisplayCGImage(from: imported.fileURL))
        XCTAssertEqual(display.width, 2400)
        XCTAssertEqual(display.height, 1200)
        let recognitionSource = try XCTUnwrap(CGImageSourceCreateWithURL(imported.fileURL as CFURL, nil))
        let recognition = try XCTUnwrap(CGImageSourceCreateImageAtIndex(recognitionSource, 0, nil))
        XCTAssertEqual(recognition.width, 4800)
        XCTAssertEqual(recognition.height, 2400)
    }

    func testRotatedRecognitionImageKeepsItsFullResolution() throws {
        let directory = try temporaryDirectory()
        let data = try imageData(width: 3000, height: 1000, orientation: 6)
        let normalizer = OcrImageNormalizer()
        let imported = try normalizer.importImage(
            data: data, suggestedName: "large-rotated.jpg", cacheDir: directory, now: now
        )

        XCTAssertEqual(imported.pixelWidth, 1000)
        XCTAssertEqual(imported.pixelHeight, 3000)
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(imported.fileURL as CFURL, nil))
        let recognition = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(recognition.width, 1000)
        XCTAssertEqual(recognition.height, 3000)
        let display = try XCTUnwrap(normalizer.decodeDisplayCGImage(from: imported.fileURL))
        XCTAssertEqual(display.width, 800)
        XCTAssertEqual(display.height, 2400)
    }

    func testPreservesUprightJpegBytesAndUsesUniqueSafeStorageNames() throws {
        let directory = try temporaryDirectory()
        let data = try imageData(width: 40, height: 20)
        let normalizer = OcrImageNormalizer()
        let first = try normalizer.importImage(
            data: data, suggestedName: "../../result.heic", cacheDir: directory, now: now
        )
        let second = try normalizer.importImage(
            data: data, suggestedName: "../../result.heic", cacheDir: directory, now: now
        )

        XCTAssertEqual(try Data(contentsOf: first.fileURL), data)
        XCTAssertEqual(first.fileName, "result.jpg")
        XCTAssertEqual(first.fileURL.deletingLastPathComponent().standardizedFileURL, directory.standardizedFileURL)
        XCTAssertNotEqual(first.fileURL, second.fileURL)
    }

    func testRotatedPngStaysPng() throws {
        let directory = try temporaryDirectory()
        let data = try imageData(width: 40, height: 20, orientation: 6, type: UTType.png.identifier)
        let imported = try OcrImageNormalizer().importImage(
            data: data, suggestedName: "transparent.png", cacheDir: directory, now: now
        )

        XCTAssertEqual(imported.fileURL.pathExtension, "png")
        XCTAssertEqual(imported.pixelWidth, 20)
        XCTAssertEqual(imported.pixelHeight, 40)
        XCTAssertEqual(Array(try Data(contentsOf: imported.fileURL).prefix(8)), [137, 80, 78, 71, 13, 10, 26, 10])
    }

    func testUnicodeSuggestedNameFitsTheStorageFilenameLimit() throws {
        let directory = try temporaryDirectory()
        let imported = try OcrImageNormalizer().importImage(
            data: imageData(width: 40, height: 20), suggestedName: String(repeating: "譜", count: 100) + ".jpg",
            cacheDir: directory, now: now
        )

        XCTAssertLessThanOrEqual(imported.fileURL.lastPathComponent.utf8.count, 255)
        XCTAssertTrue(FileManager.default.fileExists(atPath: imported.fileURL.path))
    }

    func testImportRemovesOnlyRegularFilesOlderThan24Hours() throws {
        let directory = try temporaryDirectory()
        let expired = directory.appendingPathComponent("expired.jpg")
        let boundary = directory.appendingPathComponent("boundary.jpg")
        let fresh = directory.appendingPathComponent("fresh.jpg")
        let nested = directory.appendingPathComponent("nested", isDirectory: true)
        for file in [expired, boundary, fresh] { try Data([1]).write(to: file) }
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-86_401)], ofItemAtPath: expired.path)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-86_400)], ofItemAtPath: boundary.path)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: fresh.path)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-86_401)], ofItemAtPath: nested.path)

        _ = try OcrImageNormalizer().importImage(
            data: imageData(width: 40, height: 20), suggestedName: "result.jpg", cacheDir: directory, now: now
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath: expired.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: boundary.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: nested.path))
    }

    func testRejectsInvalidImageDataWithoutSavingIt() throws {
        let directory = try temporaryDirectory()

        XCTAssertThrowsError(try OcrImageNormalizer().importImage(
            data: Data("not an image".utf8), suggestedName: "result.jpg", cacheDir: directory, now: now
        ))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    func testDurableImportExplicitlyPreservesExpiredFiles() throws {
        let directory = try temporaryDirectory()
        let old = directory.appendingPathComponent("active.jpg")
        try imageData(width: 40, height: 20).write(to: old)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-172_800)], ofItemAtPath: old.path)
        _ = try OcrImageNormalizer().importImage(data: imageData(width: 40, height: 20), suggestedName: "append.jpg",
                                                cacheDir: directory, now: now, removeExpired: false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path))
    }

    func testRejectsExtremeJpegDimensionsBeforeDecode() throws {
        let directory = try temporaryDirectory()
        let data = try imageData(width: 16_385, height: 1)
        XCTAssertThrowsError(try OcrImageNormalizer().importImage(data: data, suggestedName: "giant.jpg",
                                                                cacheDir: directory, now: now)) { error in
            guard let importError = error as? OcrImageNormalizer.ImportError,
                  case .tooManyPixels = importError else { return XCTFail("Unexpected error \(error)") }
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    func testRejectsPixelProductWithinBothEdgeLimitsAndAcceptsExactProductBoundary() throws {
        let directory = try temporaryDirectory()
        var encoded = [UInt8](try imageData(width: 40, height: 20))
        let frame = try XCTUnwrap(encoded.indices.dropLast().first {
            encoded[$0] == 0xff && [0xc0, 0xc1, 0xc2].contains(encoded[$0 + 1])
        })
        encoded[frame + 5] = UInt8(4_001 >> 8)
        encoded[frame + 6] = UInt8(4_001 & 255)
        encoded[frame + 7] = UInt8(6_000 >> 8)
        encoded[frame + 8] = UInt8(6_000 & 255)
        XCTAssertThrowsError(try OcrImageNormalizer().importImage(data: Data(encoded), suggestedName: "product.jpg",
                                                                cacheDir: directory, now: now)) { error in
            guard let error = error as? OcrImageNormalizer.ImportError, case .tooManyPixels = error else {
                return XCTFail("Expected product limit before decoding, got \(error)")
            }
        }
        let boundary = try OcrImageNormalizer().importImage(data: imageData(width: 6_000, height: 4_000),
            suggestedName: "boundary.jpg", cacheDir: directory, now: now)
        XCTAssertEqual(boundary.pixelWidth * boundary.pixelHeight, 24_000_000)
    }

    func testHEICNormalizesToBoundedUprightJpegWhenSystemEncoderAvailable() throws {
        guard (CGImageDestinationCopyTypeIdentifiers() as? [String])?.contains(UTType.heic.identifier) == true else {
            throw XCTSkip("HEIC encoder unavailable on this simulator")
        }
        let imported = try OcrImageNormalizer().importImage(
            data: imageData(width: 40, height: 20, orientation: 6, type: UTType.heic.identifier),
            suggestedName: "photo.heic", cacheDir: temporaryDirectory(), now: now, removeExpired: false
        )
        XCTAssertEqual(imported.pixelWidth, 20)
        XCTAssertEqual(imported.pixelHeight, 40)
        XCTAssertEqual(imported.fileURL.pathExtension, "jpg")
        XCTAssertLessThanOrEqual(imported.byteCount, 16 * 1024 * 1024)
    }

    func testDisplayDecodeHonorsSmallerRequestedLimitAndRejectsInvalidLimit() throws {
        let directory = try temporaryDirectory()
        let file = directory.appendingPathComponent("display.jpg")
        try imageData(width: 400, height: 200).write(to: file)
        let normalizer = OcrImageNormalizer()

        let display = try XCTUnwrap(normalizer.decodeDisplayCGImage(from: file, maxEdge: 100))
        XCTAssertEqual(display.width, 100)
        XCTAssertEqual(display.height, 50)
        XCTAssertNil(normalizer.decodeDisplayCGImage(from: file, maxEdge: 0))
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func imageData(width: Int, height: Int, orientation: Int = 1,
                           type: String = UTType.jpeg.identifier) throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 1, green: 0.2, blue: 0.1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(context.makeImage())
        let output = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(output as CFMutableData, type as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [
            kCGImagePropertyOrientation: orientation,
            kCGImageDestinationLossyCompressionQuality: 0.95
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return output as Data
    }
}
