import XCTest
import CSDL3
@testable import ZephyrCore

final class GPURenderBoundsTests: XCTestCase {

    // MARK: - clampedScissor

    func testClampedScissorInBounds() {
        let rect = GPURenderBounds.clampedScissor(
            minX: 10, minY: 20, maxX: 210, maxY: 120,
            targetWidth: 1920, targetHeight: 1080
        )
        XCTAssertNotNil(rect)
        XCTAssertEqual(rect?.x, 10)
        XCTAssertEqual(rect?.y, 20)
        XCTAssertEqual(rect?.w, 200)
        XCTAssertEqual(rect?.h, 100)
    }

    func testClampedScissorExceedingRightAndBottomBounds() {
        let rect = GPURenderBounds.clampedScissor(
            minX: 1800, minY: 1000, maxX: 2200, maxY: 1300,
            targetWidth: 1920, targetHeight: 1080
        )
        XCTAssertNotNil(rect)
        XCTAssertEqual(rect?.x, 1800)
        XCTAssertEqual(rect?.y, 1000)
        XCTAssertEqual(rect?.w, 120)
        XCTAssertEqual(rect?.h, 80)
        XCTAssertLessThanOrEqual((rect?.x ?? 0) + (rect?.w ?? 0), 1920)
        XCTAssertLessThanOrEqual((rect?.y ?? 0) + (rect?.h ?? 0), 1080)
    }

    func testClampedScissorNegativeMinCoordinates() {
        let rect = GPURenderBounds.clampedScissor(
            minX: -50.25, minY: -10.5, maxX: 100.25, maxY: 50.5,
            targetWidth: 800, targetHeight: 600
        )
        XCTAssertNotNil(rect)
        XCTAssertEqual(rect?.x, 0)
        XCTAssertEqual(rect?.y, 0)
        XCTAssertEqual(rect?.w, 101)
        XCTAssertEqual(rect?.h, 51)
    }

    func testClampedScissorCompletelyOffScreenReturnsNil() {
        XCTAssertNil(GPURenderBounds.clampedScissor(
            minX: -200, minY: 10, maxX: -1, maxY: 100,
            targetWidth: 800, targetHeight: 600
        ))
        XCTAssertNil(GPURenderBounds.clampedScissor(
            minX: 800, minY: 10, maxX: 900, maxY: 100,
            targetWidth: 800, targetHeight: 600
        ))
        XCTAssertNil(GPURenderBounds.clampedScissor(
            minX: 10, minY: 600, maxX: 100, maxY: 700,
            targetWidth: 800, targetHeight: 600
        ))
    }

    func testClampedScissorInvertedOrZeroAreaReturnsNil() {
        XCTAssertNil(GPURenderBounds.clampedScissor(
            minX: 100, minY: 10, maxX: 100, maxY: 100,
            targetWidth: 800, targetHeight: 600
        ))
        XCTAssertNil(GPURenderBounds.clampedScissor(
            minX: 150, minY: 10, maxX: 100, maxY: 100,
            targetWidth: 800, targetHeight: 600
        ))
        XCTAssertNil(GPURenderBounds.clampedScissor(
            minX: 10, minY: 200, maxX: 100, maxY: 100,
            targetWidth: 800, targetHeight: 600
        ))
    }

    func testClampedScissorZeroTargetReturnsNil() {
        XCTAssertNil(GPURenderBounds.clampedScissor(
            minX: 0, minY: 0, maxX: 100, maxY: 100,
            targetWidth: 0, targetHeight: 600
        ))
        XCTAssertNil(GPURenderBounds.clampedScissor(
            minX: 0, minY: 0, maxX: 100, maxY: 100,
            targetWidth: 800, targetHeight: 0
        ))
    }

    func testClampedScissorNonFiniteAndExtremeFloats() {
        XCTAssertNil(GPURenderBounds.clampedScissor(
            minX: .nan, minY: 0, maxX: 100, maxY: 100,
            targetWidth: 800, targetHeight: 600
        ))
        XCTAssertNil(GPURenderBounds.clampedScissor(
            minX: 0, minY: -.infinity, maxX: 100, maxY: 100,
            targetWidth: 800, targetHeight: 600
        ))
        XCTAssertNil(GPURenderBounds.clampedScissor(
            minX: 0, minY: 0, maxX: .infinity, maxY: 100,
            targetWidth: 800, targetHeight: 600
        ))

        // Extreme finite floats (e.g. ImGui's +/-FLT_MAX unclipped sentinel)
        // clamp safely without Int32 overflow.
        let rect = GPURenderBounds.clampedScissor(
            minX: -1e20, minY: -1e20, maxX: 1e20, maxY: 1e20,
            targetWidth: 1920, targetHeight: 1080
        )
        XCTAssertNotNil(rect)
        XCTAssertEqual(rect?.x, 0)
        XCTAssertEqual(rect?.y, 0)
        XCTAssertEqual(rect?.w, 1920)
        XCTAssertEqual(rect?.h, 1080)
    }

    func testClampedScissorSubPixelEdgeClip() {
        let rect = GPURenderBounds.clampedScissor(
            minX: 1919.6, minY: 1079.2, maxX: 1920.0, maxY: 1080.0,
            targetWidth: 1920, targetHeight: 1080
        )
        XCTAssertNotNil(rect)
        XCTAssertEqual(rect?.x, 1919)
        XCTAssertEqual(rect?.y, 1079)
        XCTAssertEqual(rect?.w, 1)
        XCTAssertEqual(rect?.h, 1)
        XCTAssertEqual((rect?.x ?? 0) + (rect?.w ?? 0), 1920)
        XCTAssertEqual((rect?.y ?? 0) + (rect?.h ?? 0), 1080)
    }

    func testClampedScissorSwapchainSmallerThanImGuiFramebuffer() {
        // ImGui DisplaySize*FramebufferScale was 1920x1080, but swapchain shrunk to 1280x720.
        let rect = GPURenderBounds.clampedScissor(
            minX: 1000, minY: 500, maxX: 1920, maxY: 1080,
            targetWidth: 1280, targetHeight: 720
        )
        XCTAssertNotNil(rect)
        XCTAssertEqual(rect?.x, 1000)
        XCTAssertEqual(rect?.y, 500)
        XCTAssertEqual(rect?.w, 280)
        XCTAssertEqual(rect?.h, 220)
        XCTAssertLessThanOrEqual((rect?.x ?? 0) + (rect?.w ?? 0), 1280)
        XCTAssertLessThanOrEqual((rect?.y ?? 0) + (rect?.h ?? 0), 720)
    }

    // MARK: - clampedLeafViewportAndScissor

    func testClampedLeafRoundingUpReproducer() {
        // Old code: x = 500.5.rounded() = 501, w = 499.5.rounded() = 500 -> x + w = 1001 > 1000.
        let leaf = PaneRect(x: 500.5, y: 0.5, w: 499.5, h: 499.5)
        let bounds = GPURenderBounds.clampedLeafViewportAndScissor(
            rect: leaf, scaleX: 1.0, scaleY: 1.0,
            targetWidth: 1000, targetHeight: 500
        )
        XCTAssertNotNil(bounds)
        guard let b = bounds else { return }
        XCTAssertGreaterThanOrEqual(b.scissor.x, 0)
        XCTAssertGreaterThanOrEqual(b.scissor.y, 0)
        XCTAssertGreaterThanOrEqual(b.scissor.w, 1)
        XCTAssertGreaterThanOrEqual(b.scissor.h, 1)
        XCTAssertLessThanOrEqual(b.scissor.x + b.scissor.w, 1000)
        XCTAssertLessThanOrEqual(b.scissor.y + b.scissor.h, 500)
        XCTAssertLessThanOrEqual(b.viewport.x + b.viewport.w, 1000.0)
        XCTAssertLessThanOrEqual(b.viewport.y + b.viewport.h, 500.0)
    }

    func testClampedLeafFractionalDPIScalesStayInBounds() {
        let scales: [Float] = [1.25, 1.5, 1.75]
        for scale in scales {
            let targetW = UInt32((Float(1201) * scale).rounded())
            let targetH = UInt32((Float(777) * scale).rounded())
            let leaves = [
                PaneRect(x: 0, y: 0, w: 600.5, h: 777),
                PaneRect(x: 600.5, y: 0, w: 600.5, h: 777),
                PaneRect(x: 0, y: 388.5, w: 1201, h: 388.5),
            ]
            for leaf in leaves {
                let bounds = GPURenderBounds.clampedLeafViewportAndScissor(
                    rect: leaf, scaleX: scale, scaleY: scale,
                    targetWidth: targetW, targetHeight: targetH
                )
                XCTAssertNotNil(bounds, "Expected valid bounds for scale \(scale)")
                guard let b = bounds else { continue }
                XCTAssertGreaterThanOrEqual(b.scissor.x, 0)
                XCTAssertGreaterThanOrEqual(b.scissor.y, 0)
                XCTAssertGreaterThanOrEqual(b.scissor.w, 1)
                XCTAssertGreaterThanOrEqual(b.scissor.h, 1)
                XCTAssertLessThanOrEqual(b.scissor.x + b.scissor.w, Int32(targetW))
                XCTAssertLessThanOrEqual(b.scissor.y + b.scissor.h, Int32(targetH))
                XCTAssertLessThanOrEqual(b.viewport.x + b.viewport.w, Float(targetW))
                XCTAssertLessThanOrEqual(b.viewport.y + b.viewport.h, Float(targetH))
            }
        }
    }

    func testClampedLeafStaleRectLargerThanShrunkSwapchain() {
        let staleLeaf = PaneRect(x: 400, y: 300, w: 800, h: 600)
        let bounds = GPURenderBounds.clampedLeafViewportAndScissor(
            rect: staleLeaf, scaleX: 1.0, scaleY: 1.0,
            targetWidth: 640, targetHeight: 480
        )
        XCTAssertNotNil(bounds)
        XCTAssertEqual(bounds?.scissor.x, 400)
        XCTAssertEqual(bounds?.scissor.y, 300)
        XCTAssertEqual(bounds?.scissor.w, 240)
        XCTAssertEqual(bounds?.scissor.h, 180)
    }

    func testClampedLeafOffScreenOrInvalidReturnsNil() {
        XCTAssertNil(GPURenderBounds.clampedLeafViewportAndScissor(
            rect: PaneRect(x: 800, y: 0, w: 200, h: 300),
            scaleX: 1.0, scaleY: 1.0,
            targetWidth: 800, targetHeight: 600
        ))
        XCTAssertNil(GPURenderBounds.clampedLeafViewportAndScissor(
            rect: PaneRect(x: 0, y: 0, w: 100, h: 100),
            scaleX: 0, scaleY: 1.0,
            targetWidth: 800, targetHeight: 600
        ))
        XCTAssertNil(GPURenderBounds.clampedLeafViewportAndScissor(
            rect: PaneRect(x: 0, y: 0, w: 100, h: 100),
            scaleX: 1.0, scaleY: 1.0,
            targetWidth: 0, targetHeight: 600
        ))
    }
}
