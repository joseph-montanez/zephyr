import Foundation
import ImGui
import SwiftSDL

// =========================================================================
// MARK: - ArcMath
// =========================================================================

/// Pure solvers behind ARC's LT modes (headless-testable).
/// `SolvedArc.sweep` is signed: positive = counterclockwise from `start`.
public enum ArcMath {
    public struct SolvedArc: Hashable, Sendable {
        public var center: Vector3
        public var radius: Double
        public var startAngle: Double
        public var sweep: Double  // signed radians; CCW positive

        public var end: Vector3 {
            Vector3(
                x: center.x + cos(startAngle + sweep) * radius,
                y: center.y + sin(startAngle + sweep) * radius,
                z: center.z)
        }

        /// End tangent direction of travel (unit).
        public var endTangent: Vector3 {
            let a = startAngle + sweep
            let sign = sweep >= 0 ? 1.0 : -1.0
            return Vector3(x: -sin(a) * sign, y: cos(a) * sign, z: 0)
        }
    }

    private static let twoPi = 2.0 * Double.pi

    private static func normAngle(_ a: Double) -> Double {
        var r = a.truncatingRemainder(dividingBy: twoPi)
        if r < 0 { r += twoPi }
        return r
    }

    private static func angleOf(_ p: Vector3, _ c: Vector3) -> Double {
        atan2(p.y - c.y, p.x - c.x)
    }

    private static func solved(center: Vector3, start: Vector3, sweep: Double) -> SolvedArc? {
        let r = hypot(start.x - center.x, start.y - center.y)
        guard r > 1e-9, abs(sweep) > 1e-9 else { return nil }
        return SolvedArc(
            center: center, radius: r, startAngle: angleOf(start, center), sweep: sweep)
    }

    /// Three-point arc: start, a point on the circumference, endpoint.
    public static func threePoint(start: Vector3, second: Vector3, end: Vector3) -> SolvedArc? {
        guard let s = CADGeometryMath.circleThroughThreePoints(start, second, end) else { return nil }
        let a1 = angleOf(start, s.center)
        let a2 = angleOf(second, s.center)
        let a3 = angleOf(end, s.center)
        let ccw = normAngle(a3 - a1)
        if CADGeometryMath.angleIsOnCCWSweep(angle: a2, start: a1, end: a1 + ccw) {
            return solved(center: s.center, start: start, sweep: ccw)
        }
        return solved(center: s.center, start: start, sweep: ccw - twoPi)
    }

    /// Center + included sweep (start-center, or drag-angle after a center).
    public static func centerSweep(center: Vector3, start: Vector3, sweepRad: Double) -> SolvedArc? {
        solved(center: center, start: start, sweep: sweepRad)
    }

    /// Center + chord length. Positive: minor arc CCW; negative: major CCW.
    public static func chordLength(center: Vector3, start: Vector3, chord: Double) -> SolvedArc? {
        let radius = hypot(start.x - center.x, start.y - center.y)
        guard radius > 1e-9, chord != 0, abs(chord) <= 2.0 * radius + 1e-9 else { return nil }
        let minor = 2.0 * asin(min(1.0, abs(chord) / (2.0 * radius)))
        return solved(center: center, start: start, sweep: chord >= 0 ? minor : twoPi - minor)
    }

    /// Start/endpoint with an included angle (negative = clockwise).
    public static func startEndAngle(start: Vector3, end: Vector3, sweepRad: Double) -> SolvedArc? {
        let dx = end.x - start.x, dy = end.y - start.y
        let chordLen = hypot(dx, dy)
        guard chordLen > 1e-9 else { return nil }
        let half = sweepRad / 2.0
        guard abs(sin(half)) > 1e-9 else { return nil }
        let radius = chordLen / (2.0 * abs(sin(half)))
        let h = (chordLen / 2.0) / tan(half)
        let mx = (start.x + end.x) * 0.5, my = (start.y + end.y) * 0.5
        let leftX = -dy / chordLen, leftY = dx / chordLen
        let center = Vector3(x: mx + leftX * h, y: my + leftY * h, z: start.z)
        return solved(center: center, start: start, sweep: sweepRad) ?? SolvedArc(
            center: center, radius: radius, startAngle: angleOf(start, center), sweep: sweepRad)
    }

    /// Start/endpoint/center: the true endpoint lies on the center ray
    /// through the picked end (Autodesk), and the arc sweeps CCW.
    public static func startEndCenter(start: Vector3, end: Vector3, center: Vector3) -> SolvedArc? {
        let radius = hypot(start.x - center.x, start.y - center.y)
        let endLen = hypot(end.x - center.x, end.y - center.y)
        guard radius > 1e-9, endLen > 1e-9 else { return nil }
        let sweep = PolylineMath.ccwSweep(center: center, start: start, through: end)
        return solved(center: center, start: start, sweep: sweep)
    }

    /// Start/endpoint with a radius. Positive: minor arc CCW; negative: major CCW.
    public static func startEndRadius(start: Vector3, end: Vector3, radius: Double) -> SolvedArc? {
        guard let c = PolylineMath.centerFromStartEndRadius(
            start: start, end: end, radius: radius) else { return nil }
        let r = hypot(start.x - c.center.x, start.y - c.center.y)
        let chord = hypot(end.x - start.x, end.y - start.y)
        let minor = 2.0 * asin(min(1.0, chord / (2.0 * r)))
        let sweep = radius >= 0 ? minor : twoPi - minor
        return SolvedArc(center: c.center, radius: r, startAngle: angleOf(start, c.center), sweep: sweep)
    }

    /// Start/endpoint with the start tangent direction. The start decides
    /// the sweep direction; the arc may be major or minor, CW or CCW.
    public static func startEndDirection(start: Vector3, end: Vector3, tangent: Vector3) -> SolvedArc? {
        let tLen = hypot(tangent.x, tangent.y)
        let dx = end.x - start.x, dy = end.y - start.y
        guard tLen > 1e-9, hypot(dx, dy) > 1e-9 else { return nil }
        let ux = tangent.x / tLen, uy = tangent.y / tLen
        // Center on the perpendicular at the start: C = S + t*n.
        let nx = -uy, ny = ux
        let denom = 2.0 * (nx * dx + ny * dy)
        guard abs(denom) > 1e-12 else { return nil }  // tangent ∥ chord: straight
        let t = (dx * dx + dy * dy) / denom
        if abs(t) < 1e-9 { return nil }
        let center = Vector3(x: start.x + t * nx, y: start.y + t * ny, z: start.z)
        let startAngle = angleOf(start, center)
        let endAngle = angleOf(end, center)
        let ccw = normAngle(endAngle - startAngle)
        if ccw < 1e-9 || ccw > twoPi - 1e-9 { return nil }
        // Initial tangent of a CCW sweep at the start point.
        let ccwTangentX = -sin(startAngle), ccwTangentY = cos(startAngle)
        let tangentAlignsCCW = ccwTangentX * ux + ccwTangentY * uy > 0
        return solved(center: center, start: start, sweep: tangentAlignsCCW ? ccw : ccw - twoPi)
    }

    /// Store `solved` as the entity primitive, normalized to a CCW span so
    /// every consumer sees the same point set regardless of sweep direction.
    public static func primitive(_ solved: SolvedArc) -> CADPrimitive {
        var start = solved.startAngle
        var end = solved.startAngle + solved.sweep
        if solved.sweep < 0 {
            start = solved.startAngle + solved.sweep
            end = solved.startAngle
        }
        return .arc(center: solved.center, radius: solved.radius, startAngle: start, endAngle: end)
    }
}

// =========================================================================
// MARK: - ArcCommand
// =========================================================================

/// AutoCAD ARC parity: the full LT mode tree (three-point, start-center,
/// center-start, start-end with angle/direction/radius, plus Enter-to-
/// continue tangent). Every preview solves through the same `ArcMath`
/// code that commits, so what is shown is what gets created.
@MainActor
public final class ArcCommand: FeatureCommand {

    private enum AngleCtx {
        case afterCenter(center: Vector3, start: Vector3)
        case startEnd(start: Vector3, end: Vector3)
    }

    private enum State {
        case start
        case endPickedStart(start: Vector3)
        case second(start: Vector3)
        case threeEnd(start: Vector3, second: Vector3)
        case centerFirst
        case centerAfterStart(start: Vector3)
        case centerStart(center: Vector3)
        case endAfterCenter(center: Vector3, start: Vector3)
        case endPicked(start: Vector3, end: Vector3)
        case includedAngle(AngleCtx)
        case chordLength(center: Vector3, start: Vector3)
        case directionValue(start: Vector3, end: Vector3)
        case radiusValue(start: Vector3, end: Vector3)
        case continueEnd(start: Vector3, tangent: Vector3)
    }

    private var state: State = .start
    private var currentMouseWorldX: Double = 0
    private var currentMouseWorldY: Double = 0
    private var input = DynamicNumericInput()

    public init() {}

    public func start(engine: PhrostEngine, processor: CADCommandProcessor) {
        state = .start
        input.reset()
        processor.commandPrompt = "Specify start point of arc or [Center]:"
    }

    public func cancel(engine: PhrostEngine, processor: CADCommandProcessor) {
        state = .start
        input.reset()
    }

    // MARK: - Prompts / chips

    private func refreshPrompt(_ processor: CADCommandProcessor) {
        switch state {
        case .start:
            processor.commandPrompt = "Specify start point of arc or [Center]:"
        case .endPickedStart:
            processor.commandPrompt = "Specify end point of arc:"
        case .second:
            processor.commandPrompt = "Specify second point of arc or [Center/End]:"
        case .threeEnd:
            processor.commandPrompt = "Specify end point of arc:"
        case .centerFirst, .centerAfterStart:
            processor.commandPrompt = "Specify center point of arc:"
        case .centerStart:
            processor.commandPrompt = "Specify start point of arc:"
        case .endAfterCenter:
            processor.commandPrompt = "Specify end point of arc or [Angle/chord Length]:"
        case .endPicked:
            processor.commandPrompt = "Specify center point of arc or [Angle/Direction/Radius]:"
        case .includedAngle:
            processor.commandPrompt = "Specify included angle for arc:"
        case .chordLength:
            processor.commandPrompt = "Specify length of chord:"
        case .directionValue:
            processor.commandPrompt = "Specify tangent direction for the start point of arc:"
        case .radiusValue:
            processor.commandPrompt = "Specify radius of arc:"
        case .continueEnd:
            processor.commandPrompt = "Specify end point of arc:"
        }
    }

    public func commandTextOptions(for input: String) -> [FeatureCommandTextOption] {
        let opts: [FeatureCommandTextOption]
        switch state {
        case .start:
            opts = [.init(value: "C", title: "Center", aliases: ["CENTER"], description: "Specify center first")]
        case .second:
            opts = [
                .init(value: "C", title: "Center", aliases: ["CENTER"], description: "Specify center next"),
                .init(value: "E", title: "End", aliases: ["END"], description: "Start-end arc"),
            ]
        case .endAfterCenter:
            opts = [
                .init(value: "A", title: "Angle", aliases: ["ANGLE"], description: "Include an angle"),
                .init(value: "L", title: "chord Length", aliases: ["CHORDLENGTH", "LENGTH"], description: "Chord length"),
            ]
        case .endPicked:
            opts = [
                .init(value: "A", title: "Angle", aliases: ["ANGLE"], description: "Include an angle"),
                .init(value: "D", title: "Direction", aliases: ["DIRECTION"], description: "Tangent direction at start"),
                .init(value: "R", title: "Radius", aliases: ["RADIUS"], description: "Arc radius"),
            ]
        default:
            opts = []
        }
        return opts.filter { $0.matches(input) }
    }

    // MARK: - Mouse

    public func handleMouseClick(
        worldX: Double, worldY: Double,
        engine: PhrostEngine, processor: CADCommandProcessor
    ) -> CommandResult {
        let pt = Vector3(x: worldX, y: worldY, z: 0)
        switch state {
        case .start:
            state = .second(start: pt)
        case .second(let start):
            state = .threeEnd(start: start, second: pt)
        case .endPickedStart(let start):
            guard hypot(pt.x - start.x, pt.y - start.y) > 1e-9 else {
                processor.commandPrompt = "End point coincides with start point. Specify end point of arc:"
                return .handled
            }
            state = .endPicked(start: start, end: pt)
        case .threeEnd(let start, let second):
            return commit(
                ArcMath.threePoint(start: start, second: second, end: pt),
                processor: processor, engine: engine)
        case .centerFirst:
            state = .centerStart(center: pt)
        case .centerAfterStart(let start):
            guard hypot(pt.x - start.x, pt.y - start.y) > 1e-9 else {
                processor.commandPrompt = "Center coincides with start point. Specify center point of arc:"
                return .handled
            }
            state = .endAfterCenter(center: pt, start: start)
        case .centerStart(let center):
            guard hypot(pt.x - center.x, pt.y - center.y) > 1e-9 else {
                processor.commandPrompt = "Start point coincides with center. Specify start point of arc:"
                return .handled
            }
            state = .endAfterCenter(center: center, start: pt)
        case .endAfterCenter(let center, let start):
            guard hypot(pt.x - center.x, pt.y - center.y) > 1e-9 else {
                processor.commandPrompt = "End point coincides with center. Specify end point of arc:"
                return .handled
            }
            let sweep = PolylineMath.ccwSweep(center: center, start: start, through: pt)
            return commit(
                ArcMath.centerSweep(center: center, start: start, sweepRad: sweep),
                processor: processor, engine: engine)
        case .endPicked(let start, let end):
            return commit(
                ArcMath.startEndCenter(start: start, end: end, center: pt),
                processor: processor, engine: engine)
        case .includedAngle(let ctx):
            // Drag-angle: the sweep is the pointer angle from the start.
            let sweep: Double
            switch ctx {
            case .afterCenter(let center, let start):
                sweep = PolylineMath.signedSweep(center: center, start: start, through: pt)
            case .startEnd(let start, _):
                sweep = atan2(pt.y - start.y, pt.x - start.x)
            }
            return applyIncludedAngle(sweep * 180.0 / Double.pi, processor: processor, engine: engine)
        case .directionValue(let start, let end):
            // A pick defines the tangent direction from the start point.
            let dx = pt.x - start.x, dy = pt.y - start.y
            guard hypot(dx, dy) > 1e-9 else {
                processor.commandPrompt = "Direction point coincides with start point. Specify tangent direction:"
                return .handled
            }
            return commit(
                ArcMath.startEndDirection(start: start, end: end, tangent: Vector3(x: dx, y: dy, z: 0)),
                processor: processor, engine: engine)
        case .chordLength, .radiusValue:
            refreshPrompt(processor)
            return .handled
        case .continueEnd(let start, let tangent):
            return commit(
                ArcMath.startEndDirection(start: start, end: pt, tangent: tangent),
                processor: processor, engine: engine)
        }
        refreshPrompt(processor)
        return .continue
    }

    public func handleMouseMotion(
        worldX: Double, worldY: Double,
        engine: PhrostEngine, processor: CADCommandProcessor
    ) {
        currentMouseWorldX = worldX
        currentMouseWorldY = worldY
    }

    // MARK: - Keyboard / command text

    public func handleKeyDown(
        scancode: SDL_Scancode, engine: PhrostEngine, processor: CADCommandProcessor
    ) -> CommandResult {
        // Canvas digits drive the numeric pill (angle/radius/chord); every
        // letter is left to seed the command line.
        let dynResult = input.handleKey(scancode)
        switch dynResult {
        case .ignored, .cancel:
            break
        case .consumed:
            return .handled
        case .commitValue(let value):
            return applyNumericValue(value, processor: processor, engine: engine)
        case .commitAngle(let angleDeg):
            return applyIncludedAngle(angleDeg, processor: processor, engine: engine)
        }
        switch scancode {
        case SDL_SCANCODE_RETURN, SDL_SCANCODE_KP_ENTER, SDL_SCANCODE_SPACE:
            return handleEnter(engine: engine, processor: processor)
        default:
            return .continue
        }
    }

    public func handleCommandText(
        _ text: String, engine: PhrostEngine, processor: CADCommandProcessor
    ) -> CommandResult {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let upper = trimmed.uppercased()

        if trimmed.isEmpty {
            return handleEnter(engine: engine, processor: processor)
        }
        if let value = Double(upper), value.isFinite {
            return applyNumericValue(value, processor: processor, engine: engine)
        }
        if let pt = InsertCommand.parsePoint(trimmed) {
            return applyPoint(pt, processor: processor, engine: engine)
        }

        switch state {
        case .start:
            if upper == "C" || upper == "CENTER" {
                state = .centerFirst
                refreshPrompt(processor)
                return .handled
            }
        case .second(let start):
            if upper == "C" || upper == "CENTER" {
                state = .centerAfterStart(start: start)
                refreshPrompt(processor)
                return .handled
            }
            if upper == "E" || upper == "END" {
                state = .endPickedStart(start: start)
                refreshPrompt(processor)
                return .handled
            }
        case .endAfterCenter(let center, let start):
            if upper == "A" || upper == "ANGLE" {
                state = .includedAngle(.afterCenter(center: center, start: start))
                refreshPrompt(processor)
                return .handled
            }
            if upper == "L" || upper == "CHORDLENGTH" || upper == "LENGTH" {
                state = .chordLength(center: center, start: start)
                refreshPrompt(processor)
                return .handled
            }
        case .endPicked(let start, let end):
            if upper == "A" || upper == "ANGLE" {
                state = .includedAngle(.startEnd(start: start, end: end))
                refreshPrompt(processor)
                return .handled
            }
            if upper == "D" || upper == "DIRECTION" {
                state = .directionValue(start: start, end: end)
                refreshPrompt(processor)
                return .handled
            }
            if upper == "R" || upper == "RADIUS" {
                state = .radiusValue(start: start, end: end)
                refreshPrompt(processor)
                return .handled
            }
        default:
            break
        }
        return .continue
    }

    private func handleEnter(engine: PhrostEngine, processor: CADCommandProcessor) -> CommandResult {
        // Enter at the first prompt continues tangent from the last drawn
        // segment (LINE/PLINE/ARC); elsewhere Enter just re-prompts.
        if case .start = state {
            if let last = engine.document.lastDrawnEndpointTangent {
                state = .continueEnd(start: last.point, tangent: last.tangent)
                processor.commandPrompt = "Specify end point of arc:"
                return .handled
            }
            processor.commandPrompt = "No line, arc, or polyline to continue from. Specify start point of arc or [Center]:"
            return .handled
        }
        return .continue
    }

    private func applyPoint(_ pt: Vector3, processor: CADCommandProcessor, engine: PhrostEngine) -> CommandResult {
        return handleMouseClick(worldX: pt.x, worldY: pt.y, engine: engine, processor: processor) == .finished
            ? .finished : .continue
    }

    private func applyIncludedAngle(_ degrees: Double, processor: CADCommandProcessor, engine: PhrostEngine) -> CommandResult {
        let sweep = degrees * Double.pi / 180.0
        switch state {
        case .includedAngle(.afterCenter(let center, let start)):
            return commit(
                ArcMath.centerSweep(center: center, start: start, sweepRad: sweep),
                processor: processor, engine: engine)
        case .includedAngle(.startEnd(let start, let end)):
            return commit(
                ArcMath.startEndAngle(start: start, end: end, sweepRad: sweep),
                processor: processor, engine: engine)
        default:
            refreshPrompt(processor)
            return .handled
        }
    }

    private func applyNumericValue(_ value: Double, processor: CADCommandProcessor, engine: PhrostEngine) -> CommandResult {
        switch state {
        case .includedAngle:
            return applyIncludedAngle(value, processor: processor, engine: engine)
        case .chordLength(let center, let start):
            return commit(
                ArcMath.chordLength(center: center, start: start, chord: value),
                processor: processor, engine: engine)
        case .radiusValue(let start, let end):
            return commit(
                ArcMath.startEndRadius(start: start, end: end, radius: value),
                processor: processor, engine: engine)
        case .directionValue(let start, let end):
            let rad = value * Double.pi / 180.0
            return commit(
                ArcMath.startEndDirection(
                    start: start, end: end, tangent: Vector3(x: cos(rad), y: sin(rad), z: 0)),
                processor: processor, engine: engine)
        default:
            // A bare number in a point state is a direct distance along the
            // current cursor direction from the state's start anchor.
            return applyPointFromDistance(value, processor: processor, engine: engine)
        }
    }

    // MARK: - Commit

    private func commit(_ solved: ArcMath.SolvedArc?, processor: CADCommandProcessor, engine: PhrostEngine) -> CommandResult {
        guard let solved else {
            processor.commandPrompt = "Cannot build that arc from those inputs. Try again."
            refreshPrompt(processor)
            return .handled
        }
        let entity = CADEntity(
            layerID: engine.document.activeLayerID ?? UUID(),
            localGeometry: [ArcMath.primitive(solved)])
        engine.document.addEntity(entity)
        engine.tabManager.markActiveDirty()
        engine.document.lastDrawnEndpointTangent = (point: solved.end, tangent: solved.endTangent)
        processor.commandPrompt = "Arc created (r=\(String(format: "%.4f", solved.radius)))."
        return .finished
    }

    // MARK: - Overlay

    public func renderOverlay(cam: CameraTransform, engine: PhrostEngine) {
        let drawList = igGetForegroundDrawList_ViewportPtr(nil)
        let col = makeCol32(0, 255, 128, 200)
        let mouse = Vector3(x: currentMouseWorldX, y: currentMouseWorldY, z: 0)

        func drawLine(_ a: Vector3, _ b: Vector3, color: UInt32) {
            let p1 = EngineCameraManager.worldToScreen(worldX: a.x, worldY: a.y, cam: cam)
            let p2 = EngineCameraManager.worldToScreen(worldX: b.x, worldY: b.y, cam: cam)
            ImDrawListAddLine(drawList, ImVec2(x: p1.x, y: p1.y), ImVec2(x: p2.x, y: p2.y), color, 1.0)
        }

        func drawArc(solved: ArcMath.SolvedArc) {
            let span = solved.sweep
            let segments = 48
            var pts: [ImVec2] = []
            pts.reserveCapacity(segments + 1)
            for i in 0...segments {
                let a = solved.startAngle + span * Double(i) / Double(segments)
                let sp = EngineCameraManager.worldToScreen(
                    worldX: solved.center.x + cos(a) * solved.radius,
                    worldY: solved.center.y + sin(a) * solved.radius,
                    cam: cam)
                pts.append(ImVec2(x: sp.x, y: sp.y))
            }
            pts.withUnsafeBufferPointer { buf in
                ImDrawListAddPolyline(drawList, buf.baseAddress, Int32(pts.count), col, 1.5, ImDrawFlags(0))
            }
        }

        let solved: ArcMath.SolvedArc?
        switch state {
        case .start, .centerFirst:
            solved = nil
        case .second(let start):
            drawLine(start, mouse, color: col)
            solved = nil
        case .endPickedStart(let start):
            drawLine(start, mouse, color: col)
            solved = nil
        case .threeEnd(let start, let second):
            solved = ArcMath.threePoint(start: start, second: second, end: mouse)
        case .centerAfterStart(let start):
            drawLine(start, mouse, color: col)
            solved = nil
        case .centerStart(let center):
            drawLine(center, mouse, color: col)
            solved = nil
        case .endAfterCenter(let center, let start):
            let radius = hypot(start.x - center.x, start.y - center.y)
            guard hypot(mouse.x - center.x, mouse.y - center.y) > 1e-9, radius > 1e-9 else { return }
            solved = ArcMath.centerSweep(
                center: center, start: start,
                sweepRad: PolylineMath.ccwSweep(center: center, start: start, through: mouse))
        case .endPicked(let start, let end):
            // Clicking picks the center, so preview exactly that arc.
            solved = ArcMath.startEndCenter(start: start, end: end, center: mouse)
            if solved == nil {
                drawLine(start, end, color: col)
                drawLine(end, mouse, color: col)
            }
        case .includedAngle(let ctx):
            switch ctx {
            case .afterCenter(let center, let start):
                solved = ArcMath.centerSweep(
                    center: center, start: start,
                    sweepRad: PolylineMath.signedSweep(center: center, start: start, through: mouse))
            case .startEnd(let start, let end):
                solved = ArcMath.startEndAngle(
                    start: start, end: end, sweepRad: atan2(mouse.y - start.y, mouse.x - start.x))
            }
        case .chordLength(let center, let start):
            // Typed chord previews live, exactly as Enter will commit it.
            solved = input.activeTypedValue.flatMap {
                ArcMath.chordLength(center: center, start: start, chord: $0)
            }
        case .radiusValue(let start, let end):
            solved = input.activeTypedValue.flatMap {
                ArcMath.startEndRadius(start: start, end: end, radius: $0)
            }
        case .directionValue(let start, let end):
            solved = input.activeTypedValue.flatMap { degrees in
                let rad = degrees * Double.pi / 180.0
                return ArcMath.startEndDirection(
                    start: start, end: end, tangent: Vector3(x: cos(rad), y: sin(rad), z: 0))
            }
        case .continueEnd(let start, let tangent):
            solved = ArcMath.startEndDirection(start: start, end: mouse, tangent: tangent)
        }
        if let solved {
            drawArc(solved: solved)
        }
        if !input.buffers.isEmpty {
            input.renderOverlay(cam: cam, worldX: currentMouseWorldX, worldY: currentMouseWorldY)
        }
    }

    private func applyPointFromDistance(_ distance: Double, processor: CADCommandProcessor, engine: PhrostEngine) -> CommandResult {
        let anchor: Vector3?
        switch state {
        case .second(let s), .threeEnd(let s, _), .endPickedStart(let s):
            anchor = s
        case .endPicked(let s, _):
            anchor = s
        case .endAfterCenter(_, let s):
            anchor = s
        case .continueEnd(let s, _):
            anchor = s
        case .includedAngle(.startEnd(let s, _)):
            anchor = s
        default:
            anchor = nil
        }
        guard let anchor else { return .continue }
        let dx = currentMouseWorldX - anchor.x, dy = currentMouseWorldY - anchor.y
        let len = hypot(dx, dy)
        guard len > 1e-9, abs(distance) > 1e-9 else { return .handled }
        let pt = Vector3(x: anchor.x + dx / len * distance, y: anchor.y + dy / len * distance, z: 0)
        return applyPoint(pt, processor: processor, engine: engine)
    }
}
