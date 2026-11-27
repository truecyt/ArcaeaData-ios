import ArcaeaCore
import UIKit

@MainActor
final class OcrRegionOverlayView: UIView {
    private enum DragMode {
        case none, move, northWest, northEast, southWest, southEast, pan, transform

        var editsBox: Bool {
            switch self {
            case .move, .northWest, .northEast, .southWest, .southEast: return true
            case .none, .pan, .transform: return false
            }
        }
    }

    var onSelectedChanged: (OcrRegionKind) -> Void = { _ in }
    var onBoxesChanged: ([OcrRegionKind: OcrRegionBox]) -> Void = { _ in }
    var onZoomChanged: (Float) -> Void = { _ in }
    var onWindowChanged: (UIWindow?) -> Void = { _ in }

    private(set) var selected: OcrRegionKind = .score
    private(set) var boxes: [OcrRegionKind: OcrRegionBox] = [:]
    var currentZoom: Float { viewport.zoom }

    private let viewport = RegionViewport()
    private var image: UIImage?
    private var imageID: URL?
    private var resetID = 0
    private var dragMode: DragMode = .none
    private var activeTouch: UITouch?
    private var touchesInOrder: [UITouch] = []
    private var pinchTouches: [UITouch] = []
    private var lastPoint = CGPoint.zero
    private var downPoint = CGPoint.zero
    private var downTime: TimeInterval = 0
    private var singleTravel: CGFloat = 0
    private var movedBeyondSlop = false
    private var usedMultipleTouches = false
    private var selectedBeforeDrag: OcrRegionKind = .score
    private var boxBeforeDrag: (kind: OcrRegionKind, box: OcrRegionBox)?
    private var previousSpan: CGFloat = 0
    private var previousMidpoint = CGPoint.zero
    private var lastBlankTapTime: TimeInterval = 0
    private var lastBlankTapPoint = CGPoint.zero
    private var lastNotifiedZoom: Float = 1

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        clipsToBounds = true
        isOpaque = true
        backgroundColor = UIColor(red: 11 / 255, green: 14 / 255, blue: 25 / 255, alpha: 1)
        accessibilityLabel = "结算图框选画布"
        accessibilityHint = "单指调整选框，双指缩放及平移，双击空白还原或放大。"
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(image: UIImage, imageID: URL, pixelWidth: Int, pixelHeight: Int,
                   boxes: [OcrRegionKind: OcrRegionBox], selected: OcrRegionKind, resetID: Int) {
        if self.imageID != imageID {
            endGesture()
            self.imageID = imageID
            self.image = image
            viewport.setImageSize(imageWidth: pixelWidth, imageHeight: pixelHeight)
            viewport.reset()
            lastBlankTapTime = 0
        }
        self.boxes = boxes.mapValues { $0.clamped() }
        self.selected = selected
        if self.resetID != resetID {
            self.resetID = resetID
            viewport.reset()
            lastNotifiedZoom = viewport.zoom
        }
        setNeedsDisplay()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        viewport.setBounds(viewWidth: Float(bounds.width), viewHeight: Float(bounds.height), padding: 12)
        notifyZoom()
        setNeedsDisplay()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        onWindowChanged(window)
    }

    override func draw(_ rect: CGRect) {
        guard let image, let context = UIGraphicsGetCurrentContext() else { return }
        let display = viewport.displayRect()
        guard !display.isEmpty else { return }
        let imageRect = screenRect(display)
        image.draw(in: imageRect)
        let visible = bounds.intersection(imageRect)
        let order = OcrRegionKind.allCases.filter { $0 != selected } + [selected]
        for kind in order {
            guard let box = boxes[kind] else { continue }
            let boxRect = screenRect(box, in: display)
            let active = kind == selected
            let color = regionColor(kind)
            let shape = UIBezierPath(roundedRect: boxRect, cornerRadius: 4)
            color.withAlphaComponent(active ? 70 / 255 : 36 / 255).setFill()
            shape.fill()
            color.setStroke()
            shape.lineWidth = active ? 2.6 : 1.5
            shape.stroke()
            if boxRect.intersects(bounds), !visible.isEmpty {
                drawLabel(kind, box: boxRect, visible: visible, active: active, context: context)
            }
            if active {
                let radius = min(7, max(3.8, min(boxRect.width, boxRect.height) * 0.28))
                for point in cornerPoints(boxRect) {
                    let handle = UIBezierPath(ovalIn: CGRect(x: point.x - radius, y: point.y - radius,
                                                            width: radius * 2, height: radius * 2))
                    color.setFill()
                    handle.fill()
                    UIColor(red: 11 / 255, green: 14 / 255, blue: 25 / 255, alpha: 1).setStroke()
                    handle.lineWidth = 1.5
                    handle.stroke()
                }
            }
        }
    }

    private func drawLabel(_ kind: OcrRegionKind, box: CGRect, visible: CGRect, active: Bool,
                           context: CGContext) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 11, weight: .bold),
            .foregroundColor: UIColor(red: 11 / 255, green: 14 / 255, blue: 25 / 255, alpha: 1)
        ]
        let text = kind.label as NSString
        let size = text.size(withAttributes: attributes)
        let labelWidth = size.width + 10
        let labelHeight = size.height + 4
        let side = kind == .far || kind == .lost || box.height < labelHeight * 2.2
        let vertical = min(max(box.midY - labelHeight / 2, visible.minY), max(visible.minY, visible.maxY - labelHeight))
        let origin: CGPoint
        if side && box.maxX + 4 + labelWidth <= visible.maxX {
            origin = CGPoint(x: box.maxX + 4, y: vertical)
        } else if side && box.minX - 4 - labelWidth >= visible.minX {
            origin = CGPoint(x: box.minX - 4 - labelWidth, y: vertical)
        } else {
            let preferredTop = box.minY - labelHeight >= visible.minY ? box.minY - labelHeight : box.minY
            origin = CGPoint(x: min(max(box.minX, visible.minX), max(visible.minX, visible.maxX - labelWidth)),
                             y: min(max(preferredTop, visible.minY), max(visible.minY, visible.maxY - labelHeight)))
        }
        context.saveGState()
        context.clip(to: visible)
        regionColor(kind).withAlphaComponent(active ? 245 / 255 : 200 / 255).setFill()
        UIBezierPath(roundedRect: CGRect(origin: origin, size: CGSize(width: labelWidth, height: labelHeight)),
                     cornerRadius: 3).fill()
        text.draw(at: CGPoint(x: origin.x + 5, y: origin.y + 2), withAttributes: attributes)
        context.restoreGState()
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard !viewport.isEmpty else { return }
        let wasEmpty = touchesInOrder.isEmpty
        touchesInOrder.append(contentsOf: touches.sorted { $0.timestamp < $1.timestamp })
        if wasEmpty, let touch = touchesInOrder.first {
            activeTouch = touch
            lastPoint = touch.location(in: self)
            downPoint = lastPoint
            downTime = touch.timestamp
            singleTravel = 0
            movedBeyondSlop = false
            usedMultipleTouches = false
            selectedBeforeDrag = selected
            dragMode = resolveTouchStart(lastPoint)
            boxBeforeDrag = dragMode.editsBox ? boxes[selected].map { (selected, $0) } : nil
        }
        if touchesInOrder.count >= 2 {
            if let activeTouch {
                let point = activeTouch.location(in: self)
                singleTravel += distance(point, lastPoint)
                lastPoint = point
            }
            let timestamp = touches.map(\.timestamp).max() ?? downTime
            revertAccidentalNudge(at: timestamp)
            dragMode = .transform
            usedMultipleTouches = true
            boxBeforeDrag = nil
            anchorPinch()
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        if dragMode == .transform, touchesInOrder.count >= 2 {
            if pinchTouches.count != 2 || !pinchTouches.allSatisfy({ candidate in touchesInOrder.contains { $0 === candidate } }) {
                anchorPinch()
            }
            guard pinchTouches.count == 2 else { return }
            let first = pinchTouches[0].location(in: self)
            let second = pinchTouches[1].location(in: self)
            let span = max(1, distance(first, second))
            let midpoint = CGPoint(x: (first.x + second.x) / 2, y: (first.y + second.y) / 2)
            viewport.zoomAndPan(scaleFactor: previousSpan > 8 ? Float(span / previousSpan) : 1,
                                focusX: Float(previousMidpoint.x), focusY: Float(previousMidpoint.y),
                                panDx: Float(midpoint.x - previousMidpoint.x), panDy: Float(midpoint.y - previousMidpoint.y))
            previousSpan = span
            previousMidpoint = midpoint
            notifyZoom()
            setNeedsDisplay()
            return
        }
        guard let activeTouch, touches.contains(activeTouch) else { return }
        let point = activeTouch.location(in: self)
        singleTravel += distance(point, lastPoint)
        movedBeyondSlop = movedBeyondSlop || distance(point, downPoint) > 10
        let deltaX = Float(point.x - lastPoint.x)
        let deltaY = Float(point.y - lastPoint.y)
        lastPoint = point
        if dragMode == .pan {
            viewport.pan(dx: deltaX, dy: deltaY)
            setNeedsDisplay()
        } else if dragMode.editsBox {
            let delta = viewport.screenDeltaToNormalized(dx: deltaX, dy: deltaY)
            applyDrag(dx: delta.dx, dy: delta.dy)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        let remaining = touchesInOrder.filter { candidate in !touches.contains(candidate) }
        if !remaining.isEmpty {
            touchesInOrder = remaining
            if remaining.count >= 2 {
                anchorPinch()
            } else if usedMultipleTouches, let touch = remaining.first {
                activeTouch = touch
                lastPoint = touch.location(in: self)
                downPoint = lastPoint
                dragMode = viewport.isZoomed ? .pan : .none
                pinchTouches = []
            }
            return
        }
        if let touch = activeTouch { movedBeyondSlop = movedBeyondSlop || distance(touch.location(in: self), downPoint) > 10 }
        if let touch = activeTouch, !usedMultipleTouches, !movedBeyondSlop,
           dragMode == .none || dragMode == .pan {
            let point = touch.location(in: self)
            let elapsed = touch.timestamp - lastBlankTapTime
            if lastBlankTapTime > 0, elapsed >= 0, elapsed <= 0.3, distance(point, lastBlankTapPoint) <= 48 {
                lastBlankTapTime = 0
                viewport.toggleDoubleTapZoom(focusX: Float(point.x), focusY: Float(point.y))
                notifyZoom()
                setNeedsDisplay()
            } else {
                lastBlankTapTime = touch.timestamp
                lastBlankTapPoint = point
            }
        } else {
            lastBlankTapTime = 0
        }
        endGesture()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        lastBlankTapTime = 0
        endGesture()
    }

    private func resolveTouchStart(_ point: CGPoint) -> DragMode {
        let display = viewport.displayRect()
        if let box = boxes[selected] {
            let rect = screenRect(box, in: display)
            let modes: [DragMode] = [.northWest, .northEast, .southWest, .southEast]
            let hits = zip(modes, cornerPoints(rect)).map { (mode: $0.0, distance: distance(point, $0.1)) }
            if let closest = hits.min(by: { $0.distance < $1.distance }), closest.distance <= 26 {
                return closest.mode
            }
        }
        let byArea = OcrRegionKind.allCases.compactMap { kind -> (OcrRegionKind, CGRect)? in
            boxes[kind].map { (kind, screenRect($0, in: display)) }
        }.sorted { $0.1.width * $0.1.height < $1.1.width * $1.1.height }
        if let hit = byArea.first(where: { $0.1.contains(point) }) {
            select(hit.0)
            return .move
        }
        if !viewport.isZoomed, let hit = byArea.first(where: { $0.1.insetBy(dx: -18, dy: -18).contains(point) }) {
            select(hit.0)
            return .move
        }
        return viewport.isZoomed ? .pan : .none
    }

    private func revertAccidentalNudge(at timestamp: TimeInterval) {
        guard dragMode.editsBox, timestamp - downTime <= 0.25, singleTravel <= 20 else { return }
        if let previous = boxBeforeDrag {
            boxes[previous.kind] = previous.box
            onBoxesChanged(boxes)
        }
        select(selectedBeforeDrag)
        setNeedsDisplay()
    }

    private func anchorPinch() {
        pinchTouches = Array(touchesInOrder.prefix(2))
        guard pinchTouches.count == 2 else { return }
        let first = pinchTouches[0].location(in: self)
        let second = pinchTouches[1].location(in: self)
        previousSpan = max(1, distance(first, second))
        previousMidpoint = CGPoint(x: (first.x + second.x) / 2, y: (first.y + second.y) / 2)
    }

    private func applyDrag(dx: Float, dy: Float) {
        guard let box = boxes[selected] else { return }
        var left = box.x
        var top = box.y
        var right = box.x + box.w
        var bottom = box.y + box.h
        switch dragMode {
        case .move:
            left = min(max(left + dx, 0), 1 - box.w)
            top = min(max(top + dy, 0), 1 - box.h)
            right = left + box.w
            bottom = top + box.h
        case .northWest:
            left = min(max(left + dx, 0), right - OcrRegionBox.minW)
            top = min(max(top + dy, 0), bottom - OcrRegionBox.minH)
        case .northEast:
            right = min(max(right + dx, left + OcrRegionBox.minW), 1)
            top = min(max(top + dy, 0), bottom - OcrRegionBox.minH)
        case .southWest:
            left = min(max(left + dx, 0), right - OcrRegionBox.minW)
            bottom = min(max(bottom + dy, top + OcrRegionBox.minH), 1)
        case .southEast:
            right = min(max(right + dx, left + OcrRegionBox.minW), 1)
            bottom = min(max(bottom + dy, top + OcrRegionBox.minH), 1)
        case .none, .pan, .transform: return
        }
        boxes[selected] = OcrRegionBox(x: left, y: top, w: right - left, h: bottom - top).clamped()
        onBoxesChanged(boxes)
        setNeedsDisplay()
    }

    private func select(_ kind: OcrRegionKind) {
        guard selected != kind else { return }
        selected = kind
        onSelectedChanged(kind)
        setNeedsDisplay()
    }

    private func endGesture() {
        dragMode = .none
        activeTouch = nil
        touchesInOrder = []
        pinchTouches = []
        boxBeforeDrag = nil
    }

    private func notifyZoom() {
        guard abs(viewport.zoom - lastNotifiedZoom) >= 0.01 else { return }
        lastNotifiedZoom = viewport.zoom
        onZoomChanged(viewport.zoom)
    }

    private func screenRect(_ rect: ViewportRect) -> CGRect {
        CGRect(x: CGFloat(rect.left), y: CGFloat(rect.top), width: CGFloat(rect.width), height: CGFloat(rect.height))
    }

    private func screenRect(_ box: OcrRegionBox, in image: ViewportRect) -> CGRect {
        CGRect(x: CGFloat(image.left + box.x * image.width), y: CGFloat(image.top + box.y * image.height),
               width: CGFloat(box.w * image.width), height: CGFloat(box.h * image.height))
    }

    private func cornerPoints(_ rect: CGRect) -> [CGPoint] {
        [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
         CGPoint(x: rect.minX, y: rect.maxY), CGPoint(x: rect.maxX, y: rect.maxY)]
    }

    private func distance(_ first: CGPoint, _ second: CGPoint) -> CGFloat {
        hypot(first.x - second.x, first.y - second.y)
    }

    private func regionColor(_ kind: OcrRegionKind) -> UIColor {
        let value = kind.colorHex
        return UIColor(red: CGFloat((value >> 16) & 255) / 255, green: CGFloat((value >> 8) & 255) / 255,
                       blue: CGFloat(value & 255) / 255, alpha: 1)
    }
}
