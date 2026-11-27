import ArcaeaCore
import XCTest

final class RegionViewportTests: XCTestCase {
    func testFitImageWithinPaddingAndInitial1x() {
        let viewport = RegionViewport()
        viewport.setBounds(viewWidth: 400, viewHeight: 300, padding: 12)
        viewport.setImageSize(imageWidth: 800, imageHeight: 400)

        let rect = viewport.displayRect()
        XCTAssertEqual(viewport.zoom, 1)
        XCTAssertFalse(viewport.isZoomed)
        XCTAssertFalse(viewport.isEmpty)
        XCTAssertEqual(rect.left, 12, accuracy: 0.0001)
        XCTAssertEqual(rect.top, 56, accuracy: 0.0001)
        XCTAssertEqual(rect.right, 388, accuracy: 0.0001)
        XCTAssertEqual(rect.bottom, 244, accuracy: 0.0001)
        XCTAssertEqual(rect.width, 376, accuracy: 0.0001)
        XCTAssertEqual(rect.height, 188, accuracy: 0.0001)
    }

    func testZoomAndPanAnchorsFocusPointAndClampsAtMax6x() {
        let viewport = RegionViewport()
        viewport.setBounds(viewWidth: 400, viewHeight: 300, padding: 12)
        viewport.setImageSize(imageWidth: 800, imageHeight: 600)
        let before = viewport.displayRect()
        let focusX: Float = 160
        let focusY: Float = 120
        let normalizedX = (focusX - before.left) / before.width
        let normalizedY = (focusY - before.top) / before.height

        viewport.zoomAndPan(scaleFactor: 2, focusX: focusX, focusY: focusY, panDx: 0, panDy: 0)
        let after = viewport.displayRect()
        XCTAssertEqual(viewport.zoom, 2)
        XCTAssertEqual((focusX - after.left) / after.width, normalizedX, accuracy: 0.0001)
        XCTAssertEqual((focusY - after.top) / after.height, normalizedY, accuracy: 0.0001)

        viewport.zoomAndPan(scaleFactor: 1, focusX: focusX, focusY: focusY, panDx: 10, panDy: -6)
        let translated = viewport.displayRect()
        XCTAssertEqual(translated.left, after.left + 10, accuracy: 0.0001)
        XCTAssertEqual(translated.top, after.top - 6, accuracy: 0.0001)

        viewport.zoomAndPan(scaleFactor: 100, focusX: 200, focusY: 150, panDx: 0, panDy: 0)
        XCTAssertEqual(viewport.zoom, 6)
        viewport.zoomAndPan(scaleFactor: 0.0001, focusX: 200, focusY: 150, panDx: 0, panDy: 0)
        XCTAssertEqual(viewport.zoom, 1)
        XCTAssertEqual(viewport.displayRect(), before)
    }

    func testPanClampedTo12ptInnerMargin() {
        let viewport = RegionViewport()
        viewport.setBounds(viewWidth: 400, viewHeight: 300, padding: 12)
        viewport.setImageSize(imageWidth: 800, imageHeight: 400)
        viewport.zoomAndPan(scaleFactor: 3, focusX: 200, focusY: 150, panDx: 0, panDy: 0)

        viewport.pan(dx: 100_000, dy: 100_000)
        XCTAssertEqual(viewport.displayRect().left, 12, accuracy: 0.0001)
        XCTAssertEqual(viewport.displayRect().top, 12, accuracy: 0.0001)

        viewport.pan(dx: -200_000, dy: -200_000)
        XCTAssertEqual(viewport.displayRect().right, 388, accuracy: 0.0001)
        XCTAssertEqual(viewport.displayRect().bottom, 288, accuracy: 0.0001)

        viewport.reset()
        viewport.pan(dx: 100, dy: 100)
        XCTAssertEqual(viewport.displayRect().left, 12, accuracy: 0.0001)
        XCTAssertEqual(viewport.displayRect().top, 56, accuracy: 0.0001)
    }

    func testDoubleTapTogglesBetween1xAnd2_5x() {
        let viewport = RegionViewport()
        viewport.setBounds(viewWidth: 400, viewHeight: 300, padding: 12)
        viewport.setImageSize(imageWidth: 800, imageHeight: 600)
        let original = viewport.displayRect()

        viewport.toggleDoubleTapZoom(focusX: 170, focusY: 140)
        XCTAssertEqual(viewport.zoom, 2.5)
        XCTAssertTrue(viewport.isZoomed)

        viewport.toggleDoubleTapZoom(focusX: 250, focusY: 200)
        XCTAssertEqual(viewport.zoom, 1)
        XCTAssertEqual(viewport.displayRect(), original)

        viewport.zoomAndPan(scaleFactor: 1.005, focusX: 200, focusY: 150, panDx: 0, panDy: 0)
        XCTAssertFalse(viewport.isZoomed)
        viewport.toggleDoubleTapZoom(focusX: 200, focusY: 150)
        XCTAssertEqual(viewport.zoom, 2.5, accuracy: 0.0001)
    }

    func testScreenDeltaToNormalizedScalesInverselyWithZoom() {
        let viewport = RegionViewport()
        viewport.setBounds(viewWidth: 400, viewHeight: 300, padding: 12)
        viewport.setImageSize(imageWidth: 800, imageHeight: 400)
        let initial = viewport.screenDeltaToNormalized(dx: 37.6, dy: -18.8)
        XCTAssertEqual(initial.dx, 0.1, accuracy: 0.0001)
        XCTAssertEqual(initial.dy, -0.1, accuracy: 0.0001)

        viewport.zoomAndPan(scaleFactor: 3, focusX: 200, focusY: 150, panDx: 0, panDy: 0)
        let zoomed = viewport.screenDeltaToNormalized(dx: 37.6, dy: -18.8)
        XCTAssertEqual(zoomed.dx, initial.dx / 3, accuracy: 0.0001)
        XCTAssertEqual(zoomed.dy, initial.dy / 3, accuracy: 0.0001)
    }

    func testEmptyViewportAndImageChangesResetSafely() {
        let viewport = RegionViewport()
        XCTAssertTrue(viewport.displayRect().isEmpty)
        XCTAssertEqual(viewport.screenDeltaToNormalized(dx: 5, dy: 10).dx, 0)
        XCTAssertEqual(viewport.screenDeltaToNormalized(dx: 5, dy: 10).dy, 0)
        viewport.setImageSize(imageWidth: 800, imageHeight: 400)
        XCTAssertTrue(viewport.isEmpty)
        viewport.setBounds(viewWidth: 400, viewHeight: 300, padding: 12)
        viewport.zoomAndPan(scaleFactor: 3, focusX: 200, focusY: 150, panDx: 0, panDy: 0)
        viewport.setImageSize(imageWidth: 800, imageHeight: 400)
        XCTAssertEqual(viewport.zoom, 3)

        viewport.setImageSize(imageWidth: 400, imageHeight: 800)
        XCTAssertEqual(viewport.zoom, 1)
        XCTAssertEqual(viewport.displayRect().top, 12, accuracy: 0.0001)
        XCTAssertEqual(viewport.displayRect().bottom, 288, accuracy: 0.0001)

        viewport.setBounds(viewWidth: 24, viewHeight: 24, padding: 12)
        XCTAssertTrue(viewport.isEmpty)
        viewport.setBounds(viewWidth: -1, viewHeight: -1, padding: -1)
        XCTAssertTrue(viewport.isEmpty)
    }

    func testNonfiniteGestureValuesDoNotChangeViewport() {
        let viewport = RegionViewport()
        viewport.setBounds(viewWidth: 400, viewHeight: 300, padding: 12)
        viewport.setImageSize(imageWidth: 800, imageHeight: 600)
        viewport.zoomAndPan(scaleFactor: 2, focusX: 200, focusY: 150, panDx: 0, panDy: 0)
        let original = viewport.displayRect()

        viewport.pan(dx: .nan, dy: 1)
        viewport.pan(dx: 1, dy: .infinity)
        viewport.zoomAndPan(scaleFactor: .nan, focusX: 200, focusY: 150, panDx: 0, panDy: 0)
        viewport.zoomAndPan(scaleFactor: 0, focusX: 200, focusY: 150, panDx: 0, panDy: 0)
        viewport.zoomAndPan(scaleFactor: 2, focusX: .infinity, focusY: 150, panDx: 0, panDy: 0)
        viewport.zoomAndPan(scaleFactor: 2, focusX: 200, focusY: 150, panDx: .nan, panDy: 0)

        XCTAssertEqual(viewport.zoom, 2)
        XCTAssertEqual(viewport.displayRect(), original)
    }
}
