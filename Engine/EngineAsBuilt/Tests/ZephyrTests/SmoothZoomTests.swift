import XCTest
@testable import ZephyrCore

@MainActor
final class SmoothZoomTests: XCTestCase {

    private func makeCamera() -> EngineCameraManager {
        let cam = EngineCameraManager()
        cam.smoothZoomEnabled = true
        cam.wheelZoomTimeConstant = 0.075
        cam.zoomTransitionDuration = 0.25
        return cam
    }

    func testWheelSmoothZoomConvergesAndPinsAnchor() {
        for rot in [0.0, 0.45] {
            let cam = makeCamera()
            cam.offset = (120.0, -45.0)
            cam.zoom = 2.0
            cam.rotation = rot

            let winW: Int32 = 1280
            let winH: Int32 = 720
            let sx: Float = 910.0
            let sy: Float = 215.0

            let (anchorWX, anchorWY) = EngineCameraManager.screenToWorld(
                screenX: sx, screenY: sy,
                cam: cam.currentTransform(windowWidth: winW, windowHeight: winH))

            let factor = 1.375
            let expectedZoom = cam.zoom * factor
            cam.smoothZoomView(factor: factor, screenX: sx, screenY: sy, windowWidth: winW, windowHeight: winH)

            XCTAssertTrue(cam.isAnimating)
            // First step moves partway, not all the way.
            XCTAssertTrue(cam.stepAnimation(deltaSec: 1.0 / 60.0))
            XCTAssertGreaterThan(cam.zoom, 2.0)
            XCTAssertLessThan(cam.zoom, expectedZoom)

            var steps = 1
            while cam.isAnimating && steps < 200 {
                let p = EngineCameraManager.worldToScreen(
                    worldX: anchorWX, worldY: anchorWY,
                    cam: cam.currentTransform(windowWidth: winW, windowHeight: winH))
                XCTAssertEqual(Double(p.x), Double(sx), accuracy: 1e-3, "Anchor X drifted (rot=\(rot), step=\(steps))")
                XCTAssertEqual(Double(p.y), Double(sy), accuracy: 1e-3, "Anchor Y drifted (rot=\(rot), step=\(steps))")
                cam.stepAnimation(deltaSec: 1.0 / 60.0)
                steps += 1
            }

            XCTAssertFalse(cam.isAnimating, "Wheel zoom should converge within 200 frames (rot=\(rot))")
            XCTAssertEqual(cam.zoom, expectedZoom, accuracy: expectedZoom * 1e-3)

            let finalP = EngineCameraManager.worldToScreen(
                worldX: anchorWX, worldY: anchorWY,
                cam: cam.currentTransform(windowWidth: winW, windowHeight: winH))
            XCTAssertEqual(Double(finalP.x), Double(sx), accuracy: 1e-3)
            XCTAssertEqual(Double(finalP.y), Double(sy), accuracy: 1e-3)
        }
    }

    func testWheelRapidAccumulation() {
        let cam = makeCamera()
        cam.offset = (10.0, 20.0)
        cam.zoom = 1.5
        let winW: Int32 = 1000
        let winH: Int32 = 800
        let sx: Float = 300.0
        let sy: Float = 600.0

        let (anchorWX, anchorWY) = EngineCameraManager.screenToWorld(
            screenX: sx, screenY: sy,
            cam: cam.currentTransform(windowWidth: winW, windowHeight: winH))

        let factor = 1.375
        for _ in 0..<4 {
            cam.smoothZoomView(factor: factor, screenX: sx, screenY: sy, windowWidth: winW, windowHeight: winH)
            cam.stepAnimation(deltaSec: 1.0 / 120.0)
        }

        let expectedZoom = 1.5 * pow(factor, 4.0)
        var steps = 0
        while cam.isAnimating && steps < 240 {
            cam.stepAnimation(deltaSec: 1.0 / 60.0)
            steps += 1
        }

        XCTAssertFalse(cam.isAnimating)
        XCTAssertEqual(cam.zoom, expectedZoom, accuracy: expectedZoom * 1e-3)
        let finalP = EngineCameraManager.worldToScreen(
            worldX: anchorWX, worldY: anchorWY,
            cam: cam.currentTransform(windowWidth: winW, windowHeight: winH))
        XCTAssertEqual(Double(finalP.x), Double(sx), accuracy: 1e-3)
        XCTAssertEqual(Double(finalP.y), Double(sy), accuracy: 1e-3)
    }

    func testWheelDirectionReversal() {
        let cam = makeCamera()
        cam.zoom = 1.0
        let winW: Int32 = 800
        let winH: Int32 = 600

        // Scroll in 4 notches.
        for _ in 0..<4 {
            cam.smoothZoomView(factor: 1.375, screenX: 400, screenY: 300, windowWidth: winW, windowHeight: winH)
        }
        cam.stepAnimation(deltaSec: 1.0 / 60.0)
        let zoomBeforeReverse = cam.zoom
        XCTAssertGreaterThan(zoomBeforeReverse, 1.0)

        // Reverse one notch: target should now be zoomBeforeReverse / 1.375, immediately zooming out.
        cam.smoothZoomView(factor: 1.0 / 1.375, screenX: 400, screenY: 300, windowWidth: winW, windowHeight: winH)
        cam.stepAnimation(deltaSec: 1.0 / 60.0)
        XCTAssertLessThan(cam.zoom, zoomBeforeReverse)
    }

    func testTransitionWindowZoomStraightLineAndConvergence() {
        let cam = makeCamera()
        let startOX = 0.0
        let startOY = 0.0
        let startZ = 1.0
        let targetOX = 250.0
        let targetOY = -120.0
        let targetZ = 8.0
        let winW: Int32 = 1280
        let winH: Int32 = 720

        cam.offset = (startOX, startOY)
        cam.zoom = startZ

        let startScreen = EngineCameraManager.worldToScreen(
            worldX: targetOX, worldY: targetOY,
            cam: cam.currentTransform(windowWidth: winW, windowHeight: winH))
        let endScreenX = Double(winW) * 0.5
        let endScreenY = Double(winH) * 0.5
        let lineDX = endScreenX - Double(startScreen.x)
        let lineDY = endScreenY - Double(startScreen.y)
        let lineLen = hypot(lineDX, lineDY)
        XCTAssertGreaterThan(lineLen, 1.0)

        cam.animateTo(offsetX: targetOX, offsetY: targetOY, zoom: targetZ, duration: 0.25)
        XCTAssertTrue(cam.isAnimating)

        var prevZoom = startZ
        var frames = 0
        while cam.isAnimating && frames < 60 {
            cam.stepAnimation(deltaSec: 1.0 / 60.0)
            frames += 1

            XCTAssertGreaterThan(cam.zoom, prevZoom)
            prevZoom = cam.zoom

            let p = EngineCameraManager.worldToScreen(
                worldX: targetOX, worldY: targetOY,
                cam: cam.currentTransform(windowWidth: winW, windowHeight: winH))
            let cross = abs((Double(p.x) - Double(startScreen.x)) * lineDY - (Double(p.y) - Double(startScreen.y)) * lineDX)
            let perpDist = cross / lineLen
            XCTAssertEqual(perpDist, 0.0, accuracy: 1e-3, "Target center drifted off straight line at frame \(frames)")
        }

        XCTAssertFalse(cam.isAnimating)
        XCTAssertEqual(cam.zoom, targetZ, accuracy: 1e-9)
        XCTAssertEqual(cam.offset.x, targetOX, accuracy: 1e-9)
        XCTAssertEqual(cam.offset.y, targetOY, accuracy: 1e-9)
    }

    func testExternalMutationCancelsAnimation() {
        let cam = makeCamera()
        let winW: Int32 = 800
        let winH: Int32 = 600

        // panByScreenDelta
        cam.smoothZoomView(factor: 2.0, screenX: 400, screenY: 300, windowWidth: winW, windowHeight: winH)
        XCTAssertTrue(cam.isAnimating)
        cam.panByScreenDelta(dx: 10, dy: 5)
        XCTAssertFalse(cam.isAnimating)

        // applyState
        cam.smoothZoomView(factor: 2.0, screenX: 400, screenY: 300, windowWidth: winW, windowHeight: winH)
        XCTAssertTrue(cam.isAnimating)
        cam.applyState(CameraState(offsetX: 5, offsetY: 6, zoom: 3.0, rotation: 0))
        XCTAssertFalse(cam.isAnimating)

        // setZoom
        cam.smoothZoomView(factor: 2.0, screenX: 400, screenY: 300, windowWidth: winW, windowHeight: winH)
        XCTAssertTrue(cam.isAnimating)
        cam.setZoom(4.0)
        XCTAssertFalse(cam.isAnimating)

        // zoomView
        cam.smoothZoomView(factor: 2.0, screenX: 400, screenY: 300, windowWidth: winW, windowHeight: winH)
        XCTAssertTrue(cam.isAnimating)
        cam.zoomView(factor: 1.5, screenX: 400, screenY: 300, windowWidth: winW, windowHeight: winH)
        XCTAssertFalse(cam.isAnimating)

        // direct offset assignment
        cam.animateTo(offsetX: 100, offsetY: 200, zoom: 5.0)
        XCTAssertTrue(cam.isAnimating)
        cam.offset = (1, 2)
        XCTAssertFalse(cam.isAnimating)
    }

    func testCenteredSmoothZoomConvergesAndKeepsCenterFixed() {
        let cam = makeCamera()
        cam.offset = (120.0, -45.0)
        cam.zoom = 2.0
        cam.rotation = 0.45

        let target = 2.0 * 1.2
        cam.smoothZoomViewCentered(factor: 1.2)
        XCTAssertTrue(cam.isAnimating)

        XCTAssertTrue(cam.stepAnimation(deltaSec: 1.0 / 60.0))
        XCTAssertGreaterThan(cam.zoom, 2.0)
        XCTAssertLessThan(cam.zoom, target)
        XCTAssertEqual(cam.offset.x, 120.0, accuracy: 1e-12)
        XCTAssertEqual(cam.offset.y, -45.0, accuracy: 1e-12)

        var steps = 1
        while cam.isAnimating && steps < 200 {
            cam.stepAnimation(deltaSec: 1.0 / 60.0)
            XCTAssertEqual(cam.offset.x, 120.0, accuracy: 1e-12)
            XCTAssertEqual(cam.offset.y, -45.0, accuracy: 1e-12)
            steps += 1
        }

        XCTAssertFalse(cam.isAnimating)
        XCTAssertEqual(cam.zoom, target, accuracy: target * 1e-3)
    }

    func testCenteredSmoothZoomAccumulatesRapidClicksAndReverses() {
        let cam = makeCamera()
        cam.offset = (10.0, 20.0)
        cam.zoom = 1.5

        for _ in 0..<4 {
            cam.smoothZoomViewCentered(factor: 1.2)
            cam.stepAnimation(deltaSec: 1.0 / 120.0)
        }
        let afterIn = cam.zoom
        XCTAssertGreaterThan(afterIn, 1.5)

        // Reversing should immediately zoom back out from the current value.
        cam.smoothZoomViewCentered(factor: 1.0 / 1.2)
        cam.stepAnimation(deltaSec: 1.0 / 60.0)
        XCTAssertLessThan(cam.zoom, afterIn)

        var steps = 0
        while cam.isAnimating && steps < 240 {
            cam.stepAnimation(deltaSec: 1.0 / 60.0)
            steps += 1
        }
        XCTAssertFalse(cam.isAnimating)
        XCTAssertEqual(cam.offset.x, 10.0, accuracy: 1e-12)
        XCTAssertEqual(cam.offset.y, 20.0, accuracy: 1e-12)
    }

    func testCenteredSmoothZoomDisabledIsSynchronous() {
        let cam = makeCamera()
        cam.smoothZoomEnabled = false
        cam.zoom = 2.0
        cam.offset = (3.0, 4.0)

        cam.smoothZoomViewCentered(factor: 1.2)
        XCTAssertFalse(cam.isAnimating)
        XCTAssertEqual(cam.zoom, 2.4, accuracy: 1e-9)
        XCTAssertEqual(cam.offset.x, 3.0, accuracy: 1e-12)
        XCTAssertEqual(cam.offset.y, 4.0, accuracy: 1e-12)
    }

    func testDuplicateAnimateToDoesNotRestartInFlightTransition() {
        let cam = makeCamera()
        cam.zoom = 1.0
        cam.animateTo(offsetX: 10.0, offsetY: 20.0, zoom: 4.0)
        cam.stepAnimation(deltaSec: 0.1)
        let midZoom = cam.zoom
        let midOffset = cam.offset

        cam.animateTo(offsetX: 10.0, offsetY: 20.0, zoom: 4.0)
        XCTAssertTrue(cam.isAnimating)
        XCTAssertEqual(cam.zoom, midZoom, accuracy: 1e-12)
        XCTAssertEqual(cam.offset.x, midOffset.x, accuracy: 1e-12)
        XCTAssertEqual(cam.offset.y, midOffset.y, accuracy: 1e-12)
    }

    func testDisabledSmoothZoomIsSynchronous() {
        let cam = makeCamera()
        cam.smoothZoomEnabled = false
        cam.offset = (0, 0)
        cam.zoom = 1.0

        cam.smoothZoomView(factor: 2.0, screenX: 400, screenY: 300, windowWidth: 800, windowHeight: 600)
        XCTAssertFalse(cam.isAnimating)
        XCTAssertEqual(cam.zoom, 2.0, accuracy: 1e-9)

        cam.animateTo(offsetX: 50, offsetY: -25, zoom: 4.0)
        XCTAssertFalse(cam.isAnimating)
        XCTAssertEqual(cam.zoom, 4.0, accuracy: 1e-9)
        XCTAssertEqual(cam.offset.x, 50.0, accuracy: 1e-9)
        XCTAssertEqual(cam.offset.y, -25.0, accuracy: 1e-9)
    }
}
