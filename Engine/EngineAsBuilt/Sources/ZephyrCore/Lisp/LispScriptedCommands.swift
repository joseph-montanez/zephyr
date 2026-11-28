import Foundation
import ZephyrLisp

// =========================================================================
// MARK: - Scripted Command Dispatcher ((command ...) / (command-s ...))
// =========================================================================
//
// `(command ...)` NEVER routes through the interactive `executeCommand`
// (see LispInvocationContext.swift). Instead this dispatcher implements an
// audited subset of commands directly against the document, selection, and
// variable store. Every command here:
//
// * consumes only already-evaluated arguments (points, strings, numbers,
//   entity names, selection sets) and never requests input;
// * performs exactly ONE undo push per call (single-mutator rule), so one
//   scripted call is one undo entry, matching AutoCAD;
// * fails closed on anything outside its audited surface, naming the
//   offending command, keyword, or token.
//
// Token conventions (AutoCAD-compatible):
// * `_.NAME` / `_NAME` prefixes are stripped (global command/keyword form).
// * `""` terminates the current argument sequence (Enter).
// * Osnap overrides (`_non`, `_end`, ...) are skipped: scripted geometry
//   uses exact coordinates, so overrides are vacuous.
// * `PAUSE` (user input spliced into the sequence) is rejected: nothing in
//   the Lisp path may block for input outside the broker.
// * `'`-prefixed transparent commands are rejected (interactive-only).
// * `_L` = most recently created entity, `_P` = previous selection set.

// UNISOLATED by design (see LispCADHost): runs on the eval task, which
// cannot hop to MainActor under the unpumped SDL loop.
enum LispScriptedCommands {

    /// Audited scripted set. Everything else is `.interactiveReject`.
    /// This table is pinned by LispReentrancyTests' approved-list test:
    /// add a name here only with its implementation + test below.
    static let scripted: Set<String> = [
        "LINE", "CIRCLE", "PLINE", "ARC", "PEDIT", "PE",
        "COPY", "ROTATE", "MOVE", "ERASE", "MIRROR", "STRETCH", "BREAK", "BREAKATPOINT", "EXTEND", "SELECT",
        "DIMLINEAR", "DLI", "DIMLIN", "DIMALIGNED", "DAL", "DIMALI", "DIMANGULAR", "DAN", "DIMANG",
        "DIMDIAMETER", "DDI", "DIMDIA", "DIMRADIUS", "DRA", "DIMRAD", "DIMARC", "DAR",
        "DIMORDINATE", "DOR", "DIMORD", "DIMJOGGED", "DJO", "DIMJOG",
        "-LAYER", "-LA", "LAYERSTATE", "-LAYERSTATE", "LAYERP",
        "UNDO", "U", "REDRAW", "REGEN", "INSERT", "-INSERT", "-ATTACH",
        "RECTANG", "RECTANGLE", "CHPROP", "CHANGE", "-HATCH", "HATCH", "TEXT", "-TEXT", "DTEXT", "AUTOCONTRAST",
    ]

    static func disposition(for name: String) -> LispCommandDisposition {
        scripted.contains(canonicalName(name)) ? .scripted : .interactiveReject
    }

    /// Strips `_.`/`_` prefixes and uppercases. Returns nil for transparent
    /// (`'...`) invocations, which are always interactive.
    static func canonicalName(_ raw: String) -> String {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if name.hasPrefix("'") { return name } // Transparent: never scripted.
        if name.hasPrefix("_.") { name = String(name.dropFirst(2)) }
        else if name.hasPrefix("_") { name = String(name.dropFirst(1)) }
        return name
    }

    /// Known osnap-override keywords (skipped as vacuous in scripted calls).
    static let snapOverrides: Set<String> = [
        "NON", "END", "MID", "CEN", "INT", "APP", "EXT", "INS", "PER",
        "TAN", "QUA", "PAR", "NOD", "NEA", "GCE",
    ]

    // MARK: - Entry

    private static func isTerminatingToken(_ value: LispValue) -> Bool {
        switch value {
        case .string(let s):
            let c = canonicalName(s)
            // CL closes a PLINE arc-mode polyline; an unknown trailing
            // keyword for LINE errors fast at execution instead of hanging.
            return c == "" || c == "C" || c == "CLOSE" || c == "CL"
        case .symbol(let s):
            let u = s.uppercased()
            return u == "C" || u == "CLOSE"
        default:
            return false
        }
    }

    private static func isIncompleteCommand(_ args: [LispValue]) -> Bool {
        guard let first = args.first, case let .string(rawName) = first else { return false }
        let name = canonicalName(rawName)
        guard name == "PLINE" || name == "LINE" else { return false }
        guard let last = args.dropFirst().last else { return true }
        return !isTerminatingToken(last)
    }

    private static func isCommandComplete(_ args: [LispValue]) -> Bool {
        guard let first = args.first, case let .string(rawName) = first else { return true }
        let name = canonicalName(rawName)
        if name == "PLINE" || name == "LINE" {
            guard let last = args.dropFirst().last else { return false }
            return isTerminatingToken(last)
        }
        return true
    }

    static func run(
        args: [LispValue], host: LispCADHost, isCommandS: Bool = false
    ) async throws -> LispValue {
        for token in args {
            let isPause: Bool = switch token {
            case let .string(s): canonicalName(s) == "PAUSE"
            case let .symbol(s): s.uppercased() == "PAUSE"
            default: false
            }
            if isPause {
                throw LispError.hostError(
                    "command: PAUSE (interactive input) is not supported from Lisp")
            }
        }

        if isCommandS {
            return try await executeSingle(args: args, host: host)
        }

        if !host.pendingCommandArgs.isEmpty {
            if let first = args.first, case let .string(raw) = first,
               scripted.contains(canonicalName(raw)) {
                let prev = host.pendingCommandArgs
                host.pendingCommandArgs = []
                _ = try? await executeSingle(args: prev + [.string("")], host: host)
            } else if args.isEmpty {
                host.pendingCommandArgs.append(.string(""))
                if isCommandComplete(host.pendingCommandArgs) {
                    let full = host.pendingCommandArgs
                    host.pendingCommandArgs = []
                    return try await executeSingle(args: full, host: host)
                }
                return .nilValue
            } else {
                host.pendingCommandArgs.append(contentsOf: args)
                if isCommandComplete(host.pendingCommandArgs) {
                    let full = host.pendingCommandArgs
                    host.pendingCommandArgs = []
                    return try await executeSingle(args: full, host: host)
                }
                return .nilValue
            }
        }

        if args.isEmpty { return .nilValue } // (command) alone: no-op.

        if isIncompleteCommand(args) {
            host.pendingCommandArgs = args
            return .nilValue
        }

        return try await executeSingle(args: args, host: host)
    }

    private static func executeSingle(args: [LispValue], host: LispCADHost) async throws -> LispValue {
        guard let first = args.first else { return .nilValue }
        guard case let .string(rawName) = first else {
            throw LispError.typeMismatch(
                name: "command", expected: "command name string", got: first)
        }
        if rawName.trimmingCharacters(in: .whitespaces).hasPrefix("'") {
            throw LispError.hostError(
                "command: transparent invocation '\(rawName)' is not supported from Lisp")
        }
        let name = canonicalName(rawName)
        var operands = Array(args.dropFirst())
        switch name {
        case "LINE": try await runLine(&operands, host: host)
        case "CIRCLE": try await runCircle(&operands, host: host)
        case "PLINE": try await runPline(&operands, host: host)
        case "ARC": try await runArc(&operands, host: host)
        case "RECTANG", "RECTANGLE": try await runRectang(&operands, host: host)
        case "CHPROP", "CHANGE": try runChprop(&operands, host: host)
        case "-HATCH", "HATCH": try await runHatch(&operands, host: host)
        case "TEXT", "-TEXT", "DTEXT": try await runText(&operands, host: host)
        case "AUTOCONTRAST": runAutoContrast(&operands, host: host)
        case "COPY": try await runCopy(&operands, host: host)
        case "ROTATE": try runRotate(&operands, host: host)
        case "MOVE": try runMove(&operands, host: host)
        case "ERASE": try runErase(&operands, host: host)
        case "MIRROR": try await runMirror(&operands, host: host)
        case "STRETCH": try runStretch(&operands, host: host)
        case "BREAK": try runBreak(&operands, host: host)
        case "BREAKATPOINT": try runBreakAtPoint(&operands, host: host)
        case "PEDIT", "PE": try await runPedit(&operands, host: host)
        case "EXTEND": try await runExtend(&operands, host: host)
        case "SELECT": try runSelect(&operands, host: host)
        case "DIMLINEAR", "DLI", "DIMLIN": try await runDimLinear(&operands, host: host)
        case "DIMALIGNED", "DAL", "DIMALI": try await runDimAligned(&operands, host: host)
        case "DIMANGULAR", "DAN", "DIMANG": try await runDimAngular(&operands, host: host)
        case "DIMDIAMETER", "DDI", "DIMDIA": try await runDimDiameter(&operands, host: host)
        case "DIMRADIUS", "DRA", "DIMRAD": try await runDimRadius(&operands, host: host)
        case "DIMARC", "DAR": try await runDimArc(&operands, host: host)
        case "DIMORDINATE", "DOR", "DIMORD": try await runDimOrdinate(&operands, host: host)
        case "DIMJOGGED", "DJO", "DIMJOG": try await runDimJogged(&operands, host: host)
        case "INSERT", "-INSERT": try await runInsert(&operands, host: host)
        case "-ATTACH": try runAttach(&operands, host: host)
        case "UNDO": try await runUndo(&operands, host: host)
        case "U": host.undoOnce()
        case "-LAYER", "-LA": try runDashLayer(&operands, host: host)
        case "LAYERSTATE", "-LAYERSTATE": try runLayerStateScripted(&operands, host: host)
        case "LAYERP": runLayerPreviousScripted(host: host)
        case "REDRAW": host.document.markEdited(regenerate: false)
        case "REGEN": host.document.markEdited(regenerate: true)
        default:
            throw LispError.hostError(
                "command: \"\(rawName)\" is not supported from Lisp " +
                    "(interactive-only or not yet audited)")
        }
        return .nilValue
    }

    // MARK: - Scripted dimensions (all via LispDimensionBuilder)

    /// Peeks the next point operand without consuming keywords or numbers.
    private static func tryTakeScriptPoint(_ operands: inout [LispValue]) -> Vector3? {
        guard let first = operands.first,
              let coords = first.asPoint, coords.count >= 2
        else { return nil }
        operands.removeFirst()
        return Vector3(
            x: coords[0], y: coords[1],
            z: coords.count > 2 ? coords[2] : 0)
    }

    /// Peeks the next bare number operand.
    private static func tryTakeScriptNumber(_ operands: inout [LispValue]) -> Double? {
        guard let first = operands.first, let value = first.asDouble else { return nil }
        operands.removeFirst()
        return value
    }

    private static func commitScriptDimension(
        _ points: LispDimensionBuilder.DimPoints, command: String, host: LispCADHost
    ) async throws {
        var points = points
        points.styleName = host.document.currentDimensionStyleName
        let layerID = try activeLayerID(host)
        let color = await currentColor(host)
        let metadata = try LispDimensionBuilder.metadataFromPoints(
            points, document: host.document, name: "command: \(command)")
        _ = LispDimensionBuilder.commit(
            metadata: metadata, layerID: layerID, color: color, document: host.document)
    }

    private static func runDimLinear(_ operands: inout [LispValue], host: LispCADHost) async throws {
        let p1 = try takePoint(&operands, command: "DIMLINEAR", what: "first extension origin")
        let p2 = try takePoint(&operands, command: "DIMLINEAR", what: "second extension origin")
        let dimPos = tryTakeScriptPoint(&operands)
        let rotation = tryTakeScriptNumber(&operands)
        var points = LispDimensionBuilder.DimPoints(type: .linearOrRotated)
        points.p13 = p1
        points.p14 = p2
        points.p10 = dimPos
        points.rotationDeg = rotation
        try await commitScriptDimension(points, command: "DIMLINEAR", host: host)
        try consumeOptionalEnter(&operands, command: "DIMLINEAR")
    }

    private static func runDimAligned(_ operands: inout [LispValue], host: LispCADHost) async throws {
        let p1 = try takePoint(&operands, command: "DIMALIGNED", what: "first extension origin")
        let p2 = try takePoint(&operands, command: "DIMALIGNED", what: "second extension origin")
        let dimPos = tryTakeScriptPoint(&operands)
        var points = LispDimensionBuilder.DimPoints(type: .aligned)
        points.p13 = p1
        points.p14 = p2
        points.p10 = dimPos
        try await commitScriptDimension(points, command: "DIMALIGNED", host: host)
        try consumeOptionalEnter(&operands, command: "DIMALIGNED")
    }

    private static func runDimAngular(_ operands: inout [LispValue], host: LispCADHost) async throws {
        let center = try takePoint(&operands, command: "DIMANGULAR", what: "angle vertex")
        let p1 = try takePoint(&operands, command: "DIMANGULAR", what: "first line point")
        let p2 = try takePoint(&operands, command: "DIMANGULAR", what: "second line point")
        let dimPos = tryTakeScriptPoint(&operands)
        var points = LispDimensionBuilder.DimPoints(type: .angular)
        points.p15 = center
        points.p14 = p1
        points.p16 = p2
        points.p10 = dimPos
        try await commitScriptDimension(points, command: "DIMANGULAR", host: host)
        try consumeOptionalEnter(&operands, command: "DIMANGULAR")
    }

    private static func runDimDiameter(_ operands: inout [LispValue], host: LispCADHost) async throws {
        let p1 = try takePoint(&operands, command: "DIMDIAMETER", what: "first diameter endpoint")
        let p2 = try takePoint(&operands, command: "DIMDIAMETER", what: "second diameter endpoint")
        let textPos = tryTakeScriptPoint(&operands)
        var points = LispDimensionBuilder.DimPoints(type: .diameter)
        points.p10 = p1
        points.p15 = p2
        points.p11 = textPos
        try await commitScriptDimension(points, command: "DIMDIAMETER", host: host)
        try consumeOptionalEnter(&operands, command: "DIMDIAMETER")
    }

    private static func runDimRadius(_ operands: inout [LispValue], host: LispCADHost) async throws {
        let center = try takePoint(&operands, command: "DIMRADIUS", what: "center point")
        let arc = try takePoint(&operands, command: "DIMRADIUS", what: "arc point")
        let textPos = tryTakeScriptPoint(&operands)
        var points = LispDimensionBuilder.DimPoints(type: .radius)
        points.p15 = center
        points.p10 = arc
        points.p11 = textPos
        try await commitScriptDimension(points, command: "DIMRADIUS", host: host)
        try consumeOptionalEnter(&operands, command: "DIMRADIUS")
    }

    private static func runDimArc(_ operands: inout [LispValue], host: LispCADHost) async throws {
        let center = try takePoint(&operands, command: "DIMARC", what: "arc center point")
        let start = try takePoint(&operands, command: "DIMARC", what: "arc start point")
        let end = try takePoint(&operands, command: "DIMARC", what: "arc end point")
        let dimPos = tryTakeScriptPoint(&operands)
        var points = LispDimensionBuilder.DimPoints(type: .arcLength)
        points.p15 = center
        points.p13 = start
        points.p14 = end
        points.p10 = dimPos
        try await commitScriptDimension(points, command: "DIMARC", host: host)
        try consumeOptionalEnter(&operands, command: "DIMARC")
    }

    private static func runDimOrdinate(_ operands: inout [LispValue], host: LispCADHost) async throws {
        let feature = try takePoint(&operands, command: "DIMORDINATE", what: "feature point")
        let end = tryTakeScriptPoint(&operands)
        var xType = false
        if let keyword = takeKeyword(&operands) {
            switch keyword {
            case .word("X"): xType = true
            case .word("Y"): break
            case .enter: break
            case .word(let word):
                throw LispError.hostError(
                    "command: DIMORDINATE does not support keyword \"" + word + "\"")
            }
        }
        var points = LispDimensionBuilder.DimPoints(type: .ordinate)
        points.p10 = feature
        // Leader endpoint is optional on the scripted path: it defaults
        // to the feature point (entmake still requires group 13).
        points.p13 = end ?? feature
        if xType { points.flags |= 64 }
        try await commitScriptDimension(points, command: "DIMORDINATE", host: host)
        try consumeOptionalEnter(&operands, command: "DIMORDINATE")
    }

    private static func runDimJogged(_ operands: inout [LispValue], host: LispCADHost) async throws {
        let center = try takePoint(&operands, command: "DIMJOGGED", what: "center point")
        let arc = try takePoint(&operands, command: "DIMJOGGED", what: "arc point")
        let textPos = tryTakeScriptPoint(&operands)
        var points = LispDimensionBuilder.DimPoints(type: .jogged)
        points.p10 = arc
        points.p15 = center
        points.p11 = textPos
        try await commitScriptDimension(points, command: "DIMJOGGED", host: host)
        try consumeOptionalEnter(&operands, command: "DIMJOGGED")
    }
    // MARK: - Operand cursor

    /// Consumes and returns the next string keyword (uppercased,
    /// prefix-stripped), or nil when the next operand is not a string.
    /// `""` (Enter) is consumed and reported as `.enter`.
    ///
    /// When `skippingSnaps`, osnap overrides (`_non`, `_end`, ...) are
    /// consumed and skipped as vacuous — valid only in point/selection
    /// positions. Pass false where a real keyword collides with a snap
    /// name: UNDO's END would otherwise be eaten as the ENDpoint override.
    enum Keyword { case enter, word(String) }

    static func takeKeyword(
        _ operands: inout [LispValue], skippingSnaps: Bool = true
    ) -> Keyword? {
        while let first = operands.first {
            guard case let .string(raw) = first else { return nil }
            operands.removeFirst()
            if raw == "" { return .enter }
            let word = canonicalName(raw)
            if skippingSnaps, snapOverrides.contains(word) { continue }
            return .word(word)
        }
        return nil
    }

    /// Skips vacuous osnap overrides (`_non`, ...) preceding a value.
    static func skipSnaps(_ operands: inout [LispValue]) {
        while let first = operands.first,
              case let .string(raw) = first,
              snapOverrides.contains(canonicalName(raw))
        {
            operands.removeFirst()
        }
    }

    /// Consumes the next point operand (2-3 numbers). Throws on mismatch.
    /// Throws on a keyword where a point is required, naming it.
    static func takePoint(
        _ operands: inout [LispValue], command: String, what: String
    ) throws -> Vector3 {
        skipSnaps(&operands)
        guard let first = operands.first else {
            throw LispError.hostError("command: \(command) needs \(what)")
        }
        if case let .string(raw) = first {
            if raw == "" {
                throw LispError.hostError("command: \(command) needs \(what) (got Enter)")
            }
            throw LispError.hostError(
                "command: \(command) needs \(what) (got keyword \"\(raw)\")")
        }
        guard let coords = first.asPoint, coords.count >= 2 else {
            throw LispError.typeMismatch(
                name: "command", expected: "\(command) \(what) (point)", got: first)
        }
        operands.removeFirst()
        return Vector3(
            x: coords[0], y: coords[1],
            z: coords.count > 2 ? coords[2] : 0)
    }

    static func takeNumber(
        _ operands: inout [LispValue], command: String, what: String
    ) throws -> Double {
        skipSnaps(&operands)
        guard let first = operands.first, let value = first.asDouble else {
            throw LispError.hostError("command: \(command) needs \(what)")
        }
        operands.removeFirst()
        return value
    }

    /// Consumes a selection sequence: entity names, selection sets, _L, _P,
    /// W/C windows (each followed by two corner points), ALL — terminated
    /// by `""` (Enter) or end of operands. Records the result as the
    /// previous selection when non-empty.
    static func takeSelection(
        _ operands: inout [LispValue], command: String, host: LispCADHost
    ) throws -> Set<UUID> {
        var out = Set<UUID>()
        var explicitEnd = false
        while let first = operands.first {
            switch first {
            case let .entityName(handle):
                operands.removeFirst()
                if let uuid = UUID(uuidString: handle),
                   host.document.entity(for: uuid) != nil
                {
                    out.insert(uuid)
                }
            case let .selectionSet(id):
                operands.removeFirst()
                out.formUnion(host.selectionHandles(id: id))
            case let .string(raw):
                operands.removeFirst()
                if raw == "" { explicitEnd = true; break }
                switch canonicalName(raw) {
                case "L", "LAST":
                    if let last = host.lastCreated ?? host.document.allEntities.last?.handle { out.insert(last) }
                case "P", "PREVIOUS":
                    out.formUnion(host.previousSelection)
                case "ALL":
                    out.formUnion(host.document.allEntities.map(\.handle))
                case "W", "C":
                    let style: CADSelectionManager.RectSelectStyle =
                        canonicalName(raw) == "W" ? .window : .crossing
                    let a = try takePoint(&operands, command: command, what: "first corner")
                    let b = try takePoint(&operands, command: command, what: "other corner")
                    out.formUnion(host.handlesInRect(a, b, style: style))
                case let word where snapOverrides.contains(word):
                    continue // Vacuous inside selection sequences too.
                default:
                    throw LispError.hostError(
                        "command: \(command) got unexpected selection keyword \"\(raw)\"")
                }
            default:
                throw LispError.typeMismatch(
                    name: "command",
                    expected: "\(command) selection (entity, set, _L, _P, window, or Enter)",
                    got: first)
            }
            if explicitEnd { break }
        }
        if !out.isEmpty { host.previousSelection = out }
        return out
    }

    // MARK: - Draw commands (one addEntities batch = one undo entry)

    private static func activeLayerID(_ host: LispCADHost) throws -> UUID {
        if let id = host.document.activeLayerID { return id }
        if let first = host.document.allLayers.first { return first.handle }
        throw LispError.hostError("command: drawing has no layers")
    }

    private static func currentColor(_ host: LispCADHost) async -> ColorRGBA? {
        guard let value = await host.getSystemVar("CECOLOR") else { return nil }
        switch value {
        case .int(let aci):
            if (1...255).contains(aci) {
                return DXFColorTable.aciToRGBA(Int32(aci), color24: -1)
            }
        case .string(let s), .symbol(let s):
            let canon = canonicalName(s)
            if canon == "BYLAYER" || canon == "BYBLOCK" {
                return nil
            }
            if let aci = Int(s), (1...255).contains(aci) {
                return DXFColorTable.aciToRGBA(Int32(aci), color24: -1)
            }
            if let tc = parseTrueColor(s) {
                return tc
            }
        default:
            break
        }
        return nil // BYLAYER / BYBLOCK.
    }

    private static func addPrimitives(
        _ prims: [CADPrimitive], host: LispCADHost
    ) async throws {
        guard !prims.isEmpty else { return }
        let layerID = try activeLayerID(host)
        var xdata: [String: XDataValue] = [:]
        if case let .string(celtype)? = await host.getSystemVar("CELTYPE") {
            let canon = canonicalName(celtype)
            if canon != "BYLAYER" && !canon.isEmpty {
                xdata["dxf.lineType"] = .string(canon)
            }
        }
        if let celtscale = (await host.getSystemVar("CELTSCALE"))?.asDouble, celtscale > 0, abs(celtscale - 1.0) > 1e-9 {
            xdata["dxf.lineTypeScale"] = .double(celtscale)
        }
        if let celweight = (await host.getSystemVar("CELWEIGHT"))?.asDouble, celweight >= 0 {
            xdata["dxf.lineWeight"] = .double(celweight)
        }
        let entities = prims.map { prim in
            var ent = CADEntity(layerID: layerID, localGeometry: [prim])
            if !xdata.isEmpty {
                ent.xdata = xdata
            }
            return ent
        }
        host.document.addEntities(entities)
        host.lastCreated = entities.last?.handle
    }

    private static func runLine(_ operands: inout [LispValue], host: LispCADHost) async throws {
        var points: [Vector3] = []
        var closed = false
        var done = false
        while !operands.isEmpty, !done {
            if let keyword = takeKeyword(&operands) {
                switch keyword {
                case .enter: done = true
                case .word("C"):
                    closed = points.count > 2
                    // "C" closes AND ends the sequence in AutoCAD.
                    done = true
                case .word(let word):
                    throw LispError.hostError(
                        "command: LINE does not support keyword \"\(word)\"")
                }
                continue
            }
            points.append(try takePoint(&operands, command: "LINE", what: "a point"))
        }
        guard points.count >= 2 else {
            throw LispError.hostError("command: LINE needs at least two points")
        }
        let color = await currentColor(host)
        var prims: [CADPrimitive] = []
        for index in 0..<(points.count - 1) {
            prims.append(.line(start: points[index], end: points[index + 1], color: color))
        }
        if closed, let first = points.first, let last = points.last {
            prims.append(.line(start: last, end: first, color: color))
        }
        try await addPrimitives(prims, host: host)
    }

    private static func runCircle(_ operands: inout [LispValue], host: LispCADHost) async throws {
        var center: Vector3?
        var radius: Double?
        if let keyword = takeKeyword(&operands) {
            switch keyword {
            case .word("2P"):
                let a = try takePoint(&operands, command: "CIRCLE", what: "first diameter point")
                let b = try takePoint(&operands, command: "CIRCLE", what: "second diameter point")
                center = Vector3(
                    x: (a.x + b.x) / 2, y: (a.y + b.y) / 2, z: (a.z + b.z) / 2)
                radius = distance3(a, b) / 2
            case .word("3P"):
                let a = try takePoint(&operands, command: "CIRCLE", what: "first point")
                let b = try takePoint(&operands, command: "CIRCLE", what: "second point")
                let c = try takePoint(&operands, command: "CIRCLE", what: "third point")
                guard let solved = circumcenter(a, b, c) else {
                    throw LispError.hostError("command: CIRCLE 3P points are collinear")
                }
                center = solved.center
                radius = solved.radius
            case .word("T"), .word("TTR"):
                let p1 = try takePoint(&operands, command: "CIRCLE", what: "first object point")
                let p2 = try takePoint(&operands, command: "CIRCLE", what: "second object point")
                let supports = try resolveTangentSupports(p1: p1, p2: p2, host: host)
                guard let (s1, s2) = supports else {
                    throw LispError.hostError("command: CIRCLE TTR cannot create tangent circle for those objects")
                }
                // radius operand: number, Enter (default), or expression evaluated by script layer
                var r: Double?
                if let kw = takeKeyword(&operands) {
                    if case .enter = kw {
                        if let last = CircleSettings.lastRadius { r = last } else {
                            throw LispError.hostError("command: CIRCLE needs a radius")
                        }
                    } else { throw LispError.hostError("command: CIRCLE TTR needs a radius") }
                } else {
                    // peek for number operand
                    if let next = operands.first, let v = next.asDouble {
                        operands.removeFirst()
                        r = v
                    } else if let next = operands.first, case .string(let raw) = next, let v = Double(raw) {
                        operands.removeFirst()
                        r = v
                    } else if let last = CircleSettings.lastRadius, operands.isEmpty {
                        r = last
                    } else {
                        r = try takeNumber(&operands, command: "CIRCLE", what: "a radius")
                    }
                }
                guard let rVal = r, rVal > 0 else {
                    throw LispError.hostError("command: CIRCLE needs a positive radius")
                }
                var cands = TangentCircleSolver.circlesTangentTo(radius: rVal, first: s1.infinite, second: s2.infinite, nearPicks: [p1, p2])
                cands = cands.filter { c in
                    guard let t1 = TangentCircleSolver.tangentPointPublic(on: s1.infinite, center: c, radius: rVal),
                          let t2 = TangentCircleSolver.tangentPointPublic(on: s2.infinite, center: c, radius: rVal) else { return false }
                    return s1.containsTangentPoint(t1) && s2.containsTangentPoint(t2)
                }
                guard let chosen = cands.first else {
                    throw LispError.hostError("command: CIRCLE TTR cannot create tangent circle for those objects")
                }
                center = chosen
                radius = rVal
            case .word("TTT"), .word("TANTANTAN"):
                let p1 = try takePoint(&operands, command: "CIRCLE", what: "first object point")
                let p2 = try takePoint(&operands, command: "CIRCLE", what: "second object point")
                let p3 = try takePoint(&operands, command: "CIRCLE", what: "third object point")
                guard let sups = try resolveTangentSupportsTriple(p1: p1, p2: p2, p3: p3, host: host) else {
                    throw LispError.hostError("command: CIRCLE TTT cannot create tangent circle for those objects")
                }
                guard let solved = TangentCircleSolver.circleTangentToThree(sups.0.infinite, sups.1.infinite, sups.2.infinite, nearPicks: [p1, p2, p3]) else {
                    throw LispError.hostError("command: CIRCLE TTT cannot create tangent circle for those objects")
                }
                center = solved.center
                radius = solved.radius
            case .word(let word):
                throw LispError.hostError(
                    "command: CIRCLE does not support keyword \"\(word)\"")
            case .enter:
                throw LispError.hostError("command: CIRCLE needs a center point")
            }
        } else {
            center = try takePoint(&operands, command: "CIRCLE", what: "a center point")
            if let keyword = takeKeyword(&operands) {
                switch keyword {
                case .word("D"):
                    // Allow D then number, D then Enter (default diameter), or D then R back-switch
                    if let next = takeKeyword(&operands) {
                        if case .word("R") = next {
                            radius = try takeNumber(&operands, command: "CIRCLE", what: "a radius")
                        } else if case .enter = next {
                            guard let last = CircleSettings.lastRadius else {
                                throw LispError.hostError("command: CIRCLE needs a diameter")
                            }
                            radius = last
                        } else {
                            throw LispError.hostError("command: CIRCLE does not support keyword")
                        }
                    } else {
                        let diameter = try takeNumber(&operands, command: "CIRCLE", what: "a diameter")
                        radius = diameter / 2
                    }
                case .word("R"):
                    radius = try takeNumber(&operands, command: "CIRCLE", what: "a radius")
                case .word(let word):
                    throw LispError.hostError(
                        "command: CIRCLE does not support keyword \"\(word)\"")
                case .enter:
                    guard let last = CircleSettings.lastRadius else {
                        throw LispError.hostError("command: CIRCLE needs a radius")
                    }
                    radius = last
                }
            } else {
                // Try number, numeric string, or Enter-default via keyword already handled; fallback to CIRCLERAD via takeNumber failing
                // takeNumber will throw if operands empty; treat as Enter default if CIRCLERAD present
                if let first = operands.first, first.asDouble != nil {
                    radius = try takeNumber(&operands, command: "CIRCLE", what: "a radius")
                } else if let last = CircleSettings.lastRadius, isEnterTerminator(&operands) {
                    radius = last
                } else {
                    radius = try takeNumber(&operands, command: "CIRCLE", what: "a radius")
                }
            }
        }
        guard let center, let radius, radius > 0 else {
            throw LispError.hostError("command: CIRCLE needs a positive radius")
        }
        try await addPrimitives(
            [.circle(center: center, radius: radius, color: await currentColor(host))],
            host: host)
        CircleSettings.lastRadius = radius
    }

    private static func isEnterTerminator(_ operands: inout [LispValue]) -> Bool {
        guard let first = operands.first else { return false }
        if case .string(let s) = first { return s == "" }
        return false
    }

    private static func resolveTangentSupports(p1: Vector3, p2: Vector3, host: LispCADHost) throws -> (FiniteTangentSupport, FiniteTangentSupport)? {
        guard let s1 = nearestTangentSupport(near: p1, host: host),
              let s2 = nearestTangentSupport(near: p2, host: host) else { return nil }
        return (s1, s2)
    }

    private static func resolveTangentSupportsTriple(p1: Vector3, p2: Vector3, p3: Vector3, host: LispCADHost) throws -> (FiniteTangentSupport, FiniteTangentSupport, FiniteTangentSupport)? {
        guard let s1 = nearestTangentSupport(near: p1, host: host),
              let s2 = nearestTangentSupport(near: p2, host: host),
              let s3 = nearestTangentSupport(near: p3, host: host) else { return nil }
        return (s1, s2, s3)
    }

    private static func nearestTangentSupport(near: Vector3, host: LispCADHost) -> FiniteTangentSupport? {
        let doc = host.document
        var best: FiniteTangentSupport? = nil
        var bestDist = Double.infinity
        for entity in doc.allEntities where entity.blockID == nil {
            guard let localGeometry = entity.localGeometry else { continue }
            for prim in localGeometry {
                switch prim {
                case .line(let s, let e, _):
                    let ws = entity.transform.transformPoint(s)
                    let we = entity.transform.transformPoint(e)
                    let dir = we - ws
                    let len = hypot(dir.x, dir.y)
                    guard len > 1e-8 else { continue }
                    let unit = Vector3(x: dir.x/len, y: dir.y/len, z: 0)
                    let inf: TangentSupport2 = .line(origin: ws, directionUnit: unit)
                    let finite = FiniteTangentSupport(infinite: inf, shape: .segment(start: ws, end: we))
                    let nearest = nearestPointOnSegment(near, ws, we)
                    let d = nearest.distance(to: near)
                    if d < bestDist { bestDist = d; best = finite }
                case .ray(let s, let d, _):
                    let ws = entity.transform.transformPoint(s)
                    let wd = entity.transform.transformPoint(s + d) - ws
                    let len = hypot(wd.x, wd.y)
                    guard len > 1e-8 else { continue }
                    let unit = Vector3(x: wd.x/len, y: wd.y/len, z: 0)
                    let inf: TangentSupport2 = .line(origin: ws, directionUnit: unit)
                    let finite = FiniteTangentSupport(infinite: inf, shape: .ray(origin: ws, direction: unit))
                    let t = max(0, (near - ws).x*unit.x + (near - ws).y*unit.y)
                    let nearest = ws + unit * t
                    let dd = nearest.distance(to: near)
                    if dd < bestDist { bestDist = dd; best = finite }
                case .circle(let c, let r, _):
                    let wc = entity.transform.transformPoint(c)
                    let p = entity.transform.transformPoint(Vector3(x: c.x+r, y: c.y, z: c.z))
                    let rr = hypot(p.x - wc.x, p.y - wc.y)
                    guard rr > 1e-8 else { continue }
                    let inf: TangentSupport2 = .circle(center: wc, radius: rr)
                    let finite = FiniteTangentSupport(infinite: inf, shape: .fullCircle)
                    let nearest = CADGeometryMath.nearestPointOnCircle(to: near, center: wc, radius: rr) ?? wc
                    let d = nearest.distance(to: near)
                    if d < bestDist { bestDist = d; best = finite }
                case .arc(let c, let r, let sa, let ea, _):
                    guard let wg = worldCircularSupport(center: c, radius: r, start: sa, end: ea, transform: entity.transform) else { continue }
                    let inf: TangentSupport2 = .circle(center: wg.0, radius: wg.1)
                    let finite = FiniteTangentSupport(infinite: inf, shape: .arc(center: wg.0, radius: wg.1, start: wg.2, sweep: wg.3))
                    let nearest = nearestPointOnArcLocal(to: near, center: wg.0, radius: wg.1, start: wg.2, sweep: wg.3) ?? wg.0
                    let d = nearest.distance(to: near)
                    if d < bestDist { bestDist = d; best = finite }
                case .polyline(let path, _):
                    let worldPath = path.transformed(by: entity.transform)
                    for idx in 0..<worldPath.segmentCount {
                        if worldPath.arcParameters(forSegment: idx) != nil {
                            let arc = worldPath.arcParameters(forSegment: idx)!
                            let inf: TangentSupport2 = .circle(center: arc.center, radius: arc.radius)
                            let finite = FiniteTangentSupport(infinite: inf, shape: .arc(center: arc.center, radius: arc.radius, start: arc.startAngle, sweep: arc.sweep))
                            let start = worldPath.vertices[idx].position
                            let end = worldPath.vertices[worldPath.endVertexIndex(forSegment: idx)].position
                            let d = nearestPointOnSegment(near, start, end).distance(to: near)
                            if d < bestDist { bestDist = d; best = finite }
                            continue
                        }
                        let start = worldPath.vertices[idx].position
                        let end = worldPath.vertices[worldPath.endVertexIndex(forSegment: idx)].position
                        let dir = end - start
                        let len = hypot(dir.x, dir.y)
                        guard len > 1e-8 else { continue }
                        let unit = Vector3(x: dir.x/len, y: dir.y/len, z: 0)
                        let inf: TangentSupport2 = .line(origin: start, directionUnit: unit)
                        let finite = FiniteTangentSupport(infinite: inf, shape: .segment(start: start, end: end))
                        let nearest = nearestPointOnSegment(near, start, end)
                        let d = nearest.distance(to: near)
                        if d < bestDist { bestDist = d; best = finite }
                    }
                default: continue
                }
            }
        }
        return best
    }

    private static func nearestPointOnSegment(_ p: Vector3, _ a: Vector3, _ b: Vector3) -> Vector3 {
        let dx = b.x - a.x; let dy = b.y - a.y
        let lenSq = dx*dx + dy*dy
        if lenSq < 1e-12 { return a }
        let t = max(0, min(1, ((p.x-a.x)*dx + (p.y-a.y)*dy)/lenSq))
        return Vector3(x: a.x + dx*t, y: a.y + dy*t, z: a.z)
    }

    private static func worldCircularSupport(center: Vector3, radius: Double, start: Double, end: Double, transform: Transform3D) -> (Vector3, Double, Double, Double)? {
        let wc = transform.transformPoint(center)
        let ax = transform.transformPoint(Vector3(x: center.x+radius, y: center.y, z: center.z)) - wc
        let ay = transform.transformPoint(Vector3(x: center.x, y: center.y+radius, z: center.z)) - wc
        let rx = hypot(ax.x, ax.y); let ry = hypot(ay.x, ay.y)
        guard rx > 1e-8, ry > 1e-8, abs(rx-ry) <= max(rx,ry)*1e-6 else { return nil }
        let twoPi = 2*Double.pi
        let isFull = abs(end-start) >= twoPi - 1e-8
        var span = end - start
        if !isFull && span < 0 { span += twoPi }
        if isFull { span = twoPi }
        let localStart = Vector3(x: center.x + cos(start)*radius, y: center.y + sin(start)*radius, z: center.z)
        let worldStartPt = transform.transformPoint(localStart)
        let wStart = atan2(worldStartPt.y - wc.y, worldStartPt.x - wc.x)
        let cross = ax.x*ay.y - ax.y*ay.x
        let orient = cross >= 0 ? 1.0 : -1.0
        return (wc, (rx+ry)*0.5, wStart, span*orient)
    }

    private static func nearestPointOnArcLocal(to p: Vector3, center: Vector3, radius: Double, start: Double, sweep: Double) -> Vector3? {
        let dx = p.x - center.x; let dy = p.y - center.y
        if hypot(dx, dy) < 1e-12 { return nil }
        let angle = atan2(dy, dx)
        let twoPi = 2*Double.pi
        func norm(_ v: Double) -> Double { var r = v.truncatingRemainder(dividingBy: twoPi); if r < 0 { r+=twoPi }; return r }
        let a = sweep >= 0 ? norm(angle - start) : norm(start - angle)
        let e = norm(abs(sweep))
        if a >= 0 && a <= e {
            return Vector3(x: center.x + cos(angle)*radius, y: center.y + sin(angle)*radius, z: center.z)
        }
        let sPt = Vector3(x: center.x + cos(start)*radius, y: center.y + sin(start)*radius, z: center.z)
        let ePt = Vector3(x: center.x + cos(start+sweep)*radius, y: center.y + sin(start+sweep)*radius, z: center.z)
        return sPt.distance(to: p) <= ePt.distance(to: p) ? sPt : ePt
    }

    static func takeNumberOrNumericString(
        _ operands: inout [LispValue], command: String, what: String
    ) throws -> Double {
        skipSnaps(&operands)
        guard let first = operands.first else {
            throw LispError.hostError("command: \(command) needs \(what)")
        }
        if let value = first.asDouble {
            operands.removeFirst()
            return value
        }
        if case let .string(raw) = first, let value = Double(raw.trimmingCharacters(in: .whitespaces)) {
            operands.removeFirst()
            return value
        }
        throw LispError.hostError("command: \(command) needs \(what)")
    }

    static func takeStringOperand(_ operands: inout [LispValue]) -> String? {
        guard let first = operands.first else { return nil }
        operands.removeFirst()
        switch first {
        case .string(let s): return s
        case .symbol(let s): return s
        case .int(let i): return "\(i)"
        case .real(let r): return "\(r)"
        default: return nil
        }
    }

    static let knownGradientNames: Set<String> = [
        "LINEAR", "CYLINDER", "INVCYLINDER", "SPHERICAL",
        "HEMISPHERICAL", "CURVED", "INVCURVED", "INVSPHERICAL", "INVHEMISPHERICAL",
    ]

    static let gradientIndexToName: [Int: String] = [
        1: "LINEAR",
        2: "CYLINDER",
        3: "INVCYLINDER",
        4: "SPHERICAL",
        5: "HEMISPHERICAL",
        6: "CURVED",
        7: "INVCURVED",
        8: "INVSPHERICAL",
        9: "INVHEMISPHERICAL",
    ]

    static func normalizedGradientName(_ raw: String) -> String? {
        var name = canonicalName(raw)
        if let idx = Int(name), let mapped = gradientIndexToName[idx] {
            return mapped
        }
        if name.hasPrefix("GRADIENT_") {
            name = String(name.dropFirst("GRADIENT_".count))
        } else if name.hasPrefix("GR_") {
            name = String(name.dropFirst("GR_".count))
        }
        switch name {
        case "CYLINDRICAL": return "CYLINDER"
        case "INVCYLINDRICAL": return "INVCYLINDER"
        case "GRADIENT", "GRAD": return "LINEAR"
        default:
            if knownGradientNames.contains(name) {
                return name
            }
            let upper = canonicalName(raw)
            if upper.hasPrefix("GR_") || upper.hasPrefix("GRAD") {
                return name.isEmpty ? "LINEAR" : name
            }
            return nil
        }
    }

    static func parseTrueColor(_ text: String) -> ColorRGBA? {
        var cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.uppercased().hasPrefix("RGB:") {
            cleaned = String(cleaned.dropFirst(4)).trimmingCharacters(in: .whitespaces)
        }
        let parts = cleaned.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 3,
              let r = Int(parts[0]),
              let g = Int(parts[1]),
              let b = Int(parts[2]) else { return nil }
        let clamp = { (v: Int) -> UInt8 in UInt8(max(0, min(255, v))) }
        return ColorRGBA(r: clamp(r), g: clamp(g), b: clamp(b), a: 255)
    }

    static func parseColorOperand(_ operands: inout [LispValue]) throws -> ColorRGBA? {
        if let kw = takeKeyword(&operands) {
            switch kw {
            case .word("T"), .word("TRUECOLOR"):
                if let str = takeStringOperand(&operands) {
                    return parseTrueColor(str)
                }
                return nil
            case .word("BYLAYER"): return nil
            case .word("BYBLOCK"): return nil
            case .word(let word):
                if word.contains(",") || word.hasPrefix("RGB:") {
                    return parseTrueColor(word)
                }
                if let aci = Int(word), (1...255).contains(aci) {
                    return DXFColorTable.aciToRGBA(Int32(aci), color24: -1)
                }
                return nil
            case .enter: return nil
            }
        }
        if let first = operands.first {
            switch first {
            case .int(let aci):
                operands.removeFirst()
                if (1...255).contains(aci) {
                    return DXFColorTable.aciToRGBA(Int32(aci), color24: -1)
                }
            case .string(let str), .symbol(let str):
                operands.removeFirst()
                if str.contains(",") || str.uppercased().hasPrefix("RGB:") {
                    return parseTrueColor(str)
                }
                if let aci = Int(str), (1...255).contains(aci) {
                    return DXFColorTable.aciToRGBA(Int32(aci), color24: -1)
                }
            default:
                break
            }
        }
        return nil
    }

    static func parseOptionalColorOperand(_ operands: inout [LispValue]) -> ColorRGBA? {
        guard let first = operands.first else { return nil }
        switch first {
        case .string(let raw), .symbol(let raw):
            let word = canonicalName(raw)
            if word == "T" || word == "TRUECOLOR" {
                operands.removeFirst()
                guard let str = takeStringOperand(&operands) else { return nil }
                return parseTrueColor(str)
            }
            if word == "C2" || word == "BG" || word == "BACKGROUND" {
                operands.removeFirst()
                return try? parseColorOperand(&operands)
            }
            if raw.contains(",") || word.hasPrefix("RGB:") {
                operands.removeFirst()
                return parseTrueColor(raw)
            }
            return nil
        default:
            return nil
        }
    }

    private static func extractBoundaryVertices(entity: CADEntity) -> [Vector3] {
        guard let first = entity.localGeometry?.first else { return [] }
        let t = entity.transform
        switch first {
        case .polyline(let path, _):
            return path.vertices.map { t.transformPoint($0.position) }
        case .polygon(let pts, _), .fillPolygon(let pts, _):
            return pts.map { t.transformPoint($0) }
        case .rect(let origin, let size, _), .fillRect(let origin, let size, _):
            return [
                origin,
                Vector3(x: origin.x + size.x, y: origin.y, z: origin.z),
                Vector3(x: origin.x + size.x, y: origin.y + size.y, z: origin.z),
                Vector3(x: origin.x, y: origin.y + size.y, z: origin.z),
            ].map { t.transformPoint($0) }
        case .hatch(let boundary, _, _, _, _, _):
            return boundary.map { t.transformPoint($0) }
        case .hatchPath(let boundary, _, _, _, _, _, _):
            return boundary.vertices.map { t.transformPoint($0.position) }
        default:
            return []
        }
    }

    private static func runRectang(_ operands: inout [LispValue], host: LispCADHost) async throws {
        let p1 = try takePoint(&operands, command: "RECTANG", what: "first corner")
        let p2 = try takePoint(&operands, command: "RECTANG", what: "other corner")
        _ = takeKeyword(&operands)
        let vertices = [
            CADPolylineVertex(position: Vector3(x: p1.x, y: p1.y, z: p1.z)),
            CADPolylineVertex(position: Vector3(x: p2.x, y: p1.y, z: p1.z)),
            CADPolylineVertex(position: Vector3(x: p2.x, y: p2.y, z: p2.z)),
            CADPolylineVertex(position: Vector3(x: p1.x, y: p2.y, z: p2.z)),
        ]
        let poly = CADPolyline(vertices: vertices, isClosed: true)
        try await addPrimitives(
            [.polyline(path: poly, color: await currentColor(host))],
            host: host)
    }

    private static func runPline(_ operands: inout [LispValue], host: LispCADHost) async throws {
        var vertices: [CADPolylineVertex] = []
        var closed = false
        var done = false
        var currentStartWidth = 0.0
        var currentEndWidth = 0.0
        var isArcMode = false
        // Start tangent per committed segment (parallel to vertices).
        var segTangents: [Double] = []
        var tangentOverride: Double? = nil
        var pendingAngle: Double? = nil
        var pendingCenter: Vector3? = nil
        var pendingRadius: Double? = nil
        var pendingSecond: Vector3? = nil

        func endTangent() -> Double? {
            guard vertices.count >= 2, segTangents.count >= vertices.count - 1 else { return nil }
            let i = vertices.count - 2
            return segTangents[i] + 4.0 * atan(vertices[i].bulge)
        }

        /// Commit one segment ending at `pt`. Segment properties (bulge,
        /// widths, start tangent) are recorded on the start vertex, which
        /// owns its outgoing segment; the new vertex carries placeholders
        /// until the next segment commits. Afterwards the pending width
        /// pair collapses to the ending value (later segments keep it).
        func commitSegment(end pt: Vector3, bulge: Double, tangent: Double) {
            if !vertices.isEmpty {
                vertices[vertices.count - 1].bulge = bulge
                vertices[vertices.count - 1].startWidth = currentStartWidth
                vertices[vertices.count - 1].endWidth = currentEndWidth
                segTangents.append(tangent)
                currentStartWidth = currentEndWidth
            }
            vertices.append(CADPolylineVertex(
                position: pt, bulge: 0, startWidth: currentStartWidth, endWidth: currentEndWidth))
            tangentOverride = nil
        }

        func appendArc(_ sol: PolylineArcSolution) {
            commitSegment(end: sol.endPoint, bulge: sol.bulge, tangent: sol.startTangent)
        }

        func clearPendings(exceptAngle: Bool = false) {
            if !exceptAngle { pendingAngle = nil }
            pendingCenter = nil
            pendingRadius = nil
            pendingSecond = nil
        }

        while !operands.isEmpty, !done {
            if let keyword = takeKeyword(&operands) {
                // Pending arc sub-states consume their keywords first.
                if pendingSecond != nil {
                    // A second point waits for its endpoint; any keyword
                    // abandons it and dispatches at top level.
                    pendingSecond = nil
                } else if case .word("CE") = keyword, let angle = pendingAngle {
                    let center = try takePoint(&operands, command: "PLINE", what: "a center point")
                    guard let last = vertices.last else {
                        throw LispError.hostError("command: PLINE needs a start point")
                    }
                    let r = hypot(last.position.x - center.x, last.position.y - center.y)
                    guard let sol = PolylineArcMath.centerSweepArc(
                        center: center, radius: r, start: last.position, sweep: angle) else {
                        throw LispError.hostError("command: PLINE invalid angle/center")
                    }
                    pendingAngle = nil
                    appendArc(sol)
                    if operands.isEmpty { break }
                    continue
                } else if case .word("R") = keyword, let angle = pendingAngle {
                    let radius = try takeNumberOrNumericString(&operands, command: "PLINE", what: "a radius")
                    guard radius > 0, let last = vertices.last else {
                        throw LispError.hostError("command: PLINE Radius needs a positive radius")
                    }
                    guard let t = tangentOverride ?? endTangent() else {
                        throw LispError.hostError("command: PLINE Radius needs a previous segment")
                    }
                    let side: Double = angle >= 0 ? 1.0 : -1.0
                    let nx = -sin(t), ny = cos(t)
                    let center = Vector3(
                        x: last.position.x + nx * radius * side,
                        y: last.position.y + ny * radius * side, z: last.position.z)
                    tangentOverride = nil
                    guard let sol = PolylineArcMath.centerSweepArc(
                        center: center, radius: radius, start: last.position, sweep: angle) else {
                        throw LispError.hostError("command: PLINE invalid angle/radius")
                    }
                    pendingAngle = nil
                    appendArc(sol)
                    if operands.isEmpty { break }
                    continue
                } else if case .word("A") = keyword, let radius = pendingRadius {
                    let degrees = try takeNumberOrNumericString(&operands, command: "PLINE", what: "an included angle")
                    guard degrees != 0, let last = vertices.last else {
                        throw LispError.hostError("command: PLINE Angle needs a nonzero angle")
                    }
                    guard let t = tangentOverride ?? endTangent() else {
                        throw LispError.hostError("command: PLINE Angle needs a previous segment")
                    }
                    let side: Double = degrees >= 0 ? 1.0 : -1.0
                    let nx = -sin(t), ny = cos(t)
                    let center = Vector3(
                        x: last.position.x + nx * radius * side,
                        y: last.position.y + ny * radius * side, z: last.position.z)
                    tangentOverride = nil
                    guard let sol = PolylineArcMath.centerSweepArc(
                        center: center, radius: radius, start: last.position,
                        sweep: degrees * Double.pi / 180.0) else {
                        throw LispError.hostError("command: PLINE invalid angle/radius")
                    }
                    pendingRadius = nil
                    appendArc(sol)
                    if operands.isEmpty { break }
                    continue
                } else if case .word("L") = keyword, let center = pendingCenter {
                    let chord = try takeNumberOrNumericString(&operands, command: "PLINE", what: "a chord length")
                    guard let last = vertices.last else {
                        throw LispError.hostError("command: PLINE needs a start point")
                    }
                    let r = hypot(last.position.x - center.x, last.position.y - center.y)
                    guard let sol = PolylineArcMath.centerChordArc(
                        center: center, radius: r, start: last.position, chordLength: chord) else {
                        throw LispError.hostError("command: PLINE chord must fit the circle")
                    }
                    pendingCenter = nil
                    appendArc(sol)
                    if operands.isEmpty { break }
                    continue
                } else if case .word("A") = keyword, pendingCenter != nil {
                    let degrees = try takeNumberOrNumericString(&operands, command: "PLINE", what: "an included angle")
                    guard degrees != 0, let last = vertices.last, let center = pendingCenter else {
                        throw LispError.hostError("command: PLINE Angle needs a nonzero angle")
                    }
                    let r = hypot(last.position.x - center.x, last.position.y - center.y)
                    guard let sol = PolylineArcMath.centerSweepArc(
                        center: center, radius: r, start: last.position,
                        sweep: degrees * Double.pi / 180.0) else {
                        throw LispError.hostError("command: PLINE invalid angle/center")
                    }
                    pendingCenter = nil
                    appendArc(sol)
                    if operands.isEmpty { break }
                    continue
                }
                switch keyword {
                case .enter: done = true
                case .word("C"), .word("CL"), .word("CLOSE"):
                    if isArcMode, vertices.count >= 2,
                       let first = vertices.first, let last = vertices.last,
                       let t = tangentOverride ?? endTangent(),
                       let sol = PolylineArcMath.tangentArc(
                        from: last.position, tangent: t, to: first.position) {
                        vertices[vertices.count - 1].bulge = sol.bulge
                        tangentOverride = nil
                    }
                    closed = true
                    done = true
                case .word("U"):
                    if !vertices.isEmpty {
                        vertices.removeLast()
                        while segTangents.count > max(0, vertices.count - 1) { segTangents.removeLast() }
                    }
                    clearPendings()
                    tangentOverride = nil
                case .word("W"):
                    // Command-local widths (the host never hops to the MainActor
                    // processor from evaluation); interactive PLINE syncs PLINEWID.
                    currentStartWidth = try takeNumberOrNumericString(&operands, command: "PLINE", what: "start width")
                    currentEndWidth = try takeNumberOrNumericString(&operands, command: "PLINE", what: "end width")
                case .word("H"):
                    currentStartWidth = (try takeNumberOrNumericString(&operands, command: "PLINE", what: "start half-width")) * 2
                    currentEndWidth = (try takeNumberOrNumericString(&operands, command: "PLINE", what: "end half-width")) * 2
                case .word("A"):
                    if let degrees = peekNumber(&operands) {
                        _ = try takeNumberOrNumericString(&operands, command: "PLINE", what: "an included angle")
                        guard degrees != 0 else {
                            throw LispError.hostError("command: PLINE included angle must not be zero")
                        }
                        isArcMode = true
                        pendingAngle = degrees * Double.pi / 180.0
                        clearPendings(exceptAngle: true)
                    } else {
                        isArcMode = true
                    }
                case .word("CE"):
                    isArcMode = true
                    pendingCenter = try takePoint(&operands, command: "PLINE", what: "a center point")
                    pendingAngle = nil
                    pendingRadius = nil
                    pendingSecond = nil
                case .word("D"):
                    isArcMode = true
                    let dirPt = try takePoint(&operands, command: "PLINE", what: "a direction point")
                    guard let last = vertices.last else {
                        throw LispError.hostError("command: PLINE Direction needs a start point")
                    }
                    tangentOverride = atan2(dirPt.y - last.position.y, dirPt.x - last.position.x)
                    pendingAngle = nil
                    pendingCenter = nil
                    pendingRadius = nil
                    pendingSecond = nil
                case .word("R"):
                    isArcMode = true
                    pendingRadius = try takeNumberOrNumericString(&operands, command: "PLINE", what: "a radius")
                    guard pendingRadius! > 0 else {
                        throw LispError.hostError("command: PLINE Radius must be positive")
                    }
                    pendingAngle = nil
                    pendingCenter = nil
                    pendingSecond = nil
                case .word("S"):
                    isArcMode = true
                    pendingSecond = try takePoint(&operands, command: "PLINE", what: "a second point")
                    pendingAngle = nil
                    pendingCenter = nil
                    pendingRadius = nil
                case .word("L"):
                    if isArcMode {
                        isArcMode = false
                        clearPendings()
                        tangentOverride = nil
                    } else {
                        let length = try takeNumberOrNumericString(&operands, command: "PLINE", what: "a length")
                        guard length > 0 else {
                            throw LispError.hostError("command: PLINE Length must be positive")
                        }
                        guard let dir = endTangent(), let last = vertices.last else {
                            throw LispError.hostError("command: PLINE Length needs a previous segment")
                        }
                        commitSegment(end: Vector3(
                            x: last.position.x + cos(dir) * length,
                            y: last.position.y + sin(dir) * length, z: last.position.z),
                            bulge: 0, tangent: dir)
                    }
                case .word(let word):
                    throw LispError.hostError(
                        "command: PLINE does not support keyword \"\(word)\"")
                }
                if operands.isEmpty { break }
                continue
            }
            let point = try takePoint(&operands, command: "PLINE", what: "a vertex")
            if let second = pendingSecond {
                guard let last = vertices.last else {
                    throw LispError.hostError("command: PLINE needs a start point")
                }
                guard let sol = PolylineArcMath.threePointArc(p0: last.position, p1: second, p2: point) else {
                    throw LispError.hostError("command: PLINE points are collinear")
                }
                pendingSecond = nil
                appendArc(sol)
                continue
            }
            if let center = pendingCenter {
                guard let last = vertices.last else {
                    throw LispError.hostError("command: PLINE needs a start point")
                }
                let r = hypot(last.position.x - center.x, last.position.y - center.y)
                guard let sol = PolylineArcMath.centerEndpointArc(
                    center: center, radius: r, start: last.position, toward: point,
                    counterclockwise: true) else {
                    throw LispError.hostError("command: PLINE invalid arc endpoint")
                }
                pendingCenter = nil
                appendArc(sol)
                continue
            }
            if let radius = pendingRadius {
                guard let last = vertices.last else {
                    throw LispError.hostError("command: PLINE needs a start point")
                }
                guard let t = tangentOverride ?? endTangent() else {
                    throw LispError.hostError("command: PLINE Radius needs a previous segment")
                }
                let nx = -sin(t), ny = cos(t)
                let side: Double = (nx * (point.x - last.position.x) + ny * (point.y - last.position.y)) >= 0 ? 1.0 : -1.0
                let center = Vector3(
                    x: last.position.x + nx * radius * side,
                    y: last.position.y + ny * radius * side, z: last.position.z)
                tangentOverride = nil
                guard let sol = PolylineArcMath.centerEndpointArc(
                    center: center, radius: radius, start: last.position, toward: point,
                    counterclockwise: side > 0) else {
                    throw LispError.hostError("command: PLINE invalid arc endpoint")
                }
                pendingRadius = nil
                appendArc(sol)
                continue
            }
            if let angle = pendingAngle {
                guard let last = vertices.last else {
                    throw LispError.hostError("command: PLINE needs a start point")
                }
                guard let t = tangentOverride ?? endTangent() else {
                    throw LispError.hostError("command: PLINE Angle needs a previous segment")
                }
                guard let circle = PolylineArcMath.tangentCircle(from: last.position, tangent: t, through: point) else {
                    throw LispError.hostError("command: PLINE endpoint must not lie on the tangent line")
                }
                let natural = PolylineArcMath.signedTurn(
                    from: t, to: atan2(point.y - last.position.y, point.x - last.position.x))
                let sweep = abs(angle) * (natural >= 0 ? 1.0 : -1.0)
                tangentOverride = nil
                guard let sol = PolylineArcMath.centerSweepArc(
                    center: circle.center, radius: circle.radius, start: last.position, sweep: sweep) else {
                    throw LispError.hostError("command: PLINE invalid angle for this endpoint")
                }
                pendingAngle = nil
                appendArc(sol)
                continue
            }
            if isArcMode, !vertices.isEmpty, let t = tangentOverride ?? endTangent() {
                guard let last = vertices.last else {
                    throw LispError.hostError("command: PLINE needs a start point")
                }
                if let sol = PolylineArcMath.tangentArc(from: last.position, tangent: t, to: point) {
                    appendArc(sol)
                    continue
                }
            }
            if vertices.isEmpty {
                if isArcMode { tangentOverride = nil }
                vertices.append(CADPolylineVertex(
                    position: point, bulge: 0, startWidth: currentStartWidth, endWidth: currentEndWidth))
            } else {
                let from = vertices[vertices.count - 1].position
                commitSegment(end: point, bulge: 0, tangent: atan2(point.y - from.y, point.x - from.x))
            }
        }
        guard vertices.count >= 2 else {
            throw LispError.hostError("command: PLINE needs at least two vertices")
        }
        try await addPrimitives(
            [.polyline(
                path: CADPolyline(vertices: vertices, isClosed: closed),
                color: await currentColor(host))],
            host: host)
    }

    /// Non-consuming numeric peek for scripted PLINE sub-options (Angle with
    /// a value, Length with a value). Nil for points, keywords, or missing.
    private static func peekNumber(_ operands: inout [LispValue]) -> Double? {
        guard let first = operands.first else { return nil }
        if case let .real(r) = first, r.isFinite { return r }
        if case let .int(i) = first { return Double(i) }
        if case let .string(s) = first, let v = Double(s.trimmingCharacters(in: .whitespaces)), v.isFinite {
            return v
        }
        return nil
    }

    private static func runArc(_ operands: inout [LispValue], host: LispCADHost) async throws {
        // Forms: 3-point (p1 p2 p3), C center start end, or start E end R radius.
        if let keyword = takeKeyword(&operands) {
            switch keyword {
            case .word("C"):
                let center = try takePoint(&operands, command: "ARC", what: "a center point")
                let start = try takePoint(&operands, command: "ARC", what: "a start point")
                let end = try takePoint(&operands, command: "ARC", what: "an end point")
                let radius = distance3(center, start)
                guard radius > 0 else {
                    throw LispError.hostError("command: ARC center and start coincide")
                }
                _ = takeKeyword(&operands)
                try await addPrimitives(
                    [.arc(
                        center: center, radius: radius,
                        startAngle: atan2(start.y - center.y, start.x - center.x),
                        endAngle: atan2(end.y - center.y, end.x - center.x),
                        color: await currentColor(host))],
                    host: host)
                return
            case .word(let word):
                throw LispError.hostError(
                    "command: ARC does not support keyword \"\(word)\"")
            case .enter:
                throw LispError.hostError("command: ARC needs points")
            }
        }
        let a = try takePoint(&operands, command: "ARC", what: "a start point")
        if let keyword = takeKeyword(&operands) {
            switch keyword {
            case .word("E"):
                let end = try takePoint(&operands, command: "ARC", what: "an end point")
                if let opt = takeKeyword(&operands), case .word("R") = opt {
                    let r = try takeNumberOrNumericString(&operands, command: "ARC", what: "a radius")
                    let d = distance3(a, end)
                    guard d > 1e-9 else {
                        throw LispError.hostError("command: ARC start and end points coincide")
                    }
                    let radius = max(abs(r), d / 2)
                    let mid = Vector3(x: (a.x + end.x) / 2, y: (a.y + end.y) / 2, z: (a.z + end.z) / 2)
                    let h = max(0, radius * radius - (d / 2) * (d / 2)).squareRoot()
                    let ux = (end.x - a.x) / d
                    let uy = (end.y - a.y) / d
                    let nx = -uy
                    let ny = ux
                    let center = Vector3(x: mid.x + h * nx, y: mid.y + h * ny, z: mid.z)
                    _ = takeKeyword(&operands)
                    try await addPrimitives(
                        [.arc(
                            center: center, radius: radius,
                            startAngle: atan2(a.y - center.y, a.x - center.x),
                            endAngle: atan2(end.y - center.y, end.x - center.x),
                            color: await currentColor(host))],
                        host: host)
                    return
                }
                throw LispError.hostError("command: ARC End requires Radius (_R)")
            default:
                break
            }
        }
        let b = try takePoint(&operands, command: "ARC", what: "a second point")
        let c = try takePoint(&operands, command: "ARC", what: "an end point")
        guard let solved = circumcenter(a, b, c) else {
            throw LispError.hostError("command: ARC points are collinear")
        }
        _ = takeKeyword(&operands)
        try await addPrimitives(
            [.arc(
                center: solved.center, radius: solved.radius,
                startAngle: atan2(a.y - solved.center.y, a.x - solved.center.x),
                endAngle: atan2(c.y - solved.center.y, c.x - solved.center.x),
                color: await currentColor(host))],
            host: host)
    }

    private static func runChprop(_ operands: inout [LispValue], host: LispCADHost) throws {
        let targets = try takeSelection(&operands, command: "CHPROP", host: host)
        guard !targets.isEmpty else { return }
        var done = false
        while !operands.isEmpty, !done {
            guard let kw = takeKeyword(&operands) else {
                operands.removeFirst()
                continue
            }
            switch kw {
            case .enter:
                done = true
            case .word("C"), .word("COLOR"):
                let color = try parseColorOperand(&operands)
                let isTC = color.map { !DXFColorTable.isACI($0) } ?? false
                for handle in targets {
                    if var entity = host.document.entity(for: handle) {
                        entity = LispEntityAdapter.withPrimitiveColor(entity, color)
                        if let color {
                            if isTC {
                                let rgb = (Int(color.r) << 16) | (Int(color.g) << 8) | Int(color.b)
                                entity.xdata["dxf.color24"] = .int(rgb)
                                entity.xdata["dxf.isTrueColor"] = .int(1)
                                entity.xdata.removeValue(forKey: "dxf.colorIndex")
                            } else {
                                entity.xdata["dxf.colorIndex"] = .int(Int(DXFColorTable.rgbaToACI(color)))
                                entity.xdata.removeValue(forKey: "dxf.color24")
                                entity.xdata.removeValue(forKey: "dxf.isTrueColor")
                            }
                        } else {
                            entity.xdata.removeValue(forKey: "dxf.color")
                            entity.xdata.removeValue(forKey: "dxf.color24")
                            entity.xdata.removeValue(forKey: "dxf.colorIndex")
                            entity.xdata.removeValue(forKey: "dxf.isTrueColor")
                        }
                        host.document.replaceEntity(entity)
                    }
                }
            case .word("LA"), .word("LAYER"):
                if let layerName = takeStringOperand(&operands),
                   let layer = host.document.findLayer(named: layerName) {
                    for handle in targets {
                        if var entity = host.document.entity(for: handle) {
                            entity.layerID = layer.handle
                            host.document.replaceEntity(entity)
                        }
                    }
                }
            case .word("LT"), .word("LTYPE"):
                if let ltName = takeStringOperand(&operands) {
                    let canonicalLT = canonicalName(ltName)
                    for handle in targets {
                        if var entity = host.document.entity(for: handle) {
                            if canonicalLT == "BYLAYER" || canonicalLT.isEmpty {
                                entity.xdata.removeValue(forKey: "dxf.lineType")
                            } else {
                                entity.xdata["dxf.lineType"] = .string(canonicalLT)
                            }
                            host.document.replaceEntity(entity)
                        }
                    }
                }
            case .word("S"), .word("LSCALE"), .word("LTSCALE"):
                if let scale = try? takeNumberOrNumericString(&operands, command: "CHPROP", what: "linetypescale") {
                    for handle in targets {
                        if var entity = host.document.entity(for: handle) {
                            entity.xdata["dxf.lineTypeScale"] = .double(scale)
                            host.document.replaceEntity(entity)
                        }
                    }
                }
            case .word("LW"), .word("LWEIGHT"):
                if let lw = try? takeNumberOrNumericString(&operands, command: "CHPROP", what: "lineweight") {
                    for handle in targets {
                        if var entity = host.document.entity(for: handle) {
                            if lw < 0 {
                                entity.xdata.removeValue(forKey: "dxf.lineWeight")
                            } else {
                                entity.xdata["dxf.lineWeight"] = .double(lw)
                            }
                            host.document.replaceEntity(entity)
                        }
                    }
                }
            default:
                break
            }
        }
    }

    /// Scripted `-LAYER` (command-line layer verbs). Each verb mutates
    /// exactly one layer through `LayerTransactionService` (single undo,
    /// same guards as the interactive `-LAYER`). Unknown verbs, unknown
    /// layers, and refused guards throw a clean error.
    private static func runDashLayer(_ operands: inout [LispValue], host: LispCADHost) throws {
        let service = LayerTransactionService()
        let doc = host.document
        func needLayer(_ verb: String) throws -> String {
            guard let name = takeStringOperand(&operands),
                  !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw LispError.hostError("command: -LAYER \(verb) needs a layer name")
            }
            return name
        }
        func apply(_ result: Result<LayerTransactionService.Outcome, LayerEditError>, _ verb: String) throws {
            if case .failure(let error) = result {
                throw LispError.hostError("command: -LAYER \(verb): \(error.description)")
            }
        }
        guard let kw = takeKeyword(&operands) else {
            throw LispError.hostError(
                "command: -LAYER needs an option (Make/Set/New/Rename/Delete/On/Off/Color/Freeze/Thaw/Lock/Unlock/Plot/NoPlot/Transparency/Description/Reconcile/State)")
        }
        switch kw {
        case .enter:
            return
        case .word("M"), .word("MAKE"):
            let name = try needLayer("Make")
            if case .failure(let error) = service.createLayer(in: doc, name: name) {
                throw LispError.hostError("command: -LAYER Make: \(error.description)")
            }
            if case .failure(let error) = service.setCurrentLayer(in: doc, named: name) {
                throw LispError.hostError("command: -LAYER Make: \(error.description)")
            }
        case .word("S"), .word("SET"):
            try apply(service.setCurrentLayer(in: doc, named: needLayer("Set")), "Set")
        case .word("N"), .word("NEW"):
            let name = try needLayer("New")
            if case .failure(let error) = service.createLayer(in: doc, name: name) {
                throw LispError.hostError("command: -LAYER New: \(error.description)")
            }
        case .word("R"), .word("RENAME"):
            let old = try needLayer("Rename")
            let new = try needLayer("Rename")
            try apply(service.renameLayer(in: doc, from: old, to: new), "Rename")
        case .word("DEL"), .word("DELETE"):
            let name = try needLayer("Delete")
            if case .failure(let error) = service.deleteLayer(in: doc, named: name) {
                throw LispError.hostError("command: -LAYER Delete: \(error.description)")
            }
        case .word("ON"):
            try apply(service.setVisible(in: doc, named: needLayer("On"), visible: true), "On")
        case .word("OFF"):
            try apply(service.setVisible(in: doc, named: needLayer("Off"), visible: false), "Off")
        case .word("C"), .word("COLOR"):
            skipSnaps(&operands)
            var aci: Int? = nil
            var rgb: ColorRGBA? = nil
            if case .int(let i) = operands.first {
                operands.removeFirst()
                aci = i
            } else if let text = takeStringOperand(&operands) {
                let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if cleaned.contains(",") {
                    guard let tc = parseTrueColor(cleaned) else {
                        throw LispError.hostError("command: -LAYER Color needs ACI 1-255 or R,G,B")
                    }
                    rgb = tc
                } else if let i = Int(cleaned) {
                    aci = i
                }
            }
            let name = try needLayer("Color")
            if let aci, (1...255).contains(aci) {
                try apply(service.setColor(
                    in: doc, named: name,
                    color: DXFColorTable.aciToRGBA(Int32(aci), color24: -1),
                    source: .aci(aci)), "Color")
            } else if let rgb {
                try apply(service.setColor(
                    in: doc, named: name, color: rgb, source: .trueColor), "Color")
            } else {
                throw LispError.hostError("command: -LAYER Color needs ACI 1-255 or R,G,B")
            }
        case .word("FRZ"), .word("FREEZE"):
            try apply(service.setFrozen(in: doc, named: needLayer("Freeze"), frozen: true), "Freeze")
        case .word("THW"), .word("THAW"):
            try apply(service.setFrozen(in: doc, named: needLayer("Thaw"), frozen: false), "Thaw")
        case .word("LCK"), .word("LOCK"):
            try apply(service.setLocked(in: doc, named: needLayer("Lock"), locked: true), "Lock")
        case .word("ULK"), .word("UNLOCK"):
            try apply(service.setLocked(in: doc, named: needLayer("Unlock"), locked: false), "Unlock")
        case .word("P"), .word("PLOT"):
            try apply(service.setPlottable(in: doc, named: needLayer("Plot"), plottable: true), "Plot")
        case .word("NP"), .word("NOPLOT"):
            try apply(service.setPlottable(in: doc, named: needLayer("NoPlot"), plottable: false), "NoPlot")
        case .word("T"), .word("TRANS"), .word("TRANSPARENCY"):
            let pct = Int(try takeNumberOrNumericString(&operands, command: "-LAYER", what: "transparency 0-90"))
            let name = try needLayer("Transparency")
            if case .failure(let error) = service.setTransparency(in: doc, named: name, transparency: pct) {
                throw LispError.hostError("command: -LAYER Transparency: \(error.description)")
            }
        case .word("DESCR"), .word("DESCRIPTION"):
            let name = try needLayer("Description")
            let text = takeStringOperand(&operands) ?? ""
            if case .failure(let error) = service.setDescription(in: doc, named: name, description: text) {
                throw LispError.hostError("command: -LAYER Description: \(error.description)")
            }
        case .word("REC"), .word("RECONCILE"):
            let name = try needLayer("Reconcile")
            if name == "*" {
                _ = service.reconcileAllLayers(in: doc)
            } else if case .failure(let error) = service.setReconciled(in: doc, named: name, reconciled: true) {
                throw LispError.hostError("command: -LAYER Reconcile: \(error.description)")
            }
        case .word("ST"), .word("STATE"):
            try runLayerStateScripted(&operands, host: host)
        default:
            throw LispError.hostError("command: -LAYER option is not supported from Lisp")
        }
    }

    /// Scripted `LAYERSTATE` (and `-LAYER State`): Save/Restore/Delete/
    /// Rename/List over document layer states, one undo per call.
    /// Export/Import need the file dialog and stay interactive-only.
    private static func runLayerStateScripted(_ operands: inout [LispValue], host: LispCADHost) throws {
        let service = LayerTransactionService()
        let doc = host.document
        guard let kw = takeKeyword(&operands) else {
            throw LispError.hostError("command: LAYERSTATE needs Save/Restore/Delete/Rename/List")
        }
        switch kw {
        case .enter:
            return
        case .word("SAVE"), .word("S"):
            guard let name = takeStringOperand(&operands), !name.isEmpty else {
                throw LispError.hostError("command: LAYERSTATE Save needs a name")
            }
            if case .failure(let error) = service.saveLayerState(in: doc, name: name) {
                throw LispError.hostError("command: LAYERSTATE Save: \(error.description)")
            }
        case .word("RESTORE"), .word("R"):
            guard let name = takeStringOperand(&operands), !name.isEmpty else {
                throw LispError.hostError("command: LAYERSTATE Restore needs a name")
            }
            if case .failure(let error) = service.restoreLayerState(in: doc, named: name) {
                throw LispError.hostError("command: LAYERSTATE Restore: \(error.description)")
            }
        case .word("DELETE"), .word("D"):
            guard let name = takeStringOperand(&operands), !name.isEmpty else {
                throw LispError.hostError("command: LAYERSTATE Delete needs a name")
            }
            if case .failure(let error) = service.deleteLayerState(in: doc, named: name) {
                throw LispError.hostError("command: LAYERSTATE Delete: \(error.description)")
            }
        case .word("RENAME"):
            guard let old = takeStringOperand(&operands), !old.isEmpty,
                  let new = takeStringOperand(&operands), !new.isEmpty else {
                throw LispError.hostError("command: LAYERSTATE Rename needs <old> <new>")
            }
            if case .failure(let error) = service.renameLayerState(in: doc, from: old, to: new) {
                throw LispError.hostError("command: LAYERSTATE Rename: \(error.description)")
            }
        case .word("LIST"), .word("LS"):
            return // Scripted calls return no text; states persist on the document.
        default:
            throw LispError.hostError("command: LAYERSTATE option is not supported from Lisp (no file import/export)")
        }
    }

    /// Scripted `LAYERP`: restore previous layer settings. Empty history
    /// is a silent no-op, matching ERASE-without-selection.
    private static func runLayerPreviousScripted(host: LispCADHost) {
        _ = LayerTransactionService().restoreLayerPrevious(in: host.document)
    }

    private static func runAutoContrast(_ operands: inout [LispValue], host: LispCADHost) {
        var enabled: Bool?
        if let kw = takeKeyword(&operands) {
            switch kw {
            case .word("ON"), .word("1"): enabled = true
            case .word("OFF"), .word("0"): enabled = false
            case .enter: enabled = !host.document.autoContrastTrueColor
            default: break
            }
        } else if let first = operands.first {
            operands.removeFirst()
            switch first {
            case .int(let i): enabled = (i != 0)
            case .string(let s), .symbol(let s):
                let upper = s.uppercased()
                if upper == "ON" || upper == "1" { enabled = true }
                else if upper == "OFF" || upper == "0" { enabled = false }
            default: break
            }
        } else {
            enabled = !host.document.autoContrastTrueColor
        }
        if let enabled {
            host.document.autoContrastTrueColor = enabled
            host.document.markNeedsRegeneration()
        }
    }

    private static let hatchOptionKeywords: Set<String> = [
        "P", "PATTERN", "G", "GRADIENT", "CO", "COLOR",
        "C2", "BG", "BACKGROUND", "A", "ANGLE", "S", "SCALE",
    ]

    private static func gradientStopsJSON(_ first: ColorRGBA, _ second: ColorRGBA) -> String {
        let rgb1 = (Int(first.r) << 16) | (Int(first.g) << 8) | Int(first.b)
        let rgb2 = (Int(second.r) << 16) | (Int(second.g) << 8) | Int(second.b)
        return "[{\"aci\":0,\"position\":0,\"rgb\":\(rgb1)},{\"aci\":0,\"position\":1,\"rgb\":\(rgb2)}]"
    }

    private static func runHatch(_ operands: inout [LispValue], host: LispCADHost) async throws {
        var pattern = "SOLID"
        var isGradient = false
        var color1: ColorRGBA?
        var color2: ColorRGBA?
        var angle = 0.0
        var scale = 1.0
        var doneOptions = false

        // Consult HP* / GF* system variables as initial defaults if configured via (setvar ...)
        if case let .string(hpName)? = await host.getSystemVar("HPNAME"), !hpName.isEmpty {
            if let grad = normalizedGradientName(hpName) {
                isGradient = true
                pattern = grad
            } else {
                pattern = canonicalName(hpName)
            }
        }
        if let hpScale = (await host.getSystemVar("HPSCALE"))?.asDouble, hpScale > 0 {
            scale = hpScale
        }
        if let hpAng = (await host.getSystemVar("HPANG"))?.asDouble, hpAng != 0 {
            angle = hpAng
        }
        if let gfVal = await host.getSystemVar("GFNAME") {
            switch gfVal {
            case .int(let idx) where idx > 0:
                if let grad = gradientIndexToName[idx] {
                    isGradient = true
                    pattern = grad
                }
            case .string(let s) where !s.isEmpty:
                if let grad = normalizedGradientName(s) {
                    isGradient = true
                    pattern = grad
                }
            default:
                break
            }
        }
        if case let .string(c1Str)? = await host.getSystemVar("GFCLR1"), !c1Str.isEmpty {
            color1 = parseTrueColor(c1Str) ?? Int(c1Str).flatMap {
                (1...255).contains($0) ? DXFColorTable.aciToRGBA(Int32($0), color24: -1) : nil
            }
        }
        if case let .string(c2Str)? = await host.getSystemVar("GFCLR2"), !c2Str.isEmpty {
            color2 = parseTrueColor(c2Str) ?? Int(c2Str).flatMap {
                (1...255).contains($0) ? DXFColorTable.aciToRGBA(Int32($0), color24: -1) : nil
            }
        }
        if let gfAng = (await host.getSystemVar("GFANG"))?.asDouble, gfAng != 0 {
            angle = gfAng
        }

        while !operands.isEmpty, !doneOptions {
            guard let kw = takeKeyword(&operands) else { break }
            switch kw {
            case .enter:
                if let next = operands.first,
                   case let .string(nextRaw) = next,
                   hatchOptionKeywords.contains(canonicalName(nextRaw))
                {
                    // "" closed a sub-prompt (e.g. _CO); continue reading -HATCH options.
                    continue
                }
                doneOptions = true
            case .word("P"), .word("PATTERN"):
                if let name = takeStringOperand(&operands) {
                    if let grad = normalizedGradientName(name) {
                        isGradient = true
                        pattern = grad
                    } else {
                        isGradient = false
                        pattern = canonicalName(name)
                    }
                }
            case .word("G"), .word("GRADIENT"):
                isGradient = true
                if pattern == "SOLID" { pattern = "LINEAR" }
                if let first = operands.first {
                    switch first {
                    case .string(let s), .symbol(let s):
                        let word = canonicalName(s)
                        if !word.isEmpty, !hatchOptionKeywords.contains(word),
                           let grad = normalizedGradientName(s)
                        {
                            operands.removeFirst()
                            pattern = grad
                        }
                    case .int(let i):
                        if let grad = gradientIndexToName[i] {
                            operands.removeFirst()
                            pattern = grad
                        }
                    default:
                        break
                    }
                }
                if let c = parseOptionalColorOperand(&operands) {
                    if color1 == nil {
                        color1 = c
                        if let c2 = parseOptionalColorOperand(&operands) { color2 = c2 }
                    } else if color2 == nil {
                        color2 = c
                    }
                }
            case .word("CO"), .word("COLOR"):
                color1 = try parseColorOperand(&operands)
                if let c2 = parseOptionalColorOperand(&operands) {
                    color2 = c2
                }
            case .word("C2"), .word("BG"), .word("BACKGROUND"):
                color2 = try parseColorOperand(&operands)
            case .word("A"), .word("ANGLE"):
                angle = (try? takeNumberOrNumericString(&operands, command: "-HATCH", what: "angle")) ?? 0.0
            case .word("S"), .word("SCALE"):
                scale = (try? takeNumberOrNumericString(&operands, command: "-HATCH", what: "scale")) ?? 1.0
            default:
                break
            }
        }

        let targets = try takeSelection(&operands, command: "-HATCH", host: host)
        guard !targets.isEmpty else {
            throw LispError.hostError("command: -HATCH requires a boundary object")
        }
        _ = takeKeyword(&operands)

        let layerID = try activeLayerID(host)
        var entities: [CADEntity] = []
        let defaultHatchColor = await currentColor(host)
        let useGradient = isGradient || normalizedGradientName(pattern) != nil
        let gradName = normalizedGradientName(pattern) ?? "LINEAR"
        let angleRad = angle * Double.pi / 180

        for handle in targets.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard let entity = host.document.entity(for: handle) else { continue }
            let boundary = extractBoundaryVertices(entity: entity)
            guard boundary.count >= 3 else { continue }
            let hatchColor = color1 ?? defaultHatchColor
            if useGradient {
                let c1 = color1 ?? ColorRGBA.white
                let c2 = color2 ?? ColorRGBA.black
                let prim = CADPrimitive.gradient(
                    outer: boundary, holes: [], gradientName: gradName,
                    angle: angleRad, color1: c1, color2: c2)
                var newEntity = CADEntity(layerID: layerID, localGeometry: [prim])
                newEntity.xdata["dxf.hatchIsGradient"] = .bool(true)
                newEntity.xdata["dxf.hatchGradientName"] = .string(gradName)
                newEntity.xdata["dxf.hatchGradientAngle"] = .double(angleRad)
                newEntity.xdata["dxf.hatchGradientSingleColor"] = .bool(false)
                newEntity.xdata["dxf.hatchGradientTint"] = .double(0.0)
                newEntity.xdata["dxf.hatchGradientStops"] = .string(gradientStopsJSON(c1, c2))
                entities.append(newEntity)
            } else if pattern == "SOLID" {
                let prim = CADPrimitive.fillPolygon(points: boundary, color: hatchColor)
                entities.append(CADEntity(layerID: layerID, localGeometry: [prim]))
            } else {
                let prim = CADPrimitive.hatch(
                    boundary: boundary, pattern: pattern, scale: scale,
                    angle: angleRad, color: hatchColor)
                entities.append(CADEntity(layerID: layerID, localGeometry: [prim]))
            }
        }
        guard !entities.isEmpty else { return }
        host.document.addEntities(entities)
        host.lastCreated = entities.last?.handle
    }

    private static func runText(_ operands: inout [LispValue], host: LispCADHost) async throws {
        var alignH = 0
        var alignV = 0
        if let keyword = takeKeyword(&operands) {
            switch keyword {
            case .word("J"):
                if let jOpt = takeKeyword(&operands), case .word(let jCode) = jOpt {
                    switch jCode {
                    case "L", "LEFT": alignH = 0; alignV = 0
                    case "C", "CENTER": alignH = 1; alignV = 0
                    case "R", "RIGHT": alignH = 2; alignV = 0
                    case "M", "MIDDLE": alignH = 1; alignV = 2
                    case "TL": alignH = 0; alignV = 1
                    case "TC": alignH = 1; alignV = 1
                    case "TR": alignH = 2; alignV = 1
                    case "ML": alignH = 0; alignV = 2
                    case "MC": alignH = 1; alignV = 2
                    case "MR": alignH = 2; alignV = 2
                    case "BL": alignH = 0; alignV = 0
                    case "BC": alignH = 1; alignV = 0
                    case "BR": alignH = 2; alignV = 0
                    default: break
                    }
                }
            default:
                break
            }
        }
        let pos = try takePoint(&operands, command: "TEXT", what: "an insertion point")
        let height = try takeNumberOrNumericString(&operands, command: "TEXT", what: "height")
        let rotation = try takeNumberOrNumericString(&operands, command: "TEXT", what: "rotation angle")
        let textVal: String
        if let first = operands.first {
            operands.removeFirst()
            switch first {
            case .string(let s): textVal = s
            case .int(let i): textVal = "\(i)"
            case .real(let r): textVal = "\(r)"
            default: textVal = "\(first.prin1String)"
            }
        } else {
            textVal = ""
        }
        _ = takeKeyword(&operands)
        let layerID = try activeLayerID(host)
        let styleVal = await host.getSystemVar("TEXTSTYLE")
        let style: String
        if case let .string(s)? = styleVal { style = s } else { style = "Standard" }
        let entity = CADEntity(
            layerID: layerID,
            localGeometry: [
                .text(
                    position: pos,
                    text: textVal,
                    height: height,
                    rotation: rotation * Double.pi / 180,
                    style: style,
                    alignH: alignH,
                    alignV: alignV,
                    mtextWidth: nil,
                    color: await currentColor(host))
            ])
        host.document.addEntities([entity])
        host.lastCreated = entity.handle
    }

    // MARK: - Modify commands (single-mutator rule: one call, one undo entry)

    /// `(command "INSERT" name-or-path point [xscale [yscale [rotation]]])`
    /// — classic file-insert semantics: a name that resolves to an
    /// existing .dxf/.dwg file imports it as a new block definition.
    /// Scales/rotation accept numbers or numeric strings ("1"), "" or a
    /// missing operand takes the default (unit scale / X / 0 degrees).
    private static func runInsert(_ operands: inout [LispValue], host: LispCADHost) async throws {
        guard let first = operands.first, case let .string(rawName) = first, !rawName.isEmpty else {
            throw LispError.hostError("command: INSERT needs a block name or drawing file path")
        }
        operands.removeFirst()
        let document = host.document
        let blockID: UUID
        var defaultScale = 1.0
        if let existing = document.allBlocks.first(where: {
            $0.name.caseInsensitiveCompare(rawName) == .orderedSame
                && BlockLibraryPolicy.isUserInsertable($0)
        }) {
            blockID = existing.handle
        } else {
            // Drawing-file insert: try the name as a path, then with
            // drawing extensions appended (AutoCAD's library lookup).
            let candidates = [rawName, rawName + ".dwg", rawName + ".dxf"]
            guard let path = candidates.first(where: {
                FileManager.default.fileExists(atPath: $0)
            }) else {
                throw LispError.hostError(
                    "command: INSERT block \"\(rawName)\" not found (and no such drawing file)")
            }
            do {
                let (block, scale) = try DrawingFileInsert.insertFile(at: path, into: document)
                blockID = block.handle
                defaultScale = scale
            } catch let error as DrawingFileInsert.InsertError {
                throw LispError.hostError("command: INSERT \(error)")
            }
        }
        let point = try takePoint(&operands, command: "INSERT", what: "insertion point")
        func takeScale(_ fallback: Double) -> Double {
            skipSnaps(&operands)
            guard let next = operands.first else { return fallback }
            if let value = next.asDouble { operands.removeFirst(); return value }
            if case let .string(raw) = next {
                operands.removeFirst()
                return Double(raw) ?? fallback
            }
            return fallback
        }
        let scaleX = takeScale(defaultScale)
        let scaleY = takeScale(scaleX)
        let rotation = takeScale(0)
        let entity = CADEntity(
            layerID: try activeLayerID(host),
            blockID: blockID,
            transform: DrawingFileInsert.insertionTransform(
                point: point, scaleX: scaleX, scaleY: scaleY,
                rotationDegrees: rotation))
        document.addEntities([entity])
        host.lastCreated = entity.handle
    }


    /// `(command "-ATTACH" path [page] point [scale [rotation]])`
    /// for images and PDFs: creates (or reuses) a referenced-media
    /// definition, loads it synchronously, and places one instance.
    /// Drawings reject here — use INSERT (embed) or interactive XATTACH.
    private static func runAttach(_ operands: inout [LispValue], host: LispCADHost) throws {
        guard let first = operands.first, case let .string(rawPath) = first, !rawPath.isEmpty else {
            throw LispError.hostError("command: -ATTACH needs a file path")
        }
        operands.removeFirst()
        let document = host.document
        guard FileManager.default.fileExists(atPath: rawPath) else {
            throw LispError.hostError("command: -ATTACH file \"\(rawPath)\" not found")
        }
        let ext = (rawPath as NSString).pathExtension.lowercased()
        if ext == "dwg" || ext == "dxf" {
            throw LispError.hostError(
                "command: -ATTACH of drawings is interactive-only (XATTACH); use INSERT to embed")
        }
        let store: MediaReferenceStore
        if let existing = document.mediaRuntimeStore {
            store = existing
        } else {
            store = MediaReferenceStore()
            document.mediaRuntimeStore = store
        }
        let pathType = XrefSysvars.refPathType
        let saved = XrefManager.savedPath(
            forFileAt: rawPath, pathType: pathType, hostFolder: nil)

        let name: String
        let kind: MediaReferenceKind
        var pageNumber = 1
        var naturalWidth: Double
        var naturalHeight: Double
        if ext == "pdf" {
            kind = .pdf
            if let next = operands.first, let page = next.asDouble {
                operands.removeFirst()
                pageNumber = max(1, Int(page))
            }
            if let existing = document.pdfDefinitions.values.first(where: {
                $0.savedPath == saved && $0.pageNumber == pageNumber
            }) {
                name = existing.name
            } else {
                name = MediaManager.definitionName(forFileAt: rawPath, in: document)
                document.pdfDefinitions[name] = CADPdfDefinition(
                    name: name, savedPath: saved, pageNumber: pageNumber)
            }
            naturalWidth = CADPdfUnderlayParams.placeholderPageWidth
            naturalHeight = CADPdfUnderlayParams.placeholderPageHeight
        } else if CADImageAsset.supportedExtensions.contains(ext) {
            kind = .image
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: rawPath)),
                  let dims = MediaLoader.imageDimensions(of: data) else {
                throw LispError.hostError("command: -ATTACH could not decode image \"\(rawPath)\"")
            }
            if let existing = document.imageDefinitions.values.first(where: { $0.savedPath == saved }) {
                name = existing.name
            } else {
                name = MediaManager.definitionName(forFileAt: rawPath, in: document)
                document.imageDefinitions[name] = CADImageDefinition(
                    name: name, savedPath: saved,
                    pixelWidth: dims.width, pixelHeight: dims.height)
            }
            naturalWidth = Double(dims.width)
            naturalHeight = Double(dims.height)
        } else {
            throw LispError.hostError(
                "command: -ATTACH unsupported file type .\(ext) (images and PDFs only)")
        }
        store.ensureEntry(kind: kind, name: name, savedPath: saved, pageNumber: pageNumber)
        let outcome = MediaLoader.performLoad(
            kind: kind, name: name, savedPath: saved, pageNumber: pageNumber,
            hostFolder: nil, fallbackFolder: nil, searchPaths: store.searchPaths)
        MediaLoader.apply(outcome, name: name, store: store, documents: [document])
        if kind == .pdf, let w = outcome.pageWidthPoints, let h = outcome.pageHeightPoints {
            naturalWidth = w
            naturalHeight = h
        }

        let point = try takePoint(&operands, command: "-ATTACH", what: "insertion point")
        func takeScale(_ fallback: Double) -> Double {
            skipSnaps(&operands)
            guard let next = operands.first else { return fallback }
            if let value = next.asDouble { operands.removeFirst(); return value }
            if case let .string(raw) = next {
                operands.removeFirst()
                return Double(raw) ?? fallback
            }
            return fallback
        }
        let scale = takeScale(1)
        let rotation = takeScale(0)
        let entity = MediaManager.makeInstance(
            name: name, kind: kind,
            naturalWidth: naturalWidth, naturalHeight: naturalHeight,
            center: point, scale: scale <= 0 ? 1 : scale,
            rotationDegrees: rotation,
            layerID: try activeLayerID(host))
        document.addEntities([entity])
        host.lastCreated = entity.handle
    }

    private static func runCopy(_ operands: inout [LispValue], host: LispCADHost) async throws {
        let targets = try takeSelection(&operands, command: "COPY", host: host)
        guard !targets.isEmpty else {
            throw LispError.hostError("command: COPY requires a selection")
        }
        var multiple = false
        if let keyword = takeKeyword(&operands) {
            switch keyword {
            case .word("M"): multiple = true
            case .word(let word):
                throw LispError.hostError(
                    "command: COPY does not support keyword \"\(word)\"")
            case .enter:
                throw LispError.hostError("command: COPY needs a base point")
            }
        }
        let base = try takePoint(&operands, command: "COPY", what: "a base point")
        var displacements: [Vector3] = []
        while !operands.isEmpty {
            if let keyword = takeKeyword(&operands) {
                if case .word(let word) = keyword {
                    throw LispError.hostError(
                        "command: COPY does not support keyword \"\(word)\"")
                }
                break // Enter ends the displacement list.
            }
            let second = try takePoint(&operands, command: "COPY", what: "a displacement")
            displacements.append(Vector3(
                x: second.x - base.x, y: second.y - base.y, z: second.z - base.z))
            if !multiple { break }
        }
        guard !displacements.isEmpty else {
            throw LispError.hostError("command: COPY needs a displacement")
        }
        var copies: [CADEntity] = []
        for handle in targets.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard let entity = host.document.entity(for: handle) else { continue }
            for displacement in displacements {
                var transform = entity.transform
                transform.position = Vector3(
                    x: transform.position.x + displacement.x,
                    y: transform.position.y + displacement.y,
                    z: transform.position.z + displacement.z)
                copies.append(CADEntity(
                    layerID: entity.layerID,
                    blockID: entity.blockID,
                    localGeometry: entity.localGeometry,
                    dimensionMetadata: entity.dimensionMetadata,
                    leaderData: entity.leaderData,
                    arrayData: entity.arrayData,
                    transform: transform,
                    xdata: entity.xdata))
            }
        }
        host.document.addEntities(copies)
        host.lastCreated = copies.last?.handle
    }

    private static func runRotate(_ operands: inout [LispValue], host: LispCADHost) throws {
        let targets = try takeSelection(&operands, command: "ROTATE", host: host)
        guard !targets.isEmpty else {
            throw LispError.hostError("command: ROTATE requires a selection")
        }
        if let keyword = takeKeyword(&operands), case .word(let word) = keyword {
            throw LispError.hostError(
                "command: ROTATE does not support keyword \"\(word)\" (reference angles are interactive-only)")
        }
        let base = try takePoint(&operands, command: "ROTATE", what: "a base point")
        let degrees = try takeNumber(&operands, command: "ROTATE", what: "a rotation angle in degrees")
        host.document.rotateEntities(
            handles: targets, around: base,
            angleDeltaRadians: degrees * Double.pi / 180)
    }

    private static func runMove(_ operands: inout [LispValue], host: LispCADHost) throws {
        let targets = try takeSelection(&operands, command: "MOVE", host: host)
        guard !targets.isEmpty else {
            throw LispError.hostError("command: MOVE requires a selection")
        }
        let base = try takePoint(&operands, command: "MOVE", what: "a base point")
        let second = try takePoint(&operands, command: "MOVE", what: "a displacement")
        host.document.moveEntities(
            handles: targets,
            by: Vector3(
                x: second.x - base.x, y: second.y - base.y, z: second.z - base.z))
    }

    private static func runErase(_ operands: inout [LispValue], host: LispCADHost) throws {
        let targets = try takeSelection(&operands, command: "ERASE", host: host)
        guard !targets.isEmpty else { return } // ERASE of nothing: silent no-op.
        host.document.removeEntities(handles: targets)
    }

    /// `(command "MIRROR" ss "" p1 p2 erase?)` — mirror a selection across
    /// the line p1 → p2. `ss` is any selection sequence (entity names,
    /// selection sets, `_L`, `_P`, `ALL`, `W`/`C` windows, terminated by
    /// `""`/Enter); `erase?` is `"_Y"`/`"Y"`/`"YES"` (erase sources),
    /// `"N"`/`"NO"`/`"_N"` or bare `""` (Enter, default No). One undo entry
    /// either way. Fails closed on coincident mirror points, unknown
    /// keywords, or trailing operands. `MIRRTEXT` is read live (0 keeps
    /// text/attributes readable, nonzero mirrors them truly).
    private static func runMirror(_ operands: inout [LispValue], host: LispCADHost) async throws {
        let targets = try takeSelection(&operands, command: "MIRROR", host: host)
        guard !targets.isEmpty else {
            throw LispError.hostError("command: MIRROR requires a selection")
        }
        let p1 = try takePoint(&operands, command: "MIRROR", what: "a first mirror point")
        let p2 = try takePoint(&operands, command: "MIRROR", what: "a second mirror point")
        guard let mirror = CADGeometryMath.mirrorTransform(p1: p1, p2: p2) else {
            throw LispError.hostError("command: MIRROR mirror points are coincident")
        }
        let eraseSource: Bool
        guard let keyword = takeKeyword(&operands) else {
            throw LispError.hostError("command: MIRROR needs Yes/No (erase source objects)")
        }
        switch keyword {
        case .word("Y"), .word("YES"):
            eraseSource = true
        case .word("N"), .word("NO"), .enter:
            eraseSource = false
        case .word(let word):
            throw LispError.hostError(
                "command: MIRROR does not support keyword \"\(word)\"")
        }
        if let extra = takeKeyword(&operands, skippingSnaps: false) {
            switch extra {
            case .enter:
                break
            case .word(let word):
                throw LispError.hostError(
                    "command: MIRROR got unexpected trailing keyword \"\(word)\"")
            }
        }
        if !operands.isEmpty {
            throw LispError.hostError("command: MIRROR got unexpected trailing input")
        }
        var mirrText = 0
        if let value = await host.getSystemVar("MIRRTEXT"), case .int(let raw) = value {
            mirrText = raw == 0 ? 0 : 1
        }
        let outcome = host.document.mirrorEntities(
            handles: targets, mirror: mirror,
            eraseSource: eraseSource, mirrText: mirrText)
        if !outcome.newHandles.isEmpty {
            host.lastCreated = outcome.newHandles.sorted(by: { $0.uuidString < $1.uuidString }).last
        }
    }

    /// `(command "STRETCH" "_C" p1 p2 "" base second)` — stretch the
    /// crossing window p1 → p2 by `second - base`. The `_CP` form takes a
    /// crossing polygon: `(command "STRETCH" "_CP" pt ... "" base second)`.
    /// A `"_D"`/`"D"` keyword after the selection Enter takes the
    /// displacement branch: `(command "STRETCH" "_C" p1 p2 "" "_D" disp)`
    /// (the point's coordinates ARE the displacement). A bare `""` where
    /// the second point goes uses the base point itself as the displacement.
    /// One undo entry when anything moves; zero displacement is a silent
    /// no-op. Fails closed when the selection is not a named crossing
    /// region (`_C`/`_CP`), on missing Enter terminators, unknown keywords,
    /// or trailing operands.
    private static func runStretch(_ operands: inout [LispValue], host: LispCADHost) throws {
        guard let first = operands.first, case let .string(rawRegion) = first else {
            throw LispError.hostError(
                "command: STRETCH requires a crossing window (_C) or crossing polygon (_CP) selection")
        }
        let regionWord = canonicalName(rawRegion)
        guard regionWord == "C" || regionWord == "CP" else {
            throw LispError.hostError(
                "command: STRETCH requires a crossing window (_C) or crossing polygon (_CP) selection, got \"\(rawRegion)\"")
        }
        operands.removeFirst()

        var targets = Set<UUID>()
        var regions: [StretchRegion] = []
        switch regionWord {
        case "C":
            let corner1 = try takePoint(&operands, command: "STRETCH", what: "a first crossing corner")
            let corner2 = try takePoint(&operands, command: "STRETCH", what: "an opposite crossing corner")
            guard let terminator = takeKeyword(&operands), case .enter = terminator else {
                throw LispError.hostError("command: STRETCH needs Enter after the crossing window")
            }
            regions.append(.rect(
                min: Vector3(x: min(corner1.x, corner2.x), y: min(corner1.y, corner2.y), z: 0),
                max: Vector3(x: max(corner1.x, corner2.x), y: max(corner1.y, corner2.y), z: 0)))
            targets = host.handlesInRect(
                corner1, corner2, style: .crossing)

        case "CP":
            var vertices: [Vector3] = []
            while let next = operands.first, let coords = next.asPoint, coords.count >= 2 {
                operands.removeFirst()
                vertices.append(Vector3(
                    x: coords[0], y: coords[1],
                    z: coords.count > 2 ? coords[2] : 0))
            }
            guard vertices.count >= 3 else {
                throw LispError.hostError("command: STRETCH crossing polygon needs at least 3 points")
            }
            guard let terminator = takeKeyword(&operands), case .enter = terminator else {
                throw LispError.hostError("command: STRETCH needs Enter after the crossing polygon")
            }
            regions.append(.polygon(vertices))
            targets = CADLassoSelect.handlesInPolygon(
                worldPoints: vertices, document: host.document, style: .crossing)

        default:
            throw LispError.hostError(
                "command: STRETCH requires a crossing window (_C) or crossing polygon (_CP) selection")
        }

        let delta: Vector3
        if let next = operands.first, case let .string(raw) = next,
           ["D", "DISPLACEMENT"].contains(canonicalName(raw)) {
            operands.removeFirst()
            delta = try takePoint(&operands, command: "STRETCH", what: "a displacement")
        } else {
            let base = try takePoint(&operands, command: "STRETCH", what: "a base point")
            if let next = operands.first, case .string("") = next {
                operands.removeFirst()
                delta = base
            } else {
                let second = try takePoint(&operands, command: "STRETCH", what: "a second point")
                delta = Vector3(
                    x: second.x - base.x, y: second.y - base.y, z: second.z - base.z)
            }
        }
        if let extra = takeKeyword(&operands, skippingSnaps: false) {
            switch extra {
            case .enter:
                break
            case .word(let word):
                throw LispError.hostError(
                    "command: STRETCH got unexpected trailing keyword \"\(word)\"")
            }
        }
        if !operands.isEmpty {
            throw LispError.hostError("command: STRETCH got unexpected trailing input")
        }
        guard delta.magnitude > 1e-9 else { return } // Zero displacement: no undo.
        if !targets.isEmpty { host.previousSelection = targets }
        _ = host.document.stretchEntities(
            handles: targets, regions: regions, moveWhole: [], by: delta)
        StretchSettings.lastDisplacement = delta
    }

    /// `(command "BREAK" ent p)` — break `ent` at `p` with no gap (the
    /// single point acts as both first and second point). Two points give
    /// the span: `(command "BREAK" ent p1 p2)`. The explicit first-point
    /// form is `(command "BREAK" ent "_F" p1 p2)`. The point-pick form
    /// `(command "BREAK" p1 p2)` selects the object under `p1` (Fonts
    /// door-routine idiom: `(command "BREAK" X5 X6)`). An entsel-style
    /// `(ename pickpoint)` pair may stand in for `ent`, supplying the
    /// pick (first) point. One undo entry when anything breaks; rejected
    /// kinds throw, locked/projected/degenerate targets are silent
    /// no-ops (MIRROR/STRETCH precedent).
    private static func runBreak(_ operands: inout [LispValue], host: LispCADHost) throws {
        skipSnaps(&operands)
        if let coords = operands.first?.asPoint, coords.count >= 2 {
            operands.removeFirst()
            let p1 = Vector3(
                x: coords[0], y: coords[1],
                z: coords.count > 2 ? coords[2] : 0)
            let p2 = try takePoint(&operands, command: "BREAK", what: "a second break point")
            try consumeOptionalEnter(&operands, command: "BREAK")
            guard let handle = pickBreakTarget(host: host, at: p1) else {
                throw LispError.hostError(
                    "command: BREAK found no object near the first point")
            }
            try applyBreak(
                handle: handle, first: p1, second: p2,
                host: host, command: "BREAK")
            return
        }
        let target = try takeBreakTarget(&operands, command: "BREAK", host: host)
        skipSnaps(&operands)
        let first: Vector3
        let second: Vector3
        if let next = operands.first, case let .string(raw) = next,
           ["F", "FIRST"].contains(canonicalName(raw)) {
            operands.removeFirst()
            first = try takePoint(&operands, command: "BREAK", what: "a first break point")
            second = try takePoint(&operands, command: "BREAK", what: "a second break point")
        } else if let coords = operands.first?.asPoint, coords.count >= 2 {
            operands.removeFirst()
            let pointA = Vector3(
                x: coords[0], y: coords[1],
                z: coords.count > 2 ? coords[2] : 0)
            if let nextCoords = operands.first?.asPoint,
               nextCoords.count >= 2 {
                operands.removeFirst()
                first = pointA
                second = Vector3(
                    x: nextCoords[0], y: nextCoords[1],
                    z: nextCoords.count > 2 ? nextCoords[2] : 0)
            } else {
                // Single point after the entity: no-gap split at that point.
                first = target.pick ?? pointA
                second = pointA
            }
        } else {
            throw LispError.hostError(
                "command: BREAK needs a second break point (or \"_F\" first second)")
        }
        try consumeOptionalEnter(&operands, command: "BREAK")
        try applyBreak(
            handle: target.handle, first: first, second: second,
            host: host, command: "BREAK")
    }

    /// `(command "BREAKATPOINT" ent p)` — split `ent` at `p` with no gap.
    /// One undo entry when anything breaks; otherwise the BREAK rules
    /// above (reject throws, locked/projected/degenerate silent no-op).
    private static func runBreakAtPoint(_ operands: inout [LispValue], host: LispCADHost) throws {
        skipSnaps(&operands)
        let target = try takeBreakTarget(&operands, command: "BREAKATPOINT", host: host)
        let point = try takePoint(&operands, command: "BREAKATPOINT", what: "a break point")
        try consumeOptionalEnter(&operands, command: "BREAKATPOINT")
        try applyBreak(
            handle: target.handle, first: point, second: point,
            host: host, command: "BREAKATPOINT")
    }

    /// One BREAK/BREAKATPOINT target: an entity name, an entsel-style
    /// `(ename pickpoint)` pair (the pick doubles as the first point for
    /// BREAK), `_L` (last created), `_P` (previous selection, single), or
    /// a one-handle selection set. Anything else fails closed: BREAK
    /// operates on exactly one object.
    private struct BreakTarget {
        var handle: UUID
        var pick: Vector3?
    }

    private static func takeBreakTarget(
        _ operands: inout [LispValue], command: String, host: LispCADHost
    ) throws -> BreakTarget {
        skipSnaps(&operands)
        guard let first = operands.first else {
            throw LispError.hostError("command: \(command) requires a single object")
        }
        if let items = first.properList, items.count == 2,
           case let .entityName(handleString) = items[0],
           let coords = items[1].asPoint, coords.count >= 2,
           let uuid = UUID(uuidString: handleString),
           host.document.entity(for: uuid) != nil {
            operands.removeFirst()
            return BreakTarget(
                handle: uuid,
                pick: Vector3(
                    x: coords[0], y: coords[1],
                    z: coords.count > 2 ? coords[2] : 0))
        }
        if case let .entityName(handleString) = first {
            operands.removeFirst()
            guard let uuid = UUID(uuidString: handleString),
                  host.document.entity(for: uuid) != nil else {
                throw LispError.hostError(
                    "command: \(command) selection no longer exists")
            }
            return BreakTarget(handle: uuid, pick: nil)
        }
        if case let .selectionSet(id) = first {
            operands.removeFirst()
            let handles = host.selectionHandles(id: id)
            guard handles.count == 1, let handle = handles.first else {
                throw LispError.hostError(
                    "command: \(command) requires a single object")
            }
            return BreakTarget(handle: handle, pick: nil)
        }
        if case let .string(raw) = first {
            let word = canonicalName(raw)
            if word == "L" || word == "LAST" {
                operands.removeFirst()
                if let last = host.lastCreated
                    ?? host.document.allEntities.last?.handle {
                    return BreakTarget(handle: last, pick: nil)
                }
                throw LispError.hostError(
                    "command: \(command) requires a single object (nothing drawn yet)")
            }
            if word == "P" || word == "PREVIOUS" {
                operands.removeFirst()
                guard host.previousSelection.count == 1,
                      let handle = host.previousSelection.first else {
                    throw LispError.hostError(
                        "command: \(command) requires a single object")
                }
                return BreakTarget(handle: handle, pick: nil)
            }
            throw LispError.hostError(
                "command: \(command) requires a single object (got keyword \"\(raw)\")")
        }
        throw LispError.typeMismatch(
            name: "command",
            expected: "\(command) single object (entity, _L, _P, or Enter)",
            got: first)
    }

    /// `(command "PEDIT" ent option ...)` — scripted polyline editing, one
    /// undo entry per call. Entity forms: ename, `(ename pick)`, a
    /// single-object selection set, `LAST`. A line/arc target converts
    /// in-line, but only when PEDITACCEPT is nonzero. Options:
    /// `C` close, `O` open, `R` reverse, `F` fit, `S` spline (SPLINETYPE
    /// degree: 5 = quadratic, else cubic), `D` decurve, `W width` global
    /// width, `T w0 w1` taper, `LT [ON|OFF]` linetype generation (bare
    /// `LT` toggles), `J ent...` join (terminated by `""` or end of input).
    /// Edit vertex and Multiple are interactive-only and reject. Locked
    /// layers are silent no-ops (BREAK convention); wrong kinds, bad
    /// widths, and Join chains that miss the target throw.
    private static func runPedit(
        _ operands: inout [LispValue], host: LispCADHost
    ) async throws {
        skipSnaps(&operands)
        let target = try takeBreakTarget(&operands, command: "PEDIT", host: host)
        guard let keyword = takeKeyword(&operands) else {
            throw LispError.hostError(
                "command: PEDIT needs an option (Close/Open/Join/Width/Fit/Spline/Decurve/Ltype/Reverse/Taper)")
        }
        let option: String
        switch keyword {
        case .word(let raw): option = canonicalName(raw)
        case .enter:
            throw LispError.hostError(
                "command: PEDIT needs an option (Close/Open/Join/Width/Fit/Spline/Decurve/Ltype/Reverse/Taper)")
        }
        switch option {
        case "C", "CLOSE":
            try consumeOptionalEnter(&operands, command: "PEDIT")
            try await applyPedit(handle: target.handle, host: host, what: "Close",
                           transform: { PeditGeometryEngine.closed($0) })
        case "O", "OPEN":
            try consumeOptionalEnter(&operands, command: "PEDIT")
            try await applyPedit(handle: target.handle, host: host, what: "Open",
                           transform: { PeditGeometryEngine.opened($0) })
        case "R", "REVERSE":
            try consumeOptionalEnter(&operands, command: "PEDIT")
            try await applyPedit(handle: target.handle, host: host, what: "Reverse",
                           transform: { PeditGeometryEngine.reversed($0) })
        case "F", "FIT":
            try consumeOptionalEnter(&operands, command: "PEDIT")
            try await applyPedit(handle: target.handle, host: host, what: "Fit",
                           transform: { PeditGeometryEngine.fitCurve($0) },
                           rejectMessage: "Straighten arc segments or Decurve first")
        case "S", "SPLINE":
            try consumeOptionalEnter(&operands, command: "PEDIT")
            var quadratic = false
            if let value = await host.getSystemVar("SPLINETYPE"), case .int(let raw) = value {
                quadratic = raw == 5
            }
            try await applyPedit(handle: target.handle, host: host, what: "Spline",
                           transform: { PeditGeometryEngine.splineCurve($0, quadratic: quadratic) },
                           rejectMessage: "Straighten arc segments or Decurve first")
        case "D", "DECURVE":
            try consumeOptionalEnter(&operands, command: "PEDIT")
            try await applyPedit(handle: target.handle, host: host, what: "Decurve",
                           transform: { PeditGeometryEngine.decurved($0) },
                           rejectMessage: "Nothing to decurve")
        case "W", "WIDTH":
            let width = try takeNumber(&operands, command: "PEDIT", what: "a width")
            guard width.isFinite, width >= 0 else {
                throw LispError.hostError("command: PEDIT width must be zero or greater")
            }
            try consumeOptionalEnter(&operands, command: "PEDIT")
            try await applyPedit(handle: target.handle, host: host, what: "Width",
                           transform: { PeditGeometryEngine.withGlobalWidth($0, width: width) })
        case "T", "TAPER":
            let first = try takeNumber(&operands, command: "PEDIT", what: "a starting width")
            let second = try takeNumber(&operands, command: "PEDIT", what: "an ending width")
            for value in [first, second] {
                guard value.isFinite, value >= 0 else {
                    throw LispError.hostError("command: PEDIT widths must be zero or greater")
                }
            }
            try consumeOptionalEnter(&operands, command: "PEDIT")
            try await applyPedit(handle: target.handle, host: host, what: "Taper",
                           transform: { PeditGeometryEngine.tapered($0, from: first, to: second) })
        case "LT", "LTYPE", "LTGEN":
            var enabled: Bool?
            if let peek = operands.first, case .string(let raw) = peek {
                let word = canonicalName(raw)
                if word == "ON" || word == "1" { enabled = true; operands.removeFirst() }
                else if word == "OFF" || word == "0" { enabled = false; operands.removeFirst() }
            }
            try consumeOptionalEnter(&operands, command: "PEDIT")
            try await applyPedit(handle: target.handle, host: host, what: "Ltype",
                           transform: { path in
                               PeditGeometryEngine.withLineTypeGeneration(
                                   path, enabled: enabled ?? !path.lineTypeGenerationEnabled)
                           })
        case "J", "JOIN":
            try await runPeditJoin(target: target.handle, operands: &operands, host: host)
        case "E", "EDIT", "VERTEX", "M", "MULTIPLE":
            throw LispError.hostError(
                "command: PEDIT \(option) is interactive-only (not supported from Lisp)")
        default:
            throw LispError.hostError(
                "command: PEDIT does not support option \"\(option)\"")
        }
        host.previousSelection = [target.handle]
    }

    /// Resolves a scripted PEDIT target: the first polyline primitive, else
    /// the first line/arc (converted when PEDITACCEPT allows). Returns nil
    /// for locked layers (the caller treats it as a silent no-op, following
    /// the BREAK convention); throws on wrong kinds and missing geometry.
    private static func resolvePeditTarget(
        handle: UUID, host: LispCADHost
    ) async throws -> (entity: CADEntity, primIndex: Int, path: CADPolyline, color: ColorRGBA?)? {
        guard let entity = host.document.entity(for: handle) else {
            throw LispError.hostError("command: PEDIT selection no longer exists")
        }
        guard LayerAccess.isEditable(entity: entity, in: host.document) else {
            return nil
        }
        guard let geometry = entity.localGeometry, !geometry.isEmpty else {
            throw LispError.hostError("command: PEDIT object has no editable geometry")
        }
        if let index = geometry.firstIndex(where: {
            if case .polyline(let path, _) = $0 { return !path.isHatchBoundaryCarrier }
            return false
        }), case .polyline(let path, let color) = geometry[index] {
            return (entity, index, path, color)
        }
        let lineArcIndex = geometry.firstIndex(where: {
            if case .line = $0 { return true }
            if case .arc = $0 { return true }
            return false
        })
        guard let index = lineArcIndex else {
            throw LispError.hostError("command: PEDIT object is not a polyline")
        }
        var accept = false
        if let value = await host.getSystemVar("PEDITACCEPT"), case .int(let raw) = value {
            accept = raw != 0
        }
        guard accept else {
            throw LispError.hostError(
                "command: PEDIT object is not a polyline (set PEDITACCEPT to convert)")
        }
        let converted: CADPolyline?
        switch geometry[index] {
        case .line(let start, let end, _):
            converted = PeditGeometryEngine.convertedFromLine(start: start, end: end)
        case .arc(let center, let radius, let startAngle, let endAngle, _):
            converted = PeditGeometryEngine.convertedFromArc(
                center: center, radius: radius, startAngle: startAngle, endAngle: endAngle)
        default:
            converted = nil
        }
        guard let path = converted,
              let clean = PeditGeometryEngine.sanitized(path) else {
            throw LispError.hostError("command: PEDIT object cannot be converted to a polyline")
        }
        let color: ColorRGBA?
        switch geometry[index] {
        case .line(_, _, let c): color = c
        case .arc(_, _, _, _, let c): color = c
        default: color = nil
        }
        return (entity, index, clean, color)
    }

    /// Commits one scripted PEDIT option in a single undo batch: nil
    /// transform results throw with `what`/`rejectMessage`, locked layers
    /// are silent no-ops.
    private static func applyPedit(
        handle: UUID, host: LispCADHost, what: String,
        transform: (CADPolyline) -> CADPolyline?,
        rejectMessage: String? = nil
    ) async throws {
        guard let resolved = try await resolvePeditTarget(handle: handle, host: host) else {
            return
        }
        guard var geometry = resolved.entity.localGeometry,
              geometry.indices.contains(resolved.primIndex),
              let updated = transform(resolved.path),
              let clean = PeditGeometryEngine.sanitized(updated)
        else {
            throw LispError.hostError(
                "command: PEDIT \(what) rejected (\(rejectMessage ?? "degenerate result"))")
        }
        var mutated = resolved.entity
        geometry[resolved.primIndex] = .polyline(path: clean, color: resolved.color)
        mutated.localGeometry = geometry
        host.document.replaceEntities(remove: [handle], add: [mutated])
    }

    /// Scripted Join: `(command "PEDIT" ent "J" ent... [""])`. Sources are
    /// polylines, lines, or arcs (the latter two convert when PEDITACCEPT
    /// allows); the target must already be an open plain polyline. One undo
    /// batch; a chain that misses the target throws.
    private static func runPeditJoin(
        target: UUID, operands: inout [LispValue], host: LispCADHost
    ) async throws {
        var sourceHandles: [UUID] = []
        while let first = operands.first {
            if case .string(let raw) = first,
               raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                operands.removeFirst()
                break
            }
            let source = try takeBreakTarget(&operands, command: "PEDIT", host: host)
            sourceHandles.append(source.handle)
        }
        guard let targetRef = try await resolvePeditTarget(handle: target, host: host) else {
            return
        }
        guard !targetRef.path.isClosed else {
            throw LispError.hostError("command: PEDIT Join needs an open target polyline")
        }
        var sources: [PeditGeometryEngine.JoinSource] = []
        var consumed: [CADEntity] = []
        for handle in sourceHandles where handle != target {
            guard let resolved = try await resolvePeditTarget(handle: handle, host: host),
                  !resolved.path.isClosed,
                  resolved.path.curveType == .none,
                  !resolved.path.vertices.contains(where: { $0.kind != .normal })
            else { continue }
            sources.append(PeditGeometryEngine.JoinSource(
                path: resolved.path, transform: resolved.entity.transform))
            consumed.append(resolved.entity)
        }
        guard !sources.isEmpty,
              let joined = PeditGeometryEngine.joinPolylines(
                target: PeditGeometryEngine.JoinSource(
                    path: targetRef.path, transform: targetRef.entity.transform),
                sources: sources)
        else {
            throw LispError.hostError(
                "command: PEDIT Join found no continuous chain through the target polyline")
        }
        guard var geometry = targetRef.entity.localGeometry,
              geometry.indices.contains(targetRef.primIndex)
        else {
            throw LispError.hostError("command: PEDIT Join target vanished")
        }
        geometry[targetRef.primIndex] = .polyline(path: joined, color: targetRef.color)
        var mutated = targetRef.entity
        mutated.localGeometry = geometry
        var removals = Set(consumed.map(\.handle))
        removals.insert(target)
        host.document.replaceEntities(remove: removals, add: [mutated])
    }

    /// Point-pick for the scripted `(command "BREAK" p1 p2)` form: the
    private static func pickBreakTarget(
        host: LispCADHost, at point: Vector3
    ) -> UUID? {
        let aperture = 3.0
        var best: (UUID, Double)?
        for entity in host.document.allEntities {
            if entity.isViewportProjected { continue }
            guard let layer = host.document.layer(for: entity.layerID),
                  layer.isVisible else { continue }
            guard let projected = BreakGeometryEngine.projectedPoint(
                entity: entity, worldPick: point) else { continue }
            let distance = hypot(
                projected.x - point.x, projected.y - point.y)
            if distance <= aperture,
               best == nil || distance < best!.1 {
                best = (entity.handle, distance)
            }
        }
        return best?.0
    }

    /// Apply one scripted break: rejected kinds throw (fail closed);
    /// locked, projected, and degenerate targets are silent no-ops.
    private static func applyBreak(
        handle: UUID, first: Vector3, second: Vector3,
        host: LispCADHost, command: String
    ) throws {
        let outcome = host.document.breakEntity(
            handle: handle, firstWorld: first, secondWorld: second)
        if outcome.rejected {
            throw LispError.hostError(
                "command: \(command) \(outcome.message ?? "object cannot be broken")")
        }
        guard outcome.broken + outcome.removed > 0 else { return }
        host.previousSelection = [handle]
        if !outcome.newHandles.isEmpty {
            host.lastCreated = outcome.newHandles
                .sorted { $0.uuidString < $1.uuidString }.last
        }
    }

    /// `(command "EXTEND" ss-boundaries "" pick ...)` — extend the open end
    /// nearest each pick point to the nearest boundary edge along its natural
    /// path. Boundaries are any selection sequence (entity names, sets, `_L`,
    /// `_P`, `ALL`, `W`/`C` windows, terminated by `""`); an empty boundary
    /// set means all visible, like interactive select-all. Each following
    /// point extends the nearest extendable object within the headless pick
    /// aperture. `"_F" pt ... ""` batch-extends everything the fence crosses,
    /// `"_C" c1 c2` extends the crossing window (candidates run clockwise
    /// from the first corner), `"_E" v` sets EDGEMODE (0/1) and `"_P" v` sets
    /// PROJMODE (0/1/2, also by keyword). Anything else by name rejects. One
    /// undo entry per call when anything extends; misses and locked or
    /// projected targets are silent no-ops while invalid kinds throw.
    private static func runExtend(_ operands: inout [LispValue], host: LispCADHost) async throws {
        let boundaryHandles = try takeSelection(&operands, command: "EXTEND", host: host)
        var edges = TrimGeometryEngine.collectCuttingEdges(
            document: host.document,
            cuttingHandles: boundaryHandles.isEmpty ? nil : boundaryHandles,
            excludedHandle: nil)
        var edgeMode = 0
        if let value = await host.getSystemVar("EDGEMODE"), case .int(let raw) = value {
            edgeMode = (raw == 1) ? 1 : 0
        }
        let preSnapshot = host.document.snapshot()
        var anyExtended = false
        var changed = Set<UUID>()

        func noteExtended(_ handle: UUID) {
            anyExtended = true
            changed.insert(handle)
        }

        var done = false
        while !done, !operands.isEmpty {
            skipSnaps(&operands)
            guard let current = operands.first else { break }
            if let coords = current.asPoint, coords.count >= 2 {
                operands.removeFirst()
                let pick = Vector3(
                    x: coords[0], y: coords[1],
                    z: coords.count > 2 ? coords[2] : 0)
                guard let target = nearestExtendableTarget(host: host, at: pick) else {
                    throw LispError.hostError(
                        "command: EXTEND found no extendable object near the pick point")
                }
                if try applyExtendOne(
                    handle: target, pick: pick, edges: edges, edgeMode: edgeMode, host: host) {
                    noteExtended(target)
                    edges = TrimGeometryEngine.collectCuttingEdges(
                        document: host.document,
                        cuttingHandles: boundaryHandles.isEmpty ? nil : boundaryHandles,
                        excludedHandle: nil)
                }
                continue
            }
            guard case .string = current else {
                throw LispError.typeMismatch(
                    name: "command",
                    expected: "EXTEND pick point or keyword (point, _F, _C, _E, _P, or Enter)",
                    got: current)
            }
            guard let keyword = takeKeyword(&operands, skippingSnaps: false) else { break }
            switch keyword {
            case .enter:
                done = true
            case .word("F"), .word("FENCE"):
                try runExtendFence(
                    &operands, boundaryHandles: boundaryHandles, edges: &edges,
                    edgeMode: edgeMode, note: noteExtended, host: host)
            case .word("C"), .word("CROSSING"):
                try runExtendCrossing(
                    &operands, boundaryHandles: boundaryHandles, edges: &edges,
                    edgeMode: edgeMode, note: noteExtended, host: host)
            case .word("E"), .word("EDGE"):
                edgeMode = try takeExtendSysvar(
                    &operands, name: "EDGEMODE", allowed: [0, 1], host: host)
            case .word("P"), .word("PROJECT"):
                _ = try takeExtendSysvar(
                    &operands, name: "PROJMODE", allowed: [0, 1, 2], host: host)
            case .word(let word):
                throw LispError.hostError(
                    "command: EXTEND does not support keyword \"\(word)\"")
            }
        }
        if anyExtended {
            host.document.pushUndo(preSnapshot)
            host.document.invalidateEntityGrid()
            host.document.markEdited(regenerate: true)
            host.previousSelection = changed
        }
        try consumeOptionalEnter(&operands, command: "EXTEND")
    }

    /// Nearest extendable target to a scripted pick: the closest entity with
    /// an extendable primitive (line/arc/open-polyline/spline) within the
    /// headless pick aperture. Viewport copies, block references, invisible
    /// and locked layers are skipped (the BREAK point-pick precedent).
    private static func nearestExtendableTarget(
        host: LispCADHost, at pick: Vector3
    ) -> UUID? {
        let aperture = 3.0
        var best: (UUID, Double)?
        for entity in host.document.allEntities {
            if entity.isViewportProjected { continue }
            if entity.blockID != nil { continue }
            guard let layer = host.document.layer(for: entity.layerID),
                  layer.isVisible, !layer.isLocked else { continue }
            for prim in entity.localGeometry ?? [] {
                guard let d = TrimGeometryEngine.extendDistanceSqToPrimitive(
                    prim, transform: entity.transform, point: pick) else { continue }
                if d <= aperture * aperture, best == nil || d < best!.1 {
                    best = (entity.handle, d)
                }
            }
        }
        return best?.0
    }

    /// Apply one scripted extend: invalid kinds throw (fail closed); locked,
    /// projected, and missed targets are silent no-ops. Returns whether
    /// anything changed (the caller recompiles boundaries on success).
    private static func applyExtendOne(
        handle: UUID, pick: Vector3,
        edges: TrimGeometryEngine.TrimCuttingEdges, edgeMode: Int,
        host: LispCADHost
    ) throws -> Bool {
        guard let entity = host.document.entity(for: handle) else { return false }
        if let layer = host.document.layer(for: entity.layerID), layer.isLocked { return false }
        if entity.isViewportProjected { return false }
        guard entity.blockID == nil else {
            throw LispError.hostError("command: EXTEND cannot extend block references")
        }
        let (newGeom, modified, errorMsg) = TrimGeometryEngine.extendEntity(
            entity: entity, pickWorld: pick, boundaries: edges, edgeMode: edgeMode)
        if let errorMsg {
            throw LispError.hostError("command: EXTEND \(errorMsg)")
        }
        guard modified, let geom = newGeom else { return false }
        host.document.updateEntityGeometryLive(for: handle, geometry: geom)
        return true
    }

    /// Scripted `"_F" pt ... ""` fence batch: everything the fence crosses
    /// extends toward the fence, in handle order for determinism.
    private static func runExtendFence(
        _ operands: inout [LispValue],
        boundaryHandles: Set<UUID>,
        edges: inout TrimGeometryEngine.TrimCuttingEdges,
        edgeMode: Int,
        note: (UUID) -> Void,
        host: LispCADHost
    ) throws {
        var vertices: [Vector3] = []
        while let next = operands.first, let coords = next.asPoint, coords.count >= 2 {
            operands.removeFirst()
            vertices.append(Vector3(
                x: coords[0], y: coords[1],
                z: coords.count > 2 ? coords[2] : 0))
        }
        guard vertices.count >= 2 else {
            throw LispError.hostError("command: EXTEND fence needs at least two points")
        }
        guard let terminator = takeKeyword(&operands, skippingSnaps: false),
              case .enter = terminator else {
            throw LispError.hostError("command: EXTEND needs Enter after the fence points")
        }
        var fence: [(Vector3, Vector3)] = []
        fence.reserveCapacity(vertices.count - 1)
        for i in 0..<(vertices.count - 1) {
            fence.append((vertices[i], vertices[i + 1]))
        }
        for entity in host.document.allEntities.sorted(by: { $0.handle.uuidString < $1.handle.uuidString }) {
            guard let layer = host.document.layer(for: entity.layerID),
                  layer.isVisible, !layer.isLocked else { continue }
            if entity.blockID != nil { continue }
            if entity.isViewportProjected { continue }
            guard let pick = TrimGeometryEngine.fenceCrossingPick(entity: entity, fence: fence) else {
                continue
            }
            if try applyExtendOne(
                handle: entity.handle, pick: pick, edges: edges, edgeMode: edgeMode, host: host) {
                note(entity.handle)
                edges = TrimGeometryEngine.collectCuttingEdges(
                    document: host.document,
                    cuttingHandles: boundaryHandles.isEmpty ? nil : boundaryHandles,
                    excludedHandle: nil)
            }
        }
    }

    /// Scripted `"_C" c1 c2` crossing batch: candidates run clockwise from
    /// the first corner, each extending toward the end nearest that corner.
    private static func runExtendCrossing(
        _ operands: inout [LispValue],
        boundaryHandles: Set<UUID>,
        edges: inout TrimGeometryEngine.TrimCuttingEdges,
        edgeMode: Int,
        note: (UUID) -> Void,
        host: LispCADHost
    ) throws {
        let c1 = try takePoint(&operands, command: "EXTEND", what: "a first crossing corner")
        let c2 = try takePoint(&operands, command: "EXTEND", what: "an opposite crossing corner")
        let targets = host.handlesInRect(c1, c2, style: .crossing)
        let minX = min(c1.x, c2.x), maxX = max(c1.x, c2.x)
        let minY = min(c1.y, c2.y), maxY = max(c1.y, c2.y)
        let cx = 0.5 * (minX + maxX), cy = 0.5 * (minY + maxY)
        let base = atan2(c1.y - cy, c1.x - cx)
        let ordered = targets.sorted { a, b in
            func key(_ handle: UUID) -> Double {
                guard let entity = host.document.entity(for: handle),
                      let box = entity.worldBoundingBox else {
                    return Double.greatestFiniteMagnitude
                }
                let ex = 0.5 * (box.min.x + box.max.x)
                let ey = 0.5 * (box.min.y + box.max.y)
                return TrimGeometryEngine.normAngle(base - atan2(ey - cy, ex - cx))
            }
            let ka = key(a), kb = key(b)
            if ka == kb { return a.uuidString < b.uuidString }
            return ka < kb
        }
        for handle in ordered {
            guard let entity = host.document.entity(for: handle) else { continue }
            guard let layer = host.document.layer(for: entity.layerID),
                  layer.isVisible, !layer.isLocked else { continue }
            if entity.blockID != nil { continue }
            if entity.isViewportProjected { continue }
            if try applyExtendOne(
                handle: handle, pick: c1, edges: edges, edgeMode: edgeMode, host: host) {
                note(handle)
                edges = TrimGeometryEngine.collectCuttingEdges(
                    document: host.document,
                    cuttingHandles: boundaryHandles.isEmpty ? nil : boundaryHandles,
                    excludedHandle: nil)
            }
        }
    }

    /// Scripted `"_E" v` / `"_P" v` value: a number or keyword for EDGEMODE
    /// (0/1, Extend/No extend) or PROJMODE (0/1/2, None/UCS/View). The
    /// validated write goes through the sysvar store, so out-of-range
    /// values fail closed with the store's own message.
    private static func takeExtendSysvar(
        _ operands: inout [LispValue], name: String, allowed: [Int], host: LispCADHost
    ) throws -> Int {
        guard let raw = operands.first else {
            throw LispError.hostError("command: EXTEND needs a value after \"_\(name.prefix(1))\"")
        }
        if let coords = raw.asPoint, coords.count >= 2 {
            throw LispError.hostError(
                "command: EXTEND needs a value after \"_\(name.prefix(1))\" (got a point)")
        }
        let value: Int
        if let number = raw.asDouble {
            operands.removeFirst()
            value = Int(number)
        } else if case .string(let text) = raw {
            operands.removeFirst()
            switch canonicalName(text) {
            case "EXTEND", "YES", "UCS":
                value = 1
            case "NO", "NOEXTEND", "NO EXTEND", "NONE":
                value = 0
            case "VIEW":
                value = 2
            default:
                throw LispError.hostError(
                    "command: EXTEND does not support keyword \"\(text)\"")
            }
        } else {
            throw LispError.typeMismatch(
                name: "command", expected: "EXTEND \(name) value", got: raw)
        }
        guard allowed.contains(value) else {
            throw LispError.hostError(
                "command: EXTEND \(name) requires \(allowed.map(String.init).joined(separator: ", "))")
        }
        try host.setSystemVarChecked(name, .int(value))
        return value
    }

    /// Consume one optional trailing Enter, then fail on anything left
    /// (MIRROR trailing-operand idiom).
    private static func consumeOptionalEnter(
        _ operands: inout [LispValue], command: String
    ) throws {
        if let extra = takeKeyword(&operands, skippingSnaps: false) {
            switch extra {
            case .enter:
                break
            case .word(let word):
                throw LispError.hostError(
                    "command: \(command) got unexpected trailing keyword \"\(word)\"")
            }
        }
        if !operands.isEmpty {
            throw LispError.hostError(
                "command: \(command) got unexpected trailing input")
        }
    }

    /// SELECT makes a selection current (pickfirst + previous): the
    /// scripted (vl-cmdf "_.SELECT" ss "") idiom. Pushes no undo.
    private static func runSelect(_ operands: inout [LispValue], host: LispCADHost) throws {
        let targets = try takeSelection(&operands, command: "SELECT", host: host)
        host.previousSelection = targets
        host.setPickfirst(targets)
    }

    // MARK: - UNDO / U

    private static func runUndo(_ operands: inout [LispValue], host: LispCADHost) async throws {
        // Numeric form first: (command "_.UNDO" 3) undoes N commands.
        if let first = operands.first, first.asDouble != nil {
            operands.removeFirst()
            host.undoTimes(Int(first.asDouble!))
            return
        }
        // No snap-skipping: UNDO END collides with the ENDpoint override.
        guard let keyword = takeKeyword(&operands, skippingSnaps: false) else {
            // Bare (command "_.UNDO") with no option: single undo, like U.
            host.undoOnce()
            return
        }
        switch keyword {
        case .word("BEGIN"), .word("BE"), .word("G"):
            host.document.undoManager.beginUndoGroup()
        case .word("END"):
            if !host.document.undoManager.endUndoGroup() {
                await host.write("No group to end.\n")
            }
        case .word("MARK"):
            host.undoMark = host.document.undoManager.markUndo()
        case .word("BACK"):
            host.undoBack()
        case .word("AUTO"):
            throw LispError.hostError("command: UNDO Auto is not supported from Lisp")
        case .word("CONTROL"):
            throw LispError.hostError("command: UNDO Control is not supported from Lisp")
        case .word(let word):
            throw LispError.hostError(
                "command: UNDO does not support option \"\(word)\"")
        case .enter:
            host.undoOnce()
        }
    }

    // MARK: - Geometry helpers

    private static func distance3(_ a: Vector3, _ b: Vector3) -> Double {
        let dx = a.x - b.x, dy = a.y - b.y, dz = a.z - b.z
        return (dx * dx + dy * dy + dz * dz).squareRoot()
    }

    /// Circumcenter of three 2D points (z carried from a), or nil when
    /// collinear. Standard perpendicular-bisector solve.
    private static func circumcenter(
        _ a: Vector3, _ b: Vector3, _ c: Vector3
    ) -> (center: Vector3, radius: Double)? {
        let d = 2 * (a.x * (b.y - c.y) + b.x * (c.y - a.y) + c.x * (a.y - b.y))
        guard abs(d) > 1e-12 else { return nil }
        let a2 = a.x * a.x + a.y * a.y
        let b2 = b.x * b.x + b.y * b.y
        let c2 = c.x * c.x + c.y * c.y
        let cx = (a2 * (b.y - c.y) + b2 * (c.y - a.y) + c2 * (a.y - b.y)) / d
        let cy = (a2 * (c.x - b.x) + b2 * (a.x - c.x) + c2 * (b.x - a.x)) / d
        let center = Vector3(x: cx, y: cy, z: a.z)
        return (center, distance3(center, a))
    }
}
