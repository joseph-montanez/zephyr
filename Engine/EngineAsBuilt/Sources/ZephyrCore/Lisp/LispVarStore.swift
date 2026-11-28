import Foundation
import ZephyrLisp

// =========================================================================
// MARK: - Lisp System Variable Store (getvar/setvar)
// =========================================================================
//
// Three variable kinds:
//
// * LIVE reads reflect the drawing/command state on every getvar (CLAYER,
//   UNDOCTL, CMDNAMES). CLAYER is also live on write (switches the active
//   layer, erroring on unknown names like AutoCAD).
// * READONLY variables reject setvar (ACADVER, DATE, UNDOCTL, ...).
// * MEMORY variables persist per host instance with AutoCAD-compatible
//   defaults and light validation (ranges, known names).
//
// The store is a reference type owned by the CAD host. UNISOLATED by
// design (see LispCADHost): the memory dict serializes on a lock, live
// reads consult the document directly, and CMDNAMES arrives as a snapshot
// string because the processor is MainActor-bound. Values cross threads
// as LispValue.

final class LispVarStore: @unchecked Sendable {
    private let lock = NSLock()
    private var memory: [String: LispValue] = LispVarStore.defaults

    // MARK: - Defaults

    private static let defaults: [String: LispValue] = [
        "ACADVER": .string("24.0 (Zephyr)"),
        "ANGBASE": .real(0),
        "ANGDIR": .int(0),
        "APERTURE": .int(10),
        "AUNITS": .int(0),
        "AUPREC": .int(0),
        "AUTOCONTRAST": .int(1),
        "BLIPMODE": .int(0),
        "CECOLOR": .string("BYLAYER"),
        "CELTSCALE": .real(1),
        "CELTYPE": .string("BYLAYER"),
        "CHAMFERA": .real(0),
        "CHAMFERB": .real(0),
        "CMDECHO": .int(1),
        "CMLJUST": .int(0),
        "CMLSCALE": .real(1),
        "CMLSTYLE": .string("Standard"),
        "CMDDIA": .int(1),
        "CURSORSIZE": .int(5),
        "DATE": .real(2460600.5),
        "DIMSCALE": .real(1),
        "DIMASZ": .real(2.5),
        "DIMTXT": .real(2.5),
        "DIMGAP": .real(0.625),
        "DIMEXO": .real(0.625),
        "DIMEXE": .real(1.25),
        "DIMDEC": .int(2),
        "DIMLUNIT": .int(2),
        "DWGNAME": .string("Drawing1.dxf"),
        "DWGPREFIX": .string(""),
        "DWGTITLED": .int(0),
        "EDGEMODE": .int(0),
        "ERRNO": .int(0),
        "EXPERT": .int(0),
        "EXTMAX": LispEntityAdapter.lispList([.real(1e12), .real(1e12), .real(0)]),
        "EXTMIN": LispEntityAdapter.lispList([.real(-1e12), .real(-1e12), .real(0)]),
        "FILEDIA": .int(1),
        "FILLETRAD": .real(0),
        "FILLMODE": .int(1),
        "GFANG": .real(0),
        "GFCLR1": .string(""),
        "GFCLR2": .string(""),
        "GFCLRLUM": .real(1),
        "GFCLRSTATE": .int(0),
        "GFNAME": .int(0),
        "GFSHIFT": .real(0),
        "GRIDMODE": .int(0),
        "HIGHLIGHT": .int(1),
        "HPANG": .real(0),
        "HPNAME": .string("SOLID"),
        "HPSCALE": .real(1),
        "INSUNITS": .int(0),
        "LASTANGLE": .real(0),
        "LOGINNAME": .string("zephyr"),
        "LTSCALE": .real(1),
        "LUNITS": .int(2),
        "LUPREC": .int(4),
        "LWDISPLAY": .int(0),
        "TRANSPARENCYDISPLAY": .int(1),
        "LAYLOCKFADECTL": .int(50),
        "MEASUREMENT": .int(1),
        "MENUECHO": .int(0),
        "MIRRTEXT": .int(0),
        "NOMUTT": .int(0),
        "CIRCLERAD": .real(0),
        "OFFSETDIST": .real(-1),
        "OFFSETGAPTYPE": .int(0),
        "ORTHOMODE": .int(0),
        "POLARMODE": .int(0),
        "OSMODE": .int(0),
        "PDMODE": .int(0),
        "PDSIZE": .real(0),
        "PAPERUPDATE": .int(0),
        "PEDITACCEPT": .int(0),
        "PICKADD": .int(1),
        "PICKAUTO": .int(1),
        "PICKBOX": .int(3),
        "PICKDRAG": .int(0),
        "PICKFIRST": .int(1),
        "PICKSTYLE": .int(1),
        "PLATFORM": .string("Zephyr"),
        "PLOTOFFSET": .int(0),
        "PLOTROTMODE": .int(1),
        "PLOTTRANSPARENCYOVERRIDE": .int(1),
        "PROJMODE": .int(1),
        "PSLTSCALE": .int(1),
        "QTEXTMODE": .int(0),
        "REGENMODE": .int(1),
        "SELECTSIMILARMODE": .int(130),
        "SELECTIONCYCLING": .int(2),
        "SKETCHINC": .real(0.1),
        "SNAPMODE": .int(0),
        "SNAPUNIT": LispEntityAdapter.lispList([.real(10), .real(10)]),
        "GRIDUNIT": LispEntityAdapter.lispList([.real(10), .real(10)]),
        "GRIDMAJOR": .int(5),
        "SPLINESEGS": .int(8),
        "SPLINETYPE": .int(6),
        "TEXTSTYLE": .string("Standard"),
        "TRIMEXTENDMODE": .int(1),
        "BINDTYPE": .int(0),
        "REFPATHTYPE": .int(1),
        "VISRETAIN": .int(1),
        "XDWGFADECTL": .int(50),
        "XLOADCTL": .int(2),
        "XREFNOTIFY": .int(1),
        "SSLOCATE": .int(1),
        "SSMAUTOOPEN": .int(1),
        "SSMPOLLTIME": .int(60),
        "SSMSHEETSTATUS": .int(2),
        "UPDATETHUMBNAIL": .int(1),
        "ATTREQ": .int(0),
        "BLOCKSLIBRARYPATH": .string(""),
        "DYNMODE": .int(3),
        "DYNPROMPT": .int(1),
        "PLINEWID": .real(0),
        "DYNDIGRIP": .int(31),
        "DYNDIVIS": .int(2),
        "DYNPIVIS": .int(2),
        "DYNPIFORMAT": .int(0),
        "DYNPICOORDS": .int(0),
        "DYNTOOLTIPS": .int(1),
    ]

    private static let readOnly: Set<String> = [
        "ACADVER", "AREA", "CMDNAMES", "CSPACE", "CTAB", "CVPORT", "DATE", "DWGNAME",
        "DWGPREFIX", "DWGTITLED", "ERRNO", "EXTMAX", "EXTMIN", "LASTANGLE",
        "LOGINNAME", "MILLISECS", "PERIMETER", "PLATFORM", "PSTYLEMODE", "SSFOUND", "SSMSTATE", "TILEMODE",
        "UNDOCTL", "VERSION",
    ]

    // MARK: - Access

    /// Reads a variable. Live variables consult the document directly;
    /// CMDNAMES arrives pre-snapshotted (the processor is MainActor-bound).
    /// Everything else comes from memory. Returns nil for unknown names.
    func get(
        _ name: String, document: CADDocument, activeCommand: String?,
        space: DrawingSpaceState? = nil
    ) -> LispValue? {
        switch name {
        case "TILEMODE":
            // Live from the space snapshot (frozen per Lisp run, live for
            // ribbon reads). Read-only in Phase 1: switch with PSPACE/MSPACE.
            return .int((space ?? .modelOnly).tileMode)
        case "CVPORT":
            return .int((space ?? .modelOnly).currentViewportID)
        case "CTAB", "CSPACE":
            // CTAB is the AutoCAD current-tab name; CSPACE is kept as an
            // alias for the same value (plan wording).
            return .string((space ?? .modelOnly).currentLayoutName)
        case "AUTOCONTRAST":
            return .int(document.autoContrastTrueColor ? 1 : 0)
        case "LTSCALE":
            return .real(document.globalLineTypeScale)
        case "PSLTSCALE":
            return .int(document.paperSpaceLinetypeScale)
        case "PSTYLEMODE":
            return .int(document.pstyleMode)
        case "DIMSCALE", "DIMASZ", "DIMTXT", "DIMGAP", "DIMEXO", "DIMEXE":
            // Raw stored values of the current dimension style (Phase 2.1):
            // DIMSCALE is the overall factor, the rest are unscaled metrics.
            let style = document.dimensionStyle(named: document.currentDimensionStyleName)
            switch name {
            case "DIMSCALE": return .real(style.overallScale)
            case "DIMASZ": return .real(style.arrowSize)
            case "DIMTXT": return .real(style.textHeight)
            case "DIMGAP": return .real(style.textOffset)
            case "DIMEXO": return .real(style.extensionLineOffset)
            default: return .real(style.extensionLineExtend)
            }
        case "DIMDEC":
            return .int(document.dimensionStyle(named: document.currentDimensionStyleName).unitsPrecision)
        case "DIMLUNIT":
            return .int(document.dimensionStyle(named: document.currentDimensionStyleName).unitsFormat.rawValue)
        case "CLAYER":
            guard let id = document.activeLayerID,
                  let layer = document.layer(for: id)
            else { return .string("0") }
            return .string(layer.name)
        case "UNDOCTL":
            return .int(document.undoManager.undoControlFlags)
        case "CMDNAMES":
            // Feature commands carry no registry name; legacy commands do.
            return .string(activeCommand ?? "")
        case "MILLISECS":
            return .int(Int(Date().timeIntervalSince1970 * 1000))
        case "CIRCLERAD":
            // Live: shared with CIRCLE (0 = no default, last radius otherwise).
            return .real(CircleSettings.lastRadius ?? 0)
        case "OFFSETDIST":
            // Live: shared with the OFFSET command (-1 = Through default).
            return .real(OffsetSettings.lastDistance ?? -1)
        case "OFFSETGAPTYPE":
            return .int(OffsetSettings.gapType.rawValue)
        case "TRIMEXTENDMODE":
            // Live: shared with TrimCommand.preferredMode (0 = Standard, 1 = Quick).
            return .int(TrimSettings.trimExtendMode)
        case "PICKFIRST":
            // Live: shared with TRIM/EXTEND start-up (0 = off, 1 = noun/verb).
            return .int(PickFirstSettings.pickFirst)
        case "LASTPOINT":
            if let p = document.lastPoint {
                return LispEntityAdapter.pointValue(p)
            }
            return lock.withLock { memory["LASTPOINT"] ?? .nilValue }
        case "AREA":
            return .real(document.lastArea)
        case "PERIMETER":
            return .real(document.lastPerimeter)
        case "LUPREC":
            return .int(document.lengthPrecision)
        case "SELECTSIMILARMODE":
            return .int(document.selectSimilarMode)
        case "SELECTIONCYCLING":
            // Live: shared with the Selection Cycling click/hover resolver.
            return .int(SelectionCyclingSettings.value)
        case "PICKSTYLE":
            return .int(document.pickStyle)
        case "AUPREC":
            return .int(document.anglePrecision)
        case "PDMODE":
            return .int(document.pointDisplayMode)
        case "PDSIZE":
            return .real(document.pointDisplaySize)
        case "FILLMODE":
            return .int(document.fillMode ? 1 : 0)
        case "CMLJUST":
            return .int(document.mlineJustification)
        case "CMLSCALE":
            return .real(document.mlineScale)
        case "CMLSTYLE":
            return .string(document.currentMlineStyleName)
        case "BINDTYPE":
            return .int(XrefSysvars.bindType)
        case "REFPATHTYPE":
            return .int(XrefSysvars.refPathType)
        case "VISRETAIN":
            return .int(XrefSysvars.visRetain)
        case "XDWGFADECTL":
            return .int(document.xrefFadePercent)
        case "XLOADCTL":
            return .int(XrefSysvars.xloadCtl)
        case "XREFNOTIFY":
            return .int(XrefSysvars.xrefNotify)
        case "SSLOCATE":
            return .int(SheetSetSysvars.sslocate)
        case "SSMAUTOOPEN":
            return .int(SheetSetSysvars.ssmAutoOpen)
        case "SSMPOLLTIME":
            return .int(SheetSetSysvars.ssmPollTime)
        case "SSMSHEETSTATUS":
            return .int(SheetSetSysvars.ssmSheetStatus)
        case "UPDATETHUMBNAIL":
            return .int(SheetSetSysvars.updateThumbnail)
        case "SSFOUND":
            return .string(SheetSetSysvars.lastFoundPath)
        case "SSMSTATE":
            return .int(SheetSetSysvars.managerOpen ? 1 : 0)
        case "LAYLOCKFADECTL":
            return .int(document.lockedLayerFadePercent)
        case "TRANSPARENCYDISPLAY":
            return .int(document.transparencyDisplayEnabled ? 1 : 0)
        case "LWDISPLAY":
            return .int(document.lineweightDisplayEnabled ? 1 : 0)
        default:
            return lock.withLock { memory[name] }
        }
    }

    /// Writes a variable. Returns an error message for rejected writes
    /// (unknown name, read-only, validation failure), nil on success.
    /// Unknown names are rejected by the caller (setvar checks get first).
    func set(_ name: String, _ value: LispValue, document: CADDocument) -> String? {
        if Self.readOnly.contains(name) {
            return "cannot modify read-only system variable: \(name)"
        }
        switch name {
        case "AUTOCONTRAST":
            let intVal: Int?
            switch value {
            case .int(let i): intVal = i
            case .real(let r): intVal = Int(r)
            default: intVal = nil
            }
            guard let intVal, (0...1).contains(intVal) else {
                return "AUTOCONTRAST requires 0 or 1"
            }
            document.autoContrastTrueColor = (intVal != 0)
            document.markNeedsRegeneration()
            store(name, value)
            return nil
        case "LTSCALE":
            let realVal: Double?
            switch value {
            case .real(let r): realVal = r
            case .int(let i): realVal = Double(i)
            default: realVal = nil
            }
            guard let realVal, realVal > 0, realVal.isFinite else {
                return "LTSCALE requires a positive non-zero real number"
            }
            document.globalLineTypeScale = realVal
            document.markNeedsRegeneration()
            store(name, value)
            return nil
        case "PSLTSCALE":
            let intVal: Int?
            switch value {
            case .int(let i): intVal = i
            case .real(let r): intVal = Int(r)
            default: intVal = nil
            }
            guard let intVal, (0...1).contains(intVal) else {
                return "PSLTSCALE requires 0 or 1"
            }
            document.paperSpaceLinetypeScale = intVal
            document.markNeedsRegeneration()
            store(name, value)
            return nil
        case "CMDDIA", "PAPERUPDATE", "PLOTOFFSET":
            guard case let .int(intVal) = value, (0...1).contains(intVal) else {
                return "\(name) requires 0 or 1"
            }
            store(name, .int(intVal))
            return nil
        case "PLOTROTMODE", "PLOTTRANSPARENCYOVERRIDE":
            guard case let .int(intVal) = value, (0...2).contains(intVal) else {
                return "\(name) requires 0, 1, or 2"
            }
            store(name, .int(intVal))
            return nil
        case "DIMSCALE":
            guard let realVal = numericReal(value), realVal > 0, realVal.isFinite else {
                return "DIMSCALE requires a positive non-zero real number"
            }
            return setDimensionStyleValue(name, document: document) { $0.overallScale = realVal }
        case "DIMASZ", "DIMTXT", "DIMGAP", "DIMEXO", "DIMEXE":
            guard let realVal = numericReal(value), realVal >= 0, realVal.isFinite else {
                return "\(name) requires a non-negative real number"
            }
            return setDimensionStyleValue(name, document: document) {
                switch name {
                case "DIMASZ": $0.arrowSize = realVal
                case "DIMTXT": $0.textHeight = realVal
                case "DIMGAP": $0.textOffset = realVal
                case "DIMEXO": $0.extensionLineOffset = realVal
                default: $0.extensionLineExtend = realVal
                }
            }
        case "DIMDEC":
            guard case let .int(intVal) = value, (0...8).contains(intVal) else {
                return "DIMDEC requires an integer 0-8"
            }
            return setDimensionStyleValue(name, document: document) { $0.unitsPrecision = intVal }
        case "DIMLUNIT":
            guard case let .int(intVal) = value,
                  let format = DimUnitsFormat(rawValue: intVal) else {
                return "DIMLUNIT requires an integer 1-6"
            }
            return setDimensionStyleValue(name, document: document) { $0.unitsFormat = format }
        case "CLAYER":
            guard case let .string(layerName) = value else {
                return "CLAYER requires a layer name string"
            }
            guard let layer = document.findLayer(named: layerName) else {
                return "unknown layer \"\(layerName)\""
            }
            document.activeLayerID = layer.handle
            return nil
        case "CECOLOR":
            switch value {
            case .string(let s) where ["BYLAYER", "BYBLOCK"].contains(s.uppercased()):
                store(name, .string(s.uppercased()))
                return nil
            case .int(let i) where (1...256).contains(i):
                store(name, value)
                return nil
            default:
                return "CECOLOR requires BYLAYER, BYBLOCK, or ACI 1..256"
            }
        case "LUNITS":
            guard case let .int(i) = value, (1...5).contains(i) else {
                return "LUNITS requires an integer 1..5"
            }
            store(name, value)
            return nil
        case "LUPREC":
            guard case let .int(i) = value, (0...8).contains(i) else {
                return "LUPREC requires an integer 0..8"
            }
            document.lengthPrecision = i
            store(name, value)
            return nil
        case "SELECTSIMILARMODE":
            guard case let .int(i) = value, (0...255).contains(i) else {
                return "SELECTSIMILARMODE requires an integer 0..255"
            }
            document.selectSimilarMode = i
            store(name, value)
            return nil
        case "SELECTIONCYCLING":
            guard case let .int(intVal) = value, (-2...2).contains(intVal) else {
                return "SELECTIONCYCLING requires -2, -1, 0, 1, or 2"
            }
            SelectionCyclingSettings.value = intVal
            return nil
        case "PICKSTYLE":
            guard case let .int(i) = value, (0...3).contains(i) else {
                return "PICKSTYLE requires an integer 0..3"
            }
            document.pickStyle = i
            store(name, value)
            return nil
        case "AUPREC":
            guard case let .int(i) = value, (0...8).contains(i) else {
                return "AUPREC requires an integer 0..8"
            }
            document.anglePrecision = i
            store(name, value)
            return nil
        case "PDMODE":
            guard case let .int(i) = value,
                  CADDocument.isValidPointDisplayMode(i) else {
                return "PDMODE requires 0-4, optionally +32 (circle) and/or +64 (square)"
            }
            document.pointDisplayMode = i
            document.markNeedsRegeneration()
            store(name, value)
            return nil
        case "PDSIZE":
            let realVal: Double?
            switch value {
            case .real(let r): realVal = r
            case .int(let i): realVal = Double(i)
            default: realVal = nil
            }
            guard let realVal, realVal.isFinite else {
                return "PDSIZE requires a real number (0 = 5% of viewport, negative = percent)"
            }
            document.pointDisplaySize = realVal
            document.markNeedsRegeneration()
            store(name, value)
            return nil
        case "FILLMODE":
            guard case let .int(i) = value, (0...1).contains(i) else {
                return "FILLMODE requires 0 or 1"
            }
            document.fillMode = (i != 0)
            document.markNeedsRegeneration()
            store(name, value)
            return nil
        case "CMLJUST":
            guard case let .int(i) = value, (0...2).contains(i) else {
                return "CMLJUST requires 0 (Top), 1 (Zero), or 2 (Bottom)"
            }
            document.mlineJustification = i
            store(name, value)
            return nil
        case "CMLSCALE":
            let numeric: Double?
            switch value {
            case .real(let r): numeric = r
            case .int(let i): numeric = Double(i)
            default: numeric = nil
            }
            guard let numeric, numeric > 0, numeric.isFinite else {
                return "CMLSCALE requires a positive scale"
            }
            document.mlineScale = numeric
            store(name, value)
            return nil
        case "CMLSTYLE":
            guard case let .string(s) = value, !s.isEmpty else {
                return "CMLSTYLE requires a style name"
            }
            let resolved = document.mlineStyle(named: s)
            guard resolved.name.caseInsensitiveCompare(s) == .orderedSame else {
                return "CMLSTYLE: no multiline style named '\(s)'"
            }
            document.currentMlineStyleName = resolved.name
            store(name, value)
            return nil
        case "AUNITS":
            guard case let .int(i) = value, (0...4).contains(i) else {
                return "AUNITS requires an integer 0..4"
            }
            store(name, value)
            return nil
        case "CIRCLERAD":
            let numeric: Double?
            switch value {
            case .real(let r): numeric = r
            case .int(let i): numeric = Double(i)
            default: numeric = nil
            }
            guard let numeric, numeric >= 0, numeric.isFinite else {
                return "CIRCLERAD requires a non-negative real (0 = no default)"
            }
            CircleSettings.lastRadius = numeric > 0 ? numeric : nil
            return nil
        case "OFFSETDIST":
            let numeric: Double?
            switch value {
            case .real(let r): numeric = r
            case .int(let i): numeric = Double(i)
            default: numeric = nil
            }
            guard let numeric, numeric != 0, numeric.isFinite else {
                return "OFFSETDIST requires a positive real, or -1 for Through"
            }
            OffsetSettings.lastDistance = numeric > 0 ? numeric : nil
            return nil
        case "OFFSETGAPTYPE":
            guard case let .int(i) = value, let gapType = OffsetGapType(rawValue: i) else {
                return "OFFSETGAPTYPE requires an integer 0..2"
            }
            OffsetSettings.gapType = gapType
            return nil
        case "EDGEMODE", "MIRRTEXT":
            guard case let .int(intVal) = value, (0...1).contains(intVal) else {
                return "\(name) requires 0 or 1"
            }
            store(name, .int(intVal))
            return nil
        case "PROJMODE":
            guard case let .int(intVal) = value, (0...2).contains(intVal) else {
                return "PROJMODE requires 0, 1, or 2"
            }
            store(name, .int(intVal))
            return nil
        case "TRIMEXTENDMODE":
            guard case let .int(intVal) = value, (0...1).contains(intVal) else {
                return "TRIMEXTENDMODE requires 0 (Standard) or 1 (Quick)"
            }
            TrimSettings.trimExtendMode = intVal
            return nil
        case "PICKFIRST":
            guard case let .int(intVal) = value, (0...1).contains(intVal) else {
                return "PICKFIRST requires 0 or 1"
            }
            PickFirstSettings.pickFirst = intVal
            return nil
        case "BINDTYPE", "REFPATHTYPE", "VISRETAIN", "XREFNOTIFY", "XLOADCTL", "XDWGFADECTL":
            let intValue: Int?
            switch value {
            case .int(let i): intValue = i
            case .real(let r): intValue = Int(r)
            default: intValue = nil
            }
            guard let intValue else { return "\(name) requires an integer value" }
            switch name {
            case "BINDTYPE":
                guard (0...1).contains(intValue) else { return "BINDTYPE requires 0 or 1" }
                XrefSysvars.bindType = intValue
            case "REFPATHTYPE":
                guard (0...2).contains(intValue) else { return "REFPATHTYPE requires 0, 1, or 2" }
                XrefSysvars.refPathType = intValue
            case "VISRETAIN":
                guard (0...1).contains(intValue) else { return "VISRETAIN requires 0 or 1" }
                XrefSysvars.visRetain = intValue
            case "XREFNOTIFY":
                guard (0...1).contains(intValue) else { return "XREFNOTIFY requires 0 or 1" }
                XrefSysvars.xrefNotify = intValue
            case "XLOADCTL":
                guard (0...2).contains(intValue) else { return "XLOADCTL requires 0, 1, or 2" }
                XrefSysvars.xloadCtl = intValue
            default:  // XDWGFADECTL
                guard (0...90).contains(intValue) else { return "XDWGFADECTL requires 0..90" }
                document.xrefFadePercent = intValue
                document.markNeedsRegeneration()
                XrefSysvars.fadePercent = intValue
            }
            return nil
        case "SSLOCATE", "SSMAUTOOPEN", "SSMPOLLTIME", "SSMSHEETSTATUS", "UPDATETHUMBNAIL":
            let sheetInt: Int?
            switch value {
            case .int(let i): sheetInt = i
            case .real(let r): sheetInt = Int(r)
            default: sheetInt = nil
            }
            guard let sheetInt else { return "\(name) requires an integer value" }
            switch name {
            case "SSLOCATE":
                guard (0...1).contains(sheetInt) else { return "SSLOCATE requires 0 or 1" }
                SheetSetSysvars.sslocate = sheetInt
            case "SSMAUTOOPEN":
                guard (0...1).contains(sheetInt) else { return "SSMAUTOOPEN requires 0 or 1" }
                SheetSetSysvars.ssmAutoOpen = sheetInt
            case "SSMPOLLTIME":
                guard sheetInt >= 0 else { return "SSMPOLLTIME requires a non-negative interval" }
                SheetSetSysvars.ssmPollTime = sheetInt
            case "SSMSHEETSTATUS":
                guard (0...2).contains(sheetInt) else { return "SSMSHEETSTATUS requires 0, 1, or 2" }
                SheetSetSysvars.ssmSheetStatus = sheetInt
            default: // UPDATETHUMBNAIL
                guard sheetInt >= 0 else { return "UPDATETHUMBNAIL requires a non-negative value" }
                SheetSetSysvars.updateThumbnail = sheetInt
            }
            return nil
        case "LAYLOCKFADECTL":
            guard case let .int(i) = value, (0...90).contains(i) else {
                return "LAYLOCKFADECTL requires 0..90"
            }
            document.lockedLayerFadePercent = i
            document.markNeedsRegeneration()
            store(name, value)
            return nil
        case "TRANSPARENCYDISPLAY", "LWDISPLAY":
            guard case let .int(i) = value, (0...1).contains(i) else {
                return "\(name) requires 0 or 1"
            }
            if name == "TRANSPARENCYDISPLAY" {
                document.transparencyDisplayEnabled = (i != 0)
            } else {
                document.lineweightDisplayEnabled = (i != 0)
            }
            document.markNeedsRegeneration()
            store(name, value)
            return nil
        case "TEXTSTYLE":
            guard case let .string(style) = value else {
                return "TEXTSTYLE requires a style name string"
            }
            guard document.textStyles[style] != nil else {
                return "unknown text style \"\(style)\""
            }
            store(name, value)
            return nil
        case "GRIDMAJOR":
            guard case let .int(i) = value, (1...100).contains(i) else {
                return "GRIDMAJOR requires an integer 1..100"
            }
            store(name, value)
            return nil
        case "GRIDUNIT", "SNAPUNIT":
            guard let items = value.properList, items.count == 2,
                  let x = items[0].asDouble, let y = items[1].asDouble,
                  x > 0, y > 0, x.isFinite, y.isFinite else {
                return "\(name) requires a list of two positive numbers"
            }
            store(name, LispEntityAdapter.lispList([.real(x), .real(y)]))
            return nil
        case "DYNMODE":
            let intVal: Int?
            switch value {
            case .int(let i): intVal = i
            case .real(let r): intVal = Int(r)
            default: intVal = nil
            }
            guard let intVal, (-3...3).contains(intVal) else {
                return "DYNMODE requires an integer -3..3"
            }
            store(name, .int(intVal))
            return nil
        case "DYNPROMPT":
            guard case let .int(i) = value, (0...1).contains(i) else {
                return "DYNPROMPT requires 0 or 1"
            }
            store(name, .int(i))
            return nil
        case "DYNDIGRIP":
            guard case let .int(i) = value, (0...31).contains(i) else {
                return "DYNDIGRIP requires an integer 0..31"
            }
            store(name, .int(i))
            return nil
        case "DYNDIVIS", "DYNPIVIS":
            guard case let .int(i) = value, (0...2).contains(i) else {
                return "\(name) requires 0, 1, or 2"
            }
            store(name, .int(i))
            return nil
        case "DYNPIFORMAT", "DYNPICOORDS", "DYNTOOLTIPS":
            guard case let .int(i) = value, (0...1).contains(i) else {
                return "\(name) requires 0 or 1"
            }
            store(name, .int(i))
            return nil
        case "PLINEWID":
            let numeric: Double?
            switch value {
            case .real(let r): numeric = r
            case .int(let i): numeric = Double(i)
            default: numeric = nil
            }
            guard let numeric, numeric >= 0, numeric.isFinite else {
                return "PLINEWID requires a non-negative real number"
            }
            store(name, .real(numeric))
            return nil
        default:
            let known = lock.withLock { memory[name] != nil } || name == "LASTPOINT"
            guard known else { return nil } // Caller rejects unknown names.
            store(name, value)
            return nil
        }
    }

    private func store(_ name: String, _ value: LispValue) {
        lock.withLock { memory[name] = value }
    }

    // MARK: - Plot registry (UserSettings persistence)

    /// Snapshot the four registry plot sysvars for `UserSettings` saves.
    /// Order: PLOTOFFSET, PAPERUPDATE, PLOTROTMODE, PLOTTRANSPARENCYOVERRIDE.
    func plotRegistrySnapshot() -> (Int, Int, Int, Int) {
        lock.withLock {
            (intValue(memory["PLOTOFFSET"]) ?? 0,
             intValue(memory["PAPERUPDATE"]) ?? 0,
             intValue(memory["PLOTROTMODE"]) ?? 1,
             intValue(memory["PLOTTRANSPARENCYOVERRIDE"]) ?? 1)
        }
    }

    /// Seed the registry plot sysvars from persisted `UserSettings`.
    func applyPlotRegistry(offset: Int, update: Int, rotMode: Int, transparency: Int) {
        lock.withLock {
            memory["PLOTOFFSET"] = .int((0...1).contains(offset) ? offset : 0)
            memory["PAPERUPDATE"] = .int((0...1).contains(update) ? update : 0)
            memory["PLOTROTMODE"] = .int((0...2).contains(rotMode) ? rotMode : 1)
            memory["PLOTTRANSPARENCYOVERRIDE"] = .int((0...2).contains(transparency) ? transparency : 1)
        }
    }

    private func intValue(_ value: LispValue?) -> Int? {
        switch value {
        case .int(let i): return i
        case .real(let r): return Int(r)
        default: return nil
        }
    }

    private func numericReal(_ value: LispValue) -> Double? {
        switch value {
        case .real(let r): return r
        case .int(let i): return Double(i)
        default: return nil
        }
    }

    /// Validated write into the current dimension style's table row
    /// (Phase 2.1). Mirrors the LTSCALE set tail: mutate, regenerate,
    /// echo to memory. Like LTSCALE, style edits ride the snapshot stream
    /// rather than pushing their own undo entry.
    private func setDimensionStyleValue(
        _ name: String, document: CADDocument,
        apply: (inout CADDimensionStyle) -> Void
    ) -> String? {
        let key = document.resolvedDimensionStyleName(document.currentDimensionStyleName)
        var style = document.dimensionStyle(named: key)
        apply(&style)
        style.name = key
        document.dimensionStyles[key] = style
        document.markNeedsRegeneration()
        store(name, documentValue(for: name, document: document))
        return nil
    }

    private func documentValue(for name: String, document: CADDocument) -> LispValue {
        get(name, document: document, activeCommand: nil) ?? .int(0)
    }
}


