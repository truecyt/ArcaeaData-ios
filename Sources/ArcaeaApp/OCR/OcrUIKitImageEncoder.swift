import UIKit

enum OcrUIKitImageEncoder {
    enum Failure: LocalizedError {
        case encoding

        var errorDescription: String? { "无法编码图片。" }
    }

    static func encode(_ image: UIImage, size: CGSize) async throws -> Data {
        let work = Task.detached(priority: .userInitiated) {
            try autoreleasepool {
                try Task.checkCancellation()
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1
                format.opaque = true
                let upright = UIGraphicsImageRenderer(size: size, format: format).image { context in
                    UIColor.white.setFill()
                    context.fill(CGRect(origin: .zero, size: size))
                    image.draw(in: CGRect(origin: .zero, size: size))
                }
                try Task.checkCancellation()
                guard let data = upright.jpegData(compressionQuality: 0.95) else {
                    throw Failure.encoding
                }
                try Task.checkCancellation()
                return data
            }
        }
        return try await withTaskCancellationHandler {
            let data = try await work.value
            try Task.checkCancellation()
            return data
        } onCancel: {
            work.cancel()
        }
    }
}
