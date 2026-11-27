public struct ViewportRect: Equatable, Sendable {
    public let left: Float
    public let top: Float
    public let right: Float
    public let bottom: Float

    public var width: Float { right - left }
    public var height: Float { bottom - top }
    public var isEmpty: Bool { width <= 0 || height <= 0 }

    public init(left: Float, top: Float, right: Float, bottom: Float) {
        self.left = left
        self.top = top
        self.right = right
        self.bottom = bottom
    }
}

public final class RegionViewport {
    public static let minScale: Float = 1
    public static let maxScale: Float = 6
    public static let doubleTapScale: Float = 2.5
    public static let zoomEpsilon: Float = 1.01

    private var viewWidth: Float = 0
    private var viewHeight: Float = 0
    private var padding: Float = 0
    private var imageWidth = 0
    private var imageHeight = 0
    private var baseW: Float = 0
    private var baseH: Float = 0
    private var panX: Float = 0
    private var panY: Float = 0

    public private(set) var zoom: Float

    public var isEmpty: Bool { baseW <= 0 || baseH <= 0 }
    public var isZoomed: Bool { zoom > Self.zoomEpsilon }

    public init() {
        zoom = Self.minScale
    }

    public func setBounds(viewWidth: Float, viewHeight: Float, padding: Float) {
        self.viewWidth = max(0, viewWidth)
        self.viewHeight = max(0, viewHeight)
        self.padding = max(0, padding)
        recomputeBase()
        clampPan()
    }

    public func setImageSize(imageWidth: Int, imageHeight: Int) {
        let changed = self.imageWidth != imageWidth || self.imageHeight != imageHeight
        self.imageWidth = max(0, imageWidth)
        self.imageHeight = max(0, imageHeight)
        if changed { reset() }
        recomputeBase()
        clampPan()
    }

    public func reset() {
        zoom = Self.minScale
        panX = 0
        panY = 0
    }

    public func displayRect() -> ViewportRect {
        guard !isEmpty else { return ViewportRect(left: 0, top: 0, right: 0, bottom: 0) }
        let scaledWidth = baseW * zoom
        let scaledHeight = baseH * zoom
        let left = (viewWidth - scaledWidth) / 2 + panX
        let top = (viewHeight - scaledHeight) / 2 + panY
        return ViewportRect(left: left, top: top, right: left + scaledWidth, bottom: top + scaledHeight)
    }

    public func pan(dx: Float, dy: Float) {
        guard !isEmpty, dx.isFinite, dy.isFinite else { return }
        panX += dx
        panY += dy
        clampPan()
    }

    public func zoomAndPan(scaleFactor: Float, focusX: Float, focusY: Float, panDx: Float, panDy: Float) {
        guard !isEmpty, scaleFactor.isFinite, scaleFactor > 0,
              focusX.isFinite, focusY.isFinite, panDx.isFinite, panDy.isFinite else { return }
        let before = displayRect()
        let normalizedX = (focusX - before.left) / before.width
        let normalizedY = (focusY - before.top) / before.height
        let newZoom = min(Self.maxScale, max(Self.minScale, zoom * scaleFactor))
        let newWidth = baseW * newZoom
        let newHeight = baseH * newZoom
        let newLeft = focusX + panDx - normalizedX * newWidth
        let newTop = focusY + panDy - normalizedY * newHeight

        zoom = newZoom
        panX = newLeft - (viewWidth - newWidth) / 2
        panY = newTop - (viewHeight - newHeight) / 2
        clampPan()
    }

    public func toggleDoubleTapZoom(focusX: Float, focusY: Float) {
        guard !isEmpty else { return }
        if isZoomed {
            reset()
        } else {
            zoomAndPan(scaleFactor: Self.doubleTapScale / zoom, focusX: focusX, focusY: focusY, panDx: 0, panDy: 0)
        }
    }

    public func screenDeltaToNormalized(dx: Float, dy: Float) -> (dx: Float, dy: Float) {
        let rect = displayRect()
        guard !rect.isEmpty else { return (0, 0) }
        return (dx / rect.width, dy / rect.height)
    }

    private func recomputeBase() {
        guard imageWidth > 0, imageHeight > 0, viewWidth > 0, viewHeight > 0 else {
            baseW = 0
            baseH = 0
            return
        }
        let availableWidth = max(1, viewWidth - padding * 2)
        let availableHeight = max(1, viewHeight - padding * 2)
        guard availableWidth > 1, availableHeight > 1 else {
            baseW = 0
            baseH = 0
            return
        }
        let baseScale = min(availableWidth / Float(imageWidth), availableHeight / Float(imageHeight))
        baseW = Float(imageWidth) * baseScale
        baseH = Float(imageHeight) * baseScale
    }

    private func clampPan() {
        guard !isEmpty, zoom > Self.minScale else {
            panX = 0
            panY = 0
            return
        }
        let innerWidth = max(1, viewWidth - padding * 2)
        let innerHeight = max(1, viewHeight - padding * 2)
        let maxPanX = max(0, (baseW * zoom - innerWidth) / 2)
        let maxPanY = max(0, (baseH * zoom - innerHeight) / 2)
        panX = min(maxPanX, max(-maxPanX, panX))
        panY = min(maxPanY, max(-maxPanY, panY))
    }
}
