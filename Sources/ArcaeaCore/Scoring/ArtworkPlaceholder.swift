import CoreGraphics
import Foundation

public enum ArtworkPlaceholder {
    /// Draws the fallback cover into bounds in a top-left-origin context.
    public static func draw(in context: CGContext, bounds: CGRect, title: String, pack: String) {
        guard !bounds.isEmpty else { return }

        let palette = PackPalette.colors(for: pack)
        let accent = palette.accentHex
        let titleHash = title.utf16.reduce(UInt32(0)) { 31 &* $0 &+ UInt32($1) }
        let side = min(bounds.width, bounds.height)
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: bounds)

        context.setFillColor(color(Ink.surface))
        context.fill(bounds)
        let stops = [color(palette.gradientHex), color(Ink.surface)] as CFArray
        if let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: stops, locations: nil) {
            context.drawLinearGradient(
                gradient,
                start: CGPoint(x: bounds.minX, y: bounds.minY),
                end: CGPoint(x: bounds.maxX, y: bounds.maxY),
                options: []
            )
        }

        context.saveGState()
        context.translateBy(x: bounds.midX, y: bounds.midY - side * 0.06)
        let angle = CGFloat(Int(titleHash % 41) - 20) * .pi / 180
        context.rotate(by: angle)
        for index in 0..<3 {
            let width = side * (0.57 - CGFloat(index) * 0.12)
            let rect = CGRect(x: -width / 2, y: -width / 2, width: width, height: width)
            context.setStrokeColor(color(accent, alpha: 0.48 - CGFloat(index) * 0.08))
            context.setLineWidth(side * 0.016)
            context.addPath(CGPath(roundedRect: rect, cornerWidth: side * 0.05, cornerHeight: side * 0.05, transform: nil))
            context.strokePath()
            context.rotate(by: .pi / 12)
        }
        context.restoreGState()

        context.setFillColor(color(accent, alpha: 0.76))
        let barWidth = side * 0.04
        for index in 0..<5 {
            let shift = UInt32(index * 5)
            let height = side * (0.06 + CGFloat((titleHash >> shift) % 7) * 0.018)
            let x = bounds.midX + side * 0.073 * CGFloat(index - 2) - barWidth / 2
            let bar = CGRect(x: x, y: bounds.midY + side * 0.34 - height, width: barWidth, height: height)
            context.addPath(CGPath(roundedRect: bar, cornerWidth: barWidth / 2, cornerHeight: barWidth / 2, transform: nil))
            context.fillPath()
        }
    }

    private static func color(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
        CGColor(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha
        )
    }
}
