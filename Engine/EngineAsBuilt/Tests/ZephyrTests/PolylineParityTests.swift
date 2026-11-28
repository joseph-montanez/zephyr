import XCTest
import ZephyrLisp
@testable import ZephyrCore

/// AutoCAD-LT parity for PLINE: arc solver math, exact prompt strings,
/// per-state option lists, PLINEWID, and scripted end-to-end runs.
///
/// Contract sources: the inspected LinceCAD PLINE manual (AutoCAD behavior)
/// and the repo's own scripted-PLINE precedent (tangent arcs, Width rules).
@MainActor
final class PolylineParityTests: XCTestCase {

    // MARK: - Harness (mirrors LispCADHostTests / PeditCommandTests)

    private func makeHost() -> LispCADHost {
        let doc = CADDocument()
        doc.addLayer(Layer(name: "0"))
        doc.activeLayerID = doc.findLayer(named: "0")?.handle
        let host = LispCADHost(
            document: doc,
            selection: CADSelectionManager(),
            processor: CADCommandProcessor())
        host.output = { _ in }
        return host
    }

    private func eval(
        _ source: String, host: LispCADHost, env: inout LispEnvironment
    ) async throws -> LispValue {
        let forms = try LispReader().readAll(source)
        return try await LispEvaluator().run(forms, env: &env, host: host)
    }

    private func committedPath(_ host: LispCADHost) -> CADPolyline? {
        guard let ent = host.document.allEntities.first,
              case let .polyline(path, _)? = ent.localGeometry?.first else { return nil }
        return path
    }

    // MARK: - Arc solver: tangent arcs

    func testTangentArcQuarterCircle() {
        // East tangent at origin, endpoint NE: 90-deg CCW arc.
        guard let sol = PolylineArcMath.tangentArc(
            from: Vector3(x: 0, y: 0, z: 0), tangent: 0,
            to: Vector3(x: 10, y: 10, z: 0)) else {
            return XCTFail("expected a tangent arc")
        }
        XCTAssertEqual(sol.sweep, Double.pi / 2, accuracy: 1e-9)
        XCTAssertEqual(sol.bulge, tan(Double.pi / 8), accuracy: 1e-9)
        XCTAssertEqual(sol.radius, 10, accuracy: 1e-9)
        XCTAssertEqual(sol.center.x, 0, accuracy: 1e-9)
        XCTAssertEqual(sol.center.y, 10, accuracy: 1e-9)
        XCTAssertEqual(sol.endTangent, Double.pi / 2, accuracy: 1e-9)
        XCTAssertEqual(sol.endPoint.x, 10, accuracy: 1e-9)
        XCTAssertEqual(sol.endPoint.y, 10, accuracy: 1e-9)
    }

    func testTangentArcClockwise() {
        guard let sol = PolylineArcMath.tangentArc(
            from: Vector3(x: 0, y: 0, z: 0), tangent: 0,
            to: Vector3(x: 10, y: -10, z: 0)) else {
            return XCTFail("expected a tangent arc")
        }
        XCTAssertEqual(sol.sweep, -Double.pi / 2, accuracy: 1e-9)
        XCTAssertEqual(sol.bulge, -tan(Double.pi / 8), accuracy: 1e-9)
    }

    func testTangentArcDegenerateCollinear() {
        // Endpoint on the tangent line: no arc exists; caller draws straight.
        XCTAssertNil(PolylineArcMath.tangentArc(
            from: Vector3(x: 0, y: 0, z: 0), tangent: 0,
            to: Vector3(x: 10, y: 0, z: 0)))
        XCTAssertNil(PolylineArcMath.tangentArc(
            from: Vector3(x: 0, y: 0, z: 0), tangent: 0,
            to: Vector3(x: 0, y: 0, z: 0)))
    }

    func testTangentArcMatchesScriptedPrecedent() {
        // The old scripted formula (bulge = tan(alpha/2)) must agree.
        let p0 = Vector3(x: 5, y: 0, z: 0)
        let tangent = Double.pi / 4
        let p1 = Vector3(x: 12, y: 9, z: 0)
        guard let sol = PolylineArcMath.tangentArc(from: p0, tangent: tangent, to: p1) else {
            return XCTFail("expected a tangent arc")
        }
        let chordAngle = atan2(p1.y - p0.y, p1.x - p0.x)
        var alpha = chordAngle - tangent
        while alpha > Double.pi { alpha -= 2 * Double.pi }
        while alpha < -Double.pi { alpha += 2 * Double.pi }
        XCTAssertEqual(sol.bulge, tan(alpha / 2), accuracy: 1e-12)
    }

    // MARK: - Arc solver: three-point / center / chord

    func testThreePointSemicircle() {
        guard let sol = PolylineArcMath.threePointArc(
            p0: Vector3(x: 10, y: 0, z: 0),
            p1: Vector3(x: 0, y: 10, z: 0),
            p2: Vector3(x: -10, y: 0, z: 0)) else {
            return XCTFail("expected a three-point arc")
        }
        XCTAssertEqual(sol.sweep, Double.pi, accuracy: 1e-9)
        XCTAssertEqual(sol.bulge, 1.0, accuracy: 1e-9)
        XCTAssertEqual(sol.radius, 10, accuracy: 1e-9)
    }

    func testThreePointClockwise() {
        guard let sol = PolylineArcMath.threePointArc(
            p0: Vector3(x: 10, y: 0, z: 0),
            p1: Vector3(x: 0, y: -10, z: 0),
            p2: Vector3(x: -10, y: 0, z: 0)) else {
            return XCTFail("expected a three-point arc")
        }
        XCTAssertEqual(sol.sweep, -Double.pi, accuracy: 1e-9)
        XCTAssertEqual(sol.bulge, -1.0, accuracy: 1e-9)
    }

    func testThreePointCollinearIsNil() {
        XCTAssertNil(PolylineArcMath.threePointArc(
            p0: Vector3(x: 0, y: 0, z: 0),
            p1: Vector3(x: 5, y: 0, z: 0),
            p2: Vector3(x: 10, y: 0, z: 0)))
    }

    func testCenterEndpointCCW() {
        // Center (0,0), start (10,0), pick (0,10): CCW quarter arc.
        guard let sol = PolylineArcMath.centerEndpointArc(
            center: Vector3(x: 0, y: 0, z: 0), radius: 10,
            start: Vector3(x: 10, y: 0, z: 0),
            toward: Vector3(x: 0, y: 10, z: 0), counterclockwise: true) else {
            return XCTFail("expected a center/endpoint arc")
        }
        XCTAssertEqual(sol.sweep, Double.pi / 2, accuracy: 1e-9)
        XCTAssertEqual(sol.endPoint.x, 0, accuracy: 1e-9)
        XCTAssertEqual(sol.endPoint.y, 10, accuracy: 1e-9)
    }

    func testCenterEndpointSnapsOffCirclePick() {
        // The pick fixes only the end angle: radius stays exact.
        guard let sol = PolylineArcMath.centerEndpointArc(
            center: Vector3(x: 0, y: 0, z: 0), radius: 10,
            start: Vector3(x: 10, y: 0, z: 0),
            toward: Vector3(x: 1, y: 9, z: 0), counterclockwise: true) else {
            return XCTFail("expected a center/endpoint arc")
        }
        XCTAssertEqual(hypot(sol.endPoint.x, sol.endPoint.y), 10, accuracy: 1e-9)
        XCTAssertGreaterThan(sol.endPoint.y, 0)
    }

    func testCenterSweepAndChord() {
        guard let sweep = PolylineArcMath.centerSweepArc(
            center: Vector3(x: 0, y: 0, z: 0), radius: 10,
            start: Vector3(x: 10, y: 0, z: 0), sweep: Double.pi / 2) else {
            return XCTFail("expected a sweep arc")
        }
        XCTAssertEqual(sweep.endPoint.x, 0, accuracy: 1e-9)
        XCTAssertEqual(sweep.endPoint.y, 10, accuracy: 1e-9)
        // Chord 10 on r=10: minor arc of 60 degrees.
        guard let minor = PolylineArcMath.centerChordArc(
            center: Vector3(x: 0, y: 0, z: 0), radius: 10,
            start: Vector3(x: 10, y: 0, z: 0), chordLength: 10) else {
            return XCTFail("expected a chord arc")
        }
        XCTAssertEqual(minor.sweep, Double.pi / 3, accuracy: 1e-9)
        // Negative chord = major arc; over-diameter is rejected.
        guard let major = PolylineArcMath.centerChordArc(
            center: Vector3(x: 0, y: 0, z: 0), radius: 10,
            start: Vector3(x: 10, y: 0, z: 0), chordLength: -10) else {
            return XCTFail("expected a major chord arc")
        }
        XCTAssertEqual(major.sweep, -Double.pi / 3, accuracy: 1e-9)
        XCTAssertNil(PolylineArcMath.centerChordArc(
            center: Vector3(x: 0, y: 0, z: 0), radius: 10,
            start: Vector3(x: 10, y: 0, z: 0), chordLength: 25))
        XCTAssertNil(PolylineArcMath.centerChordArc(
            center: Vector3(x: 0, y: 0, z: 0), radius: 10,
            start: Vector3(x: 10, y: 0, z: 0), chordLength: 0))
    }

    func testDirectedSweep() {
        XCTAssertEqual(
            PolylineArcMath.directedSweep(from: 0, to: Double.pi / 2, counterclockwise: true),
            Double.pi / 2, accuracy: 1e-12)
        XCTAssertEqual(
            PolylineArcMath.directedSweep(from: Double.pi / 2, to: 0, counterclockwise: true),
            3 * Double.pi / 2, accuracy: 1e-12)
        XCTAssertEqual(
            PolylineArcMath.directedSweep(from: 0, to: Double.pi / 2, counterclockwise: false),
            -3 * Double.pi / 2, accuracy: 1e-12)
    }

    // MARK: - Prompt strings (AutoCAD wording, pinned verbatim)

    func testPromptStrings() {
        XCTAssertEqual(PolylineCommand.promptStart, "Specify start point:")
        XCTAssertEqual(
            PolylineCommand.promptLineNext(closeAvailable: false),
            "Specify next point or [Arc/Halfwidth/Length/Undo/Width]:")
        XCTAssertEqual(
            PolylineCommand.promptLineNext(closeAvailable: true),
            "Specify next point or [Arc/Close/Halfwidth/Length/Undo/Width]:")
        XCTAssertEqual(
            PolylineCommand.promptArcNext(closeAvailable: false),
            "Specify endpoint of arc or [Angle/CEnter/Direction/Halfwidth/Line/Radius/Second pt/Undo/Width]:")
        XCTAssertEqual(
            PolylineCommand.promptArcNext(closeAvailable: true),
            "Specify endpoint of arc or [Angle/CEnter/CLose/Direction/Halfwidth/Line/Radius/Second pt/Undo/Width]:")
        XCTAssertEqual(
            PolylineCommand.promptArcAngleEndpoint, "Specify endpoint of arc or [CEnter/Radius]:")
        XCTAssertEqual(PolylineCommand.promptArcCenter, "Specify center point of arc:")
        XCTAssertEqual(
            PolylineCommand.promptArcCenterEndpoint, "Specify endpoint of arc or [Angle/Length]:")
        XCTAssertEqual(
            PolylineCommand.promptArcRadiusEndpoint, "Specify endpoint of arc or [Angle]:")
        XCTAssertEqual(
            PolylineCommand.promptArcDirection,
            "Specify the tangent direction for the start point of arc:")
        XCTAssertEqual(PolylineCommand.promptArcRadius, "Specify radius of arc:")
        XCTAssertEqual(PolylineCommand.promptArcSecond, "Specify second point of arc:")
        XCTAssertEqual(PolylineCommand.promptIncludedAngle, "Specify included angle:")
        XCTAssertEqual(PolylineCommand.promptLength, "Specify length of line:")
        XCTAssertEqual(PolylineCommand.promptChordLength, "Specify length of chord:")
        XCTAssertEqual(
            PolylineCommand.promptWidthStart(current: 0, half: false),
            "Specify starting width <0.0000>:")
        XCTAssertEqual(
            PolylineCommand.promptWidthEnd(first: 0.5, half: false),
            "Specify ending width <0.5000>:")
        XCTAssertEqual(
            PolylineCommand.promptWidthStart(current: 0.5, half: true),
            "Specify starting half-width <0.2500>:")
        XCTAssertEqual(
            PolylineCommand.promptWidthEnd(first: 0.5, half: true),
            "Specify ending half-width <0.2500>:")
    }

    // MARK: - Option lists (order + aliases pinned)

    func testLineOptions() {
        XCTAssertEqual(
            PolylineCommand.lineOptions(closeAvailable: false).map(\.value),
            ["Arc", "Halfwidth", "Length", "Undo", "Width"])
        XCTAssertEqual(
            PolylineCommand.lineOptions(closeAvailable: true).map(\.value),
            ["Arc", "Close", "Halfwidth", "Length", "Undo", "Width"])
        let close = PolylineCommand.lineOptions(closeAvailable: true)[1]
        XCTAssertEqual(close.aliases, ["C"])
        let arc = PolylineCommand.lineOptions(closeAvailable: false)[0]
        XCTAssertEqual(arc.aliases, ["A"])
    }

    func testArcOptions() {
        XCTAssertEqual(
            PolylineCommand.arcOptions(closeAvailable: false).map(\.value),
            ["Angle", "CEnter", "Direction", "Halfwidth", "Line", "Radius",
             "Second pt", "Undo", "Width"])
        XCTAssertEqual(
            PolylineCommand.arcOptions(closeAvailable: true).map(\.value),
            ["Angle", "CEnter", "CLose", "Direction", "Halfwidth", "Line", "Radius",
             "Second pt", "Undo", "Width"])
        let center = PolylineCommand.arcOptions(closeAvailable: false)[1]
        XCTAssertTrue(center.aliases.contains("CE"))
        let close = PolylineCommand.arcOptions(closeAvailable: true)[2]
        XCTAssertEqual(close.value, "CLose")
        XCTAssertTrue(close.aliases.contains("CL"))
        let second = PolylineCommand.arcOptions(closeAvailable: false)[6]
        XCTAssertTrue(second.aliases.contains("S"))
    }

    func testArcSubOptionLists() {
        XCTAssertEqual(
            PolylineCommand.arcAngleEndpointOptions.map(\.value), ["CEnter", "Radius"])
        XCTAssertEqual(
            PolylineCommand.arcCenterEndpointOptions.map(\.value), ["Angle", "Length"])
        XCTAssertEqual(
            PolylineCommand.arcRadiusEndpointOptions.map(\.value), ["Angle"])
    }

    // MARK: - PLINEWID

    func testPlineWidthDefaultAndClamp() {
        let processor = CADCommandProcessor()
        XCTAssertEqual(processor.plineWidth, 0)
        processor.plineWidth = 0.5
        XCTAssertEqual(processor.plineWidth, 0.5)
        processor.plineWidth = -1
        XCTAssertEqual(processor.plineWidth, 0)
    }

    func testPlineWidthSysvarValidation() {
        let doc = CADDocument()
        doc.addLayer(Layer(name: "0"))
        let store = LispVarStore()
        XCTAssertNil(store.set("PLINEWID", .real(2.5), document: doc))
        XCTAssertNotNil(store.set("PLINEWID", .real(-1), document: doc))
    }

    // MARK: - Scripted end-to-end (Lisp host, mirrors LispCADHostTests)

    func testScriptedTaperedArcPolyline() async throws {
        let host = makeHost()
        var env = LispEnvironment()
        _ = try await eval(
            #"(command "_.PLINE" '(0 0 0) "_W" 0.5 0.25 '(10 0 0) "_A" '(10 10 0) "_L" '(20 10 0) "_C")"#,
            host: host, env: &env)
        XCTAssertEqual(host.document.allEntities.count, 1)
        guard let path = committedPath(host) else {
            return XCTFail("expected a committed polyline")
        }
        XCTAssertTrue(path.isClosed)
        // Four picked points: straight, tangent arc, straight, straight close.
        XCTAssertEqual(path.vertices.count, 4)
        // Tapered first segment: widths live on the start vertex.
        XCTAssertEqual(path.vertices[0].startWidth, 0.5, accuracy: 1e-12)
        XCTAssertEqual(path.vertices[0].endWidth, 0.25, accuracy: 1e-12)
        XCTAssertEqual(path.vertices[0].bulge, 0, accuracy: 1e-12)
        // Tangent arc east -> north: 180-degree semicircle, bulge 1.
        XCTAssertEqual(path.vertices[1].bulge, 1.0, accuracy: 1e-9)
        XCTAssertEqual(path.vertices[1].startWidth, 0.25, accuracy: 1e-12)
        // Straight close back to the start.
        XCTAssertEqual(path.vertices[3].bulge, 0, accuracy: 1e-12)
    }

    func testScriptedUndoDropsLastVertex() async throws {
        let host = makeHost()
        var env = LispEnvironment()
        _ = try await eval(
            #"(command "_.PLINE" '(0 0 0) '(10 0 0) '(10 10 0) "_U" "_C")"#,
            host: host, env: &env)
        guard let path = committedPath(host) else {
            return XCTFail("expected a committed polyline")
        }
        XCTAssertTrue(path.isClosed)
        XCTAssertEqual(path.vertices.count, 2)
        XCTAssertEqual(path.vertices[1].position.x, 10, accuracy: 1e-12)
        XCTAssertEqual(path.vertices[1].position.y, 0, accuracy: 1e-12)
    }

    func testScriptedLengthContinuesDirection() async throws {
        let host = makeHost()
        var env = LispEnvironment()
        _ = try await eval(
            #"(command "_.PLINE" '(0 0 0) '(10 0 0) "_L" 5.0 "")"#,
            host: host, env: &env)
        guard let path = committedPath(host) else {
            return XCTFail("expected a committed polyline")
        }
        XCTAssertFalse(path.isClosed)
        XCTAssertEqual(path.vertices.count, 3)
        XCTAssertEqual(path.vertices[2].position.x, 15, accuracy: 1e-9)
        XCTAssertEqual(path.vertices[2].position.y, 0, accuracy: 1e-9)
    }

    func testScriptedCenterArc() async throws {
        let host = makeHost()
        var env = LispEnvironment()
        // Center (10,5), start (10,0); CCW endpoint snap toward (20,5).
        _ = try await eval(
            #"(command "_.PLINE" '(0 0 0) '(10 0 0) "_A" "_CE" '(10 5 0) '(20 5 0) "")"#,
            host: host, env: &env)
        guard let path = committedPath(host) else {
            return XCTFail("expected a committed polyline")
        }
        XCTAssertEqual(path.vertices.count, 3)
        XCTAssertEqual(path.vertices[1].bulge, tan(Double.pi / 8), accuracy: 1e-6)
        XCTAssertEqual(path.vertices[2].position.x, 15, accuracy: 1e-6)
        XCTAssertEqual(path.vertices[2].position.y, 5, accuracy: 1e-6)
    }

    func testScriptedSecondPointArc() async throws {
        let host = makeHost()
        var env = LispEnvironment()
        _ = try await eval(
            #"(command "_.PLINE" '(0 0 0) '(10 0 0) "_S" '(15 5 0) '(10 10 0) "")"#,
            host: host, env: &env)
        guard let path = committedPath(host) else {
            return XCTFail("expected a committed polyline")
        }
        XCTAssertEqual(path.vertices.count, 3)
        XCTAssertEqual(path.vertices[1].bulge, 1.0, accuracy: 1e-9)
    }

    func testScriptedArcCloseBulgesToStart() async throws {
        let host = makeHost()
        var env = LispEnvironment()
        _ = try await eval(
            #"(command "_.PLINE" '(0 0 0) '(10 0 0) "_A" '(10 10 0) "_CL")"#,
            host: host, env: &env)
        guard let path = committedPath(host) else {
            return XCTFail("expected a committed polyline")
        }
        XCTAssertTrue(path.isClosed)
        XCTAssertEqual(path.vertices.count, 3)
        // Closing arc: tangent west at (10,10) back to the origin.
        XCTAssertEqual(path.vertices[2].bulge, tan(Double.pi / 8), accuracy: 1e-6)
    }

    func testScriptedWidthCollapse() async throws {
        // Widths apply to the next segment; later segments keep the ending
        // value (and scripted widths stay command-local: the host never hops
        // to the MainActor processor from evaluation).
        let host = makeHost()
        var env = LispEnvironment()
        _ = try await eval(
            #"(command "_.PLINE" '(0 0 0) "_W" 0.5 0.25 '(10 0 0) '(20 0 0) "")"#,
            host: host, env: &env)
        guard let path = committedPath(host) else {
            return XCTFail("expected a committed polyline")
        }
        XCTAssertEqual(path.vertices.count, 3)
        XCTAssertEqual(path.vertices[0].startWidth, 0.5, accuracy: 1e-12)
        XCTAssertEqual(path.vertices[0].endWidth, 0.25, accuracy: 1e-12)
        XCTAssertEqual(path.vertices[1].startWidth, 0.25, accuracy: 1e-12)
        XCTAssertEqual(path.vertices[1].endWidth, 0.25, accuracy: 1e-12)
    }

    func testScriptedUnknownPlineKeywordStillErrors() async throws {
        // Multi-call form: an unknown keyword is buffered, then the closing
        // Enter runs the full line and runPline rejects it.
        let host = makeHost()
        var env = LispEnvironment()
        _ = try await eval(#"(command "_PLINE" '(0 0 0) '(10 0 0))"#, host: host, env: &env)
        _ = try await eval(#"(command "_Q")"#, host: host, env: &env)
        do {
            _ = try await eval(#"(command "")"#, host: host, env: &env)
            XCTFail("unknown keyword should error")
        } catch let error as LispError {
            XCTAssertTrue("\(error)".contains("does not support keyword"), "\(error)")
        }
    }
}
