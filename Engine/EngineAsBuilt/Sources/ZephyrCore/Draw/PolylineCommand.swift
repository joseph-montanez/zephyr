import Foundation
import CSDL3
import ImGui
import SwiftSDL

// =========================================================================
// MARK: - PolylineMath
// =========================================================================

/// Pure geometry behind PLINE's arc modes (headless-testable). Bulge sign
/// follows `CADPolyline`: positive = counterclockwise sweep.
public enum PolylineMath {
    /// Bulge of the arc from `start` to `end` whose start tangent is
    /// `tangent` (unit, or any non-zero vector). The included angle psi
    /// is measured from the tangent to the chord; bulge = tan(psi/2).
    /// A tangent parallel to the chord degenerates to a straight segment.
    public static func bulge(tangent: Vector3, start: Vector3, end: Vector3) -> Double {
        let tx = tangent.x, ty = tangent.y
        let cx = end.x - start.x, cy = end.y - start.y
        let chordLen = hypot(cx, cy)
        let tLen = hypot(tx, ty)
        guard chordLen > 1e-9, tLen > 1e-9 else { return 0 }
        let ux = tx / tLen, uy = ty / tLen
        let vx = cx / chordLen, vy = cy / chordLen
        let psi = atan2(ux * vy - uy * vx, ux * vx + uy * vy)
        if abs(abs(psi) - Double.pi) < 1e-9 || abs(psi) < 1e-12 { return 0 }
        return tan(psi / 2.0)
    }

    /// End tangent direction of a segment. `bulge == 0` is a straight
    /// segment; otherwise the tangent at `endAngle` of the arc.
    public static func endTangent(start: Vector3, end: Vector3, bulge: Double) -> Vector3 {
        let chordLen = hypot(end.x - start.x, end.y - start.y)
        guard chordLen > 1e-9 else { return Vector3(x: 1, y: 0, z: 0) }
        if abs(bulge) < 1e-12 {
            return Vector3(x: (end.x - start.x) / chordLen, y: (end.y - start.y) / chordLen, z: 0)
        }
        let dx = end.x - start.x, dy = end.y - start.y
        let factor = (1.0 - bulge * bulge) / (4.0 * bulge)
        let cx = (start.x + end.x) * 0.5 - dy * factor
        let cy = (start.y + end.y) * 0.5 + dx * factor
        let startAngle = atan2(start.y - cy, start.x - cx)
        let endAngle = startAngle + 4.0 * atan(bulge)
        let ccw = (-sin(endAngle), cos(endAngle))
        let sign = bulge > 0 ? 1.0 : -1.0
        return Vector3(x: ccw.0 * sign, y: ccw.1 * sign, z: 0)
    }

    /// Bulge + center for the arc through `start`, `second`, `end`
    /// (the arc passes through the second point, like ARC's three-point).
    public static func bulgeThroughPoint(
        start: Vector3, second: Vector3, end: Vector3
    ) -> (center: Vector3, radius: Double, bulge: Double)? {
        guard let solved = CADGeometryMath.circleThroughThreePoints(start, second, end) else { return nil }
        let startAngle = atan2(start.y - solved.center.y, start.x - solved.center.x)
        let endAngle = atan2(end.y - solved.center.y, end.x - solved.center.x)
        let midAngle = atan2(second.y - solved.center.y, second.x - solved.center.x)
        let twoPi = 2.0 * Double.pi
        func norm(_ v: Double) -> Double {
            var r = v.truncatingRemainder(dividingBy: twoPi)
            if r < 0 { r += twoPi }
            return r
        }
        let ccwSweep = norm(endAngle - startAngle)
        let midOnCCW = CADGeometryMath.angleIsOnCCWSweep(angle: midAngle, start: startAngle, end: startAngle + ccwSweep)
        if midOnCCW {
            return (solved.center, solved.radius, tan(ccwSweep / 4.0))
        } else {
            let cwSweep = twoPi - ccwSweep
            return (solved.center, solved.radius, -tan(cwSweep / 4.0))
        }
    }

    /// Center of the arc from `start` to `end` with included angle
    /// `sweepRad` (signed: positive = counterclockwise sweep). Radius is
    /// chord / (2 sin(sweep/2)); a half-turn is undefined (returns nil).
    public static func centerFromStartEndAngle(
        start: Vector3, end: Vector3, sweepRad: Double
    ) -> (center: Vector3, radius: Double, bulge: Double)? {
        let dx = end.x - start.x, dy = end.y - start.y
        let chord = hypot(dx, dy)
        guard chord > 1e-9 else { return nil }
        let half = sweepRad / 2.0
        guard abs(sin(half)) > 1e-9 else { return nil }
        let radius = chord / (2.0 * abs(sin(half)))
        // Leverage: center lies at distance h from the chord midpoint, on
        // the left of the chord when sweeping CCW (minor and major alike).
        let h = (chord / 2.0) / tan(half)
        let mx = (start.x + end.x) * 0.5, my = (start.y + end.y) * 0.5
        let leftX = -dy / chord, leftY = dx / chord
        let center = Vector3(x: mx + leftX * h, y: my + leftY * h, z: start.z)
        return (center, radius, tan(sweepRad / 4.0))
    }

    /// Center + sweep for the arc from `start` to `end` with radius
    /// `radius` (signed: positive = minor counterclockwise, negative =
    /// major counterclockwise).
    public static func centerFromStartEndRadius(
        start: Vector3, end: Vector3, radius: Double
    ) -> (center: Vector3, radius: Double, bulge: Double)? {
        let dx = end.x - start.x, dy = end.y - start.y
        let chord = hypot(dx, dy)
        let r = abs(radius)
        guard chord > 1e-9, r > 1e-9, chord <= 2.0 * r + 1e-9 else { return nil }
        let clamped = min(1.0, chord / (2.0 * r))
        let minorSweep = 2.0 * asin(clamped)
        let sweep = radius >= 0 ? minorSweep : 2.0 * Double.pi - minorSweep
        let h = sqrt(max(0, r * r - (chord / 2.0) * (chord / 2.0)))
        let mx = (start.x + end.x) * 0.5, my = (start.y + end.y) * 0.5
        let leftX = -dy / chord, leftY = dx / chord
        // Minor CCW puts the center left of the chord; major CCW is the
        // complementary circle, whose center sits on the right.
        let side = radius >= 0 ? 1.0 : -1.0
        let center = Vector3(x: mx + leftX * h * side, y: my + leftY * h * side, z: start.z)
        return (center, r, tan(sweep / 4.0))
    }

    /// Endpoint of the CCW arc centered at `center` starting at `start`
    /// with the given signed sweep in radians.
    public static func endpointOnCenter(center: Vector3, start: Vector3, sweepRad: Double) -> Vector3 {
        let r = hypot(start.x - center.x, start.y - center.y)
        let a = atan2(start.y - center.y, start.x - center.x) + sweepRad
        return Vector3(x: center.x + cos(a) * r, y: center.y + sin(a) * r, z: start.z)
    }

    /// Signed sweep (-π..π] from the start radius to the through radius.
    public static func signedSweep(center: Vector3, start: Vector3, through: Vector3) -> Double {
        let r1x = start.x - center.x, r1y = start.y - center.y
        let r2x = through.x - center.x, r2y = through.y - center.y
        let l1 = hypot(r1x, r1y), l2 = hypot(r2x, r2y)
        guard l1 > 1e-9, l2 > 1e-9 else { return 0 }
        return atan2((r1x * r2y - r1y * r2x) / (l1 * l2), (r1x * r2x + r1y * r2y) / (l1 * l2))
    }

    /// Sweep from `start` to the ray center→`through` (CCW, 0..<2π).
    public static func ccwSweep(center: Vector3, start: Vector3, through: Vector3) -> Double {
        let startAngle = atan2(start.y - center.y, start.x - center.x)
        let throughAngle = atan2(through.y - center.y, through.x - center.x)
        var sweep = throughAngle - startAngle
        let twoPi = 2.0 * Double.pi
        while sweep < 0 { sweep += twoPi }
        while sweep >= twoPi { sweep -= twoPi }
        return sweep
    }
}

// =========================================================================
// MARK: - PolylineCommand
// =========================================================================

/// AutoCAD PLINE parity: interleaved line/arc segments with widths,
/// dynamic distance/angle entry, and keyword modes. Keywords only act on
/// Enter/Space or a chip click — a bare letter merely seeds the command
/// line (see `commandLineSeed`). Closes as a single closed polyline.
@MainActor
public final class PolylineCommand: FeatureCommand {

    private enum Mode { case line, arc }

    private enum WidthKind: Equatable { case width, halfwidth }

    /// Pending keyword sub-state. `.none` = vertex prompts per mode.
    private enum Pending: Equatable {
        case none
        case center                            // CEnter: pick the center
        case endAfterCenter(center: Vector3)   // pick end / Angle / chord Length
        case angleValue(center: Vector3?)      // Angle: included angle next
        case endAfterAngle(sweep: Double)      // then pick endpoint
        case chordValue(center: Vector3)       // chord Length next
        case radiusValue                       // Radius: value next
        case endAfterRadius(radius: Double)    // then pick endpoint
        case directionPick                     // Direction: pick tangent
        case directionEnd(tangent: Vector3)    // then pick endpoint
        case secondPoint                       // Second pt: pick point on arc
        case secondEnd(second: Vector3)        // then pick endpoint
        case widthStart(kind: WidthKind)       // Width/Halfwidth: start next
        case widthEnd(kind: WidthKind, start: Double)  // then end
        case lengthValue                       // Length: length next
    }

    private var vertices: [CADPolylineVertex] = []
    private var mode: Mode = .line
    /// Entering any sub-prompt clears the dynamic buffers, so a locked
    /// Length (or a typed radius) can never leak into the next numeric
    /// answer (e.g. Length 200 followed by Radius typing "50" must read
    /// 50, not 200.050). Vertex prompts (`.none`) keep the buffers so a
    /// locked length survives until the segment is placed.
    private var pending: Pending = .none {
        didSet {
            if pending != oldValue, pending != .none {
                input.reset()
            }
        }
    }
    private var currentStartWidth: Double = 0
    private var currentEndWidth: Double = 0
    private var currentMouseWorldX: Double = 0
    private var currentMouseWorldY: Double = 0
    private var input = DynamicNumericInput()

    public init() {}

    public func start(engine: PhrostEngine, processor: CADCommandProcessor) {
        vertices.removeAll()
        mode = .line
        pending = .none
        currentStartWidth = 0
        currentEndWidth = 0
        currentMouseWorldX = 0
        currentMouseWorldY = 0
        input.reset()
        processor.commandPrompt = "Specify start point:"
    }

    public func cancel(engine: PhrostEngine, processor: CADCommandProcessor) {
        vertices.removeAll()
        input.reset()
    }

    public func getDrawingSnapPoints() -> [Vector3] { vertices.map(\.position) }

    private var segmentCount: Int { max(0, vertices.count - 1) }

    private func prompt(for mode: Mode, afterPoints count: Int) -> String {
        switch mode {
        case .line:
            let opts = count >= 2
                ? "[Arc/Close/Halfwidth/Length/Undo/Width]"
                : "[Arc/Halfwidth/Length/Undo/Width]"
            return "Specify next point or \(opts):"
        case .arc:
            let opts = count >= 2
                ? "[Angle/CEnter/CLose/Direction/Halfwidth/Line/Radius/Second pt/Undo/Width]"
                : "[Angle/CEnter/Direction/Halfwidth/Line/Radius/Second pt/Undo/Width]"
            return "Specify endpoint of arc (hold Ctrl to switch direction) or \(opts):"
        }
    }

    private func refreshPrompt(_ processor: CADCommandProcessor) {
        switch pending {
        case .none:
            if vertices.isEmpty {
                processor.commandPrompt = "Specify start point:"
            } else if vertices.count == 1 {
                processor.commandPrompt =
                    "Current line-width is \(String(format: "%.4f", currentStartWidth))\n"
                    + prompt(for: mode, afterPoints: 1)
            } else {
                processor.commandPrompt = prompt(for: mode, afterPoints: vertices.count)
            }
        case .center:
            processor.commandPrompt = "Specify center point of arc:"
        case .endAfterCenter:
            processor.commandPrompt = "Specify end point of arc or [Angle/chord Length]:"
        case .angleValue:
            processor.commandPrompt = "Specify included angle for arc:"
        case .endAfterAngle:
            processor.commandPrompt = "Specify end point of arc:"
        case .chordValue:
            processor.commandPrompt = "Specify length of chord:"
        case .radiusValue:
            processor.commandPrompt = "Specify radius of arc:"
        case .endAfterRadius:
            processor.commandPrompt = "Specify end point of arc:"
        case .directionPick:
            processor.commandPrompt = "Specify tangent direction for the start point of arc:"
        case .directionEnd:
            processor.commandPrompt = "Specify end point of arc:"
        case .secondPoint:
            processor.commandPrompt = "Specify point on arc:"
        case .secondEnd:
            processor.commandPrompt = "Specify end point of arc:"
        case .widthStart:
            processor.commandPrompt = "Specify starting width <\(String(format: "%.4f", currentStartWidth))>:"
        case .widthEnd(_, let s):
            processor.commandPrompt = "Specify ending width <\(String(format: "%.4f", s))>:"
        case .lengthValue:
            processor.commandPrompt = "Specify length of line:"
        }
    }

    // MARK: - Mouse

    public func handleMouseClick(
        worldX: Double, worldY: Double,
        engine: PhrostEngine, processor: CADCommandProcessor
    ) -> CommandResult {
        let pt = Vector3(x: worldX, y: worldY, z: 0)
        guard let last = vertices.last else {
            vertices.append(CADPolylineVertex(
                position: pt, startWidth: currentStartWidth, endWidth: currentEndWidth))
            input.reset()
            refreshPrompt(processor)
            return .continue
        }

        switch pending {
        case .none:
            let end = input.effectivePoint(
                last: last.position, mouseWorldX: worldX, mouseWorldY: worldY)
            appendSegment(endingAt: end, engine: engine, ctrlFlip: ctrlHeld(engine))
        case .center:
            pending = .endAfterCenter(center: pt)
        case .endAfterCenter(let center):
            let radius = hypot(last.position.x - center.x, last.position.y - center.y)
            guard radius > 1e-9, hypot(pt.x - center.x, pt.y - center.y) > 1e-9 else {
                processor.commandPrompt = "End point coincides with center. Specify end point of arc:"
                return .handled
            }
            let end = Vector3(
                x: center.x + (pt.x - center.x) / hypot(pt.x - center.x, pt.y - center.y) * radius,
                y: center.y + (pt.y - center.y) / hypot(pt.x - center.x, pt.y - center.y) * radius,
                z: 0)
            let sweep = PolylineMath.ccwSweep(center: center, start: last.position, through: pt)
            appendSegment(endingAt: end, bulge: tan(sweep / 4.0), engine: engine)
        case .angleValue(let center):
            // With a center, dragging specifies the sweep; without one a
            // typed angle is required.
            guard let center else {
                processor.commandPrompt = "Specify included angle for arc:"
                return .handled
            }
            let sweep = PolylineMath.signedSweep(center: center, start: last.position, through: pt)
            let end = PolylineMath.endpointOnCenter(center: center, start: last.position, sweepRad: sweep)
            appendSegment(endingAt: end, bulge: tan(sweep / 4.0), engine: engine)
        case .endAfterAngle(let sweep):
            appendSegmentWithSolver(sweep: sweep, endingAt: pt, processor: processor, engine: engine)
        case .chordValue:
            processor.commandPrompt = "Specify length of chord:"
            return .handled
        case .radiusValue:
            processor.commandPrompt = "Specify radius of arc:"
            return .handled
        case .endAfterRadius(let radius):
            guard let solved = PolylineMath.centerFromStartEndRadius(
                start: last.position, end: pt, radius: radius) else {
                processor.commandPrompt = "Radius is too small for that chord. Specify end point of arc:"
                return .handled
            }
            appendSegment(endingAt: pt, bulge: solved.bulge, engine: engine)
        case .directionPick:
            let dx = pt.x - last.position.x, dy = pt.y - last.position.y
            guard hypot(dx, dy) > 1e-9 else {
                processor.commandPrompt = "Direction point coincides with start point. Specify tangent direction:"
                return .handled
            }
            pending = .directionEnd(tangent: Vector3(x: dx, y: dy, z: 0))
            refreshPrompt(processor)
        case .directionEnd(let tangent):
            appendSegment(endingAt: pt, bulge: PolylineMath.bulge(tangent: tangent, start: last.position, end: pt), engine: engine)
        case .secondPoint:
            pending = .secondEnd(second: pt)
            refreshPrompt(processor)
        case .secondEnd(let second):
            guard let solved = PolylineMath.bulgeThroughPoint(
                start: last.position, second: second, end: pt) else {
                processor.commandPrompt = "Points are collinear. Specify end point of arc:"
                return .handled
            }
            appendSegment(endingAt: pt, bulge: solved.bulge, engine: engine)
        case .widthStart, .widthEnd:
            refreshPrompt(processor)
            return .handled
        case .lengthValue:
            // A click accepts the typed length (and any typed/locked angle)
            // and places the segment at the clamped preview point — same as
            // direct-distance entry at a vertex prompt. Without a valid
            // typed length the click only re-prompts.
            guard let len = input.typedValue(for: .distance), len.isFinite, len > 1e-9 else {
                refreshPrompt(processor)
                return .handled
            }
            let end = input.effectivePoint(
                last: last.position, mouseWorldX: worldX, mouseWorldY: worldY)
            appendSegment(endingAt: end, engine: engine, ctrlFlip: ctrlHeld(engine))
        }
        refreshPrompt(processor)
        return .continue
    }

    private func appendSegmentWithSolver(
        sweep: Double, endingAt pt: Vector3,
        processor: CADCommandProcessor, engine: PhrostEngine
    ) {
        guard let last = vertices.last,
              let solved = PolylineMath.centerFromStartEndAngle(
                start: last.position, end: pt, sweepRad: sweep) else {
            processor.commandPrompt = "End point coincides with start point. Specify end point of arc:"
            return
        }
        appendSegment(endingAt: pt, bulge: solved.bulge, engine: engine)
    }

    public func handleMouseMotion(
        worldX: Double, worldY: Double,
        engine: PhrostEngine, processor: CADCommandProcessor
    ) {
        currentMouseWorldX = worldX
        currentMouseWorldY = worldY
    }

    private func ctrlHeld(_ engine: PhrostEngine) -> Bool {
        engine.io?.pointee.KeyCtrl ?? false
    }

    // MARK: - Keyboard

    public func handleKeyDown(
        scancode: SDL_Scancode, engine: PhrostEngine, processor: CADCommandProcessor
    ) -> CommandResult {
        let dynResult = input.handleKey(scancode)
        switch dynResult {
        case .ignored:
            break
        case .consumed:
            return .handled
        case .commitValue(let distance):
            return applyCanvasNumeric(distance, engine: engine, processor: processor)
        case .commitAngle(let angleDeg):
            processor.commandPrompt = "Angle locked at \(String(format: "%.1f", angleDeg))°. Enter distance."
            return .handled
        case .cancel:
            // Esc never reaches here with points in the app (the engine
            // cascade discards); direct calls discard without creating.
            return .finished
        }

        // Letters deliberately NOT intercepted: they fall through and the
        // engine seeds the command line so Enter/Space or a chip click
        // submits the keyword. Enter with an empty buffer finishes open.
        switch scancode {
        case SDL_SCANCODE_RETURN, SDL_SCANCODE_KP_ENTER, SDL_SCANCODE_SPACE:
            // A pending sub-prompt takes Enter-for-default, never finalize.
            if case .none = pending {
                return finishOrCancel(engine: engine, processor: processor, closeShape: false)
            }
            return handleCommandText("", engine: engine, processor: processor)
        default:
            return .continue
        }
    }

    public func handleCommandText(
        _ text: String, engine: PhrostEngine, processor: CADCommandProcessor
    ) -> CommandResult {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let upper = trimmed.uppercased()

        // Empty submit: Enter-for-default where LT offers one, else re-prompt.
        if trimmed.isEmpty {
            switch pending {
            case .widthStart(let kind):
                // Keep current starting width; advance to the ending width.
                pending = .widthEnd(kind: kind, start: currentStartWidth)
                refreshPrompt(processor)
                return .handled
            case .widthEnd(let kind, let s):
                applyWidths(kind: kind, start: s, end: s, processor: processor)
                return .handled
            case .none:
                return finishOrCancel(engine: engine, processor: processor, closeShape: false)
            default:
                refreshPrompt(processor)
                return .handled
            }
        }

        // Numeric sub-states first (a number is an answer, not a keyword).
        switch pending {
        case .angleValue(let center):
            guard let deg = Double(upper), deg.isFinite, deg != 0 else {
                processor.commandPrompt = "Specify included angle for arc:"
                return .handled
            }
            let sweep = deg * Double.pi / 180.0
            if let center {
                guard let last = vertices.last else { return .handled }
                let end = PolylineMath.endpointOnCenter(center: center, start: last.position, sweepRad: sweep)
                appendSegment(endingAt: end, bulge: tan(sweep / 4.0), engine: engine)
                refreshPrompt(processor)
            } else {
                pending = .endAfterAngle(sweep: sweep)
                refreshPrompt(processor)
            }
            return .continue
        case .chordValue(let center):
            guard let len = Double(upper), len.isFinite, len != 0 else {
                processor.commandPrompt = "Specify length of chord:"
                return .handled
            }
            guard let last = vertices.last else { return .handled }
            let radius = hypot(last.position.x - center.x, last.position.y - center.y)
            guard abs(len) <= 2.0 * radius + 1e-9 else {
                processor.commandPrompt = "Chord is longer than the diameter. Specify length of chord:"
                return .handled
            }
            let minor = 2.0 * asin(min(1.0, abs(len) / (2.0 * radius)))
            // Positive chord: minor arc CCW; negative: major arc CCW.
            let signedSweep = len >= 0 ? minor : 2.0 * Double.pi - minor
            let end = PolylineMath.endpointOnCenter(center: center, start: last.position, sweepRad: signedSweep)
            appendSegment(endingAt: end, bulge: tan(signedSweep / 4.0), engine: engine)
            refreshPrompt(processor)
            return .continue
        case .radiusValue:
            guard let r = Double(upper), r.isFinite, r != 0 else {
                processor.commandPrompt = "Specify radius of arc:"
                return .handled
            }
            pending = .endAfterRadius(radius: r)
            refreshPrompt(processor)
            return .handled
        case .directionPick:
            if let deg = Double(upper), deg.isFinite {
                let rad = deg * Double.pi / 180.0
                pending = .directionEnd(tangent: Vector3(x: cos(rad), y: sin(rad), z: 0))
                refreshPrompt(processor)
                return .handled
            }
        case .widthStart(let kind):
            guard let w = Double(upper), w.isFinite, w >= 0 else {
                processor.commandPrompt = "Specify starting width:"
                return .handled
            }
            let width = kind == .halfwidth ? 2.0 * w : w
            pending = .widthEnd(kind: kind, start: width)
            refreshPrompt(processor)
            return .handled
        case .widthEnd(let kind, let s):
            guard let w = Double(upper), w.isFinite, w >= 0 else {
                processor.commandPrompt = "Specify ending width:"
                return .handled
            }
            let width = kind == .halfwidth ? 2.0 * w : w
            applyWidths(kind: kind, start: s, end: width, processor: processor)
            return .handled
        case .lengthValue:
            guard let len = Double(upper), len.isFinite, len > 1e-9 else {
                processor.commandPrompt = "Specify length of line:"
                return .handled
            }
            lockLengthForAim(len, processor: processor)
            return .continue
        case .endAfterCenter(let center):
            // [Angle/chord Length] belong to this sub-prompt and keep the
            // center — the generic arc-mode dispatch must not see them.
            switch upper {
            case "A", "ANGLE":
                pending = .angleValue(center: center)
                refreshPrompt(processor)
                return .handled
            case "L", "CHORDLENGTH", "LENGTH":
                pending = .chordValue(center: center)
                refreshPrompt(processor)
                return .handled
            default:
                return .continue
            }
        case .center, .endAfterAngle, .endAfterRadius,
             .directionEnd, .secondPoint, .secondEnd:
            // Point-awaiting sub-states accept picks, not mode keywords;
            // a point token already had its chance above in .none handling.
            return .continue
        case .none:
            break
        }

        // Vertex + keyword states.
        if case .none = pending {
            // Coordinate entry (`x,y`, `@x,y`, `@d<angle`) and direct numbers.
            if let pt = InsertCommand.parsePoint(trimmed) {
                if vertices.isEmpty {
                    vertices.append(CADPolylineVertex(position: pt, startWidth: currentStartWidth, endWidth: currentEndWidth))
                } else {
                    appendSegment(endingAt: pt, engine: engine, ctrlFlip: ctrlHeld(engine))
                }
                input.reset()
                refreshPrompt(processor)
                return .handled
            }
            let dynResult = input.handleText(trimmed)
            switch dynResult {
            case .ignored:
                break
            case .consumed:
                return .handled
            case .commitValue(let d):
                return placePoint(atDistance: d, engine: engine, processor: processor)
            case .commitAngle:
                return .handled
            case .cancel:
                return .finished
            }
        }

        // Keyword dispatch (case-insensitive, minimum prefixes per LT).
        switch mode {
        case .line:
            switch upper {
            case "A", "ARC":
                mode = .arc
                refreshPrompt(processor)
                return .handled
            case "C", "CLOSE":
                guard vertices.count >= 2 else {
                    processor.commandPrompt = "Close requires at least two points."
                    refreshPrompt(processor)
                    return .handled
                }
                return finalize(engine: engine, processor: processor, closeShape: true)
            case "H", "HALFWIDTH":
                pending = .widthStart(kind: .halfwidth)
                refreshPrompt(processor)
                return .handled
            case "L", "LENGTH":
                pending = .lengthValue
                refreshPrompt(processor)
                return .handled
            case "U", "UNDO":
                return undoLastSegment(processor: processor)
            case "W", "WIDTH":
                pending = .widthStart(kind: .width)
                refreshPrompt(processor)
                return .handled
            default:
                return .continue
            }
        case .arc:
            switch upper {
            case "A", "ANGLE":
                pending = .angleValue(center: nil)
                refreshPrompt(processor)
                return .handled
            case "CE", "CENTER":
                pending = .center
                refreshPrompt(processor)
                return .handled
            case "CL", "CLOSE":
                guard vertices.count >= 2 else {
                    processor.commandPrompt = "Close requires at least two points."
                    refreshPrompt(processor)
                    return .handled
                }
                return finalize(engine: engine, processor: processor, closeShape: true)
            case "D", "DIRECTION":
                pending = .directionPick
                refreshPrompt(processor)
                return .handled
            case "H", "HALFWIDTH":
                pending = .widthStart(kind: .halfwidth)
                refreshPrompt(processor)
                return .handled
            case "L", "LINE":
                mode = .line
                refreshPrompt(processor)
                return .handled
            case "R", "RADIUS":
                pending = .radiusValue
                refreshPrompt(processor)
                return .handled
            case "SP", "SECONDPOINT", "SECONDPt":
                pending = .secondPoint
                refreshPrompt(processor)
                return .handled
            case "U", "UNDO":
                return undoLastSegment(processor: processor)
            case "W", "WIDTH":
                pending = .widthStart(kind: .width)
                refreshPrompt(processor)
                return .handled
            case "C":
                // Ambiguous between CEnter and CLose: LT re-prompts.
                refreshPrompt(processor)
                return .handled
            default:
                return .continue
            }
        }
    }

    private func applyWidths(kind: WidthKind, start: Double, end: Double, processor: CADCommandProcessor) {
        _ = kind
        currentStartWidth = start
        currentEndWidth = end
        // Stamp the last vertex so its outgoing segment carries the new widths.
        if !vertices.isEmpty {
            vertices[vertices.count - 1].startWidth = start
            vertices[vertices.count - 1].endWidth = end
        }
        pending = .none
        refreshPrompt(processor)
    }

    private func undoLastSegment(processor: CADCommandProcessor) -> CommandResult {
        guard vertices.count > 1 else {
            processor.commandPrompt = "Nothing to undo."
            return .handled
        }
        vertices.removeLast()
        pending = .none
        input.reset()
        refreshPrompt(processor)
        return .handled
    }

    // MARK: - Options chips

    public func commandTextOptions(for input: String) -> [FeatureCommandTextOption] {
        let opts: [FeatureCommandTextOption]
        switch pending {
        case .none:
            switch mode {
            case .line:
                var list = [
                    FeatureCommandTextOption(value: "A", title: "Arc", aliases: ["ARC"], description: "Add arc segments"),
                    FeatureCommandTextOption(value: "H", title: "Halfwidth", aliases: ["HALFWIDTH"], description: "Set segment halfwidths"),
                    FeatureCommandTextOption(value: "L", title: "Length", aliases: ["LENGTH"], description: "Specify the next segment's length"),
                    FeatureCommandTextOption(value: "U", title: "Undo", aliases: ["UNDO"], description: "Remove the last segment"),
                    FeatureCommandTextOption(value: "W", title: "Width", aliases: ["WIDTH"], description: "Set segment widths"),
                ]
                if vertices.count >= 2 {
                    list.insert(FeatureCommandTextOption(value: "C", title: "Close", aliases: ["CLOSE"], description: "Close the polyline"), at: 1)
                }
                opts = list
            case .arc:
                var list = [
                    FeatureCommandTextOption(value: "A", title: "Angle", aliases: ["ANGLE"], description: "Include an angle"),
                    FeatureCommandTextOption(value: "CE", title: "CEnter", aliases: ["CENTER"], description: "Arc by center"),
                    FeatureCommandTextOption(value: "D", title: "Direction", aliases: ["DIRECTION"], description: "Tangent direction at start"),
                    FeatureCommandTextOption(value: "H", title: "Halfwidth", aliases: ["HALFWIDTH"], description: "Set segment halfwidths"),
                    FeatureCommandTextOption(value: "L", title: "Line", aliases: ["LINE"], description: "Return to line segments"),
                    FeatureCommandTextOption(value: "R", title: "Radius", aliases: ["RADIUS"], description: "Arc by radius"),
                    FeatureCommandTextOption(value: "SP", title: "Second pt", aliases: ["SECONDPOINT"], description: "Point on the arc"),
                    FeatureCommandTextOption(value: "U", title: "Undo", aliases: ["UNDO"], description: "Remove the last segment"),
                    FeatureCommandTextOption(value: "W", title: "Width", aliases: ["WIDTH"], description: "Set segment widths"),
                ]
                if vertices.count >= 2 {
                    list.insert(FeatureCommandTextOption(value: "CL", title: "CLose", aliases: ["CLOSE"], description: "Close the polyline"), at: 2)
                }
                opts = list
            }
        case .endAfterCenter:
            opts = [
                .init(value: "A", title: "Angle", aliases: ["ANGLE"], description: "Include an angle"),
                .init(value: "L", title: "chord Length", aliases: ["LENGTH"], description: "Chord length"),
            ]
        default:
            opts = []
        }
        return opts.filter { $0.matches(input) }
    }

    // MARK: - Segment building

    private func lastEndTangent() -> Vector3? {
        guard vertices.count >= 2 else { return nil }
        let start = vertices[vertices.count - 2]
        let end = vertices[vertices.count - 1]
        return PolylineMath.endTangent(start: start.position, end: end.position, bulge: start.bulge)
    }

    private func appendSegment(endingAt end: Vector3, bulge: Double, engine: PhrostEngine) {
        guard vertices.count >= 1 else { return }
        vertices[vertices.count - 1].bulge = bulge
        vertices.append(CADPolylineVertex(
            position: end, startWidth: currentStartWidth, endWidth: currentEndWidth))
        pending = .none
        input.reset()
        _ = engine
    }

    /// Segment in the current mode: lines stay straight; arcs continue the
    /// previous tangent (Ctrl mirrors across the chord). A first arc segment
    /// with no tangent to continue is drawn as a semicircle (bulge ±1).
    private func appendSegment(endingAt end: Vector3, engine: PhrostEngine, ctrlFlip: Bool) {
        guard let last = vertices.last else { return }
        switch mode {
        case .line:
            vertices[vertices.count - 1].bulge = 0
            vertices.append(CADPolylineVertex(
                position: end, startWidth: currentStartWidth, endWidth: currentEndWidth))
        case .arc:
            let bulge: Double
            if let tangent = lastEndTangent() {
                bulge = ctrlFlip
                    ? -PolylineMath.bulge(tangent: tangent, start: last.position, end: end)
                    : PolylineMath.bulge(tangent: tangent, start: last.position, end: end)
            } else {
                bulge = ctrlFlip ? -1.0 : 1.0
            }
            appendSegment(endingAt: end, bulge: bulge, engine: engine)
            return
        }
        pending = .none
        input.reset()
        _ = engine
    }

    /// Canvas-typed numbers answer the pending sub-prompt when one is open
    /// (widths, chord, radius, included angle, length); at a plain vertex
    /// prompt they are a direct distance.
    private func applyCanvasNumeric(_ value: Double, engine: PhrostEngine, processor: CADCommandProcessor) -> CommandResult {
        switch pending {
        case .none:
            return placePoint(atDistance: value, engine: engine, processor: processor)
        case .angleValue(let center):
            guard let last = vertices.last else { return .handled }
            let sweep = value * Double.pi / 180.0
            if let center {
                let end = PolylineMath.endpointOnCenter(center: center, start: last.position, sweepRad: sweep)
                appendSegment(endingAt: end, bulge: tan(sweep / 4.0), engine: engine)
                refreshPrompt(processor)
            } else {
                pending = .endAfterAngle(sweep: sweep)
                refreshPrompt(processor)
            }
            return .continue
        case .chordValue(let center):
            guard let last = vertices.last else { return .handled }
            let radius = hypot(last.position.x - center.x, last.position.y - center.y)
            guard abs(value) <= 2.0 * radius + 1e-9, value != 0 else {
                processor.commandPrompt = "Chord is longer than the diameter. Specify length of chord:"
                return .handled
            }
            let minor = 2.0 * asin(min(1.0, abs(value) / (2.0 * radius)))
            let sweep = value >= 0 ? minor : 2.0 * Double.pi - minor
            let end = PolylineMath.endpointOnCenter(center: center, start: last.position, sweepRad: sweep)
            appendSegment(endingAt: end, bulge: tan(sweep / 4.0), engine: engine)
            refreshPrompt(processor)
            return .continue
        case .radiusValue:
            guard value.isFinite, value != 0 else {
                processor.commandPrompt = "Specify radius of arc:"
                return .handled
            }
            pending = .endAfterRadius(radius: value)
            refreshPrompt(processor)
            return .handled
        case .widthStart(let kind):
            guard value.isFinite, value >= 0 else {
                processor.commandPrompt = "Specify starting width:"
                return .handled
            }
            let width = kind == .halfwidth ? 2.0 * value : value
            pending = .widthEnd(kind: kind, start: width)
            refreshPrompt(processor)
            return .handled
        case .widthEnd(let kind, let s):
            guard value.isFinite, value >= 0 else {
                processor.commandPrompt = "Specify ending width:"
                return .handled
            }
            let width = kind == .halfwidth ? 2.0 * value : value
            applyWidths(kind: kind, start: s, end: width, processor: processor)
            return .handled
        case .lengthValue:
            guard value.isFinite, value > 1e-9 else {
                processor.commandPrompt = "Specify length of line:"
                return .handled
            }
            lockLengthForAim(value, processor: processor)
            return .handled
        default:
            // Point-awaiting states ignore canvas numbers.
            refreshPrompt(processor)
            return .handled
        }
    }

    /// `Length` accepts the value but does NOT place the segment: it locks
    /// the distance field so the preview stays clamped to that length while
    /// the cursor (or Tab angle) aims it; a click or Enter then places it.
    private func lockLengthForAim(_ length: Double, processor: CADCommandProcessor) {
        pending = .none
        input.reset()
        input.distanceBuffer = String(length)
        processor.commandPrompt =
            "Length locked at \(String(format: "%.4f", length)). Move to set angle, click or Enter to place."
    }

    private func placePoint(atDistance distance: Double, engine: PhrostEngine, processor: CADCommandProcessor) -> CommandResult {
        guard let last = vertices.last else {
            processor.commandPrompt = "Click a start point first."
            return .handled
        }
        guard abs(distance) > 1e-9 else {
            processor.commandPrompt = "Distance must not be zero."
            return .handled
        }
        // Rebuild the effective point with the committed distance; the
        // preview used this same resolver while the user typed.
        let saved = input.distanceBuffer
        input.distanceBuffer = String(distance)
        let end = input.effectivePoint(last: last.position, mouseWorldX: currentMouseWorldX, mouseWorldY: currentMouseWorldY)
        input.distanceBuffer = saved
        appendSegment(endingAt: end, engine: engine, ctrlFlip: ctrlHeld(engine))
        refreshPrompt(processor)
        return .handled
    }

    // MARK: - Finalize

    private func finishOrCancel(engine: PhrostEngine, processor: CADCommandProcessor, closeShape: Bool) -> CommandResult {
        finalize(engine: engine, processor: processor, closeShape: closeShape)
    }

    private func finalize(engine: PhrostEngine, processor: CADCommandProcessor, closeShape: Bool) -> CommandResult {
        guard vertices.count >= 2 else {
            processor.commandPrompt = "Command cancelled."
            return .finished
        }
        let path = CADPolyline(vertices: vertices, isClosed: closeShape)
        var entity = CADEntity(
            layerID: engine.document.activeLayerID ?? UUID(),
            localGeometry: [.polyline(path: path)])
        if closeShape {
            entity.xdata["dxf.closed"] = .bool(true)
            processor.commandPrompt = "\(vertices.count) points. Closed polyline created."
        } else {
            processor.commandPrompt = "Polyline created with \(vertices.count) points."
        }
        if let tangent = lastEndTangent(), let end = vertices.last?.position {
            engine.document.lastDrawnEndpointTangent = (point: end, tangent: tangent)
        }
        if engine.tabManager.isFloatingModelSpace,
           engine.tabManager.commitPaperEntitiesAsModel([entity]) {
            engine.tabManager.markActiveDirty()
        } else {
            engine.document.addEntity(entity)
            engine.tabManager.markActiveDirty()
        }
        return .finished
    }

    // MARK: - Overlay

    public func renderOverlay(cam: CameraTransform, engine: PhrostEngine) {
        let drawList = igGetForegroundDrawList_ViewportPtr(nil)
        let col = makeCol32(0, 255, 128, 200)

        func drawBulgeArc(start: Vector3, end: Vector3, bulge: Double, color: UInt32, width: Float) {
            let dx = end.x - start.x, dy = end.y - start.y
            let chord = hypot(dx, dy)
            guard chord > 1e-9, abs(bulge) > 1e-12 else { return }
            let factor = (1.0 - bulge * bulge) / (4.0 * bulge)
            let cx = (start.x + end.x) * 0.5 - dy * factor
            let cy = (start.y + end.y) * 0.5 + dx * factor
            let radius = chord * (1.0 + bulge * bulge) / (4.0 * abs(bulge))
            let startAngle = atan2(start.y - cy, start.x - cx)
            let sweep = 4.0 * atan(bulge)
            let segments = 24
            var pts: [ImVec2] = []
            pts.reserveCapacity(segments + 1)
            for i in 0...segments {
                let a = startAngle + sweep * Double(i) / Double(segments)
                let sp = EngineCameraManager.worldToScreen(
                    worldX: cx + cos(a) * radius, worldY: cy + sin(a) * radius, cam: cam)
                pts.append(ImVec2(x: sp.x, y: sp.y))
            }
            pts.withUnsafeBufferPointer { buf in
                ImDrawListAddPolyline(drawList, buf.baseAddress, Int32(pts.count), color, width, ImDrawFlags(0))
            }
        }

        // Committed segments (bulges tessellated).
        for i in 0..<segmentCount {
            let start = vertices[i], end = vertices[i + 1]
            let bulge = start.bulge
            if abs(bulge) < 1e-12 {
                let p1 = EngineCameraManager.worldToScreen(worldX: start.position.x, worldY: start.position.y, cam: cam)
                let p2 = EngineCameraManager.worldToScreen(worldX: end.position.x, worldY: end.position.y, cam: cam)
                ImDrawListAddLine(drawList, ImVec2(x: p1.x, y: p1.y), ImVec2(x: p2.x, y: p2.y), col, 1.5)
            } else {
                drawBulgeArc(start: start.position, end: end.position, bulge: bulge, color: col, width: 1.5)
            }
        }

        // Pending sub-prompt point picks get a plain rubber band.
        if let last = vertices.last {
            switch pending {
            case .center, .endAfterCenter, .endAfterAngle, .endAfterRadius,
                 .directionPick, .directionEnd, .secondPoint, .secondEnd:
                let p1 = EngineCameraManager.worldToScreen(worldX: last.position.x, worldY: last.position.y, cam: cam)
                let p2 = EngineCameraManager.worldToScreen(worldX: currentMouseWorldX, worldY: currentMouseWorldY, cam: cam)
                ImDrawListAddLine(drawList, ImVec2(x: p1.x, y: p1.y), ImVec2(x: p2.x, y: p2.y),
                                  makeCol32(0, 255, 128, 100), 1.0)
            default:
                break
            }
        }

        // Pending segment preview: the same effective point commit uses.
        // Also live while typing a Length value, so the clamp is visible
        // before Enter accepts it.
        let showClampedPreview: Bool = {
            switch pending {
            case .none, .lengthValue: return true
            default: return false
            }
        }()
        if let last = vertices.last, showClampedPreview {
            let preview = input.effectivePoint(
                last: last.position, mouseWorldX: currentMouseWorldX, mouseWorldY: currentMouseWorldY)
            let p1 = EngineCameraManager.worldToScreen(worldX: last.position.x, worldY: last.position.y, cam: cam)
            let p2 = EngineCameraManager.worldToScreen(worldX: preview.x, worldY: preview.y, cam: cam)
            let previewBulge: Double
            if mode == .arc {
                if let tangent = lastEndTangent() {
                    previewBulge = ctrlHeld(engine)
                        ? -PolylineMath.bulge(tangent: tangent, start: last.position, end: preview)
                        : PolylineMath.bulge(tangent: tangent, start: last.position, end: preview)
                } else {
                    previewBulge = ctrlHeld(engine) ? -1.0 : 1.0
                }
            } else {
                previewBulge = 0
            }
            if abs(previewBulge) < 1e-12 {
                ImDrawListAddLine(drawList, ImVec2(x: p1.x, y: p1.y), ImVec2(x: p2.x, y: p2.y),
                                  makeCol32(0, 255, 128, 100), 1.0)
            } else {
                drawBulgeArc(start: last.position, end: preview, bulge: previewBulge,
                             color: makeCol32(0, 255, 128, 100), width: 1.0)
            }
            ImDrawListAddCircleFilled(drawList, ImVec2(x: p2.x, y: p2.y), 3.0,
                                      makeCol32(0, 255, 128, 180), 0)

            let dx = preview.x - last.position.x
            let dy = preview.y - last.position.y
            let dist = hypot(dx, dy)
            let angleDeg = atan2(dy, dx) * 180.0 / .pi
            let midX = (last.position.x + preview.x) / 2.0
            let midY = (last.position.y + preview.y) / 2.0
            let midScreen = EngineCameraManager.worldToScreen(worldX: midX, worldY: midY, cam: cam)
            let labelText = String(format: "%.2f  <%.1f°", dist, angleDeg)
            let textSize = ImGuiCalcTextSize(labelText, nil, false, -1.0)
            let textW = textSize.x
            let pad: Float = 4.0
            let fontSize = ImGuiGetFontSize()
            let bgMin = ImVec2(x: midScreen.x - textW / 2.0 - pad, y: midScreen.y - fontSize - pad * 2)
            let bgMax = ImVec2(x: midScreen.x + textW / 2.0 + pad, y: midScreen.y + pad)
            ImDrawListAddRectFilled(drawList, bgMin, bgMax, makeCol32(20, 20, 20, 180), 3.0, 0)
            ImDrawListAddText(drawList,
                              ImVec2(x: midScreen.x - textW / 2.0, y: midScreen.y - fontSize - pad),
                              makeCol32(200, 200, 200, 255), labelText, nil)
        }

        let dotCol = makeCol32(0, 200, 100, 255)
        for v in vertices {
            let sp = EngineCameraManager.worldToScreen(worldX: v.position.x, worldY: v.position.y, cam: cam)
            ImDrawListAddCircleFilled(drawList, ImVec2(x: sp.x, y: sp.y), 3.0, dotCol, 0)
        }

        if !vertices.isEmpty, showClampedPreview {
            input.renderOverlay(cam: cam, worldX: currentMouseWorldX, worldY: currentMouseWorldY)
        }
    }

}
