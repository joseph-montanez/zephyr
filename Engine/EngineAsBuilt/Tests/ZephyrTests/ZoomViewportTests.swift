import XCTest
@testable import ZephyrCore

/// ZOOM window-fit must account for docked panels (ribbon, layers,
/// properties, blocks, ...): the fit uses the panel-free `mainViewportRect`
/// size and centers on the viewport center, mirroring `zoomExtents` and
/// `SavedInitialView`, not the full window.
@MainActor
final class ZoomViewportTests: XCTestCase {

    private struct Frame {
        let windowW: Double = 1600
        let windowH: Double = 900
        // Right panel 300px + top ribbon 100px + bottom chrome 40px.
        let vpX: Double = 0
        let vpY: Double = 100
        let vpW: Double = 1300
        let vpH: Double = 760
        var vpCX: Double { vpX + vpW / 2 }   // 650
        var vpCY: Double { vpY + vpH / 2 }   // 480
    }

    private func worldAtScreen(
        offsetX: Double, offsetY: Double, zoom: Double, rotation: Double,
        screenX: Double, screenY: Double, windowW: Double, windowH: Double
    ) -> (Double, Double) {
        let cam = CameraTransform(
            camX: offsetX, camY: offsetY, camZoom: zoom,
            camSin: sin(-rotation), camCos: cos(-rotation),
            screenCenterX: windowW / 2, screenCenterY: windowH / 2)
        return EngineCameraManager.screenToWorld(
            screenX: Float(screenX), screenY: Float(screenY), cam: cam)
    }

    func testFittedCameraIgnoresPanelsSizeAndCenter() {
        let f = Frame()
        guard let fitted = ZoomCommand.fittedCamera(
            rectMinX: 0, rectMinY: 0, rectMaxX: 100, rectMaxY: 100,
            viewportX: f.vpX, viewportY: f.vpY, viewportWidth: f.vpW, viewportHeight: f.vpH,
            windowWidth: f.windowW, windowHeight: f.windowH, rotation: 0) else {
            return XCTFail("expected fitted camera")
        }
        // Panel-free height drives the fit (760/100), not the window (900).
        XCTAssertEqual(fitted.zoom, 7.6, accuracy: 1e-9)
        // Rect center lands on the viewport center, not the window center.
        let (wx, wy) = worldAtScreen(
            offsetX: fitted.offsetX, offsetY: fitted.offsetY, zoom: fitted.zoom, rotation: 0,
            screenX: f.vpCX, screenY: f.vpCY, windowW: f.windowW, windowH: f.windowH)
        XCTAssertEqual(wx, 50, accuracy: 1e-6)
        XCTAssertEqual(wy, 50, accuracy: 1e-6)
        // Old full-window fit would have left the center at the window center.
        XCTAssertNotEqual(fitted.offsetX, 50, accuracy: 1e-6)
    }

    func testFittedCameraMatchesFullWindowWhenNoPanels() {
        guard let fitted = ZoomCommand.fittedCamera(
            rectMinX: 0, rectMinY: 0, rectMaxX: 100, rectMaxY: 50,
            viewportX: 0, viewportY: 0, viewportWidth: 1600, viewportHeight: 900,
            windowWidth: 1600, windowHeight: 900, rotation: 0) else {
            return XCTFail("expected fitted camera")
        }
        // min(1600/100, 900/50) = 16; offset is the rect center.
        XCTAssertEqual(fitted.zoom, 16, accuracy: 1e-9)
        XCTAssertEqual(fitted.offsetX, 50, accuracy: 1e-9)
        XCTAssertEqual(fitted.offsetY, 25, accuracy: 1e-9)
    }

    func testFittedCameraRoundTripsUnderRotation() {
        let f = Frame()
        for rotation in [0.0, 0.3, -1.2] {
            guard let fitted = ZoomCommand.fittedCamera(
                rectMinX: -20, rectMinY: 10, rectMaxX: 80, rectMaxY: 60,
                viewportX: f.vpX, viewportY: f.vpY, viewportWidth: f.vpW, viewportHeight: f.vpH,
                windowWidth: f.windowW, windowHeight: f.windowH, rotation: rotation) else {
                return XCTFail("expected fitted camera")
            }
            let (wx, wy) = worldAtScreen(
                offsetX: fitted.offsetX, offsetY: fitted.offsetY, zoom: fitted.zoom,
                rotation: rotation, screenX: f.vpCX, screenY: f.vpCY,
                windowW: f.windowW, windowH: f.windowH)
            XCTAssertEqual(wx, 30, accuracy: 1e-5, "rotation: \(rotation)")
            XCTAssertEqual(wy, 35, accuracy: 1e-5, "rotation: \(rotation)")
        }
    }

    func testFittedCameraDegenerateRectIsNil() {
        XCTAssertNil(ZoomCommand.fittedCamera(
            rectMinX: 5, rectMinY: 5, rectMaxX: 5, rectMaxY: 10,
            viewportX: 0, viewportY: 0, viewportWidth: 800, viewportHeight: 600,
            windowWidth: 800, windowHeight: 600, rotation: 0))
    }

    func testCenteredCameraPlacesPointAtViewportCenter() {
        let f = Frame()
        guard let centered = ZoomCommand.centeredCamera(
            centerX: 50, centerY: 50, height: 76,
            viewportX: f.vpX, viewportY: f.vpY, viewportWidth: f.vpW, viewportHeight: f.vpH,
            windowWidth: f.windowW, windowHeight: f.windowH, rotation: 0) else {
            return XCTFail("expected centered camera")
        }
        XCTAssertEqual(centered.zoom, 10, accuracy: 1e-9)
        let (wx, wy) = worldAtScreen(
            offsetX: centered.offsetX, offsetY: centered.offsetY, zoom: centered.zoom, rotation: 0,
            screenX: f.vpCX, screenY: f.vpCY, windowW: f.windowW, windowH: f.windowH)
        XCTAssertEqual(wx, 50, accuracy: 1e-6)
        XCTAssertEqual(wy, 50, accuracy: 1e-6)
    }

    func testCornerCameraAnchorsLeftToViewportMin() {
        let f = Frame()
        guard let corner = ZoomCommand.cornerCamera(
            cornerX: 0, cornerY: 0, cornerScreenX: f.vpX, cornerScreenY: f.vpY, height: 76,
            viewportX: f.vpX, viewportY: f.vpY, viewportWidth: f.vpW, viewportHeight: f.vpH,
            windowWidth: f.windowW, windowHeight: f.windowH, rotation: 0) else {
            return XCTFail("expected corner camera")
        }
        XCTAssertEqual(corner.zoom, 10, accuracy: 1e-9)
        let (wx, wy) = worldAtScreen(
            offsetX: corner.offsetX, offsetY: corner.offsetY, zoom: corner.zoom, rotation: 0,
            screenX: f.vpX, screenY: f.vpY, windowW: f.windowW, windowH: f.windowH)
        XCTAssertEqual(wx, 0, accuracy: 1e-6)
        XCTAssertEqual(wy, 0, accuracy: 1e-6)
    }

    func testCornerCameraAnchorsRightToViewportTopRight() {
        let f = Frame()
        guard let corner = ZoomCommand.cornerCamera(
            cornerX: 100, cornerY: 0, cornerScreenX: f.vpX + f.vpW, cornerScreenY: f.vpY,
            height: 76,
            viewportX: f.vpX, viewportY: f.vpY, viewportWidth: f.vpW, viewportHeight: f.vpH,
            windowWidth: f.windowW, windowHeight: f.windowH, rotation: 0) else {
            return XCTFail("expected corner camera")
        }
        let (wx, wy) = worldAtScreen(
            offsetX: corner.offsetX, offsetY: corner.offsetY, zoom: corner.zoom, rotation: 0,
            screenX: f.vpX + f.vpW, screenY: f.vpY, windowW: f.windowW, windowH: f.windowH)
        XCTAssertEqual(wx, 100, accuracy: 1e-6)
        XCTAssertEqual(wy, 0, accuracy: 1e-6)
    }

    func testScaleKeepsViewportCenterFixed() {
        let f = Frame()
        let oldOffsetX = 50.0, oldOffsetY = 50.0, oldZoom = 5.0, newZoom = 10.0
        let before = worldAtScreen(
            offsetX: oldOffsetX, offsetY: oldOffsetY, zoom: oldZoom, rotation: 0,
            screenX: f.vpCX, screenY: f.vpCY, windowW: f.windowW, windowH: f.windowH)
        let recent = ZoomCommand.recenteredOffset(
            offsetX: oldOffsetX, offsetY: oldOffsetY, oldZoom: oldZoom, newZoom: newZoom,
            viewportX: f.vpX, viewportY: f.vpY, viewportWidth: f.vpW, viewportHeight: f.vpH,
            windowWidth: f.windowW, windowHeight: f.windowH, rotation: 0)
        let after = worldAtScreen(
            offsetX: recent.offsetX, offsetY: recent.offsetY, zoom: newZoom, rotation: 0,
            screenX: f.vpCX, screenY: f.vpCY, windowW: f.windowW, windowH: f.windowH)
        XCTAssertEqual(after.0, before.0, accuracy: 1e-6)
        XCTAssertEqual(after.1, before.1, accuracy: 1e-6)
        // With an offset viewport the recent must move; without panels it is identity.
        XCTAssertNotEqual(recent.offsetX, oldOffsetX, accuracy: 1e-9)
        let identity = ZoomCommand.recenteredOffset(
            offsetX: oldOffsetX, offsetY: oldOffsetY, oldZoom: oldZoom, newZoom: newZoom,
            viewportX: 0, viewportY: 0, viewportWidth: 1600, viewportHeight: 900,
            windowWidth: 1600, windowHeight: 900, rotation: 0)
        XCTAssertEqual(identity.offsetX, oldOffsetX, accuracy: 1e-9)
        XCTAssertEqual(identity.offsetY, oldOffsetY, accuracy: 1e-9)
    }
}
