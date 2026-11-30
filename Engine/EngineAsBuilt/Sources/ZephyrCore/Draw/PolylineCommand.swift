import Foundation
import CSDL3
import ImGui
import SwiftSDL

// =========================================================================
// MARK: - PolylineCommand
// =========================================================================

/// AutoCAD-LT-parity interactive polyline: straight and tangent-arc segments
/// with per-segment width (constant or tapered), Close/Undo/Length, and the
/// full arc sub-option set (Angle/CEnter/Direction/Radius/Second pt).
///
/// State machine: `mode` (line/arc) x `pending` sub-state. Typing an option
/// keyword (Down menu + Enter, command line + Enter, or raw single key)
/// switches mode or enters a numeric/click sub-state; Enter/Space confirms
/// and typing alone never executes. Width/Length/Angle/Radius numbers are
/// entered in the canvas buffer (command-line text routes to the same commit
/// path), exactly like direct-distance entry.
@MainActor
public final class PolylineCommand: FeatureCommand {

    // MARK: - Segment model

    /// One committed vertex; `bulge`/widths/`startTangent` describe the
    /// segment leaving it (toward the next vertex, or toward vertex 0 when
    /// closed). Mirrors CADPolylineVertex plus the tangent used, so Undo and
    /// Length/arc tangency never need recomputation.
    private struct Vertex {
        var position: Vector3
        var bulge: Double = 0
        var startWidth: Double = 0
        var endWidth: Double = 0
        var startTangent: Double = 0
    }

    private enum Mode { case line, arc }

    private enum Pending {
        case none
        case widthFirst(half: Bool)
        case widthSecond(half: Bool, first: Double)
        case length
        case arcAngle
        case arcAngleEndpoint(angle: Double)
        case arcAngleCenter(angle: Double)
        case arcAngleRadius(angle: Double)
        case arcCenter
        case arcCenterEndpoint(center: Vector3)
        case arcCenterAngle(center: Vector3)
        case arcCenterLength(center: Vector3)
        case arcDirection
        case arcRadius
        case arcRadiusEndpoint(radius: Double)
        case arcRadiusAngle(radius: Double)
        case arcSecondFirst
        case arcSecondEndpoint(second: Vector3)
    }

    private var vertices: [Vertex] = []
    private var mode: Mode = .line
    private var pending: Pending = .none
    /// Width pair applied to the next drawn segment; the ending value becomes
    /// the default afterwards (AutoCAD PLINEWID behavior).
    private var curStartWidth = 0.0
    private var curEndWidth = 0.0
    /// Direction-override tangent for the next arc only (Direction option).
    private var tangentOverride: Double? = nil
    private var currentMouseWorldX: Double = 0
    private var currentMouseWorldY: Double = 0
    private var input = DynamicNumericInput()

    public init() {}

    // MARK: - AutoCAD prompt strings (golden-tested in PolylineParityTests)

    static let promptStart = "Specify start point:"

    static func promptLineNext(closeAvailable: Bool) -> String {
        closeAvailable
            ? "Specify next point or [Arc/Close/Halfwidth/Length/Undo/Width]:"
            : "Specify next point or [Arc/Halfwidth/Length/Undo/Width]:"
    }

    static func promptArcNext(closeAvailable: Bool) -> String {
        closeAvailable
            ? "Specify endpoint of arc or [Angle/CEnter/CLose/Direction/Halfwidth/Line/Radius/Second pt/Undo/Width]:"
            : "Specify endpoint of arc or [Angle/CEnter/Direction/Halfwidth/Line/Radius/Second pt/Undo/Width]:"
    }

    static let promptArcAngleEndpoint = "Specify endpoint of arc or [CEnter/Radius]:"
    static let promptArcCenter = "Specify center point of arc:"
    static let promptArcCenterEndpoint = "Specify endpoint of arc or [Angle/Length]:"
    static let promptArcRadiusEndpoint = "Specify endpoint of arc or [Angle]:"
    static let promptArcDirection = "Specify the tangent direction for the start point of arc:"
    static let promptArcRadius = "Specify radius of arc:"
    static let promptArcSecond = "Specify second point of arc:"
    static let promptIncludedAngle = "Specify included angle:"
    static let promptLength = "Specify length of line:"
    static let promptChordLength = "Specify length of chord:" // verify-vs-LT
    static func promptWidthStart(current: Double, half: Bool) -> String {
        half ? "Specify starting half-width <\(fmt(current / 2))>:"
             : "Specify starting width <\(fmt(current))>:"
    }
    static func promptWidthEnd(first: Double, half: Bool) -> String {
        half ? "Specify ending half-width <\(fmt(first / 2))>:"
             : "Specify ending width <\(fmt(first))>:"
    }

    static func fmt(_ v: Double) -> String { String(format: "%.4f", v) }

    // MARK: - Option lists (golden-tested in PolylineParityTests)

    static func lineOptions(closeAvailable: Bool) -> [FeatureCommandTextOption] {
        var opts = [
            FeatureCommandTextOption(value: "Arc", title: "Arc", aliases: ["A"], description: "Arc segments tangent to previous"),
            FeatureCommandTextOption(value: "Halfwidth", title: "Halfwidth", aliases: ["H"], description: "Halfwidth of the next segment"),
            FeatureCommandTextOption(value: "Length", title: "Length", aliases: ["L"], description: "Segment along previous direction"),
            FeatureCommandTextOption(value: "Undo", title: "Undo", aliases: ["U"], description: "Remove the last vertex"),
            FeatureCommandTextOption(value: "Width", title: "Width", aliases: ["W"], description: "Width of the next segment"),
        ]
        if closeAvailable {
            opts.insert(
                FeatureCommandTextOption(value: "Close", title: "Close", aliases: ["C"], description: "Close to the first point and finish"),
                at: 1)
        }
        return opts
    }

    static func arcOptions(closeAvailable: Bool) -> [FeatureCommandTextOption] {
        var opts = [
            FeatureCommandTextOption(value: "Angle", title: "Angle", aliases: ["A"], description: "Included angle arc"),
            FeatureCommandTextOption(value: "CEnter", title: "CEnter", aliases: ["CE", "CENTER"], description: "Arc from center point"),
            FeatureCommandTextOption(value: "Direction", title: "Direction", aliases: ["D"], description: "Start tangent direction"),
            FeatureCommandTextOption(value: "Halfwidth", title: "Halfwidth", aliases: ["H"], description: "Halfwidth of the next segment"),
            FeatureCommandTextOption(value: "Line", title: "Line", aliases: ["L"], description: "Back to straight segments"),
            FeatureCommandTextOption(value: "Radius", title: "Radius", aliases: ["R"], description: "Arc of given radius"),
            FeatureCommandTextOption(value: "Second pt", title: "Second pt", aliases: ["S", "SECOND"], description: "Three-point arc"),
            FeatureCommandTextOption(value: "Undo", title: "Undo", aliases: ["U"], description: "Remove the last vertex"),
            FeatureCommandTextOption(value: "Width", title: "Width", aliases: ["W"], description: "Width of the next segment"),
        ]
        if closeAvailable {
            opts.insert(
                FeatureCommandTextOption(value: "CLose", title: "CLose", aliases: ["CL", "CLOSE"], description: "Close with an arc and finish"),
                at: 2)
        }
        return opts
    }

    static let arcAngleEndpointOptions = [
        FeatureCommandTextOption(value: "CEnter", title: "CEnter", aliases: ["CE", "CENTER"], description: "Arc from center point"),
        FeatureCommandTextOption(value: "Radius", title: "Radius", aliases: ["R"], description: "Arc of given radius"),
    ]

    static let arcCenterEndpointOptions = [
        FeatureCommandTextOption(value: "Angle", title: "Angle", aliases: ["A"], description: "Included angle arc"),
        FeatureCommandTextOption(value: "Length", title: "Length", aliases: ["L"], description: "Chord length"),
    ]

    static let arcRadiusEndpointOptions = [
        FeatureCommandTextOption(value: "Angle", title: "Angle", aliases: ["A"], description: "Included angle arc"),
    ]

    // MARK: - Lifecycle

    public func start(engine: PhrostEngine, processor: CADCommandProcessor) {
        vertices.removeAll()
        mode = .line
        pending = .none
        tangentOverride = nil
        currentMouseWorldX = 0
        currentMouseWorldY = 0
        input.reset()
        curStartWidth = processor.plineWidth
        curEndWidth = processor.plineWidth
        processor.commandPrompt = Self.promptStart
    }

    public func cancel(engine: PhrostEngine, processor: CADCommandProcessor) {
        vertices.removeAll()
        mode = .line
        pending = .none
        tangentOverride = nil
        input.reset()
    }

    public func getDrawingSnapPoints() -> [Vector3] { vertices.map(\.position) }

    // MARK: - Mouse

    public func handleMouseClick(
        worldX: Double, worldY: Double,
        engine: PhrostEngine, processor: CADCommandProcessor
    ) -> CommandResult {
        let pt = Vector3(x: worldX, y: worldY, z: 0)
        switch pending {
        case .none:
            guard !vertices.isEmpty else {
                vertices.append(Vertex(position: pt, startTangent: 0))
                input.reset()
                print("[CAD] Current line-width is \(Self.fmt(curEndWidth)).")
                showPointPrompt(processor: processor)
                return .continue
            }
            return commitEndpoint(pt, processor: processor)
        case .widthFirst, .widthSecond:
            // Click gives the width as the distance from the last vertex.
            guard let last = vertices.last else {
                showPointPrompt(processor: processor)
                return .handled
            }
            let dist = hypot(pt.x - last.position.x, pt.y - last.position.y)
            return commitWidthNumber(dist, processor: processor)
        case .arcSecondFirst:
            pending = .arcSecondEndpoint(second: pt)
            input.reset()
            processor.commandPrompt = "Specify end point of arc:"
            return .handled
        case .arcSecondEndpoint(let second):
            return commitThreePointArc(second: second, end: pt, processor: processor)
        case .arcCenter:
            return commitArcCenter(center: pt, processor: processor)
        case .arcAngleCenter(let angle):
            return commitAngleCenter(angle: angle, center: pt, processor: processor)
        case .arcDirection:
            guard let last = vertices.last else { return .handled }
            tangentOverride = atan2(pt.y - last.position.y, pt.x - last.position.x)
            pending = .none
            input.reset()
            showPointPrompt(processor: processor)
            return .handled
        case .arcAngleEndpoint(_), .arcCenterEndpoint(_), .arcRadiusEndpoint(_):
            // An endpoint click resolves the pending arc; the alternatives
            // stay one Down-menu pick away.
            return commitArcEndpoint(pt, processor: processor)
        case .length, .arcAngle, .arcAngleRadius,
             .arcCenterAngle, .arcCenterLength, .arcRadius, .arcRadiusAngle:
            // Pure numeric states: clicks are not points here.
            return .handled
        }
    }

    public func handleMouseMotion(
        worldX: Double, worldY: Double,
        engine: PhrostEngine, processor: CADCommandProcessor
    ) {
        currentMouseWorldX = worldX
        currentMouseWorldY = worldY
    }

    // MARK: - Keyboard

    public func handleKeyDown(
        scancode: SDL_Scancode, engine: PhrostEngine, processor: CADCommandProcessor
    ) -> CommandResult {
        // Numeric sub-states own the buffer: digits feed the pending entry,
        // Enter/Space confirms, Esc ends the command, letters switch options.
        if !isPointPromptState {
            switch scancode {
            case SDL_SCANCODE_RETURN, SDL_SCANCODE_KP_ENTER, SDL_SCANCODE_SPACE:
                return commitEntryBuffer(processor: processor)
            case SDL_SCANCODE_ESCAPE:
                return finishOrCancel(engine: engine, processor: processor)
            case SDL_SCANCODE_BACKSPACE, SDL_SCANCODE_DELETE:
                _ = input.handleKey(scancode)
                return .handled
            default:
                break
            }
            let dynResult = input.handleKey(scancode)
            switch dynResult {
            case .ignored:
                break // fall through to letter handling below
            case .consumed:
                return .handled
            case .commitValue, .commitAngle:
                // Enter/Space are intercepted above; anything else carrying a
                // value cannot happen here.
                return .handled
            case .cancel:
                return finishOrCancel(engine: engine, processor: processor)
            }
        } else {
            let dynResult = input.handleKey(scancode)
            switch dynResult {
            case .ignored:
                break
            case .consumed:
                return .handled
            case .commitValue(let distance):
                return commitEndpoint(atDistance: distance, processor: processor)
            case .commitAngle(let angleDeg):
                processor.commandPrompt = "Angle locked at \(Self.fmt(angleDeg))°. Enter distance."
                return .handled
            case .cancel:
                return finishOrCancel(engine: engine, processor: processor)
            }
        }

        // Single letters open the Down-arrow menu filtered by that letter —
        // typing alone never executes (Enter/Space confirms, Esc dismisses).
        // With dynamic prompts off (or no options here) the key falls through
        // to the command-line seed below.
        if let letter = Self.singleLetter(scancode) {
            let mouse = ImGuiGetMousePos()
            if processor.openMenuForLetter(
                letter, anchorX: mouse.x + 12, anchorY: mouse.y + 18,
                mouseX: mouse.x, mouseY: mouse.y) {
                input.reset()
                return .handled
            }
            return .continue
        }

        switch scancode {
        case SDL_SCANCODE_RETURN, SDL_SCANCODE_KP_ENTER:
            return finishOrCancel(engine: engine, processor: processor)
        case SDL_SCANCODE_ESCAPE:
            return finishOrCancel(engine: engine, processor: processor)
        default:
            return .continue
        }
    }

    /// True while the prompt takes points/distances directly (not a numeric
    /// or click sub-state entry).
    private var isPointPromptState: Bool {
        switch pending {
        case .none, .arcSecondFirst, .arcSecondEndpoint(_), .arcCenter,
             .arcAngleCenter(_), .arcDirection,
             .arcAngleEndpoint(_), .arcCenterEndpoint(_), .arcRadiusEndpoint(_):
            return true
        case .widthFirst, .widthSecond, .length, .arcAngle, .arcAngleRadius,
             .arcCenterAngle, .arcCenterLength, .arcRadius, .arcRadiusAngle:
            return false
        }
    }

    private static func singleLetter(_ scancode: SDL_Scancode) -> String? {
        let raw = scancode.rawValue
        guard raw >= SDL_SCANCODE_A.rawValue, raw <= SDL_SCANCODE_Z.rawValue else { return nil }
        let scalar = UnicodeScalar(UInt8(65 + (raw - SDL_SCANCODE_A.rawValue)))
        return String(Character(scalar))
    }

    // MARK: - Command-line text

    public func handleCommandText(
        _ text: String, engine: PhrostEngine, processor: CADCommandProcessor
    ) -> CommandResult {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let upper = trimmed.uppercased()
        // Option keywords first (words, CE/CL, single letters from the menu).
        if !upper.isEmpty, let result = handleOption(upper, engine: engine, processor: processor) {
            input.reset()
            return result
        }
        if !isPointPromptState {
            // Numeric sub-state: empty accepts the shown default, a number
            // commits, anything else reprompts.
            if trimmed.isEmpty {
                return commitEntryDefault(processor: processor)
            }
            if let v = Self.parseNumber(trimmed) {
                return commitEntryNumber(v, processor: processor)
            }
            showPendingPrompt(processor: processor, lead: "Requires a numeric value. ")
            return .handled
        }
        // Click-await states (center/direction/second): numbers are invalid;
        // endpoint states take a direct distance.
        switch pending {
        case .arcCenter, .arcAngleCenter, .arcDirection, .arcSecondFirst:
            showPointPrompt(processor: processor)
            return .handled
        default:
            break
        }
        let dynResult = input.handleText(text)
        switch dynResult {
        case .ignored:  return .continue
        case .consumed: return .handled
        case .commitValue(let d): return commitEndpoint(atDistance: d, processor: processor)
        case .commitAngle(let a):
            processor.commandPrompt = "Angle locked at \(Self.fmt(a))°. Enter distance."
            return .handled
        case .cancel: return finishOrCancel(engine: engine, processor: processor)
        }
    }

    private static func parseNumber(_ text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let v = Double(trimmed), v.isFinite { return v }
        if let v = NumericExpressionEvaluator.evaluate(trimmed), v.isFinite { return v }
        return nil
    }

    // MARK: - Options

    public func commandTextOptions(for input: String) -> [FeatureCommandTextOption] {
        baseOptions().filter { $0.matches(input) }
    }

    /// Full option list for the current mode/state (unfiltered). Single
    /// source for the Down menu, the type-to-filter resolver, and keyword
    /// dispatch, so all three input paths always agree.
    private func baseOptions() -> [FeatureCommandTextOption] {
        guard !vertices.isEmpty else { return [] }
        let close = vertices.count >= 2
        switch mode {
        case .line:
            return Self.lineOptions(closeAvailable: close)
        case .arc:
            switch pending {
            case .arcAngleEndpoint(_):
                return Self.arcAngleEndpointOptions
            case .arcCenterEndpoint(_):
                return Self.arcCenterEndpointOptions
            case .arcRadiusEndpoint(_):
                return Self.arcRadiusEndpointOptions
            default:
                return Self.arcOptions(closeAvailable: close)
            }
        }
    }

    private func matchOption(_ upper: String) -> FeatureCommandTextOption? {
        let list = baseOptions()
        if let exact = list.first(where: {
            $0.value.uppercased() == upper
                || $0.aliases.contains(where: { $0.uppercased() == upper })
        }) { return exact }
        return list.first(where: { $0.matches(upper) })
    }

    /// Dispatch an option keyword; true when consumed. Context-sensitive:
    /// Angle/CEnter/Radius/Length resolve against the pending sub-state.
    private func handleOption(_ upper: String, engine: PhrostEngine, processor: CADCommandProcessor) -> CommandResult? {
        guard let opt = matchOption(upper) else { return nil }
        input.reset()
        switch opt.value {
        case "Arc":
            mode = .arc
            pending = .none
            tangentOverride = nil
            showPointPrompt(processor: processor)
        case "Close":
            guard vertices.count >= 2 else {
                showPendingPrompt(processor: processor, lead: "Need at least two points to close. ")
                return .handled
            }
            return closeStraight(engine: engine, processor: processor)
        case "CLose":
            guard vertices.count >= 2 else {
                showPendingPrompt(processor: processor, lead: "Need at least two points to close. ")
                return .handled
            }
            return closeArc(engine: engine, processor: processor)
        case "Halfwidth":
            pending = .widthFirst(half: true)
            showPendingPrompt(processor: processor)
        case "Length":
            if case .arcCenterEndpoint(let center) = pending {
                pending = .arcCenterLength(center: center)
                showPendingPrompt(processor: processor)
                return .handled
            }
            guard endTangentOfLastSegment() != nil else {
                showPendingPrompt(processor: processor, lead: "Requires a previous segment. ")
                return .handled
            }
            pending = .length
            showPendingPrompt(processor: processor)
        case "Undo":
            return undoLastVertex(processor: processor)
        case "Width":
            pending = .widthFirst(half: false)
            showPendingPrompt(processor: processor)
        case "Angle":
            switch pending {
            case .arcCenterEndpoint(let center):
                pending = .arcCenterAngle(center: center)
            case .arcRadiusEndpoint(let radius):
                pending = .arcRadiusAngle(radius: radius)
            default:
                pending = .arcAngle
            }
            showPendingPrompt(processor: processor)
        case "CEnter":
            switch pending {
            case .arcAngleEndpoint(let angle):
                pending = .arcAngleCenter(angle: angle)
            default:
                pending = .arcCenter
            }
            showPendingPrompt(processor: processor)
        case "Direction":
            pending = .arcDirection
            showPendingPrompt(processor: processor)
        case "Line":
            mode = .line
            pending = .none
            tangentOverride = nil
            showPointPrompt(processor: processor)
        case "Radius":
            switch pending {
            case .arcAngleEndpoint(let angle):
                pending = .arcAngleRadius(angle: angle)
            default:
                pending = .arcRadius
            }
            showPendingPrompt(processor: processor)
        case "Second pt":
            pending = .arcSecondFirst
            showPendingPrompt(processor: processor)
        default:
            return nil
        }
        return .handled
    }

    // MARK: - Numeric entry commit

    /// Enter/Space in a numeric sub-state: empty buffer accepts the shown
    /// default, a number commits, anything else reprompts.
    private func commitEntryBuffer(processor: CADCommandProcessor) -> CommandResult {
        let raw = input.buffers[.distance, default: ""].trimmingCharacters(in: .whitespaces)
        if raw.isEmpty {
            return commitEntryDefault(processor: processor)
        }
        guard let v = Self.parseNumber(raw) else {
            input.reset()
            showPendingPrompt(processor: processor, lead: "Requires a numeric value. ")
            return .handled
        }
        return commitEntryNumber(v, processor: processor)
    }

    private func commitEntryDefault(processor: CADCommandProcessor) -> CommandResult {
        switch pending {
        case .widthFirst(let half):
            // Empty accepts the shown default (the pending start width).
            pending = .widthSecond(half: half, first: curStartWidth)
            input.reset()
            showPendingPrompt(processor: processor)
            return .handled
        case .widthSecond(_, let first):
            return applyWidths(first: first, second: first, processor: processor)
        default:
            showPendingPrompt(processor: processor, lead: "Requires a value. ")
            return .handled
        }
    }

    private func commitEntryNumber(_ v: Double, processor: CADCommandProcessor) -> CommandResult {
        switch pending {
        case .widthFirst(let half):
            guard v >= 0, v.isFinite else {
                input.reset()
                showPendingPrompt(processor: processor, lead: "Width must be zero or greater. ")
                return .handled
            }
            let first = half ? v * 2.0 : v
            pending = .widthSecond(half: half, first: first)
            input.reset()
            showPendingPrompt(processor: processor)
            return .handled
        case .widthSecond(let half, let first):
            guard v >= 0, v.isFinite else {
                input.reset()
                showPendingPrompt(processor: processor, lead: "Width must be zero or greater. ")
                return .handled
            }
            return applyWidths(first: first, second: half ? v * 2.0 : v, processor: processor)
        case .length:
            guard v > 0, v.isFinite else {
                input.reset()
                showPendingPrompt(processor: processor, lead: "Length must be positive. ")
                return .handled
            }
            guard let dir = endTangentOfLastSegment() else {
                input.reset()
                pending = .none
                showPendingPrompt(processor: processor, lead: "Requires a previous segment. ")
                return .handled
            }
            guard let last = vertices.last else { return .handled }
            input.reset()
            return appendStraight(
                to: Vector3(x: last.position.x + cos(dir) * v,
                             y: last.position.y + sin(dir) * v, z: 0),
                processor: processor)
        case .arcAngle:
            guard v != 0, v.isFinite else {
                input.reset()
                showPendingPrompt(processor: processor, lead: "Included angle must not be zero. ")
                return .handled
            }
            pending = .arcAngleEndpoint(angle: v * Double.pi / 180.0)
            input.reset()
            showPendingPrompt(processor: processor)
            return .handled
        case .arcAngleRadius(let angle):
            guard v > 0, v.isFinite, let resolved = resolveRadiusAngle(radius: v, sweep: angle) else {
                input.reset()
                showPendingPrompt(processor: processor, lead: "Radius must be positive with a usable tangent. ")
                return .handled
            }
            input.reset()
            return appendArc(resolved, processor: processor)
        case .arcCenterAngle(let center):
            guard let last = vertices.last,
                  v != 0, v.isFinite,
                  let sol = PolylineArcMath.centerSweepArc(
                    center: center, radius: hypot(center.x - last.position.x,
                                                  center.y - last.position.y),
                    start: last.position, sweep: v * Double.pi / 180.0) else {
                input.reset()
                showPendingPrompt(processor: processor, lead: "Invalid angle or degenerate center. ")
                return .handled
            }
            input.reset()
            return appendArc(sol, processor: processor)
        case .arcCenterLength(let center):
            guard let last = vertices.last,
                  let sol = PolylineArcMath.centerChordArc(
                    center: center,
                    radius: hypot(center.x - last.position.x, center.y - last.position.y),
                    start: last.position, chordLength: v) else {
                input.reset()
                showPendingPrompt(processor: processor, lead: "Chord must fit the circle. ")
                return .handled
            }
            input.reset()
            return appendArc(sol, processor: processor)
        case .arcRadius:
            guard v > 0, v.isFinite else {
                input.reset()
                showPendingPrompt(processor: processor, lead: "Radius must be positive. ")
                return .handled
            }
            pending = .arcRadiusEndpoint(radius: v)
            input.reset()
            showPendingPrompt(processor: processor)
            return .handled
        case .arcRadiusAngle(let radius):
            guard v != 0, v.isFinite, let resolved = resolveRadiusAngle(radius: radius, sweep: v * Double.pi / 180.0) else {
                input.reset()
                showPendingPrompt(processor: processor, lead: "Invalid angle or missing tangent. ")
                return .handled
            }
            input.reset()
            return appendArc(resolved, processor: processor)
        default:
            return .handled
        }
    }

    /// Click-as-distance feeds the width entry (the distance IS the value;
    /// typed halfwidths are doubled, clicks are literal).
    private func commitWidthNumber(_ dist: Double, processor: CADCommandProcessor) -> CommandResult {
        commitEntryNumber(dist, processor: processor)
    }

    private func applyWidths(first: Double, second: Double, processor: CADCommandProcessor) -> CommandResult {
        curStartWidth = first
        curEndWidth = second
        processor.plineWidth = second
        pending = .none
        input.reset()
        showPointPrompt(processor: processor)
        return .handled
    }

    // MARK: - Geometry commit

    /// Shared vertex commit. The new segment's properties (bulge, widths,
    /// start tangent) are recorded on the *previous* vertex, which owns the
    /// outgoing segment; the new vertex carries placeholders until the next
    /// segment commits. Afterwards the pending width pair collapses to the
    /// ending value, so later segments keep it (AutoCAD behavior).
    private func appendVertex(
        position: Vector3, bulge: Double, startTangent: Double,
        processor: CADCommandProcessor
    ) {
        if !vertices.isEmpty {
            vertices[vertices.count - 1].bulge = bulge
            vertices[vertices.count - 1].startTangent = startTangent
            vertices[vertices.count - 1].startWidth = curStartWidth
            vertices[vertices.count - 1].endWidth = curEndWidth
            curStartWidth = curEndWidth
        }
        vertices.append(Vertex(
            position: position, bulge: 0,
            startWidth: curStartWidth, endWidth: curEndWidth,
            startTangent: startTangent))
        tangentOverride = nil
        input.reset()
        showPointPrompt(processor: processor)
    }

    private func appendStraight(to pt: Vector3, processor: CADCommandProcessor) -> CommandResult {
        guard let last = vertices.last else { return .handled }
        let dir = atan2(pt.y - last.position.y, pt.x - last.position.x)
        appendVertex(position: pt, bulge: 0, startTangent: dir, processor: processor)
        return .handled
    }

    private func appendArc(_ sol: PolylineArcSolution, processor: CADCommandProcessor) -> CommandResult {
        appendVertex(position: sol.endPoint, bulge: sol.bulge, startTangent: sol.startTangent, processor: processor)
        return .handled
    }

    /// Endpoint commit: straight in line mode, tangent arc in arc mode
    /// (straight fallback when degenerate or directionless).
    private func commitEndpoint(_ pt: Vector3, processor: CADCommandProcessor) -> CommandResult {
        guard !vertices.isEmpty else { return .handled }
        if mode == .line {
            return appendStraight(to: pt, processor: processor)
        }
        let t = tangentOverride ?? endTangentOfLastSegment()
        guard let tangent = t else {
            // No previous direction: fall back to a straight segment, matching
            // the scripted PLINE precedent. Flagged verify-vs-LT.
            return appendStraight(to: pt, processor: processor)
        }
        guard let last = vertices.last else { return .handled }
        if let sol = PolylineArcMath.tangentArc(from: last.position, tangent: tangent, to: pt) {
            return appendArc(sol, processor: processor)
        }
        return appendStraight(to: pt, processor: processor)
    }

    private func commitEndpoint(atDistance distance: Double, processor: CADCommandProcessor) -> CommandResult {
        guard let last = vertices.last else {
            processor.commandPrompt = "Click a start point first."
            return .handled
        }
        guard abs(distance) > 1e-9 else {
            processor.commandPrompt = "Distance must not be zero."
            return .handled
        }
        let direction: Vector3
        if let lockedAngle = input.lockedAngleRadians {
            direction = Vector3(x: cos(lockedAngle), y: sin(lockedAngle), z: 0)
        } else {
            let dx = currentMouseWorldX - last.position.x
            let dy = currentMouseWorldY - last.position.y
            let len = hypot(dx, dy)
            direction = len < 1e-9
                ? Vector3(x: 1, y: 0, z: 0)
                : Vector3(x: dx / len, y: dy / len, z: 0)
        }
        input.reset()
        return commitEndpoint(
            Vector3(x: last.position.x + direction.x * distance,
                    y: last.position.y + direction.y * distance, z: 0),
            processor: processor)
    }

    /// End tangent of the last committed segment (start tangent + sweep);
    /// nil when there is no segment yet.
    private func endTangentOfLastSegment() -> Double? {
        guard vertices.count >= 2 else { return nil }
        let from = vertices[vertices.count - 2]
        return from.startTangent + 4.0 * atan(from.bulge)
    }

    /// Resolve a Radius+Angle pair against the current tangent (side follows
    /// the sweep sign). Nil when there is no usable tangent.
    private func resolveRadiusAngle(radius: Double, sweep: Double) -> PolylineArcSolution? {
        guard let last = vertices.last else { return nil }
        let t = tangentOverride ?? endTangentOfLastSegment()
        guard let tangent = t else { return nil }
        let side: Double = sweep >= 0 ? 1.0 : -1.0
        let nx = -sin(tangent), ny = cos(tangent)
        let center = Vector3(
            x: last.position.x + nx * radius * side,
            y: last.position.y + ny * radius * side, z: last.position.z)
        tangentOverride = nil
        return PolylineArcMath.centerSweepArc(
            center: center, radius: radius, start: last.position, sweep: sweep)
    }

    /// Endpoint click while an arc sub-state is pending.
    private func commitArcEndpoint(_ pt: Vector3, processor: CADCommandProcessor) -> CommandResult {
        guard let last = vertices.last else { return .handled }
        switch pending {
        case .arcAngleEndpoint(let angle):
            guard let t = tangentOverride ?? endTangentOfLastSegment() else {
                showPendingPrompt(processor: processor, lead: "Requires a previous segment for tangency. ")
                return .handled
            }
            guard let circle = PolylineArcMath.tangentCircle(from: last.position, tangent: t, through: pt) else {
                showPendingPrompt(processor: processor, lead: "Endpoint must not lie on the tangent line. ")
                return .handled
            }
            // The angle gives the magnitude, the pick gives the side.
            let natural = PolylineArcMath.signedTurn(from: t, to: atan2(pt.y - last.position.y, pt.x - last.position.x))
            guard abs(natural) > 1e-9 else {
                showPendingPrompt(processor: processor, lead: "Endpoint must not lie on the tangent line. ")
                return .handled
            }
            let sweep = abs(angle) * (natural >= 0 ? 1.0 : -1.0)
            guard let sol = PolylineArcMath.centerSweepArc(
                center: circle.center, radius: circle.radius, start: last.position, sweep: sweep) else {
                showPendingPrompt(processor: processor, lead: "Invalid angle for this endpoint. ")
                return .handled
            }
            tangentOverride = nil
            return appendArc(sol, processor: processor)
        case .arcCenterEndpoint(let center):
            let r = hypot(last.position.x - center.x, last.position.y - center.y)
            guard r > 1e-9 else {
                showPendingPrompt(processor: processor, lead: "Center and start point coincide. ")
                return .handled
            }
            guard let sol = PolylineArcMath.centerEndpointArc(
                center: center, radius: r, start: last.position, toward: pt, counterclockwise: true) else {
                showPendingPrompt(processor: processor, lead: "Invalid endpoint. ")
                return .handled
            }
            tangentOverride = nil
            return appendArc(sol, processor: processor)
        case .arcRadiusEndpoint(let radius):
            guard let t = tangentOverride ?? endTangentOfLastSegment() else {
                showPendingPrompt(processor: processor, lead: "Requires a previous segment for tangency. ")
                return .handled
            }
            let nx = -sin(t), ny = cos(t)
            let side: Double = (nx * (pt.x - last.position.x) + ny * (pt.y - last.position.y)) >= 0 ? 1.0 : -1.0
            let center = Vector3(
                x: last.position.x + nx * radius * side,
                y: last.position.y + ny * radius * side, z: last.position.z)
            guard let sol = PolylineArcMath.centerEndpointArc(
                center: center, radius: radius, start: last.position, toward: pt,
                counterclockwise: side > 0) else {
                showPendingPrompt(processor: processor, lead: "Invalid endpoint. ")
                return .handled
            }
            tangentOverride = nil
            return appendArc(sol, processor: processor)
        default:
            return commitEndpoint(pt, processor: processor)
        }
    }

    private func commitArcCenter(center: Vector3, processor: CADCommandProcessor) -> CommandResult {
        pending = .arcCenterEndpoint(center: center)
        input.reset()
        showPendingPrompt(processor: processor)
        return .handled
    }

    private func commitAngleCenter(angle: Double, center: Vector3, processor: CADCommandProcessor) -> CommandResult {
        guard let last = vertices.last else { return .handled }
        let r = hypot(last.position.x - center.x, last.position.y - center.y)
        guard r > 1e-9 else {
            showPendingPrompt(processor: processor, lead: "Center and start point coincide. ")
            return .handled
        }
        guard let sol = PolylineArcMath.centerSweepArc(
            center: center, radius: r, start: last.position, sweep: angle) else {
            showPendingPrompt(processor: processor, lead: "Invalid angle. ")
            return .handled
        }
        tangentOverride = nil
        return appendArc(sol, processor: processor)
    }

    private func commitThreePointArc(second: Vector3, end pt: Vector3, processor: CADCommandProcessor) -> CommandResult {
        guard let last = vertices.last else { return .handled }
        guard let sol = PolylineArcMath.threePointArc(p0: last.position, p1: second, p2: pt) else {
            showPendingPrompt(processor: processor, lead: "Points are collinear. ")
            return .handled
        }
        tangentOverride = nil
        return appendArc(sol, processor: processor)
    }

    private func closeStraight(engine: PhrostEngine, processor: CADCommandProcessor) -> CommandResult {
        guard vertices.count >= 2,
              let first = vertices.first, let last = vertices.last else { return .handled }
        vertices[vertices.count - 1].startWidth = curStartWidth
        vertices[vertices.count - 1].endWidth = curEndWidth
        vertices[vertices.count - 1].bulge = 0
        vertices[vertices.count - 1].startTangent = atan2(
            first.position.y - last.position.y, first.position.x - last.position.x)
        return finishOrCancel(engine: engine, processor: processor, closed: true)
    }

    private func closeArc(engine: PhrostEngine, processor: CADCommandProcessor) -> CommandResult {
        guard vertices.count >= 2,
              let first = vertices.first, let last = vertices.last else { return .handled }
        let t = tangentOverride ?? endTangentOfLastSegment()
        if let tangent = t,
           let sol = PolylineArcMath.tangentArc(from: last.position, tangent: tangent, to: first.position) {
            vertices[vertices.count - 1].bulge = sol.bulge
            vertices[vertices.count - 1].startTangent = sol.startTangent
        } else {
            // Degenerate (closing point on the tangent line): straight close.
            vertices[vertices.count - 1].bulge = 0
        }
        vertices[vertices.count - 1].startWidth = curStartWidth
        vertices[vertices.count - 1].endWidth = curEndWidth
        tangentOverride = nil
        return finishOrCancel(engine: engine, processor: processor, closed: true)
    }

    private func undoLastVertex(processor: CADCommandProcessor) -> CommandResult {
        guard !vertices.isEmpty else {
            showPointPrompt(processor: processor)
            return .handled
        }
        vertices.removeLast()
        pending = .none
        tangentOverride = nil
        input.reset()
        showPointPrompt(processor: processor)
        return .handled
    }

    // MARK: - Prompts

    private func showPointPrompt(processor: CADCommandProcessor) {
        guard !vertices.isEmpty else {
            processor.commandPrompt = Self.promptStart
            return
        }
        let close = vertices.count >= 2
        switch mode {
        case .line:
            processor.commandPrompt = Self.promptLineNext(closeAvailable: close)
        case .arc:
            processor.commandPrompt = Self.promptArcNext(closeAvailable: close)
        }
    }

    private func showPendingPrompt(processor: CADCommandProcessor, lead: String = "") {
        let prompt: String
        switch pending {
        case .none:
            showPointPrompt(processor: processor)
            return
        case .widthFirst(let half):
            prompt = Self.promptWidthStart(current: curEndWidth, half: half)
        case .widthSecond(let half, let first):
            prompt = Self.promptWidthEnd(first: first, half: half)
        case .length:
            prompt = Self.promptLength
        case .arcAngle:
            prompt = Self.promptIncludedAngle
        case .arcAngleEndpoint:
            prompt = Self.promptArcAngleEndpoint
        case .arcAngleCenter:
            prompt = Self.promptArcCenter
        case .arcAngleRadius:
            prompt = Self.promptArcRadius
        case .arcCenter:
            prompt = Self.promptArcCenter
        case .arcCenterEndpoint:
            prompt = Self.promptArcCenterEndpoint
        case .arcCenterAngle:
            prompt = Self.promptIncludedAngle
        case .arcCenterLength:
            prompt = Self.promptChordLength
        case .arcDirection:
            prompt = Self.promptArcDirection
        case .arcRadius:
            prompt = Self.promptArcRadius
        case .arcRadiusEndpoint:
            prompt = Self.promptArcRadiusEndpoint
        case .arcRadiusAngle:
            prompt = Self.promptIncludedAngle
        case .arcSecondFirst:
            prompt = Self.promptArcSecond
        case .arcSecondEndpoint:
            prompt = "Specify end point of arc:"
        }
        processor.commandPrompt = lead + prompt
    }

    // MARK: - Preview

    /// Bulge of the rubber-band arc from the last vertex to the cursor for
    /// the current state, if an arc preview applies.
    private func previewBulge() -> Double? {
        guard vertices.count >= 1 else { return nil }
        let last = vertices[vertices.count - 1].position
        let cursor = Vector3(x: currentMouseWorldX, y: currentMouseWorldY, z: 0)
        if hypot(cursor.x - last.x, cursor.y - last.y) < 1e-9 { return nil }
        switch (mode, pending) {
        case (.arc, .none), (.arc, .arcAngleEndpoint(_)), (.arc, .arcRadiusEndpoint(_)):
            let t = tangentOverride ?? endTangentOfLastSegment()
            guard let tangent = t else { return nil }
            return PolylineArcMath.tangentArc(from: last, tangent: tangent, to: cursor)?.bulge
        case (.arc, .arcCenterEndpoint(let center)):
            let r = hypot(last.x - center.x, last.y - center.y)
            guard r > 1e-9 else { return nil }
            return PolylineArcMath.centerEndpointArc(
                center: center, radius: r, start: last, toward: cursor,
                counterclockwise: true)?.bulge
        case (.arc, .arcSecondEndpoint(let second)):
            return PolylineArcMath.threePointArc(p0: last, p1: second, p2: cursor)?.bulge
        default:
            return nil
        }
    }

    public func renderOverlay(cam: CameraTransform, engine: PhrostEngine) {
        let drawList = igGetForegroundDrawList_ViewportPtr(nil)
        let col = makeCol32(0, 255, 128, 200)

        // Committed segments (straight lines + tessellated arcs).
        if vertices.count >= 2 {
            let path = CADPolyline(vertices: vertices.map {
                CADPolylineVertex(
                    position: $0.position, bulge: $0.bulge,
                    startWidth: 0, endWidth: 0)
            })
            for i in 0..<path.segmentCount {
                let firstScreen = EngineCameraManager.worldToScreen(
                    worldX: path.vertices[i].position.x,
                    worldY: path.vertices[i].position.y, cam: cam)
                var prevScreen = ImVec2(x: firstScreen.x, y: firstScreen.y)
                let steps = abs(path.vertices[i].bulge) > 1e-12 ? 24 : 1
                for s in 1...steps {
                    let p = path.point(onSegment: i, t: Double(s) / Double(steps))
                    let raw = EngineCameraManager.worldToScreen(worldX: p.x, worldY: p.y, cam: cam)
                    let sp = ImVec2(x: raw.x, y: raw.y)
                    ImDrawListAddLine(drawList, prevScreen, sp, col, 1.5)
                    prevScreen = sp
                }
            }
        }

        // Rubber band: tangent arc preview in arc mode, straight otherwise.
        if let last = vertices.last {
            let rawP1 = EngineCameraManager.worldToScreen(
                worldX: last.position.x, worldY: last.position.y, cam: cam)
            let p1 = ImVec2(x: rawP1.x, y: rawP1.y)
            if let bulge = previewBulge(), abs(bulge) > 1e-12 {
                let tmp = CADPolyline(vertices: [
                    CADPolylineVertex(position: last.position, bulge: bulge),
                    CADPolylineVertex(position: Vector3(
                        x: currentMouseWorldX, y: currentMouseWorldY, z: 0)),
                ])
                var prevScreen = p1
                for s in 1...24 {
                    let p = tmp.point(onSegment: 0, t: Double(s) / 24.0)
                    let raw = EngineCameraManager.worldToScreen(worldX: p.x, worldY: p.y, cam: cam)
                    let sp = ImVec2(x: raw.x, y: raw.y)
                    ImDrawListAddLine(drawList, prevScreen, sp, makeCol32(0, 255, 128, 100), 1.0)
                    prevScreen = sp
                }
            } else {
                let rawP2 = EngineCameraManager.worldToScreen(
                    worldX: currentMouseWorldX, worldY: currentMouseWorldY, cam: cam)
                ImDrawListAddLine(drawList, p1, ImVec2(x: rawP2.x, y: rawP2.y), makeCol32(0, 255, 128, 100), 1.0)
            }

            let dx = currentMouseWorldX - last.position.x
            let dy = currentMouseWorldY - last.position.y
            let dist = hypot(dx, dy)
            let angleDeg = atan2(dy, dx) * 180.0 / .pi
            let midX = (last.position.x + currentMouseWorldX) / 2.0
            let midY = (last.position.y + currentMouseWorldY) / 2.0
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
            let raw = EngineCameraManager.worldToScreen(worldX: v.position.x, worldY: v.position.y, cam: cam)
            ImDrawListAddCircleFilled(drawList, ImVec2(x: raw.x, y: raw.y), 3.0, dotCol, 0)
        }

        if !vertices.isEmpty {
            if engine.commandProcessor.isDynamicNumericPillEnabled() { input.renderOverlay(cam: cam, worldX: currentMouseWorldX, worldY: currentMouseWorldY) }
        }
    }

    // MARK: - Finalize

    private func finishOrCancel(
        engine: PhrostEngine, processor: CADCommandProcessor, closed: Bool = false
    ) -> CommandResult {
        return finalize(engine: engine, processor: processor, closeShape: closed)
    }

    private func finalize(engine: PhrostEngine, processor: CADCommandProcessor,
                          closeShape: Bool = false) -> CommandResult {
        guard vertices.count >= 2 else {
            processor.commandPrompt = "Command cancelled."
            return .finished
        }

        let path = CADPolyline(
            vertices: vertices.map {
                CADPolylineVertex(
                    position: $0.position, bulge: $0.bulge,
                    startWidth: $0.startWidth, endWidth: $0.endWidth)
            },
            isClosed: closeShape)
        let entity = CADEntity(
            layerID: engine.document.activeLayerID ?? UUID(),
            localGeometry: [.polyline(path: path, color: nil)])
        if engine.tabManager.isFloatingModelSpace,
           engine.tabManager.commitPaperEntitiesAsModel([entity]) {
            engine.tabManager.markActiveDirty()
        } else {
            engine.document.addEntity(entity)
            engine.tabManager.markActiveDirty()
        }
        if closeShape {
            processor.commandPrompt = "Closed polyline created with \(vertices.count) vertices."
        } else {
            processor.commandPrompt = "Polyline created with \(vertices.count) vertices."
        }
        return .finished
    }
}
