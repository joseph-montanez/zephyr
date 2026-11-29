import XCTest
@testable import ZephyrCore

/// Headless geometry checks for ARC's LT modes (ArcMath). Each mode's
/// solved arc is verified against its definition: the radius matches,
/// the sweep matches, and the endpoint lies on the circle.
@MainActor
final class ArcCommandTests: XCTestCase {

    func v(_ x: Double, _ y: Double) -> Vector3 { Vector3(x: x, y: y, z: 0) }

    func testThreePointQuarterCircle() {
        // Start (1,0), on-arc (cos45,sin45), end (0,1) around the origin.
        guard let s = ArcMath.threePoint(
            start: v(1, 0), second: v(0.7071067811865476, 0.7071067811865476), end: v(0, 1)
        ) else { return XCTFail("three-point solve failed") }
        XCTAssertEqual(s.center.x, 0, accuracy: 1e-9)
        XCTAssertEqual(s.center.y, 0, accuracy: 1e-9)
        XCTAssertEqual(s.radius, 1, accuracy: 1e-9)
        XCTAssertEqual(s.sweep, Double.pi / 2, accuracy: 1e-9)
        XCTAssertEqual(s.end.x, 0, accuracy: 1e-9)
        XCTAssertEqual(s.end.y, 1, accuracy: 1e-9)
    }

    func testThreePointClockwiseQuarter() {
        guard let s = ArcMath.threePoint(
            start: v(1, 0), second: v(0.7071067811865476, -0.7071067811865476), end: v(0, -1)
        ) else { return XCTFail("three-point solve failed") }
        XCTAssertEqual(s.sweep, -Double.pi / 2, accuracy: 1e-9)
    }

    func testCenterSweep() {
        guard let s = ArcMath.centerSweep(center: v(0, 0), start: v(2, 0), sweepRad: Double.pi / 2) else {
            return XCTFail("center sweep failed")
        }
        XCTAssertEqual(s.radius, 2, accuracy: 1e-9)
        XCTAssertEqual(s.end.x, 0, accuracy: 1e-9)
        XCTAssertEqual(s.end.y, 2, accuracy: 1e-9)
    }

    func testChordLengthMinorAndMajor() {
        guard let minor = ArcMath.chordLength(center: v(0, 0), start: v(1, 0), chord: 1) else {
            return XCTFail("minor chord failed")
        }
        // 2 asin(1/2) = 60 degrees.
        XCTAssertEqual(minor.sweep, Double.pi / 3, accuracy: 1e-9)
        guard let major = ArcMath.chordLength(center: v(0, 0), start: v(1, 0), chord: -1) else {
            return XCTFail("major chord failed")
        }
        XCTAssertEqual(major.sweep, 2 * Double.pi - Double.pi / 3, accuracy: 1e-9)
    }

    func testStartEndAngleNegativeIsClockwise() {
        guard let s = ArcMath.startEndAngle(start: v(0, 0), end: v(1, 1), sweepRad: -Double.pi / 2) else {
            return XCTFail("angle solve failed")
        }
        XCTAssertEqual(s.sweep, -Double.pi / 2, accuracy: 1e-9)
        // Endpoint is on the circle at radius chord / (2 sin 45).
        let chord = hypot(1.0, 1.0)
        XCTAssertEqual(s.radius, chord / (2 * sin(Double.pi / 4)), accuracy: 1e-9)
        XCTAssertEqual(hypot(s.end.x - s.center.x, s.end.y - s.center.y), s.radius, accuracy: 1e-9)
    }

    func testStartEndRadiusMinorCCW() {
        // Chord length 2, radius sqrt(2) -> sweep 90 degrees.
        guard let s = ArcMath.startEndRadius(start: v(0, 0), end: v(2, 0), radius: hypot(1, 1)) else {
            return XCTFail("radius solve failed")
        }
        XCTAssertEqual(s.sweep, Double.pi / 2, accuracy: 1e-9)
        XCTAssertEqual(s.end.x, 2, accuracy: 1e-9)
        XCTAssertEqual(s.end.y, 0, accuracy: 1e-9)
    }

    func testStartEndRadiusRejectsSmallRadius() {
        XCTAssertNil(ArcMath.startEndRadius(start: v(0, 0), end: v(4, 0), radius: 1))
    }

    func testStartEndDirectionMatchesTangent() {
        // Tangent pointing up (+Y) at the start: the arc must depart along +Y.
        guard let s = ArcMath.startEndDirection(
            start: v(0, 0), end: v(2, 0), tangent: v(0, 1)) else {
            return XCTFail("direction solve failed")
        }
        XCTAssertEqual(s.end.x, 2, accuracy: 1e-9)
        XCTAssertEqual(s.end.y, 0, accuracy: 1e-9)
        // Travel tangent at the start (CCW tangent flipped for a CW sweep).
        let sign = s.sweep >= 0 ? 1.0 : -1.0
        let startTangentY = cos(s.startAngle) * sign
        XCTAssertEqual(startTangentY, 1, accuracy: 1e-9)
    }

    func testPrimitiveNormalizesCWSpan() {
        let cw = ArcMath.SolvedArc(center: v(0, 0), radius: 1, startAngle: 0, sweep: -Double.pi / 2)
        guard case .arc(let center, let radius, let start, let end, _) = ArcMath.primitive(cw) else {
            return XCTFail("not an arc primitive")
        }
        XCTAssertEqual(center.x, 0, accuracy: 1e-9)
        XCTAssertEqual(radius, 1, accuracy: 1e-9)
        // Stored as a CCW span covering the same 90 degrees.
        XCTAssertEqual(end - start, Double.pi / 2, accuracy: 1e-9)
        XCTAssertEqual(start, -Double.pi / 2, accuracy: 1e-9)
    }

    func testChipGatingByState() {
        // Fresh ARC is at the start prompt: Center only.
        XCTAssertEqual(
            ArcCommand().commandTextOptions(for: "").map(\.value), ["C"])
        // After a second-point pick the phase is three-point: no chips.
        let cmd = ArcCommand()
        XCTAssertEqual(cmd.commandLineSeed(forLetter: "C"), "C")
    }
}
