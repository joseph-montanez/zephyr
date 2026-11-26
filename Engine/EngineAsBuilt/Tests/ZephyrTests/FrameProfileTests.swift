import XCTest
@testable import ZephyrCore

final class FrameProfileTests: XCTestCase {
    func testResetClearsBucketsAndCounters() {
        var p = FrameProfile()
        p.overlayMs = 3.5
        p.layersMs = 1.25
        p.textureUploads = 7
        p.textureUploadBytes = 1024
        p.blockPreviewBuilds = 1116
        p.layerRowsRendered = 22860
        p.layerWarmups = 1
        p.blockRowsRendered = 1500
        p.blockWarmups = 2
        p.layerOrderRecomputes = 60
        p.splineDecompositions = 9
        p.reset()
        XCTAssertEqual(p.overlayMs, 0, accuracy: 1e-12)
        XCTAssertEqual(p.layersMs, 0, accuracy: 1e-12)
        XCTAssertEqual(p.textureUploads, 0)
        XCTAssertEqual(p.textureUploadBytes, 0)
        XCTAssertEqual(p.blockPreviewBuilds, 0)
        XCTAssertEqual(p.layerRowsRendered, 0)
        XCTAssertEqual(p.layerWarmups, 0)
        XCTAssertEqual(p.blockRowsRendered, 0)
        XCTAssertEqual(p.blockWarmups, 0)
        XCTAssertEqual(p.layerOrderRecomputes, 0)
        XCTAssertEqual(p.splineDecompositions, 0)
    }

    func testMeanDividesBucketsButKeepsCounterTotals() {
        var p = FrameProfile()
        p.overlayMs = 120
        p.panelsMs = 60
        p.swapWaitMs = 30
        p.textureUploads = 90
        p.textureUploadBytes = 3 * 1_048_576
        p.blockPreviewBuilds = 10
        let m = p.mean(over: 60)
        XCTAssertEqual(m.overlayMs, 2, accuracy: 1e-9)
        XCTAssertEqual(m.panelsMs, 1, accuracy: 1e-9)
        XCTAssertEqual(m.swapWaitMs, 0.5, accuracy: 1e-9)
        // Counters print as window totals, except per-frame upload means.
        XCTAssertEqual(m.textureUploads, 1)
        XCTAssertEqual(m.textureUploadBytes, 3 * 1_048_576 / 60)
        XCTAssertEqual(m.blockPreviewBuilds, 10)
    }

    func testMeanOverZeroFramesReturnsEmptyWithoutNaN() {
        var p = FrameProfile()
        p.overlayMs = 5
        let m = p.mean(over: 0)
        XCTAssertEqual(m.overlayMs, 0, accuracy: 1e-12)
        let line = p.reportLine(frames: 0)
        XCTAssertFalse(line.contains("nan"), "report line must never print NaN")
        XCTAssertFalse(line.contains("inf"), "report line must never print inf")
    }

    func testReportSuffixCountsRowsAndWarmups() {
        var p = FrameProfile()
        p.layerRowsRendered = 1800
        p.blockRowsRendered = 900
        p.layerWarmups = 1
        p.blockWarmups = 2
        let line = p.reportLine(frames: 60)
        XCTAssertTrue(line.contains("rows:L1800/B900"))
        XCTAssertTrue(line.contains("warm:L1/B2"))
        XCTAssertTrue(line.contains("txtHits:0"))
    }

    func testReportLineContainsEveryBucketAndCounter() {
        var p = FrameProfile()
        p.overlayMs = 60
        p.textureUploads = 2
        p.textureUploadBytes = 2_097_152
        p.blockPreviewBuilds = 3
        p.layerOrderRecomputes = 4
        p.splineDecompositions = 5
        p.splineCacheHits = 7
        let line = p.reportLine(frames: 60)
        XCTAssertTrue(line.hasPrefix("[FrameProfile]"))
        for key in ["overlay:", "panels:", "layers:", "blocks:", "props:",
                    "ribbon:", "cmd:", "sprites:", "pick:", "swapWait:",
                    "imguiUp:", "cadPass:", "cadD:", "uploads:", "previews:",
                    "layerOrders:", "splines:"] {
            XCTAssertTrue(line.contains(key), "report line should contain \(key)")
        }
        XCTAssertTrue(line.contains("uploads:0/2.00MB"))
        XCTAssertTrue(line.contains("previews:3"))
        XCTAssertTrue(line.contains("layerOrders:4"))
        XCTAssertTrue(line.contains("splines:5/7"))
    }
}
