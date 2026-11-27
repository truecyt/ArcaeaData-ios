import CoreGraphics
import Foundation

public enum ArtworkPlaceholder {
    public static func renderCGImage(title: String, pack: String, size: CGSize) -> CGImage? {
        guard let width = Int(exactly: size.width.rounded(.up)),
              let height = Int(exactly: size.height.rounded(.up)),
              let context = topLeftBitmap(width: width, height: height) else { return nil }
        draw(in: context, rect: CGRect(origin: .zero, size: size), title: title, pack: pack)
        return context.makeImage()
    }

    public static func draw(in context: CGContext, bounds: CGRect, title: String, pack: String) {
        draw(in: context, rect: bounds, title: title, pack: pack)
    }

    /// Draws into a top-left-origin context, using the same UTF-16 title seed as Android.
    public static func draw(in context: CGContext, rect: CGRect, title: String, pack: String) {
        guard !rect.isEmpty else { return }
        let palette = PackPalette.colors(for: pack)
        let seed = title.utf16.reduce(UInt32(0)) { 31 &* $0 &+ UInt32($1) } & 0x7FFF_FFFF
        let w = rect.width
        let h = rect.height
        context.saveGState()
        defer { context.restoreGState() }
        context.addPath(CGPath(roundedRect: rect, cornerWidth: w * 0.16, cornerHeight: h * 0.16, transform: nil))
        context.clip()
        let colors = [Ink.cgColor(palette.gradientHex), Ink.cgColor(Ink.background)] as CFArray
        if let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors, locations: nil) {
            context.drawLinearGradient(gradient, start: CGPoint(x: rect.minX, y: rect.minY),
                                       end: CGPoint(x: rect.maxX, y: rect.maxY), options: [])
        }

        context.translateBy(x: rect.midX, y: rect.midY)
        context.rotate(by: CGFloat(Int(seed % 65) - 45) * .pi / 180)
        context.setStrokeColor(Ink.cgColor(palette.accentHex, alpha: 145 / 255))
        context.setLineWidth(w * 0.014)
        for i in 0..<3 {
            let offset = w * (0.15 + CGFloat(i) * 0.07)
            let square = CGRect(x: -offset, y: -offset, width: 2 * offset, height: 2 * offset)
            context.addPath(CGPath(roundedRect: square, cornerWidth: w * 0.035, cornerHeight: w * 0.035, transform: nil))
            context.strokePath()
        }
        context.setFillColor(Ink.cgColor(palette.accentHex, alpha: 240 / 255))
        for i in 0..<5 {
            let x = CGFloat(i - 2) * w * 0.067
            let extent = CGFloat(9 + ((seed >> (i * 4)) & 15)) * h / 115
            let bar = CGRect(x: x - w * 0.015, y: -extent, width: w * 0.03, height: extent * 2)
            context.addPath(CGPath(roundedRect: bar, cornerWidth: w * 0.012, cornerHeight: w * 0.012, transform: nil))
            context.fillPath()
        }
    }
}

/// The thumbnail Canvas already uses top-left coordinates. Offscreen images use this equivalent transform.
func topLeftBitmap(width: Int, height: Int) -> CGContext? {
    guard width > 0, height > 0,
          let space = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    context.translateBy(x: 0, y: CGFloat(height))
    context.scaleBy(x: 1, y: -1)
    return context
}

extension Ink {
    static func cgColor(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
        CGColor(srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
                blue: CGFloat(hex & 255) / 255, alpha: alpha)
    }
}
