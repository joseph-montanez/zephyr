import XCTest
@testable import ZephyrCore

/// Headless geometry + prompt checks for PLINE's arc/width math.
@MainActor
final class PolylineCommandTests: XCTestCase {

    func v(_ x: Double, _ y: Double) -> Vector3 { Vector3(x: x, y: y, z: 0) }

    func testBulgeSemicircleFromPerpendicularTangent() {
        // Departing straight up (+Y) toward (2,0) sweeps clockwise over
        // the top semicircle: included angle -90°, bulge = tan(-45°) = -1.
        let b = PolylineMath.bulge(tangent: v(0, 1), start: v(0, 0), end: v(2, 0))
        XCTAssertEqual(b, -1, accuracy: 1e-9)
    }

    func testBulgeParallelTangentIsStraight() {
        let b = PolylineMath.bulge(tangent: v(1, 0), start: v(0, 0), end: v(2, 0))
        XCTAssertEqual(b, 0, accuracy: 1e-9)
    }

    func testBulgeContinuationStraightLine() {
        // Continuing straight: tangent along the chord keeps bulge 0.
        let b = PolylineMath.bulge(tangent: v(1, 0), start: v(1, 1), end: v(3, 1))
        XCTAssertEqual(b, 0, accuracy: 1e-9)
    }

    func testEndTangentOfStraightSegment() {
        let t = PolylineMath.endTangent(start: v(0, 0), end: v(3, 4), bulge: 0)
        XCTAssertEqual(t.x, 0.6, accuracy: 1e-9)
        XCTAssertEqual(t.y, 0.8, accuracy: 1e-9)
    }

    func testEndTangentOfSemicircle() {
        // Positive bulge = CCW sweep: from the west point it passes the
        // south point and arrives at the east point pointing north (+Y).
        let t = PolylineMath.endTangent(start: v(0, 0), end: v(2, 0), bulge: 1)
        XCTAssertEqual(t.x, 0, accuracy: 1e-9)
        XCTAssertEqual(t.y, 1, accuracy: 1e-9)
    }

    func testBulgeThroughPointMatchesSameArc() {
        // The quarter circle's bulge through its midpoint angle.
        guard let solved = PolylineMath.bulgeThroughPoint(
            start: v(1, 0),
            second: v(0.7071067811865476, 0.7071067811865476),
            end: v(0, 1)) else { return XCTFail("solve failed") }
        XCTAssertEqual(solved.center.x, 0, accuracy: 1e-9)
        XCTAssertEqual(solved.center.y, 0, accuracy: 1e-9)
        XCTAssertEqual(solved.bulge, tan(Double.pi / 8), accuracy: 1e-9)
    }

    func testCenterFromStartEndAngle() {
        guard let solved = PolylineMath.centerFromStartEndAngle(
            start: v(0, 0), end: v(2, 0), sweepRad: Double.pi / 2) else {
            return XCTFail("solve failed")
        }
        XCTAssertEqual(solved.center.x, 1, accuracy: 1e-9)
        XCTAssertEqual(solved.center.y, 1, accuracy: 1e-9)
        XCTAssertEqual(solved.bulge, tan(Double.pi / 8), accuracy: 1e-9)
    }

    func testNoOptionsBeforeStartPoint() {
        // Merged input contract: `Specify start point:` offers no keywords
        // (matches AutoCAD). Options appear per step once vertices exist;
        // the full per-state tables are pinned in PolylineParityTests.
        let cmd = PolylineCommand()
        XCTAssertTrue(cmd.commandTextOptions(for: "").isEmpty)
    }

    func testCloseChipRequiresTwoSegments() {
        // Chips are state-gated: no Close before two segments exist.
        let cmd = PolylineCommand()
        XCTAssertFalse(cmd.commandTextOptions(for: "").map(\.value).contains("C"))
        XCTAssertFalse(cmd.commandTextOptions(for: "").map(\.value).contains("Close"))
    }

    func testSeedsNothingBeforeStartPoint() {
        // Merged input contract: with no keywords on offer, letters never
        // open the command line (raw option keys act directly once a step
        // offers them). The protocol default returns the letter only when
        // the current step has options.
        let cmd = PolylineCommand()
        XCTAssertNil(cmd.commandLineSeed(forLetter: "A"))
        XCTAssertNil(cmd.commandLineSeed(forLetter: "C"))
        XCTAssertNil(cmd.commandLineSeed(forLetter: "W"))
    }

    func testSignedSweep() {
        let s = PolylineMath.signedSweep(center: v(0, 0), start: v(1, 0), through: v(0, 1))
        XCTAssertEqual(s, Double.pi / 2, accuracy: 1e-9)
        let cw = PolylineMath.signedSweep(center: v(0, 0), start: v(1, 0), through: v(0, -1))
        XCTAssertEqual(cw, -Double.pi / 2, accuracy: 1e-9)
    }
}
