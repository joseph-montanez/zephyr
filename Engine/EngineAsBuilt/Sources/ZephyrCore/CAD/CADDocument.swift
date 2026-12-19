import Foundation

// =========================================================================
// MARK: - CADDocument
//
// The core CAD document model. Owns all layers, blocks, entities,
// constraints, and undo history for a single drawing.
//
// Supports:
//   - Layer management (add, remove, rename, reorder)
//   - Block definitions with geometry storage
//   - Entity CRUD with transform tracking
//   - Undo/Redo via snapshot-based history
//   - Snapshot capture for async regeneration
//   - Coordination with the dedicated entity spatial index
//   - Entity-level XData (extended data) overrides
//   - Collapsed text-spacing tracking (MText justification)

// =========================================================================
// MARK: - CADDocumentSnapshot
// =========================================================================

/// A Sendable, value-type snapshot of the full document state.
public struct CADDocumentSnapshot: Sendable {
    public let layers: [UUID: Layer]
    public let blocks: [UUID: CADBlock]
    public let entities: [UUID: CADEntity]
    public let constraints: [UUID: CADConstraint]
    public let solvedTransforms: [UUID: Transform3D]
    public let activeLayerID: UUID?
    public let unit: CADUnit
    public let textStyles: [String: CADTextStyle]
    public var textStyleFonts: [String: String] {
        Dictionary(textStyles.values.map { ($0.name, $0.fontFile) }, uniquingKeysWith: { first, _ in first })
    }
    public let dimensionStyles: [String: CADDimensionStyle]
    public let leaderStyles: [String: CADLeaderStyle]
    public let currentLeaderStyleName: String
    public let currentDimensionStyleName: String
    public let mlineStyles: [String: CADMlineStyle]
    public let currentMlineStyleName: String
    public let linetypePatterns: [String: [Double]]
    public let globalLineTypeScale: Double
    /// Paper-space linetype scale (AutoCAD PSLTSCALE sysvar). When 1
    /// (default), linetypes on viewport-projected copies scale with the
    /// viewport so dashes read the same size on paper. When 0, projected
    /// copies use the model linetype scale unchanged.
    public let paperSpaceLinetypeScale: Int
    /// Plot-style mode at snapshot time (PSTYLEMODE, 0 = .stb, 1 = .ctb).
    public let pstyleMode: Int
    public let autoContrastTrueColor: Bool
    public let pointDisplayMode: Int
    public let pointDisplaySize: Double
    public let fillMode: Bool
    public let dxfRoundTripPayload: DXFRoundTripPayload?
    /// Names of image assets currently referenced by entities (not the raw Data blobs).
    /// The actual `imageStore` lives on `CADDocument` and persists across undo/redo.
    public let imageAssetNames: Set<String>
    /// Xref fade percent at snapshot time (render-only).
    public let xrefFadePercent: Int
    /// Render-only layer display switches (lock fade, transparency and
    /// lineweight display) at snapshot time.
    public let layerDisplay: LayerDisplayOptions
    /// Referenced media definitions (ATTACH).
    public let imageDefinitions: [String: CADImageDefinition]
    public let pdfDefinitions: [String: CADPdfDefinition]
    /// Image asset names with pixels actually available at snapshot
    /// time (embedded store ∪ loaded media references). Names not in
    /// this set render as placeholder frames.
    public let availableImageAssetNames: Set<String>
    public let layoutSettings: CADLayoutSettings?
    public let plotSettings: CADPlotSettings?
    /// Per-entity isolation (ISOLATEOBJECTS/HIDEOBJECTS) at snapshot time.
    /// Render-only session state: restore paths ignore it, so undo/redo
    /// never changes isolation, and it is never persisted to DXF/EAB.
    public let isolatedHiddenHandles: Set<UUID>
    /// Named selection groups (GROUP/UNGROUP) at snapshot time.
    public let groups: [String: CADGroup]
    public let viewportOverrides: ViewportOverrideMap
    /// Sheet documents only: full viewport definitions (incl. OFF and
    /// locked). Snapshotted (undoable), persisted to DXF/EAB.
    public let storedViewportDefinitions: [DXFImporter.SheetViewport]
    public let layerStates: [String: LayerState]
    public let layerFilters: [String: LayerFilter]

    public init(
        layers: [UUID: Layer],
        blocks: [UUID: CADBlock],
        entities: [UUID: CADEntity],
        constraints: [UUID: CADConstraint],
        solvedTransforms: [UUID: Transform3D],
        activeLayerID: UUID?,
        unit: CADUnit,
        textStyles: [String: CADTextStyle],
        dimensionStyles: [String: CADDimensionStyle] = [:],
        leaderStyles: [String: CADLeaderStyle] = ["Standard": .standard],
        currentLeaderStyleName: String = "Standard",
        currentDimensionStyleName: String = "Standard",
        mlineStyles: [String: CADMlineStyle] = ["Standard": .standard],
        currentMlineStyleName: String = "Standard",
        linetypePatterns: [String: [Double]] = [:],
        globalLineTypeScale: Double = 1.0,
        paperSpaceLinetypeScale: Int = 1,
        pstyleMode: Int = 1,
        autoContrastTrueColor: Bool = true,
        pointDisplayMode: Int = 0,
        pointDisplaySize: Double = 0,
        fillMode: Bool = true,
        dxfRoundTripPayload: DXFRoundTripPayload? = nil,
        imageAssetNames: Set<String> = [],
        xrefFadePercent: Int = 50,
        layerDisplay: LayerDisplayOptions = .default,
        imageDefinitions: [String: CADImageDefinition] = [:],
        pdfDefinitions: [String: CADPdfDefinition] = [:],
        availableImageAssetNames: Set<String> = [],
        layoutSettings: CADLayoutSettings? = nil,
        plotSettings: CADPlotSettings? = nil,
        isolatedHiddenHandles: Set<UUID> = [],
        groups: [String: CADGroup] = [:],
        viewportOverrides: ViewportOverrideMap = [:],
        storedViewportDefinitions: [DXFImporter.SheetViewport] = [],
        layerStates: [String: LayerState] = [:],
        layerFilters: [String: LayerFilter] = [:]
    ) {
        self.groups = groups
        self.viewportOverrides = viewportOverrides
        self.storedViewportDefinitions = storedViewportDefinitions
        self.layerStates = layerStates
        self.layerFilters = layerFilters
        self.isolatedHiddenHandles = isolatedHiddenHandles
        self.layoutSettings = layoutSettings
        self.plotSettings = plotSettings
        self.xrefFadePercent = xrefFadePercent
        self.layerDisplay = layerDisplay
        self.imageDefinitions = imageDefinitions
        self.pdfDefinitions = pdfDefinitions
        self.availableImageAssetNames = availableImageAssetNames
        self.layers = layers
        self.blocks = blocks
        self.entities = entities
        self.constraints = constraints
        self.solvedTransforms = solvedTransforms
        self.activeLayerID = activeLayerID
        self.unit = unit
        self.textStyles = textStyles
        self.dimensionStyles = dimensionStyles.isEmpty ? ["Standard": .default] : dimensionStyles
        self.leaderStyles = leaderStyles.isEmpty ? ["Standard": .standard] : leaderStyles
        self.currentLeaderStyleName = currentLeaderStyleName
        self.currentDimensionStyleName = currentDimensionStyleName
        self.mlineStyles = mlineStyles.isEmpty ? ["Standard": .standard] : mlineStyles
        self.currentMlineStyleName = currentMlineStyleName
        self.linetypePatterns = linetypePatterns
        self.globalLineTypeScale = globalLineTypeScale
        self.paperSpaceLinetypeScale = paperSpaceLinetypeScale
        self.pstyleMode = (pstyleMode == 0) ? 0 : 1
        self.autoContrastTrueColor = autoContrastTrueColor
        self.pointDisplayMode = pointDisplayMode
        self.pointDisplaySize = pointDisplaySize
        self.fillMode = fillMode
        self.dxfRoundTripPayload = dxfRoundTripPayload
        self.imageAssetNames = imageAssetNames
    }

    public init(
        layers: [UUID: Layer],
        blocks: [UUID: CADBlock],
        entities: [UUID: CADEntity],
        constraints: [UUID: CADConstraint],
        solvedTransforms: [UUID: Transform3D],
        activeLayerID: UUID?,
        unit: CADUnit,
        textStyleFonts: [String: String],
        dimensionStyles: [String: CADDimensionStyle] = [:],
        leaderStyles: [String: CADLeaderStyle] = ["Standard": .standard],
        currentLeaderStyleName: String = "Standard",
        currentDimensionStyleName: String = "Standard",
        linetypePatterns: [String: [Double]] = [:],
        globalLineTypeScale: Double = 1.0,
        paperSpaceLinetypeScale: Int = 1,
        pstyleMode: Int = 1,
        autoContrastTrueColor: Bool = true,
        pointDisplayMode: Int = 0,
        pointDisplaySize: Double = 0,
        fillMode: Bool = true,
        dxfRoundTripPayload: DXFRoundTripPayload? = nil,
        imageAssetNames: Set<String> = [],
        layoutSettings: CADLayoutSettings? = nil,
        plotSettings: CADPlotSettings? = nil
    ) {
        let styles = Dictionary(uniqueKeysWithValues: textStyleFonts.map { name, font in
            (name, CADTextStyle(name: name, fontFile: font).normalized)
        })
        self.init(
            layers: layers,
            blocks: blocks,
            entities: entities,
            constraints: constraints,
            solvedTransforms: solvedTransforms,
            activeLayerID: activeLayerID,
            unit: unit,
            textStyles: styles.isEmpty ? ["Standard": .standard] : styles,
            dimensionStyles: dimensionStyles,
            leaderStyles: leaderStyles,
            currentLeaderStyleName: currentLeaderStyleName,
            currentDimensionStyleName: currentDimensionStyleName,
            linetypePatterns: linetypePatterns,
            globalLineTypeScale: globalLineTypeScale,
            paperSpaceLinetypeScale: paperSpaceLinetypeScale,
            pstyleMode: pstyleMode,
            autoContrastTrueColor: autoContrastTrueColor,
            pointDisplayMode: pointDisplayMode,
            pointDisplaySize: pointDisplaySize,
            fillMode: fillMode,
            dxfRoundTripPayload: dxfRoundTripPayload,
            imageAssetNames: imageAssetNames,
            layoutSettings: layoutSettings,
            plotSettings: plotSettings)
    }
}

// =========================================================================
// MARK: - CADLayoutSettings
// =========================================================================

public struct CADLayoutSettings: Sendable, Equatable {
    public var paperName: String?
    public var paperWidthMM: Double
    public var paperHeightMM: Double
    public var marginLM: Double
    public var marginBM: Double
    public var marginRM: Double
    public var marginTM: Double
    public var plotPaperUnits: Int // 0 = inches, 1 = mm, 2 = pixels
    public var plotRotation: Int

    public init(
        paperName: String? = nil,
        paperWidthMM: Double,
        paperHeightMM: Double,
        marginLM: Double = 0,
        marginBM: Double = 0,
        marginRM: Double = 0,
        marginTM: Double = 0,
        plotPaperUnits: Int = 0,
        plotRotation: Int = 0
    ) {
        self.paperName = paperName
        self.paperWidthMM = paperWidthMM
        self.paperHeightMM = paperHeightMM
        self.marginLM = marginLM
        self.marginBM = marginBM
        self.marginRM = marginRM
        self.marginTM = marginTM
        self.plotPaperUnits = plotPaperUnits
        self.plotRotation = plotRotation
    }
}

// =========================================================================
// MARK: - SaveDocumentSnapshot
// =========================================================================

/// A Sendable snapshot of a single drawing view for background save.
/// Includes the CADDocumentSnapshot plus referenced image assets (raw Data).
public struct SaveDocumentSnapshot: Sendable {
    public let viewName: String
    public let viewKind: DXFDrawingViewKind
    public let cameraState: CameraState
    public let docSnapshot: CADDocumentSnapshot
    public let imageAssets: [String: CADImageAsset]
    /// Folder of the document's file at snapshot time (xref resolution
    /// fallback stored in EAB; nil for never-saved documents).
    public let sourceFolderPath: String?
    /// Xref blocks unloaded at snapshot time (EAB persistence).
    public let unloadedXrefHandles: Set<UUID>

    public init(viewName: String, viewKind: DXFDrawingViewKind,
                cameraState: CameraState, docSnapshot: CADDocumentSnapshot,
                imageAssets: [String: CADImageAsset],
                sourceFolderPath: String? = nil,
                unloadedXrefHandles: Set<UUID> = []) {
        self.viewName = viewName
        self.viewKind = viewKind
        self.cameraState = cameraState
        self.docSnapshot = docSnapshot
        self.imageAssets = imageAssets
        self.sourceFolderPath = sourceFolderPath
        self.unloadedXrefHandles = unloadedXrefHandles
    }
}

/// A Sendable snapshot of an entire tab for background save.
/// Captured synchronously on MainActor, then passed to a detached task.
public struct SaveTabSnapshot: Sendable {
    public let tabID: UUID
    public let drawingViews: [SaveDocumentSnapshot]
    public let fileURL: URL?
    public let displayName: String
    /// Drawing-scoped named page setups (ACAD_PLOTSETTINGS) at snapshot time.
    public let namedPageSetups: [CADNamedPageSetup]
    /// Drawing custom scale factors at snapshot time.
    public let customScaleFactors: [Double]
    /// The active view's editRevision at the moment the snapshot was taken.
    /// Kept for compatibility with single-view callers.
    public let editRevision: UInt64
    /// Each drawing view's editRevision at the moment the snapshot was taken.
    /// Used to avoid clearing edits made while a background save is in flight.
    public let viewEditRevisions: [UInt64]
    /// File format version for the exporter to embed in output.
    public let formatVersion: UInt32
    /// Application version string.
    public let appVersion: String
    public let activeViewIndex: Int

    public init(tabID: UUID, drawingViews: [SaveDocumentSnapshot], fileURL: URL?,
                displayName: String, editRevision: UInt64,
                viewEditRevisions: [UInt64] = [],
                formatVersion: UInt32, appVersion: String,
                activeViewIndex: Int = 0,
                namedPageSetups: [CADNamedPageSetup] = [],
                customScaleFactors: [Double] = []) {
        self.tabID = tabID
        self.drawingViews = drawingViews
        self.fileURL = fileURL
        self.displayName = displayName
        self.editRevision = editRevision
        self.viewEditRevisions = viewEditRevisions
        self.formatVersion = formatVersion
        self.appVersion = appVersion
        self.activeViewIndex = activeViewIndex
        self.namedPageSetups = namedPageSetups
        self.customScaleFactors = customScaleFactors
    }
}

// =========================================================================
// MARK: - UndoManager
// =========================================================================

public final class UndoManager {
    private var undoStack: [CADDocumentSnapshot] = []
    private var redoStack: [CADDocumentSnapshot] = []

    // UNDO Begin/End group state (see LispUndoGroups.swift). Depth > 0
    // means pushes coalesce; the pending snapshot is the pre-group state.
    var _undoGroupDepth: Int = 0
    var _pendingGroupSnapshot: CADDocumentSnapshot?

    /// Serializes all stack/group state. Recursive: group methods nest
    /// (end → push, backTo → end/pop). Needed because Lisp evaluation
    /// runs off the main thread while the UI reads depth and the user
    /// can undo concurrently.
    let undoLock = NSRecursiveLock()

    public var maxDepth: Int = 256

    public init() {}

    public func pushUndo(_ snapshot: CADDocumentSnapshot) {
        undoLock.withLock {
            undoStack.append(snapshot)
            if maxDepth > 0, undoStack.count > maxDepth {
                undoStack.removeFirst()
            }
            redoStack.removeAll()
        }
    }

    public func popUndo(currentSnapshot: CADDocumentSnapshot) -> CADDocumentSnapshot? {
        undoLock.withLock {
            guard !undoStack.isEmpty else { return nil }
            redoStack.append(currentSnapshot)
            return undoStack.removeLast()
        }
    }

    public func popRedo(currentSnapshot: CADDocumentSnapshot) -> CADDocumentSnapshot? {
        undoLock.withLock {
            guard !redoStack.isEmpty else { return nil }
            undoStack.append(currentSnapshot)
            return redoStack.removeLast()
        }
    }

    public var canUndo: Bool { undoLock.withLock { !undoStack.isEmpty } }
    public var canRedo: Bool { undoLock.withLock { !redoStack.isEmpty } }

    public var undoDepth: Int { undoLock.withLock { undoStack.count } }
    public var redoDepth: Int { undoLock.withLock { redoStack.count } }
}

// =========================================================================
// MARK: - CADDocument
// =========================================================================

private struct CADRenderBoundsAccumulator {
    var minX = Double.infinity
    var minY = Double.infinity
    var minZ = Double.infinity
    var maxX = -Double.infinity
    var maxY = -Double.infinity
    var maxZ = -Double.infinity
    var hasPoints = false

    mutating func include(_ point: Vector3) {
        guard point.x.isFinite, point.y.isFinite, point.z.isFinite else { return }
        hasPoints = true
        minX = min(minX, point.x)
        minY = min(minY, point.y)
        minZ = min(minZ, point.z)
        maxX = max(maxX, point.x)
        maxY = max(maxY, point.y)
        maxZ = max(maxZ, point.z)
    }

    mutating func include(contentsOf points: [Vector3]) {
        for point in points { include(point) }
    }

    var boundingBox: BoundingBox3D? {
        guard hasPoints else { return nil }
        return BoundingBox3D(
            min: Vector3(x: minX, y: minY, z: minZ),
            max: Vector3(x: maxX, y: maxY, z: maxZ))
    }
}

public final class CADDocument {
    /// Recursive lock to serialize document mutations and snapshot/render reads
    /// across background evaluation tasks and the main render loop.
    public let documentLock = NSRecursiveLock()

    // MARK: Tables

    private var layerTable: [UUID: Layer] = [:] {
        didSet { cachedLayersByUpper = nil }
    }
    private var cachedLayersByUpper: [String: Layer]?
    /// Cached `renderableWorldBoundingBox` results, keyed by
    /// `renderRevision`. Every bounds-affecting mutation path bumps the
    /// revision (`markEdited`/`markNeedsRegeneration`); live-drag
    /// transforms intentionally skip it, but no bounds caller runs
    /// mid-drag (regen launch and zoom-extents only).
    private var cachedVisibleBoundsRevision: UInt64 = 0
    private var cachedAllBoundsRevision: UInt64 = 0
    private var cachedVisibleBounds: BoundingBox3D?
    private var cachedVisibleBoundsValid = false
    private var cachedAllBounds: BoundingBox3D?
    private var cachedAllBoundsValid = false
    private var blockTable: [UUID: CADBlock] = [:]
    private var entityRegistry: [UUID: CADEntity] = [:]
    private var constraintTable: [UUID: CADConstraint] = [:]

    public var activeLayerID: UUID?

    /// Drawing base unit. Saved/loaded in EAB; used by DXF exporter for $INSUNITS.
    public var unit: CADUnit = .millimeter

    /// Solved transforms from the constraint solver (nil = not yet solved).
    /// Keyed by entity handle. These are world-space transforms produced by the solver.
    public var solvedTransforms: [UUID: Transform3D] = [:]

    /// Text styles keyed by their drawing-visible names.
    public var textStyles: [String: CADTextStyle] = ["Standard": .standard]

    /// Compatibility bridge for existing font-resolution and export code.
    public var textStyleFonts: [String: String] {
        get {
            Dictionary(textStyles.values.map { ($0.name, $0.fontFile) }, uniquingKeysWith: { first, _ in first })
        }
        set {
            var rebuilt: [String: CADTextStyle] = [:]
            for (name, font) in newValue {
                let existing = textStyle(named: name)
                var style = existing ?? CADTextStyle(name: name)
                style.name = name
                style.fontFile = font
                let normalized = style.normalized
                if !normalized.name.isEmpty { rebuilt[normalized.name] = normalized }
            }
            if rebuilt.keys.contains(where: { $0.caseInsensitiveCompare("Standard") == .orderedSame }) == false {
                rebuilt["Standard"] = .standard
            }
            textStyles = rebuilt
        }
    }
    
    /// Map of dimension style name -> CADDimensionStyle
    public var dimensionStyles: [String: CADDimensionStyle] = ["Standard": .default]

    /// Referenced image definitions (DXF IMAGEDEF), keyed by name.
    /// Document data: part of undo snapshots and saves; decoded
    /// pixels live in the per-tab MediaReferenceStore.
    public var imageDefinitions: [String: CADImageDefinition] = [:]

    /// Referenced PDF-page definitions (DXF PDFDEFINITION), keyed by name.
    public var pdfDefinitions: [String: CADPdfDefinition] = [:]

    /// Named multileader styles and the active style used by new leaders.
    public var leaderStyles: [String: CADLeaderStyle] = ["Standard": .standard]
    public var currentLeaderStyleName: String = "Standard"
    public var currentDimensionStyleName: String = "Standard"

    /// DXF linetype dash pattern definitions (e.g. "DASHED" -> [10.0, 5.0]).
    /// Key is the uppercased linetype name. Saved/loaded in EAB for accurate round-trip.
    public var linetypePatterns: [String: [Double]] = [:]

    /// Global linetype scale factor (AutoCAD LTSCALE sysvar). Multiplies all entity linetype scales.
    public var globalLineTypeScale: Double = 1.0 {
        didSet { markNeedsRegeneration() }
    }

    /// Paper-space linetype scale (AutoCAD PSLTSCALE sysvar, 0 or 1).
    /// Applies to viewport-projected copies in sheet views; see
    /// `paperLinetypeMultiplier`. Persisted in DXF ($PSLTSCALE) and EAB.
    public var paperSpaceLinetypeScale: Int = 1 {
        didSet { markNeedsRegeneration() }
    }

    /// Plot-style mode (AutoCAD PSTYLEMODE sysvar, read-only). 0 = named
    /// plot styles (.stb), 1 = color-dependent (.ctb). Persisted in DXF
    /// ($PSTYLEMODE) and EAB. Render-only invalidation like PSLTSCALE.
    public var pstyleMode: Int = 1 {
        didSet { markNeedsRegeneration() }
    }

    /// PSLTSCALE multiplier for one entity's linetype scale. Projected
    /// model copies in a sheet view scale with their viewport
    /// (paperHeight / viewHeight) when `psltscale == 1`, so dashes read
    /// the same size on paper at any viewport zoom. Native paper geometry
    /// and model-space entities are unaffected (multiplier 1).
    public static func paperLinetypeMultiplier(for entity: CADEntity, psltscale: Int) -> Double {
        guard psltscale == 1, entity.isViewportProjected else { return 1 }
        func num(_ key: String) -> Double? {
            switch entity.xdata[key] {
            case .double(let v): return v
            case .int(let v): return Double(v)
            default: return nil
            }
        }
        guard let paperH = num("dxf.viewport.paperHeight"),
              let viewH = num("dxf.viewport.viewHeight"),
              viewH > 1e-9, paperH.isFinite else { return 1 }
        let scale = paperH / viewH
        return scale.isFinite && scale > 1e-9 ? scale : 1
    }

    /// When true (default), true colors (gradients, explicit 24-bit RGB values) are adjusted
    /// by the viewport auto-contrast guard just like ACI colors.
    /// When false, true colors render in their exact RGB values without auto-contrast clamp,
    /// while AutoCAD Color Index (ACI) colors retain auto-contrast.
    public var autoContrastTrueColor: Bool = true {
        didSet { markNeedsRegeneration() }
    }

    /// Raw DXF classes/objects retained for lossless round-trip of native entities.
    public var dxfRoundTripPayload: DXFRoundTripPayload?
    public var layoutSettings: CADLayoutSettings? = nil

    /// Full plot settings for this view (paper + device/scale/flags).
    /// The importer keeps it in sync with `layoutSettings` from the same
    /// DXF layout entry; both persist in EAB. Nil means writer defaults.
    public var plotSettings: CADPlotSettings? = nil

    /// Folder of the file this document was loaded from, as recorded in
    /// the EAB xrefs section — a resolution fallback for relative xref
    /// paths when the live file location is unknown (autosave recovery).
    public var xrefSourceFolder: String?

    /// Xref block handles that were unloaded when the EAB file was
    /// written; consumed by the runtime store on document open.
    public var eabUnloadedXrefHandles: Set<UUID> = []

    /// Per-tab xref runtime store (load status + shadow geometry),
    /// assigned by TabManager so all view documents in a tab share one.
    /// Never snapshotted.
    public var xrefRuntimeStore: XrefRuntimeStore?

    /// Per-tab referenced-media runtime state (set by TabManager).
    public var mediaRuntimeStore: MediaReferenceStore?

    /// Embedded assets plus loaded referenced-media assets — what the
    /// renderer may draw. Runtime assets never enter `imageStore`,
    /// so saves and undo stay free of referenced pixels.
    public var effectiveImageStore: [String: CADImageAsset] {
        guard let mediaRuntimeStore else { return imageStore }
        let loaded = mediaRuntimeStore.loadedAssets()
        guard !loaded.isEmpty else { return imageStore }
        return imageStore.merging(loaded) { _, runtime in runtime }
    }

    /// Xref display fade percent (XDWGFADECTL): 0 = off, 90 = max.
    /// Display only; carried into render snapshots.
    public var xrefFadePercent: Int = 50 {
        didSet { xrefFadePercent = max(0, min(90, xrefFadePercent)) }
    }

    /// Display precision for inquiry output (LUPREC/AUPREC sysvars, live
    /// through LispVarStore like LTSCALE). Session state, not snapshotted:
    /// precision changes are never undoable, matching AutoCAD.
    /// Locked-layer fade percent (AutoCAD LAYLOCKFADECTL, 0...90, default 50).
    /// Locked layers still draw, pick, and snap; their pixels dim by this
    /// amount via the render snapshot. Display-only session state: carried
    /// into snapshots, never persisted, never undoable.
    public var lockedLayerFadePercent: Int = 50 {
        didSet {
            lockedLayerFadePercent = max(0, min(90, lockedLayerFadePercent))
            markNeedsRegeneration()
        }
    }

    /// Transparency display (AutoCAD TRANSPARENCYDISPLAY). When false, layer
    /// and entity transparency render opaque. Screen only; plotting honors
    /// its own transparency flag.
    public var transparencyDisplayEnabled: Bool = true {
        didSet { markNeedsRegeneration() }
    }

    /// Lineweight display (AutoCAD LWDISPLAY). When false, geometry renders
    /// hairline (0.0 mm). Screen only; plotting honors PrintLineweights.
    public var lineweightDisplayEnabled: Bool = true {
        didSet { markNeedsRegeneration() }
    }

    public var lengthPrecision: Int = 4 {
        didSet { lengthPrecision = max(0, min(8, lengthPrecision)) }
    }

    /// SELECTSIMILARMODE bitmask (type 1, layer 2, color 4, linetype 8,
    /// lineweight 16, name 128; default 130 = layer+name like AutoCAD).
    /// Session state, not snapshotted.
    public var selectSimilarMode: Int = EntityFilter.defaultMode

    /// Named selection groups (GROUP/UNGROUP), keyed by group name.
    /// Model data: snapshotted (undoable), persisted to DXF/EAB.
    public var groups: [String: CADGroup] = [:]
        /// Per-viewport layer deltas (Phase 3): viewport stable key -> layer-handle string -> override.
    /// Sheet documents only; snapshotted (undoable), persisted to DXF/EAB. See CADViewportOverrides.
    public var viewportLayerOverrides: ViewportOverrideMap = [:]

    /// Full floating-viewport definitions for sheet documents.
    /// Includes OFF (status 0) and locked viewports that project no
    /// geometry and therefore leave no xdata trace. Snapshotted
    /// (undoable), persisted to DXF (native VIEWPORT + XDATA) and EAB.
    public var storedViewportDefinitions: [DXFImporter.SheetViewport] = []

    /// PICKSTYLE (0 = none, 1 = group select, 2 = associative hatch
    /// select, 3 = both; default 1 like AutoCAD). Bit 0 drives group
    /// expansion in `selectionExpansion(for:)`; bit 1 is reserved until
    /// associative hatches land. Session state, not snapshotted.
    public var pickStyle: Int = 1

    /// Insertion base point (BASE, DXF $INSBASE). Session state like a
    /// sysvar, never undoable; round-tripped via DXF HEADER and EAB
    /// metadata (custom bytes).
    public var insertionBase: Vector3 = .zero
    /// Live planar UCS for the view that owns this document (session-only).
    public var ucsState: UCSViewState = .world
    public var anglePrecision: Int = 0 {
        didSet { anglePrecision = max(0, min(8, anglePrecision)) }
    }

    /// Point display style/size (PDMODE/PDSIZE sysvars, live through
    /// LispVarStore like LTSCALE). Session state, not snapshotted:
    /// style changes retessellate but are never undoable, matching AutoCAD.
    /// PDMODE base: 0 dot, 1 none, 2 plus, 3 X, 4 tick; +32 circle,
    /// +64 square around the glyph.
    public var pointDisplayMode: Int = 0 {
        didSet {
            if !Self.isValidPointDisplayMode(pointDisplayMode) {
                pointDisplayMode = oldValue
                return
            }
            markNeedsRegeneration()
        }
    }
    public var pointDisplaySize: Double = 0 {
        didSet { markNeedsRegeneration() }
    }

    public static func isValidPointDisplayMode(_ v: Int) -> Bool {
        guard v >= 0 else { return false }
        let base = v % 32
        let extra = v - base
        return (0...4).contains(base) && [0, 32, 64, 96].contains(extra)
    }

    /// Fill display (FILLMODE sysvar, live through LispVarStore).
    /// Wide polylines and hatches render filled when true.
    public var fillMode: Bool = true {
        didSet { markNeedsRegeneration() }
    }

    /// Last inquiry results (AREA/PERIMETER/LASTPOINT sysvars, live reads).
    /// Written by DIST/AREA/ID; session state, not snapshotted.
    public var lastArea: Double = 0
    public var lastPerimeter: Double = 0
    public var lastPoint: Vector3?

    /// Endpoint + end tangent of the last drawn line/polyline/arc segment,
    /// written by LINE/PLINE/ARC on finalize and consumed by ARC's
    /// press-Enter-at-first-prompt tangent continuation. Session state like
    /// the inquiry results above.
    public var lastDrawnEndpointTangent: (point: Vector3, tangent: Vector3)?

    /// Open-time file identity for FIELD evaluation ($FILENAME/$TABNAME).
    /// Recorded by `finalizeOpen`; session state, never undoable or persisted.
    public var sourceFileName: String?
    public var layoutName: String?

    /// Records open-time identity and refreshes every FIELD expression.
    /// Called by the file-open funnels (DXF + EAB); returns refreshed count.
    @discardableResult
    public func finalizeOpen(sourceFileName: String?, layoutName: String?) -> Int {
        self.sourceFileName = sourceFileName
        self.layoutName = layoutName
        return evaluateFields()
    }

    /// Re-evaluates every `field.expr` carrier in one undo entry.
    /// Unresolvable expressions keep their last text.
    @discardableResult
    public func evaluateFields() -> Int {
        var staged: [(UUID, CADEntity)] = []
        for entity in allEntities {
            guard case .string(let expr) = entity.xdata[FieldEval.exprKey],
                  let value = FieldEval.evaluate(expr, in: self),
                  var geom = entity.localGeometry else {
                continue
            }
            var changed = false
            for i in 0..<geom.count {
                guard case .text(
                    let pos, let current, let height, let rotation, let style,
                    let alignH, let alignV, let mtextWidth, let color) = geom[i] else {
                    continue
                }
                if current == value { continue }
                geom[i] = .text(
                    position: pos, text: value, height: height, rotation: rotation,
                    style: style, alignH: alignH, alignV: alignV,
                    mtextWidth: mtextWidth, color: color)
                changed = true
                break
            }
            guard changed else { continue }
            var updated = entity
            updated.localGeometry = geom
            updated.xdata["dxf.text"] = .string(value)
            staged.append((entity.handle, updated))
        }
        guard !staged.isEmpty else { return 0 }
        return documentLock.withLock {
            let before = snapshot()
            for (handle, updated) in staged {
                guard entityRegistry[handle] != nil else { continue }
                updateEntityLive(updated)
            }
            invalidateEntityGrid()
            pushUndo(before)
            return staged.count
        }
    }

    /// Bumped whenever rendering must refresh, including non-dirty
    /// changes (xref load/unload/reload, fade). Secondary render
    /// contexts (floated windows, split panes) compare against this —
    /// `editRevision` alone misses non-edit invalidation.
    public private(set) var renderRevision: UInt64 = 0

    /// Image asset store keyed by sha256 hex name. Multiple entities can reference
    /// the same asset. Persists across undo/redo boundaries (snapshots only store
    /// `imageAssetNames: Set<String>`, not the raw data blobs).
    public var imageStore: [String: CADImageAsset] = [:]

    /// Add or overwrite an image asset. No-op if the asset already exists.
    /// Returns the asset name (sha256) for use in primitives.
    @discardableResult
    public func addImageAsset(_ asset: CADImageAsset) -> String {
        if imageStore[asset.name] == nil {
            imageStore[asset.name] = asset
        }
        return asset.name
    }

    /// Prune image assets that are no longer referenced by any entity.
    /// Called after restore(from:) to clean up GC'd references.
    public func pruneUnreferencedImageAssets() {
        guard !imageStore.isEmpty else { return }
        var referenced = Set<String>()
        for entity in entityRegistry.values {
            if let geom = entity.localGeometry {
                for prim in geom {
                    if case .image(_, _, _, let name, _, _) = prim {
                        referenced.insert(name)
                    }
                }
            }
            // Also check block definitions that reference images
            if let bid = entity.blockID, let block = blockTable[bid] {
                for prim in block.geometry {
                    if case .image(_, _, _, let name, _, _) = prim {
                        referenced.insert(name)
                    }
                }
            }
        }
        // Check all block definitions even if not referenced by entities
        for block in blockTable.values {
            for prim in block.geometry {
                if case .image(_, _, _, let name, _, _) = prim {
                    referenced.insert(name)
                }
            }
        }
        imageStore = imageStore.filter { referenced.contains($0.key) }
    }

    // MARK: Entity Spatial Index

    /// Derived broad-phase cache used by hit testing and ray casting.
    ///
    /// The document remains responsible for deciding when geometry changes
    /// invalidate the cache; `CADEntitySpatialIndex` owns the grid mechanics.
    private let entitySpatialIndex = CADEntitySpatialIndex()

    /// Whether the broad-phase entity index currently represents this document.
    public var entityGridBuilt: Bool { documentLock.withLock { entitySpatialIndex.isBuilt } }

    /// Invalidate the entity spatial grid. Call after any entity transform mutation,
    /// undo/redo, or bulk import. The grid will be rebuilt on the next hit-test demand.
    ///
    /// IMPORTANT: this is deliberately decoupled from `isDirty`. Marking the document dirty
    /// for a non-geometric reason (xdata, layer assignment, visibility) must NOT throw away
    /// the grid — otherwise the next hover pays for a full 153k rebuild + full scan.
    public func invalidateEntityGrid() {
        documentLock.withLock { entitySpatialIndex.invalidate() }
    }

    /// Rebuild the entity spatial grid from current entity world bounding boxes.
    /// Uses the same cell-size heuristic as GeometryManager.
    public func rebuildEntityGrid() {
        documentLock.withLock {
            entitySpatialIndex.rebuild(from: entityRegistry.values)
        }
    }

    /// Returns entity handles potentially visible in the given world-space AABB.
    /// Uses the spatial grid if built; returns nil to signal caller to fall back to full scan.
    public func entityHandlesInWorldRect(
        minX: Double, minY: Double,
        maxX: Double, maxY: Double
    ) -> [UUID]? {
        return documentLock.withLock {
            entitySpatialIndex.handles(
                inWorldRectMinX: minX,
                minY: minY,
                maxX: maxX,
                maxY: maxY)
        }
    }

    /// Returns entity handles along a ray using DDA grid traversal (broad-phase for raycasting).
    /// Walks the uniform spatial grid along the ray direction, collecting unique handles from
    /// every cell the ray passes through up to `maxDistance` world units.
    /// - Parameters:
    ///   - rayOrigin: World-space starting point.
    ///   - rayDir: Direction vector (normalized internally, safe to pass unnormalized).
    ///   - maxDistance: Maximum traversal distance in world units.
    /// - Returns: Deduplicated list of candidate entity handles, or nil if the grid is not built.
    ///   Callers should fall back to a full scan when nil is returned.
    public func entityHandlesAlongRay(
        rayOrigin: Vector3, rayDir: Vector3, maxDistance: Double = 100_000
    ) -> [UUID]? {
        return documentLock.withLock {
            if !entityGridBuilt {
                if entityRegistry.count > 1 {
                    rebuildEntityGrid()
                }
                guard entityGridBuilt else { return nil }
            }
            return entitySpatialIndex.handles(
                alongRayFrom: rayOrigin,
                direction: rayDir,
                maxDistance: maxDistance)
        }
    }

    // MARK: Undo

    public let undoManager = UndoManager()

    // MARK: - Revision Tracking (replaces `isDirty`)

    /// Monotonically incremented on every state mutation that should be persisted.
    public internal(set) var editRevision: UInt64 = 0
    /// Set to `editRevision` on successful manual save.
    public internal(set) var savedRevision: UInt64 = 0
    /// True when geometry/visual state needs regeneration.
    public internal(set) var needsRegeneration: Bool = false

    /// True when the document has unsaved changes (tab asterisk, autosave trigger).
    public var hasUnsavedChanges: Bool { editRevision != savedRevision }

    /// Call whenever the document changes in a way that should be persisted.
    /// - Parameter regenerate: If true (default), also marks the document for regeneration.
    public func markEdited(regenerate: Bool = true) {
        documentLock.withLock {
            editRevision &+= 1
            renderRevision &+= 1
            if regenerate { needsRegeneration = true }
        }
    }

    /// Call for render/cache-only invalidation (palette change, theme toggle).
    public func markNeedsRegeneration() {
        documentLock.withLock {
            renderRevision &+= 1
            needsRegeneration = true
        }
    }

    /// Call on successful manual save, passing the revision captured in the save snapshot.
    /// - Parameter revision: The `editRevision` value from the snapshot, NOT the live value.
    public func markSaved(upTo revision: UInt64) {
        savedRevision = revision
    }

    public init() {
        textStyles = ["Standard": .standard]
    }

    // MARK: - Text Style Operations

    // MARK: - Referenced media definitions (ATTACH)

    public func imageDefinition(named name: String) -> CADImageDefinition? {
        if let exact = imageDefinitions[name] { return exact }
        return imageDefinitions.values.first {
            $0.name.caseInsensitiveCompare(name) == .orderedSame
        }
    }

    public func pdfDefinition(named name: String) -> CADPdfDefinition? {
        if let exact = pdfDefinitions[name] { return exact }
        return pdfDefinitions.values.first {
            $0.name.caseInsensitiveCompare(name) == .orderedSame
        }
    }

    /// True when `name` is a referenced-media definition (image or PDF),
    /// as opposed to an embedded image asset in `imageStore`.
    public func isMediaReferenceName(_ name: String) -> Bool {
        imageDefinition(named: name) != nil || pdfDefinition(named: name) != nil
    }

    public func importMediaDefinitions(
        image: [CADImageDefinition], pdf: [CADPdfDefinition]
    ) {
        for def in image where !def.name.isEmpty { imageDefinitions[def.name] = def }
        for def in pdf where !def.name.isEmpty { pdfDefinitions[def.name] = def }
    }

    /// Count entities (model space, incl. block contents one level) whose
    /// image primitives reference `name`.
    public func mediaInstanceCount(forName name: String) -> Int {
        var count = 0
        func scan(_ geometry: [CADPrimitive]?) {
            guard let geometry else { return }
            for prim in geometry where prim.imageReferenceName == name { count += 1 }
        }
        for entity in allEntities { scan(entity.localGeometry) }
        return count
    }

    public func textStyle(named name: String?) -> CADTextStyle? {
        guard let name else { return nil }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let exact = textStyles[trimmed] { return exact }
        return textStyles.values.first { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }
    }

    public func resolvedTextStyleName(_ name: String?) -> String {
        if let style = textStyle(named: name) { return style.name }
        return textStyle(named: "Standard")?.name ?? "Standard"
    }

    public func effectiveTextHeight(styleName: String?, localHeight: Double) -> Double {
        let style = textStyle(named: styleName) ?? textStyle(named: "Standard") ?? .standard
        return style.fixedHeight > 0 ? style.fixedHeight : localHeight
    }

    public func applyTextStyle(_ style: CADTextStyle, replacing oldName: String? = nil) -> Bool {
        let normalized = style.normalized
        guard !normalized.name.isEmpty else { return false }
        if let oldName,
           oldName.caseInsensitiveCompare("Standard") == .orderedSame,
           normalized.name.caseInsensitiveCompare("Standard") != .orderedSame {
            return false
        }
        if textStyles.values.contains(where: {
            $0.name.caseInsensitiveCompare(normalized.name) == .orderedSame
                && $0.name.caseInsensitiveCompare(oldName ?? normalized.name) != .orderedSame
        }) {
            return false
        }

        let previousName = oldName.flatMap { textStyle(named: $0)?.name }
        pushUndo()
        if let previousName, previousName.caseInsensitiveCompare(normalized.name) != .orderedSame {
            textStyles.removeValue(forKey: previousName)
            rewriteTextStyleReferences(from: previousName, to: normalized.name)
        }
        textStyles[normalized.name] = normalized
        markEdited(regenerate: true)
        invalidateEntityGrid()
        return true
    }

    public func deleteTextStyle(named name: String) -> Bool {
        guard let existing = textStyle(named: name),
              existing.name.caseInsensitiveCompare("Standard") != .orderedSame else { return false }
        pushUndo()
        textStyles.removeValue(forKey: existing.name)
        rewriteTextStyleReferences(from: existing.name, to: resolvedTextStyleName("Standard"))
        markEdited(regenerate: true)
        invalidateEntityGrid()
        return true
    }

    private func rewriteTextStyleReferences(from oldName: String, to newName: String) {
        for handle in Array(entityRegistry.keys) {
            guard var entity = entityRegistry[handle] else { continue }
            if case .string(let value) = entity.xdata["dxf.textStyle"],
               value.caseInsensitiveCompare(oldName) == .orderedSame {
                entity.xdata["dxf.textStyle"] = .string(newName)
            }
            if let geometry = entity.localGeometry {
                entity.localGeometry = geometry.map { replacingTextStyle(in: $0, from: oldName, to: newName) }
            }
            entityRegistry[handle] = entity
        }
        for handle in Array(blockTable.keys) {
            guard var block = blockTable[handle] else { continue }
            block.geometry = block.geometry.map { replacingTextStyle(in: $0, from: oldName, to: newName) }
            blockTable[handle] = block
        }
    }

    private func replacingTextStyle(in primitive: CADPrimitive, from oldName: String, to newName: String) -> CADPrimitive {
        guard case .text(let position, let text, let height, let rotation, let style, let alignH, let alignV, let mtextWidth, let color) = primitive,
              let style, style.caseInsensitiveCompare(oldName) == .orderedSame else { return primitive }
        return .text(position: position, text: text, height: height, rotation: rotation, style: newName, alignH: alignH, alignV: alignV, mtextWidth: mtextWidth, color: color)
    }

    // MARK: - Layer Operations

    public func addLayer(_ layer: Layer) {
        checkpointLayerPrevious()
        pushUndo()
        layerTable[layer.handle] = layer
        if activeLayerID == nil { activeLayerID = layer.handle }
        markEdited(regenerate: true)
        if !layer.isReconciled { _ = updateReconcileBaseline() }
    }

    public func removeLayer(handle: UUID) {
        if let layer = layerTable[handle], isXrefDependentLayer(layer) {
            print("[Xref] Layer '\(layer.name)' is xref-dependent and cannot be deleted (Detach the xref).")
            return
        }
        checkpointLayerPrevious()
        pushUndo()
        layerTable.removeValue(forKey: handle)
        pruneViewportOverridesInPlace(forDeletedLayer: handle)
        if activeLayerID == handle { activeLayerID = layerTable.keys.first }


        markEdited(regenerate: true)
    }

    /// Merge several source layers into one target layer (LAYMRG).
    /// Every entity on a source layer is re-pointed at the target, then
    /// the source layers are deleted — all in exactly one undo step with
    /// one LAYERP checkpoint. Callers validate (existence, protected and
    /// current-layer guards); unknown handles and the target itself are
    /// skipped. A current layer pointing at a deleted source is re-pointed
    /// at the target. Returns the entities moved and sources deleted.
    @discardableResult
    public func mergeLayers(sourceHandles: [UUID], into targetHandle: UUID) -> (moved: Int, deleted: Int) {
        documentLock.withLock {
            guard layerTable[targetHandle] != nil else { return (0, 0) }
            let sources = sourceHandles.filter { $0 != targetHandle && layerTable[$0] != nil }
            guard !sources.isEmpty else { return (0, 0) }
            checkpointLayerPrevious()
            pushUndo()
            let sourceSet = Set(sources)
            var moved = 0
            for handle in Array(entityRegistry.keys) {
                guard var entity = entityRegistry[handle],
                      sourceSet.contains(entity.layerID),
                      entity.isViewportProjected != true else { continue }
                entity.layerID = targetHandle
                entityRegistry[handle] = preparedEntityForStorage(entity)
                moved += 1
            }
            var deleted = 0
            for source in sources {
                layerTable.removeValue(forKey: source)
                pruneViewportOverridesInPlace(forDeletedLayer: source)
                deleted += 1
            }
            if let active = activeLayerID, sourceSet.contains(active) {
                activeLayerID = targetHandle
            }
            markEdited(regenerate: true)
            invalidateEntityGrid()
            return (moved, deleted)
        }
    }

    /// Delete a layer together with every entity drawn on it (LAYDEL).
    /// Exactly one undo step with one LAYERP checkpoint. The erased
    /// entities land in the OOPS buffer like a normal erase.
    /// Returns the entities deleted, or nil for an unknown layer.
    @discardableResult
    public func deleteLayerAndEntities(handle: UUID) -> Int? {
        documentLock.withLock {
            guard layerTable[handle] != nil else { return nil }
            checkpointLayerPrevious()
            pushUndo()
            var erased: [CADEntity] = []
            for (key, entity) in Array(entityRegistry) where entity.layerID == handle {
                if entity.isViewportProjected != true {
                    erased.append(entity)
                    entityRegistry.removeValue(forKey: key)
                }
            }
            oopsBuffer = erased
            layerTable.removeValue(forKey: handle)
            pruneViewportOverridesInPlace(forDeletedLayer: handle)
            if activeLayerID == handle { activeLayerID = layerTable.keys.first }
            markEdited(regenerate: true)
            invalidateEntityGrid()
            return erased.count
        }
    }

    /// Delete several layers at once (bulk LAYDEL). Exactly one undo
    /// step with one LAYERP checkpoint no matter how many layers are
    /// removed. Callers (`LayerTransactionService.deleteLayersBulk`)
    /// validate first (protected, current, xref, in-use guards);
    /// unknown handles are skipped. When `eraseEntities` is true every
    /// entity on a deleted layer is erased into the OOPS buffer like a
    /// normal erase; otherwise the caller guarantees the layers are
    /// unused. Returns the layers deleted and entities erased.
    @discardableResult
    public func deleteLayers(
        handles: [UUID], eraseEntities: Bool
    ) -> (deleted: Int, erased: Int) {
        documentLock.withLock {
            var ordered: [UUID] = []
            var seen = Set<UUID>()
            for handle in handles where seen.insert(handle).inserted {
                if layerTable[handle] != nil { ordered.append(handle) }
            }
            guard !ordered.isEmpty else { return (0, 0) }
            checkpointLayerPrevious()
            pushUndo()
            let doomed = Set(ordered)
            var erased: [CADEntity] = []
            if eraseEntities {
                for (key, entity) in Array(entityRegistry)
                    where doomed.contains(entity.layerID) {
                    if entity.isViewportProjected != true {
                        erased.append(entity)
                        entityRegistry.removeValue(forKey: key)
                    }
                }
                oopsBuffer = erased
            }
            var deleted = 0
            for handle in ordered {
                layerTable.removeValue(forKey: handle)
                pruneViewportOverridesInPlace(forDeletedLayer: handle)
                deleted += 1
            }
            if let active = activeLayerID, doomed.contains(active) {
                activeLayerID = layerTable.keys.first
            }
            markEdited(regenerate: true)
            invalidateEntityGrid()
            return (deleted, erased.count)
        }
    }

    /// Render-only layer removal for sibling view documents: drop layers
    /// without pushing undo or dirtying the revision (same contract as
    /// `adoptLayers`, which only upserts and never removes). Prunes
    /// viewport overrides and repoints a dangling current-layer pointer.
    func dropLayersRenderOnly(handles: [UUID]) {
        documentLock.withLock {
            var changed = false
            for handle in handles where layerTable[handle] != nil {
                layerTable.removeValue(forKey: handle)
                _ = pruneViewportOverridesInPlace(forDeletedLayer: handle)
                changed = true
            }
            if let active = activeLayerID, layerTable[active] == nil {
                activeLayerID = layerTable.keys.first
                changed = true
            }
            if changed { markNeedsRegeneration() }
        }
    }

    /// Copy entities onto another layer (COPYTOLAYER). Duplicates keep
    /// their geometry and gain fresh handles on the target layer, in
    /// exactly one undo step. Viewport-projected copies are skipped.
    /// Returns the entities copied, or nil for an unknown target layer.
    @discardableResult
    public func copyEntitiesToLayer(handles: Set<UUID>, targetLayer: UUID) -> Int? {
        documentLock.withLock {
            guard layerTable[targetLayer] != nil else { return nil }
            var todo: [CADEntity] = []
            for handle in handles {
                if let entity = entityRegistry[handle], entity.isViewportProjected != true {
                    todo.append(entity)
                }
            }
            guard !todo.isEmpty else { return 0 }
            pushUndo()
            for entity in todo {
                let copy = CADEntity(
                    handle: UUID(),
                    layerID: targetLayer,
                    blockID: entity.blockID,
                    localGeometry: entity.localGeometry,
                    dimensionMetadata: entity.dimensionMetadata,
                    leaderData: entity.leaderData,
                    arrayData: entity.arrayData,
                    transform: entity.transform,
                    xdata: entity.xdata,
                    drawOrder: entity.drawOrder)
                entityRegistry[copy.handle] = preparedEntityForStorage(copy)
            }
            markEdited(regenerate: true)
            invalidateEntityGrid()
            return todo.count
        }
    }

    public func layer(for handle: UUID) -> Layer? {
        documentLock.withLock { layerTable[handle] }
    }

    /// Reachability sweep for PURGE: unreferenced layers, blocks, text /
    /// dimension / leader styles, and linetype patterns. Protected (never
    /// listed): referenced definitions, layer "0", the current layer,
    /// "Standard" styles, the current text/dimension/leader styles,
    /// "CONTINUOUS", xref blocks, and xref-dependent layers. Name matching
    /// is case-insensitive throughout.
    public func purgeableDefinitions(currentTextStyle: String) -> PurgeReport {
        var items: [PurgeItem] = []
        var kept: [PurgeKind: Int] = [:]
        func keep(_ kind: PurgeKind) {
            kept[kind, default: 0] += 1
        }

        let usedBlockIDs = Set(entityRegistry.values.compactMap(\.blockID))
        var usedTextStyles = Set<String>()
        var usedDimStyles = Set<String>()
        var usedLeaderStyles = Set<String>()
        var usedLinetypes = Set<String>()
        for entity in entityRegistry.values {
            for prim in entity.localGeometry ?? [] {
                if case .text(_, _, _, _, let style, _, _, _, _) = prim,
                   let style {
                    usedTextStyles.insert(style.uppercased())
                }
            }
            if case .string(let style) = entity.xdata["dxf.textStyle"],
               !style.isEmpty {
                usedTextStyles.insert(style.uppercased())
            }
            if case .string(let name) = entity.xdata["dxf.lineType"],
               !name.isEmpty {
                usedLinetypes.insert(name.uppercased())
            }
            if let box = entity.dimensionMetadata {
                usedDimStyles.insert(box.value.styleName.uppercased())
            }
            if let leader = entity.leaderData?.value {
                usedLeaderStyles.insert(leader.styleName.uppercased())
            }
        }
        for block in blockTable.values {
            for prim in block.geometry {
                if case .text(_, _, _, _, let style, _, _, _, _) = prim,
                   let style {
                    usedTextStyles.insert(style.uppercased())
                }
            }
            for style in block.primitiveStyles.values {
                if let name = style.lineType {
                    usedLinetypes.insert(name.uppercased())
                }
            }
        }
        for layer in layerTable.values {
            usedLinetypes.insert(layer.lineType.uppercased())
        }
        let currentDim = currentDimensionStyleName.uppercased()
        let currentLeader = currentLeaderStyleName.uppercased()
        let currentText = currentTextStyle.uppercased()

        for layer in allLayers.sorted(by: { $0.name < $1.name }) {
            if layer.name.caseInsensitiveCompare("0") == .orderedSame
                || layer.handle == activeLayerID
                || isXrefDependentLayer(layer)
                || isLayerStillReferenced(layer) {
                keep(.layer)
            } else {
                items.append(PurgeItem(
                    kind: .layer, key: layer.handle.uuidString,
                    displayName: layer.name))
            }
        }

        for block in allBlocks.sorted(by: { $0.name < $1.name }) {
            if block.isXref || usedBlockIDs.contains(block.handle) {
                keep(.block)
            } else {
                items.append(PurgeItem(
                    kind: .block, key: block.handle.uuidString,
                    displayName: block.name))
            }
        }

        for name in textStyles.keys.sorted() {
            let upper = name.uppercased()
            if upper == "STANDARD" || upper == currentText || usedTextStyles.contains(upper) {
                keep(.textStyle)
            } else {
                items.append(PurgeItem(kind: .textStyle, key: name, displayName: name))
            }
        }

        for name in dimensionStyles.keys.sorted() {
            let upper = name.uppercased()
            if upper == "STANDARD" || upper == currentDim || usedDimStyles.contains(upper) {
                keep(.dimStyle)
            } else {
                items.append(PurgeItem(kind: .dimStyle, key: name, displayName: name))
            }
        }

        for name in leaderStyles.keys.sorted() {
            let upper = name.uppercased()
            if upper == "STANDARD" || upper == currentLeader || usedLeaderStyles.contains(upper) {
                keep(.leaderStyle)
            } else {
                items.append(PurgeItem(kind: .leaderStyle, key: name, displayName: name))
            }
        }

        for key in linetypePatterns.keys.sorted() {
            if key.uppercased() == "CONTINUOUS" || usedLinetypes.contains(key.uppercased()) {
                keep(.linetype)
            } else {
                items.append(PurgeItem(kind: .linetype, key: key, displayName: key))
            }
        }

        return PurgeReport(items: items, protectedCounts: kept)
    }

    /// Removes every item in a purge report under ONE undo entry. Returns
    /// per-kind removal counts. Items whose definitions vanished since the
    /// report (or that became protected) are skipped, never forced.
    @discardableResult
    public func applyPurge(_ report: PurgeReport) -> [PurgeKind: Int] {
        guard !report.items.isEmpty else { return [:] }
        pushUndo()
        var removed: [PurgeKind: Int] = [:]
        for item in report.items {
            switch item.kind {
            case .layer:
                guard let handle = UUID(uuidString: item.key),
                      let layer = layerTable[handle],
                      layer.handle != activeLayerID,
                      !isXrefDependentLayer(layer),
                      !isLayerStillReferenced(layer) else {
                    continue
                }
                layerTable.removeValue(forKey: handle)
                removed[.layer, default: 0] += 1
            case .block:
                guard let handle = UUID(uuidString: item.key),
                      blockTable[handle] != nil,
                      !entityRegistry.values.contains(where: { $0.blockID == handle }) else {
                    continue
                }
                blockTable.removeValue(forKey: handle)
                blockGridCache.removeValue(forKey: handle)
                removed[.block, default: 0] += 1
            case .textStyle:
                guard textStyles[item.key] != nil,
                      item.key.caseInsensitiveCompare("Standard") != .orderedSame else {
                    continue
                }
                textStyles.removeValue(forKey: item.key)
                removed[.textStyle, default: 0] += 1
            case .dimStyle:
                guard dimensionStyles[item.key] != nil,
                      item.key.caseInsensitiveCompare("Standard") != .orderedSame else {
                    continue
                }
                dimensionStyles.removeValue(forKey: item.key)
                removed[.dimStyle, default: 0] += 1
            case .leaderStyle:
                guard leaderStyles[item.key] != nil,
                      item.key.caseInsensitiveCompare("Standard") != .orderedSame else {
                    continue
                }
                leaderStyles.removeValue(forKey: item.key)
                removed[.leaderStyle, default: 0] += 1
            case .linetype:
                guard linetypePatterns[item.key] != nil else { continue }
                linetypePatterns.removeValue(forKey: item.key)
                removed[.linetype, default: 0] += 1
            }
        }
        markEdited(regenerate: true)
        return removed
    }

    // Legacy Array copy (Avoid using in performance loops)
    public var allLayers: [Layer] { documentLock.withLock { Array(layerTable.values) } }


    // Fast O(1) properties for UI and Rendering
    public var layerCount: Int { documentLock.withLock { layerTable.count } }
    public var layersView: Dictionary<UUID, Layer>.Values {
        documentLock.withLock { layerTable }.values
    }

    public func setLayerVisible(_ handle: UUID, visible: Bool) {
        documentLock.withLock {
            checkpointLayerPrevious()
            pushUndo()
            guard var layer = layerTable[handle] else { return }
            layer.isVisible = visible
            layerTable[handle] = layer
            markEdited(regenerate: true)
            // Visibility is filtered at query time; the grid still holds all handles. No invalidation.
        }
    }

    public func renameLayer(handle: UUID, name: String) {
        if let layer = layerTable[handle], isXrefDependentLayer(layer) {
            print("[Xref] Layer '\(layer.name)' is xref-dependent and cannot be renamed.")
            return
        }
        checkpointLayerPrevious()
        pushUndo()
        guard var layer = layerTable[handle] else { return }
        layer.name = name
        layerTable[handle] = layer
        markEdited(regenerate: true)
    }

    // MARK: - RENAME per-type renames (see CADRename for validation)

    func renameBlockDefinition(from oldName: String, to newName: String) -> String? {
        guard var block = allBlocks.first(where: {
            $0.name.caseInsensitiveCompare(oldName) == .orderedSame
        }) else { return "Block '\(oldName)' not found." }
        if block.name.hasPrefix("*") || block.name.contains("|") {
            return "Anonymous and xref-dependent blocks cannot be renamed."
        }
        if block.isXref {
            return "External references cannot be renamed (Bind it first)."
        }
        if allBlocks.contains(where: {
            $0.handle != block.handle
                && $0.name.caseInsensitiveCompare(newName) == .orderedSame
        }) { return "A block named '\(newName)' already exists." }
        pushUndo()
        block.name = newName
        blockTable[block.handle] = block
        markEdited(regenerate: true)
        return nil
    }

    func renameLayerByName(from oldName: String, to newName: String) -> String? {
        if oldName.caseInsensitiveCompare("0") == .orderedSame {
            return "Layer '0' cannot be renamed."
        }
        guard let layer = allLayers.first(where: {
            $0.name.caseInsensitiveCompare(oldName) == .orderedSame
        }) else { return "Layer '\(oldName)' not found." }
        if allLayers.contains(where: {
            $0.handle != layer.handle
                && $0.name.caseInsensitiveCompare(newName) == .orderedSame
        }) { return "A layer named '\(newName)' already exists." }
        renameLayer(handle: layer.handle, name: newName)
        return nil
    }

    func renameTextStyleDefinition(from oldName: String, to newName: String) -> String? {
        // Key-based (not value-name-based): a value filed under a key
        // keeps the key's identity, so protection and collisions use keys.
        guard let key = textStyles.keys.first(where: {
            $0.caseInsensitiveCompare(oldName) == .orderedSame
        }), let existing = textStyles[key] else {
            return "Text style '\(oldName)' not found."
        }
        if key.caseInsensitiveCompare("Standard") == .orderedSame {
            return "The 'Standard' text style cannot be renamed."
        }
        if textStyles.keys.contains(where: {
            $0.caseInsensitiveCompare(newName) == .orderedSame
                && $0.caseInsensitiveCompare(key) != .orderedSame
        }) { return "A text style named '\(newName)' already exists." }
        var renamed = existing
        renamed.name = newName
        return applyTextStyle(renamed, replacing: key) ? nil
            : "Could not rename text style."
    }

    func renameDimensionStyleDefinition(from oldName: String, to newName: String) -> String? {
        guard let key = dimensionStyles.keys.first(where: {
            $0.caseInsensitiveCompare(oldName) == .orderedSame
        }), var style = dimensionStyles[key] else {
            return "Dimension style '\(oldName)' not found."
        }
        if key.caseInsensitiveCompare("Standard") == .orderedSame {
            return "The 'Standard' dimension style cannot be renamed."
        }
        if dimensionStyles.keys.contains(where: {
            $0.caseInsensitiveCompare(newName) == .orderedSame
                && $0.caseInsensitiveCompare(key) != .orderedSame
        }) { return "A dimension style named '\(newName)' already exists." }
        style.name = newName
        return applyDimensionStyle(style, replacing: key) ? nil
            : "Could not rename dimension style."
    }

    func renameLeaderStyleDefinition(from oldName: String, to newName: String) -> String? {
        // Key-based: see renameTextStyleDefinition.
        guard let key = leaderStyles.keys.first(where: {
            $0.caseInsensitiveCompare(oldName) == .orderedSame
        }), let existing = leaderStyles[key] else {
            return "Leader style '\(oldName)' not found."
        }
        if key.caseInsensitiveCompare("Standard") == .orderedSame {
            return "The 'Standard' leader style cannot be renamed."
        }
        if leaderStyles.keys.contains(where: {
            $0.caseInsensitiveCompare(newName) == .orderedSame
                && $0.caseInsensitiveCompare(key) != .orderedSame
        }) { return "A leader style named '\(newName)' already exists." }
        var renamed = existing
        renamed.name = newName
        return applyLeaderStyle(renamed, replacing: key) ? nil
            : "Could not rename leader style."
    }

    func renameLinetypeDefinition(from oldName: String, to newName: String) -> String? {
        guard let key = linetypePatterns.keys.first(where: {
            $0.caseInsensitiveCompare(oldName) == .orderedSame
        }) else { return "Linetype '\(oldName)' not found." }
        for reserved in ["CONTINUOUS", "BYLAYER", "BYBLOCK"] {
            if key.caseInsensitiveCompare(reserved) == .orderedSame {
                return "Linetype '\(key)' cannot be renamed."
            }
        }
        if linetypePatterns.keys.contains(where: {
            $0.caseInsensitiveCompare(newName) == .orderedSame
                && $0.caseInsensitiveCompare(key) != .orderedSame
        }) { return "A linetype named '\(newName)' already exists." }
        pushUndo()
        let pattern = linetypePatterns[key] ?? []
        linetypePatterns.removeValue(forKey: key)
        linetypePatterns[newName] = pattern
        for handle in Array(entityRegistry.keys) {
            guard var entity = entityRegistry[handle] else { continue }
            if case .string(let name) = entity.xdata["dxf.lineType"],
               name.caseInsensitiveCompare(key) == .orderedSame {
                entity.xdata["dxf.lineType"] = .string(newName)
                entityRegistry[handle] = entity
            }
        }
        for (handle, var block) in blockTable {
            var changed = false
            for (index, var style) in block.primitiveStyles {
                if let name = style.lineType,
                   name.caseInsensitiveCompare(key) == .orderedSame {
                    style.lineType = newName
                    block.primitiveStyles[index] = style
                    changed = true
                }
            }
            if changed { blockTable[handle] = block }
        }
        for layer in allLayers
        where layer.lineType.caseInsensitiveCompare(key) == .orderedSame {
            if var updated = layerTable[layer.handle] {
                updated.lineType = newName
                layerTable[layer.handle] = updated
            }
        }
        markEdited(regenerate: true)
        return nil
    }

    public func setLayerOpacity(_ handle: UUID, opacity: Double) {
        pushUndo()
        guard var layer = layerTable[handle] else { return }
        layer.opacity = max(0.0, min(1.0, opacity))
        layerTable[handle] = layer
        markEdited(regenerate: true)
    }

    public func setLayerColor(_ handle: UUID, color: ColorRGBA) {
        pushUndo()
        guard var layer = layerTable[handle] else { return }
        layer.color = color
        layerTable[handle] = layer
        markEdited(regenerate: true)
    }

    /// Adopt layer records from a sibling view's document (cross-view layer
    /// coherence). Upserts every source layer by handle -- adopting missing
    /// ones and refreshing changed properties (color, visibility, linetype,
    /// lineweight, opacity, ...) -- without touching entities, undo history,
    /// or the saved/dirty revision. Sibling-only layers are kept: a sheet
    /// may own paper-only layers the source never had, and an unadopted
    /// layer is harmless (nothing references it).
    /// Render-only: marks the document for regeneration when anything
    /// changed, exactly like viewport-projection refresh.
    @discardableResult
    public func adoptLayers(from source: CADDocument) -> Bool {
        let sourceLayers = source.allLayers
        var changed = false
        documentLock.withLock {
            for layer in sourceLayers where layerTable[layer.handle] != layer {
                layerTable[layer.handle] = layer
                changed = true
            }
            if layerStates != source.layerStates {
                layerStates = source.layerStates
                changed = true
            }
            if layerFilters != source.layerFilters {
                layerFilters = source.layerFilters
                changed = true
            }
        }
        if changed { markNeedsRegeneration() }
        return changed
    }

    public func setLayerLineWeight(_ handle: UUID, lineWeight: Double) {
        pushUndo()
        guard var layer = layerTable[handle] else { return }
        layer.lineWeight = Layer.nearestFixedLineWeight(lineWeight)
        layerTable[handle] = layer
        markEdited(regenerate: true)
    }

    /// Isolation save stack for LAYISO/LAYUNISO (session state, not
    /// snapshotted: isolation is a working state, never undoable).
    public var layerIsolationStack: [[UUID: Layer]] = []
    /// LAYISO hides other layers (false) or lock-fades them (true).
    /// Fade stands in for locking until the 1C frozen/locked model lands.
    public var layisoFadeOthers = false
    public var layerStates: [String: LayerState] = [:]
    public var layerFilters: [String: LayerFilter] = [:]
    public var layerPreviousHistory = LayerPreviousHistory()
    public var reconciledBaseline: Set<UUID> = []
    public var reconcileNotificationHandler: (([Layer]) -> Void)?

    /// Set visibility on many layers in exactly one undo step.
    /// Canonical implementation lives on `LayerTransactionService`
    /// (Phase 4); this wrapper keeps the single-document call path.
    public func setLayersVisible(_ handles: [UUID], visible: Bool) {
        LayerTransactionService().setLayersVisible(in: self, handles: handles, visible: visible)
    }

    /// Isolate: kept layers are forced visible; every other layer is
    /// hidden (or faded to 0.3 opacity when `layisoFadeOthers`).
    /// Canonical implementation lives on `LayerTransactionService`
    /// (Phase 4); this wrapper keeps the single-document call path.
    /// Pushes the prior state for LAYUNISO. Exactly one undo step.
    public func isolateLayers(keeping: Set<UUID>) {
        LayerTransactionService().isolateLayers(in: self, keeping: keeping)
    }

    /// Restore the most recent isolation. Returns false (and pushes no
    /// undo) when the stack is empty. Canonical implementation lives on
    /// `LayerTransactionService` (Phase 4).
    @discardableResult
    public func unisolateLayers() -> Bool {
        LayerTransactionService().unisolateLayers(in: self)
    }

    // MARK: - Per-entity isolation (ISOLATEOBJECTS/HIDEOBJECTS)

    /// Handles hidden by per-entity isolation. Render-only session state:
    /// these methods never push undo, snapshots carry the set for the
    /// renderer but restore paths ignore it, and file IO never sees it.
    public var isolatedHiddenHandles: Set<UUID> = []

    public func isIsolatedHidden(_ handle: UUID) -> Bool {
        documentLock.withLock { isolatedHiddenHandles.contains(handle) }
    }

    /// Hide exactly these entities (HIDEOBJECTS). Unknown handles are
    /// ignored so UNISOLATE counts stay exact.
    public func hideEntitiesIsolated(_ handles: Set<UUID>) {
        documentLock.withLock {
            isolatedHiddenHandles.formUnion(handles.filter {
                entityRegistry[$0] != nil
            })
            markEdited(regenerate: true)
        }
    }

    /// Hide every entity except the kept ones (ISOLATEOBJECTS).
    public func isolateEntities(keeping handles: Set<UUID>) {
        documentLock.withLock {
            isolatedHiddenHandles = Set(entityRegistry.keys.filter {
                !handles.contains($0)
            })
            markEdited(regenerate: true)
        }
    }

    /// Restore all per-entity isolated entities. Returns the restored count.
    /// Handles whose entity is already gone are pruned, not counted.
    @discardableResult
    public func unisolateEntities() -> Int {
        documentLock.withLock {
            let live = isolatedHiddenHandles.filter { entityRegistry[$0] != nil }
            isolatedHiddenHandles.removeAll()
            if !live.isEmpty {
                markEdited(regenerate: true)
            }
            return live.count
        }
    }

    public func setLayerLineType(_ handle: UUID, lineType: String) {
        pushUndo()
        guard var layer = layerTable[handle] else { return }
        layer.lineType = lineType
        layerTable[handle] = layer
        markEdited(regenerate: true)
    }

    /// Store a fully-formed layer record in exactly one undo step.
    /// `LayerTransactionService` validates first, then stores here.
    /// Unknown handles are ignored so a stale handle can never corrupt
    /// the table.
    public func storeLayer(_ layer: Layer) {
        checkpointLayerPrevious()
        pushUndo()
        guard layerTable[layer.handle] != nil else { return }
        layerTable[layer.handle] = layer
        markEdited(regenerate: true)
    }

    /// Apply a mutation closure to one layer in exactly one undo step.
    /// Unknown handles are ignored.
    func mutateLayer(_ handle: UUID, _ change: (inout Layer) -> Void) {
        checkpointLayerPrevious()
        pushUndo()
        guard var layer = layerTable[handle] else { return }
        change(&layer)
        layerTable[handle] = layer
        markEdited(regenerate: true)
    }

    /// Push the current layer table onto the LAYERP history.
    /// Called before every layer mutation; render-only propagation
    /// (`adoptLayers`) and undo/redo (`restore(from:)`) never call it.
    func checkpointLayerPrevious() {
        layerPreviousHistory.push(layerTable)
    }

    /// Replace the whole layer table in place without pushing undo.
    /// Callers (`LayerTransactionService`) push exactly one undo first,
    /// so batch restores stay a single undo step.
    func storeLayerTable(_ table: [UUID: Layer]) {
        layerTable = table
        markEdited(regenerate: true)
    }

    /// Layers of this document passing a filter. Read-only.
    public func layers(matching filter: LayerFilter) -> [Layer] {
        allLayers.filter { filter.matches($0) }
    }

    /// Refresh the reconciled-layer baseline, returning layers that
    /// became unreconciled since the last call, and firing
    /// `reconcileNotificationHandler` when that set is non-empty.
    /// Newly added unreconciled layers (xref attach, import) surface
    /// here; `addLayer` calls this automatically for such layers.
    @discardableResult
    public func updateReconcileBaseline() -> [Layer] {
        let pending = allLayers.filter {
            !$0.isReconciled && !reconciledBaseline.contains($0.handle)
        }
        reconciledBaseline.formUnion(allLayers.map({ $0.handle }))
        if !pending.isEmpty { reconcileNotificationHandler?(pending) }
        return pending
    }

    /// Freeze/thaw a layer. Freezing the current layer is refused by
    /// `LayerTransactionService`; this direct setter applies unconditionally.
    public func setLayerFrozen(_ handle: UUID, frozen: Bool) {
        mutateLayer(handle) { $0.isFrozen = frozen }
    }

    /// Lock/unlock a layer (locked layers still draw).
    public func setLayerLocked(_ handle: UUID, locked: Bool) {
        mutateLayer(handle) { $0.isLocked = locked }
    }

    /// Freeze-in-new-viewports flag for a layer.
    public func setLayerFreezeInNewViewports(_ handle: UUID, freeze: Bool) {
        mutateLayer(handle) { $0.freezeInNewViewports = freeze }
    }

    /// Layer description text (DXF group 3).
    public func setLayerDescription(_ handle: UUID, description: String) {
        mutateLayer(handle) { $0.layerDescription = description }
    }

    /// Mark a layer reconciled (true) or pending reconcile (false).
    public func setLayerReconciled(_ handle: UUID, reconciled: Bool) {
        mutateLayer(handle) { $0.isReconciled = reconciled }
    }

    /// Layer transparency percent, clamped to the canonical 0...90 range.
    public func setLayerTransparency(_ handle: UUID, transparency: Int) {
        mutateLayer(handle) { $0.transparency = Layer.clampedTransparency(transparency) }
    }

    /// Named plot style for a layer (e.g. "Normal").
    public func setLayerPlotStyle(_ handle: UUID, plotStyleName: String) {
        mutateLayer(handle) { $0.plotStyleName = plotStyleName }
    }

    /// Layer color plus its specification intent (ACI / RGB / color book).
    public func setLayerColor(_ handle: UUID, color: ColorRGBA, source: LayerColorSource) {
        mutateLayer(handle) {
            $0.color = color
            $0.colorSource = source
        }
    }

    /// Whether a layer plots.
    public func setLayerPlottable(_ handle: UUID, plottable: Bool) {
        mutateLayer(handle) { $0.isPlottable = plottable }
    }

    /// Find a layer by name (first match, case-insensitive, trimmed).
    public func findLayer(named name: String) -> Layer? {
        return documentLock.withLock {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            if let exact = layerTable.values.first(where: { $0.name == trimmed }) { return exact }
            return layerTable.values.first { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }
        }
    }

    /// Generate a unique layer name by appending a counter.
    public func uniqueLayerName(base: String = "Layer") -> String {
        var counter = 1
        var candidate = base
        while findLayer(named: candidate) != nil {
            counter += 1
            candidate = "\(base) \(counter)"
        }
        return candidate
    }

    private func preparedEntityForStorage(_ entity: CADEntity) -> CADEntity {
        var result = entity
        if let blockID = result.blockID, let block = effectiveBlock(for: blockID) {
            if var array = result.arrayData {
                let path = CADArrayPathResolver.points(
                    for: array,
                    containerTransform: result.transform,
                    document: self)
                if array.kind == .path, path.count >= 2 {
                    array.cachedPath = path
                    result.arrayData = array
                }
                result.updateArrayCache(
                    sourceBoundingBox: block.localBoundingBox,
                    pathPoints: path)
            } else if blockTable[blockID]?.isXref == true && block.geometry.isEmpty {
                // Unresolved xref: placeholder bounds/anchors.
                let placeholder = CADRendererBridge.unresolvedXrefPlaceholder(
                    blockName: block.name)
                result.localBoundingBox = CADBlock.computeBoundingBox(from: placeholder)
                result.updateAnchorCache(from: placeholder)
            } else {
                result.localBoundingBox = block.localBoundingBox
                result.updateAnchorCache(from: block.geometry)
            }
        } else if result.arrayData == nil {
            // Migrate legacy/raw pen samples to the current stabilized fit-point
            // representation the next time the entity is stored or loaded.
            var penStabilization = PenStrokeStabilizationSettings.from(xdata: result.xdata)
            if penStabilization.useSpline,
               !penStabilization.fitPointsStored,
               let geometry = result.localGeometry {
                var updatedGeometry = geometry
                var migrated = false
                for index in updatedGeometry.indices {
                    guard case .penStroke(let vertices, let baseLineWeight, let color) = updatedGeometry[index],
                          let fit = PenStrokeSplineFitter.fit(
                            vertices: vertices,
                            settings: penStabilization,
                            simplifyInput: true)
                    else { continue }
                    updatedGeometry[index] = .penStroke(
                        vertices: fit.fitVertices,
                        baseLineWeight: baseLineWeight,
                        color: color)
                    migrated = true
                }
                if migrated {
                    result.localGeometry = updatedGeometry
                    penStabilization.fitPointsStored = true
                    penStabilization.apply(to: &result)
                }
            }

            // SHX text measures with the resolved style faces so the
            // cached box matches the rendered ink (not the legacy
            // character-count estimate).
            if result.localGeometry != nil {
                result.localBoundingBox = CADEntity.computeLocalBoundingBox(
                    blockID: result.blockID,
                    localGeometry: result.localGeometry,
                    textContext: CADTextBoundsContext(
                        textStyleFonts: textStyleFonts,
                        textStyles: textStyles,
                        defaultXData: result.xdata))
            }

            // A pen stroke stores sparse on-curve fit points. Its solved NURBS
            // controls can extend outside that fit-point box, so include them in
            // the cached AABB to keep spatial queries conservative.
            if let geometry = result.localGeometry {
                let stabilization = PenStrokeStabilizationSettings.from(xdata: result.xdata)
                var penControlPoints: [Vector3] = []
                for primitive in geometry {
                    guard case .penStroke(let vertices, _, _) = primitive else { continue }
                    if stabilization.useSpline,
                       let fit = PenStrokeSplineFitter.fit(
                        vertices: vertices,
                        settings: stabilization) {
                        penControlPoints.append(contentsOf: fit.controlVertices.map(\.position))
                    } else {
                        penControlPoints.append(contentsOf: vertices.map(\.position))
                    }
                }
                if !penControlPoints.isEmpty {
                    let penBox = BoundingBox3D(from: penControlPoints)
                    if var box = result.localBoundingBox {
                        box.min.x = min(box.min.x, penBox.min.x)
                        box.min.y = min(box.min.y, penBox.min.y)
                        box.min.z = min(box.min.z, penBox.min.z)
                        box.max.x = max(box.max.x, penBox.max.x)
                        box.max.y = max(box.max.y, penBox.max.y)
                        box.max.z = max(box.max.z, penBox.max.z)
                        result.localBoundingBox = box
                    } else {
                        result.localBoundingBox = penBox
                    }
                }
            }
            result.updateAnchorCache()
        }
        return result
    }

    private func refreshPathArrays(dependingOn pathHandle: UUID? = nil) {
        documentLock.withLock {
        if let pathHandle {
            refreshPathArrays(dependingOn: Set([pathHandle]))
            return
        }
        let handles = entityRegistry.values.compactMap { entity -> UUID? in
            guard let array = entity.arrayData, array.kind == .path else { return nil }
            return entity.handle
        }
        for handle in handles {
            guard let entity = entityRegistry[handle] else { continue }
            entityRegistry[handle] = preparedEntityForStorage(entity)
        }
        }
    }

    /// Set version: one registry scan no matter how many movers. Bulk
    /// MOVE/ROTATE/SCALE used to call the single-handle version per
    /// handle — O(selection × registry), which froze large documents
    /// once 100+ objects moved at once.
    private func refreshPathArrays(dependingOn pathHandles: Set<UUID>) {
        documentLock.withLock {
        guard !pathHandles.isEmpty else { return }
        let handles = entityRegistry.values.compactMap { entity -> UUID? in
            guard let array = entity.arrayData, array.kind == .path,
                  let pathHandle = array.pathEntityHandle,
                  pathHandles.contains(pathHandle) else { return nil }
            return entity.handle
        }
        for handle in handles {
            guard let entity = entityRegistry[handle] else { continue }
            entityRegistry[handle] = preparedEntityForStorage(entity)
        }
        }
    }

    // MARK: - Block Operations

    public func addBlock(_ block: CADBlock) {
        documentLock.withLock {
            pushUndo()
            blockTable[block.handle] = block
            markEdited(regenerate: true)
        }
    }

    /// Insert a block definition without undo/dirty side effects
    /// (xref attach fan-out into non-active view documents).
    public func insertBlockSilently(_ block: CADBlock) {
        documentLock.withLock { blockTable[block.handle] = block }
    }

    /// Update the descriptor of an xref definition in place (repath).
    public func updateXrefDescriptor(blockHandle: UUID, descriptor: CADXrefDescriptor) {
        guard var block = blockTable[blockHandle], block.isXref else { return }
        block.xrefDescriptor = descriptor
        blockTable[blockHandle] = block
    }

    /// Detach an xref: remove the definition, every instance, and any
    /// dependent layers no remaining geometry references. One undo step.
    /// Returns (instances removed, layers purged).
    @discardableResult
    public func detachXref(blockHandle: UUID, pushUndoBefore: Bool = true) -> (instances: Int, layersPurged: [String]) {
        guard let block = blockTable[blockHandle], block.isXref else { return (0, []) }
        checkpointLayerPrevious()
        if pushUndoBefore { pushUndo() }
        let instanceHandles = entityRegistry.values
            .filter { $0.blockID == blockHandle }.map(\.handle)
        for handle in instanceHandles { entityRegistry.removeValue(forKey: handle) }
        blockTable.removeValue(forKey: blockHandle)

        // Purge dependent layers owned by this xref that nothing else uses.
        let prefix = block.name.uppercased() + "|"
        let dependentLayers = layerTable.values.filter {
            $0.name.uppercased().hasPrefix(prefix)
        }
        var purged: [String] = []
        for layer in dependentLayers
        where !isLayerStillReferenced(layer, excludingShadowOf: blockHandle) {
            layerTable.removeValue(forKey: layer.handle)
            purged.append(layer.name)
        }
        invalidateEntityGrid()
        markEdited(regenerate: true)
        return (instanceHandles.count, purged)
    }

    /// True when any entity sits on the layer or any block primitive
    /// (including loaded xref shadows) styles against it by name.
    public func isLayerStillReferenced(
        _ layer: Layer, excludingShadowOf excludedBlock: UUID? = nil
    ) -> Bool {
        if entityRegistry.values.contains(where: { $0.layerID == layer.handle }) {
            return true
        }
        let upper = layer.name.uppercased()
        func stylesUse(_ styles: [Int: CADPrimitiveStyle]) -> Bool {
            styles.values.contains { $0.effectiveLayerUppercased == upper }
        }
        if blockTable.values.contains(where: { stylesUse($0.primitiveStyles) }) {
            return true
        }
        if let store = xrefRuntimeStore {
            for (handle, entry) in store.allEntries() where handle != excludedBlock {
                if let shadow = entry.shadow, stylesUse(shadow.primitiveStyles) {
                    return true
                }
            }
        }
        return false
    }

    /// Dependent-symbol rename for a bind: mode 0 turns `Owner|Name`
    /// into `Owner$0$Name` (incrementing `$n$` on collision with
    /// `existingUpperNames`); mode 1 strips the prefix (merge).
    public static func boundSymbolName(
        _ name: String, bindType: Int, existingUpperNames: Set<String>
    ) -> String? {
        guard let sep = name.firstIndex(of: "|") else { return nil }
        let owner = String(name[..<sep])
        let leaf = String(name[name.index(after: sep)...])
        if bindType == 1 { return leaf }
        var n = 0
        var candidate = "\(owner)$\(n)$\(leaf)"
        while existingUpperNames.contains(candidate.uppercased()) {
            n += 1
            candidate = "\(owner)$\(n)$\(leaf)"
        }
        return candidate
    }

    /// Bind one xref into this document using its loaded shadow block:
    /// materializes geometry, renames/merges dependent symbols per
    /// BINDTYPE, and clears the descriptor. One undo step when asked.
    @discardableResult
    public func bindXref(
        blockHandle: UUID, shadow: CADBlock, bindType: Int, pushUndoBefore: Bool = true
    ) -> Bool {
        return documentLock.withLock {
        guard var block = blockTable[blockHandle], block.isXref else { return false }
        if pushUndoBefore { pushUndo() }

        // Scope: only dependent symbols this xref (and its nested
        // children, baked into the shadow) actually brought in.
        var owners: Set<String> = [block.name.uppercased()]
        for style in shadow.primitiveStyles.values {
            if let name = style.effectiveLayerName,
               let sep = name.firstIndex(of: "|") {
                owners.insert(String(name[..<sep]).uppercased())
            }
        }
        func owned(_ name: String) -> Bool {
            guard let sep = name.firstIndex(of: "|") else { return false }
            return owners.contains(String(name[..<sep]).uppercased())
        }

        // Rename maps are derived per symbol table from live names.
        let layerNames = { Set(self.layerTable.values.map { $0.name.uppercased() }) }
        var layerRemap: [String: String] = [:]  // uppercased old -> new
        for layer in layerTable.values where owned(layer.name) {
            if let newName = Self.boundSymbolName(
                layer.name, bindType: bindType, existingUpperNames: layerNames()) {
                layerRemap[layer.name.uppercased()] = newName
            }
        }
        func remapDict<V>(_ map: [String: String], _ dict: inout [String: V], rename: (inout V, String) -> Void) {
            var result: [String: V] = [:]
            for (key, var value) in dict {
                if let newKey = map[key.uppercased()] {
                    if bindType == 1, dict[newKey] != nil || result[newKey] != nil {
                        continue  // merge: host definition wins
                    }
                    rename(&value, newKey)
                    result[newKey] = value
                } else {
                    result[key] = value
                }
            }
            dict = result
        }
        func symbolRemap<V>(_ dict: [String: V]) -> [String: String] {
            var map: [String: String] = [:]
            let existing = Set(dict.keys.map { $0.uppercased() })
            for key in dict.keys where owned(key) {
                if let newKey = Self.boundSymbolName(key, bindType: bindType, existingUpperNames: existing) {
                    map[key.uppercased()] = newKey
                }
            }
            return map
        }
        let textStyleRemap = symbolRemap(textStyles)
        let linetypeRemap = symbolRemap(linetypePatterns)

        // Remap shadow styles/xdata into host names.
        func remapStyles(
            _ styles: [Int: CADPrimitiveStyle]
        ) -> [Int: CADPrimitiveStyle] {
            var out = styles
            for (index, var style) in out {
                if let name = style.layerName, let mapped = layerRemap[name.uppercased()] {
                    style.layerName = mapped
                }
                if let name = style.lineType, let mapped = linetypeRemap[name.uppercased()] {
                    style.lineType = mapped
                }
                out[index] = style
            }
            return out
        }
        func remapXData(
            _ xdata: [Int: [String: XDataValue]]
        ) -> [Int: [String: XDataValue]] {
            var out = xdata
            for (index, var entry) in out {
                if case .string(let name) = entry["dxf.textStyle"],
                   let mapped = textStyleRemap[name.uppercased()] {
                    entry["dxf.textStyle"] = .string(mapped)
                }
                if case .string(let name) = entry["dxf.lineType"],
                   let mapped = linetypeRemap[name.uppercased()] {
                    entry["dxf.lineType"] = .string(mapped)
                }
                out[index] = entry
            }
            return out
        }

        // Rename/merge the symbol tables themselves.
        var handleByUpperName: [String: UUID] = [:]
        for layer in layerTable.values { handleByUpperName[layer.name.uppercased()] = layer.handle }
        for (upper, newName) in layerRemap {
            guard let handle = handleByUpperName[upper] else { continue }
            if bindType == 1, handleByUpperName[newName.uppercased()] != nil {
                layerTable.removeValue(forKey: handle)
            } else if var layer = layerTable[handle] {
                layer.name = newName
                layerTable[handle] = layer
            }
        }
        remapDict(textStyleRemap, &textStyles) { $0.name = $1 }
        remapDict(symbolRemap(dimensionStyles), &dimensionStyles) { _, _ in }
        remapDict(symbolRemap(leaderStyles), &leaderStyles) { $0.name = $1 }
        remapDict(linetypeRemap, &linetypePatterns) { _, _ in }

        // Host blocks that styled against dependent names follow along.
        for (handle, var other) in blockTable where handle != blockHandle {
            let remapped = remapStyles(other.primitiveStyles)
            if remapped != other.primitiveStyles {
                other.primitiveStyles = remapped
                other.primitiveXData = remapXData(other.primitiveXData)
                blockTable[handle] = other
            }
        }

        block.geometry = shadow.geometry
        block.primitiveStyles = remapStyles(shadow.primitiveStyles)
        block.primitiveXData = remapXData(shadow.primitiveXData)
        block.xrefDescriptor = nil
        block.dxfFlags &= ~(CADXrefDescriptor.Flags.xref | CADXrefDescriptor.Flags.xrefOverlay)
        block.updateBoundingBox()
        blockTable[blockHandle] = block
        blockGridCache.removeValue(forKey: blockHandle)

        for (handle, entity) in entityRegistry where entity.blockID == blockHandle {
            entityRegistry[handle] = preparedEntityForStorage(entity)
        }
        invalidateEntityGrid()
        markEdited(regenerate: true)
        return true
        }
    }

    /// XBIND one dependent layer: rename (bind mode 0) or merge into
    /// the host layer of the same leaf name (mode 1), rewriting
    /// references in host blocks. Returns the resulting layer name.
    @discardableResult
    public func xbindLayer(named dependentName: String, bindType: Int) -> String? {
        guard let layer = allLayers.first(where: {
            $0.name.caseInsensitiveCompare(dependentName) == .orderedSame
        }), isXrefDependentLayer(layer) else { return nil }
        let existing = Set(layerTable.values.map { $0.name.uppercased() })
        guard let newName = Self.boundSymbolName(
            layer.name, bindType: bindType, existingUpperNames: existing) else { return nil }
        pushUndo()
        let upper = layer.name.uppercased()
        if bindType == 1, existing.contains(newName.uppercased()) {
            layerTable.removeValue(forKey: layer.handle)
        } else {
            var copy = layer
            copy.name = newName
            layerTable[layer.handle] = copy
        }
        for (handle, var block) in blockTable {
            var changed = false
            for (index, var style) in block.primitiveStyles
            where style.effectiveLayerUppercased == upper {
                style.layerName = newName
                block.primitiveStyles[index] = style
                changed = true
            }
            if changed { blockTable[handle] = block }
        }
        // Loaded shadows referencing the old name follow along.
        if let store = xrefRuntimeStore {
            for (handle, entry) in store.allEntries() {
                guard var shadow = entry.shadow else { continue }
                var changed = false
                for (index, var style) in shadow.primitiveStyles
                where style.effectiveLayerUppercased == upper {
                    style.layerName = newName
                    shadow.primitiveStyles[index] = style
                    changed = true
                }
                if changed {
                    let updated = shadow
                    store.updateEntry(for: handle) { $0.shadow = updated }
                }
            }
        }
        markEdited(regenerate: true)
        return newName
    }

    /// Binds one xref-dependent style or linetype (`Owner|Name`) into the
    /// host: rename per BINDTYPE, or merge when BINDTYPE=1 and the leaf
    /// name already exists. Covers text, dimension, and leader styles plus
    /// linetype patterns. Returns the bound name, or nil when `name` is
    /// not a dependent symbol of any known category.
    /// Stored dict key matching `name` case-insensitively (table keys
    /// preserve authoring case; lookups must not assume uppercasing).
    private static func styleKey<V>(
        in dict: [String: V], matching name: String
    ) -> String? {
        let wanted = name.uppercased()
        if dict[name] != nil { return name }
        return dict.keys.first(where: { $0.uppercased() == wanted })
    }

    @discardableResult
    public func xbindStyle(named name: String, bindType: Int) -> String? {
        guard name.contains("|") else { return nil }
        let key = name.uppercased()
        if let stored = Self.styleKey(in: textStyles, matching: name) {
            let existing = Set(textStyles.keys.map { $0.uppercased() })
            guard let newName = Self.boundSymbolName(
                name, bindType: bindType, existingUpperNames: existing) else {
                return nil
            }
            pushUndo()
            if bindType == 1,
               Self.styleKey(in: textStyles, matching: newName) != nil {
                textStyles.removeValue(forKey: stored)
            } else {
                var style = textStyles.removeValue(forKey: stored)!
                style.name = newName
                textStyles[newName] = style
            }
            // Text-style references in host blocks and loose entities
            // follow the rename (mirrors bindXref's remapXData).
            for (handle, var block) in blockTable {
                var changed = false
                for (index, var entry) in block.primitiveXData {
                    if case .string(let name) = entry["dxf.textStyle"],
                       name.uppercased() == key {
                        entry["dxf.textStyle"] = .string(newName)
                        block.primitiveXData[index] = entry
                        changed = true
                    }
                }
                if changed { blockTable[handle] = block }
            }
            for (handle, var entity) in entityRegistry {
                if case .string(let name) = entity.xdata["dxf.textStyle"],
                   name.uppercased() == key {
                    entity.xdata["dxf.textStyle"] = .string(newName)
                    entityRegistry[handle] = preparedEntityForStorage(entity)
                }
            }
            markEdited(regenerate: true)
            return newName
        }
        if let stored = Self.styleKey(in: dimensionStyles, matching: name) {
            guard let newName = Self.boundSymbolName(
                name, bindType: bindType,
                existingUpperNames: Set(dimensionStyles.keys.map {
                    $0.uppercased()
                })) else {
                return nil
            }
            pushUndo()
            if bindType == 1,
               Self.styleKey(in: dimensionStyles, matching: newName) != nil {
                dimensionStyles.removeValue(forKey: stored)
            } else {
                var style = dimensionStyles.removeValue(forKey: stored)!
                style.name = newName
                dimensionStyles[newName] = style
            }
            markEdited(regenerate: true)
            return newName
        }
        if let stored = Self.styleKey(in: leaderStyles, matching: name) {
            guard let newName = Self.boundSymbolName(
                name, bindType: bindType,
                existingUpperNames: Set(leaderStyles.keys.map {
                    $0.uppercased()
                })) else {
                return nil
            }
            pushUndo()
            if bindType == 1,
               Self.styleKey(in: leaderStyles, matching: newName) != nil {
                leaderStyles.removeValue(forKey: stored)
            } else {
                var style = leaderStyles.removeValue(forKey: stored)!
                style.name = newName
                leaderStyles[newName] = style
            }
            markEdited(regenerate: true)
            return newName
        }
        if let stored = Self.styleKey(in: linetypePatterns, matching: name) {
            guard let newName = Self.boundSymbolName(
                name, bindType: bindType,
                existingUpperNames: Set(linetypePatterns.keys.map {
                    $0.uppercased()
                })) else {
                return nil
            }
            pushUndo()
            if bindType == 1,
               Self.styleKey(in: linetypePatterns, matching: newName) != nil {
                linetypePatterns.removeValue(forKey: stored)
            } else {
                let pattern = linetypePatterns.removeValue(forKey: stored)!
                linetypePatterns[newName] = pattern
            }
            // Layers, block styles, and xdata referencing the old
            // pattern follow along (mirrors bindXref's remap).
            for (handle, var layer) in layerTable
                where layer.lineType.uppercased() == key {
                layer.lineType = newName
                layerTable[handle] = layer
            }
            for (handle, var block) in blockTable {
                var changed = false
                for (index, var style) in block.primitiveStyles
                    where style.lineType?.uppercased() == key {
                    style.lineType = newName
                    block.primitiveStyles[index] = style
                    changed = true
                }
                for (index, var entry) in block.primitiveXData {
                    if case .string(let name) = entry["dxf.lineType"],
                       name.uppercased() == key {
                        entry["dxf.lineType"] = .string(newName)
                        block.primitiveXData[index] = entry
                        changed = true
                    }
                }
                if changed { blockTable[handle] = block }
            }
            markEdited(regenerate: true)
            return newName
        }
        return nil
    }

    // MARK: - Multiline Styles (MLSTYLE)

    /// Named multiline styles by exact name. "Standard" is guaranteed.
    public var mlineStyles: [String: CADMlineStyle] = ["Standard": .standard]
    /// Current multiline style for the MLINE command (CMLSTYLE).
    public var currentMlineStyleName: String = "Standard"
    /// Default multiline scale for the MLINE command (CMLSCALE).
    public var mlineScale: Double = 1.0
    /// Default multiline justification: 0 top, 1 zero, 2 bottom (CMLJUST).
    public var mlineJustification: Int = 0

    /// Case-insensitive style lookup with Standard fallback.
    public func mlineStyle(named name: String) -> CADMlineStyle {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = mlineStyles[trimmed] { return exact }
        if let match = mlineStyles.values.first(where: {
            $0.name.caseInsensitiveCompare(trimmed) == .orderedSame
        }) { return match }
        return mlineStyles["Standard"] ?? .standard
    }

    /// Adds or replaces a style. Standard cannot be removed, only replaced.
    public func setMlineStyle(_ style: CADMlineStyle) {
        pushUndo()
        mlineStyles[style.name] = style
        markEdited(regenerate: true)
    }

    /// Deletes a style. Returns false for Standard or unknown names.
    @discardableResult
    public func deleteMlineStyle(named name: String) -> Bool {
        guard name.caseInsensitiveCompare("Standard") != .orderedSame,
              let key = mlineStyles.keys.first(where: {
                  $0.caseInsensitiveCompare(name) == .orderedSame
              }) else {
            return false
        }
        pushUndo()
        mlineStyles.removeValue(forKey: key)
        if currentMlineStyleName.caseInsensitiveCompare(name) == .orderedSame {
            currentMlineStyleName = "Standard"
        }
        markEdited(regenerate: true)
        return true
    }

    public func removeBlock(handle: UUID) {
        pushUndo()
        blockTable.removeValue(forKey: handle)
        markEdited(regenerate: true)
    }

    public func block(for handle: UUID) -> CADBlock? {
        documentLock.withLock { blockTable[handle] }
    }

    // Legacy Array copy
    public var allBlocks: [CADBlock] { documentLock.withLock { Array(blockTable.values) } }

    // Fast O(1) properties for UI and Rendering
    public var blockCount: Int { documentLock.withLock { blockTable.count } }
    public var blocksView: Dictionary<UUID, CADBlock>.Values {
        documentLock.withLock { blockTable }.values
    }

    public func updateBlockGeometry(handle: UUID, geometry: [CADPrimitive]) {
        guard blockTable[handle]?.isXref != true else {
            print("[Xref] Block geometry of an external reference cannot be edited (Bind it first).")
            return
        }
        pushUndo()
        guard var block = blockTable[handle] else { return }
        block.geometry = geometry
        block.primitiveStyles.removeAll(keepingCapacity: false)
        block.primitiveXData.removeAll(keepingCapacity: false)
        block.updateBoundingBox()
        blockTable[handle] = block
        blockGridCache.removeValue(forKey: handle)
        let affectedHandles = entityRegistry.values
            .filter { $0.blockID == handle }
            .map(\.handle)
        for entityHandle in affectedHandles {
            if let entity = entityRegistry[entityHandle] {
                entityRegistry[entityHandle] = preparedEntityForStorage(entity)
            }
        }
        refreshPathArrays(dependingOn: Set(affectedHandles))
        markEdited(regenerate: true)
        invalidateEntityGrid()   // instance world boxes changed
    }

    // MARK: - Block Attributes (ATTDEF / ATTEDIT / ATTSYNC)

    /// Adds an attribute definition to an edit-side block (never an xref).
    /// Returns false when the block is missing, an xref, or the tag exists.
    @discardableResult
    public func addAttributeDefinition(
        _ definition: CADAttributeDefinition, to blockHandle: UUID
    ) -> Bool {
        guard var block = blockTable[blockHandle], !block.isXref else { return false }
        let key = definition.key
        guard !key.isEmpty,
              !block.attributeDefinitions.contains(where: { $0.key == key }) else {
            return false
        }
        pushUndo()
        block.attributeDefinitions.append(definition)
        blockTable[blockHandle] = block
        markEdited(regenerate: true)
        return true
    }

    /// ATTSYNC for one insert: missing tags gain defaults, orphaned tags
    /// are dropped, edited values survive, placement overrides reset.
    /// Returns false when the entity is not an insert of a local block.
    @discardableResult
    public func syncAttributes(for handle: UUID) -> Bool {
        guard var entity = entityRegistry[handle],
              let blockID = entity.blockID,
              let block = blockTable[blockID],
              !block.isXref else { return false }
        pushUndo()
        entity.attributeValues = CADAttributeSync.apply(
            definitions: block.attributeDefinitions, to: entity.attributeValues)
        entityRegistry[handle] = preparedEntityForStorage(entity)
        refreshPathArrays(dependingOn: handle)
        markEdited(regenerate: true)
        invalidateEntityGrid()
        return true
    }

    /// ATTSYNC across inserts: every insert of `blockHandle` (or every
    /// insert in the document when nil). One undo entry. Returns the
    /// synced insert count.
    @discardableResult
    public func syncAttributesForBlock(_ blockHandle: UUID? = nil) -> Int {
        let targets = entityRegistry.values.filter {
            guard let bid = $0.blockID else { return false }
            if let wanted = blockHandle { return bid == wanted }
            return true
        }
        guard !targets.isEmpty else { return 0 }
        pushUndo()
        var synced = 0
        for var entity in targets {
            guard let bid = entity.blockID,
                  let block = blockTable[bid], !block.isXref else { continue }
            entity.attributeValues = CADAttributeSync.apply(
                definitions: block.attributeDefinitions, to: entity.attributeValues)
            entityRegistry[entity.handle] = preparedEntityForStorage(entity)
            refreshPathArrays(dependingOn: entity.handle)
            synced += 1
        }
        markEdited(regenerate: true)
        invalidateEntityGrid()
        return synced
    }

    // MARK: - Entity Operations

    public func addEntity(_ entity: CADEntity) {
        documentLock.withLock {
            pushUndo()
            let e = preparedEntityForStorage(entity)
            entityRegistry[e.handle] = e
            markEdited(regenerate: true)
            invalidateEntityGrid()
        }
    }

    /// Batch-insert multiple entities under a single undo snapshot.
    /// Use this when creating multi-segment lines, exploded blocks, etc.
    /// to avoid pushing one snapshot per entity.
    public func addEntities(_ entities: [CADEntity]) {
        guard !entities.isEmpty else { return }
        documentLock.withLock {
            pushUndo()
            for entity in entities {
                let prepared = preparedEntityForStorage(entity)
                entityRegistry[prepared.handle] = prepared
            }
            markEdited(regenerate: true)
            invalidateEntityGrid()
        }
    }

    public func removeEntity(handle: UUID) {
        documentLock.withLock {
            // Viewport-projected copies are derived render geometry;
            // erasing them is a no-op (edit the model original instead).
            if entityRegistry[handle]?.isViewportProjected == true { return }
            pushUndo()
            if let erased = entityRegistry[handle] {
                oopsBuffer = [erased]
            }
            entityRegistry.removeValue(forKey: handle)
            markEdited(regenerate: true)
            invalidateEntityGrid()
        }
    }

    /// Last erased entity set for OOPS. Session state: replaced on every
    /// `removeEntity`/`removeEntities`, never snapshotted or persisted,
    /// consumed (cleared) by `oopsRestore()`.
    public var oopsBuffer: [CADEntity] = []

    /// Restore the last erased set (OOPS). Re-inserts with original
    /// handles under one undo entry and clears the buffer. Returns the
    /// restored count; pushes no undo when the buffer is empty.
    @discardableResult
    public func oopsRestore() -> Int {
        documentLock.withLock {
            guard !oopsBuffer.isEmpty else { return 0 }
            pushUndo()
            for entity in oopsBuffer {
                entityRegistry[entity.handle] = preparedEntityForStorage(entity)
            }
            let count = oopsBuffer.count
            oopsBuffer.removeAll()
            markEdited(regenerate: true)
            invalidateEntityGrid()
            return count
        }
    }

    /// Remove an entity without pushing undo or invalidating the spatial grid.
    /// Intended for an interactive edit that captures one undo snapshot up front
    /// and deliberately keeps the old grid as a conservative broad-phase until
    /// the gesture ends.
    public func removeEntityLive(handle: UUID) {
        guard entityRegistry[handle]?.isViewportProjected != true else { return }
        guard entityRegistry.removeValue(forKey: handle) != nil else { return }
        refreshPathArrays(dependingOn: handle)
        markEdited(regenerate: true)
    }

    /// Batch live geometry edits under one regeneration. Interactive tools such
    /// as the pen eraser may touch several entities during one motion event; doing
    /// one `markEdited(regenerate:)` here avoids rebuilding render state once per
    /// entity while the spatial index deliberately remains a conservative snapshot.
    public func applyLiveEntityEdits(
        removing handles: Set<UUID>,
        updating entities: [CADEntity]
    ) {
        var changedHandles = Set<UUID>()

        for handle in handles {
            guard entityRegistry[handle]?.isViewportProjected != true else { continue }
            if entityRegistry.removeValue(forKey: handle) != nil {
                changedHandles.insert(handle)
            }
        }

        for entity in entities {
            guard entityRegistry[entity.handle] != nil else { continue }
            guard entityRegistry[entity.handle]?.isViewportProjected != true else { continue }
            let updated = preparedEntityForStorage(entity)
            entityRegistry[updated.handle] = updated
            changedHandles.insert(updated.handle)
        }

        guard !changedHandles.isEmpty else { return }
        for handle in changedHandles { refreshPathArrays(dependingOn: handle) }
        markEdited(regenerate: true)
    }

    // MARK: - Entity Duplication (for COPY / PASTE commands)

    /// Deep-copy a set of entities, generating new UUIDs for each entity.
    /// Named block definitions are **shared** (copies keep the same
    /// `blockID`, like AutoCAD COPY); only anonymous blocks (`*…`, whose
    /// geometry is per-instance — dimensions and friends) are cloned, with
    /// all fields preserved. Returns the duplicated entities ready to be
    /// added via `addEntity(_:)`, plus any cloned blocks for `addBlock(_:)`.
    ///
    /// - Parameters:
    ///   - handles: The entity handles to duplicate.
    ///   - offset: A translation applied to each duplicated entity's transform
    ///     (e.g., to offset from original for COPY, or from base-point for PASTECLIP).
    /// - Returns: Duplicated entities, the anonymous-block remap
    ///   (original → clone handle), and the cloned block definitions.
    public func duplicateEntities(
        handles: Set<UUID>,
        offset: Vector3 = .zero
    ) -> (entities: [CADEntity], blockRemap: [UUID: UUID], clonedBlocks: [CADBlock]) {
        return documentLock.withLock {
        var newEntities: [CADEntity] = []
        var blockRemap: [UUID: UUID] = [:]
        var clonedBlocks: [CADBlock] = []

        // First pass: collect all referenced block IDs so we can remap them.
        var referencedBlockIDs = Set<UUID>()
        for handle in handles {
            guard entityRegistry[handle]?.isViewportProjected != true else { continue }
            guard let entity = entityRegistry[handle] else { continue }
            if let bid = entity.blockID {
                referencedBlockIDs.insert(bid)
            }
        }

        // Clone only anonymous blocks; named definitions are shared so a
        // copied INSERT keeps referencing the same definition (and, for
        // xrefs, the same runtime-store entry keyed by block handle).
        for origBlockID in referencedBlockIDs {
            guard let orig = blockTable[origBlockID], orig.name.hasPrefix("*") else { continue }
            let newBlockID = UUID()
            blockRemap[origBlockID] = newBlockID
            clonedBlocks.append(CADBlock(
                handle: newBlockID,
                name: orig.name,
                geometry: orig.geometry,
                primitiveStyles: orig.primitiveStyles,
                primitiveXData: orig.primitiveXData,
                dxfFlags: orig.dxfFlags,
                isInternalTableDisplayBlock: orig.isInternalTableDisplayBlock))
        }

        // Second pass: duplicate each entity.
        for handle in handles {
            guard entityRegistry[handle]?.isViewportProjected != true else { continue }
            guard var entity = entityRegistry[handle] else { continue }

            // New handle
            entity = CADEntity(
                handle: UUID(),
                layerID: entity.layerID,
                blockID: entity.blockID.flatMap { blockRemap[$0] ?? $0 },
                localGeometry: entity.localGeometry,
                dimensionMetadata: entity.dimensionMetadata,
                leaderData: entity.leaderData,
                arrayData: entity.arrayData,
                transform: entity.transform,
                xdata: entity.xdata,
                drawOrder: entity.drawOrder
            )

            // Apply offset
            var t = entity.transform
            t.position = Vector3(
                x: t.position.x + offset.x,
                y: t.position.y + offset.y,
                z: t.position.z + offset.z
            )
            entity.transform = t

            newEntities.append(entity)
        }

        return (newEntities, blockRemap, clonedBlocks)
        }
    }

    public func entity(for handle: UUID) -> CADEntity? {
        documentLock.withLock { entityRegistry[handle] }
    }

    // Legacy Array copy (Avoid using in performance loops)
    public var allEntities: [CADEntity] {
        documentLock.withLock { Array(entityRegistry.values) }
    }

    // Fast O(1) properties for UI and Rendering.
    //
    // Every one of these takes `documentLock`: the main thread reads them
    // per frame (status bar, snap, hit testing) while a detached
    // AutoLISP/MCP evaluator may mutate the registry. An unlocked
    // `Dictionary.count`/`values` racing a rehashing write is undefined
    // behavior and was the reported crash (access violation in
    // `entityCount` while a Lisp function ran).
    public var entityCount: Int { documentLock.withLock { entityRegistry.count } }

    /// Snapshot copy of the registry's values. The dictionary copy is taken
    /// under `documentLock` (CoW makes the copy itself O(1)), so iterating
    /// the result is safe even while a background evaluator mutates the
    /// live registry. Prefer `withEntities(_:)` on hot per-frame paths to
    /// avoid pinning superseded storage.
    public var entitiesView: Dictionary<UUID, CADEntity>.Values {
        documentLock.withLock { entityRegistry }.values
    }

    /// Scoped locked iteration over the live registry. Holds `documentLock`
    /// for the closure body: the fastest safe path for per-frame filters
    /// (snap, hit testing). Do not escape the view outside the closure,
    /// and do not do long work while holding the lock.
    public func withEntities<R>(_ body: (Dictionary<UUID, CADEntity>.Values) -> R) -> R {
        documentLock.withLock { body(entityRegistry.values) }
    }

    /// One locked read of the status-bar inputs (count + active layer
    /// name), so the per-window status line never observes a torn mix of a
    /// Lisp write landing between separate reads.
    public func statusBarSnapshot() -> (entityCount: Int, layerName: String?) {
        documentLock.withLock {
            let count = entityRegistry.count
            let name: String?
            if let id = activeLayerID, let layer = layerTable[id] {
                name = layer.name
            } else {
                name = nil
            }
            return (count, name)
        }
    }

    /// World-space bounds of geometry that can actually be drawn in the current document.
    /// This walks the renderable primitives instead of trusting cached entity boxes so rotated
    /// text, SHX glyphs, dimension blocks, arcs, ellipses, and splines match what is displayed.
    public func renderableWorldBoundingBox(visibleLayersOnly: Bool = true) -> BoundingBox3D? {
        documentLock.withLock {
            if visibleLayersOnly, cachedVisibleBoundsValid,
               cachedVisibleBoundsRevision == renderRevision { return cachedVisibleBounds }
            if !visibleLayersOnly, cachedAllBoundsValid,
               cachedAllBoundsRevision == renderRevision { return cachedAllBounds }
            var bounds = CADRenderBoundsAccumulator()

        let layersByName = visibleLayersOnly ? layersByUppercasedName() : [:]
        // Rasters that never loaded render nothing; keep them out of extents.
        let drawableImageNames = Set(effectiveImageStore.keys)

        for entity in entityRegistry.values {
            guard let layer = layerTable[entity.layerID] else { continue }
            if visibleLayersOnly && !layer.isEffectivelyVisible { continue }
            if visibleLayersOnly && isolatedHiddenHandles.contains(entity.handle) { continue }

            let entityBackgroundScale: Double?
            if let value = entity.xdata["dxf.mtextBackgroundScale"],
               case .double(let scale) = value {
                entityBackgroundScale = scale
            } else {
                entityBackgroundScale = nil
            }
            let entityBackgroundUsesViewportColor: Bool
            if let value = entity.xdata["dxf.mtextBackgroundUsesViewportColor"],
               case .int(let flag) = value {
                entityBackgroundUsesViewportColor = flag != 0
            } else {
                entityBackgroundUsesViewportColor = false
            }
            let entityHasBackgroundColor: Bool
            if let value = entity.xdata["dxf.mtextBackgroundColor"],
               case .string(let hex) = value {
                entityHasBackgroundColor = ColorRGBA(hex: hex) != nil
            } else {
                entityHasBackgroundColor = false
            }

            if let value = entity.xdata["dxf.text"],
               case .string(let rawText) = value,
               !rawText.isEmpty {
                let displayText: String
                if let formattedValue = entity.xdata["dxf.formattedText"],
                   case .string(let json) = formattedValue,
                   let data = json.data(using: .utf8),
                   let formatted = try? JSONDecoder().decode(FormattedText.self, from: data) {
                    displayText = formatted.toPlainText()
                } else {
                    displayText = rawText
                }

                let height: Double
                if let heightValue = entity.xdata["dxf.textHeight"],
                   case .double(let value) = heightValue {
                    height = value
                } else {
                    height = 2.5
                }
                let style: String?
                if let styleValue = entity.xdata["dxf.textStyle"],
                   case .string(let value) = styleValue {
                    style = value
                } else {
                    style = nil
                }
                let alignH: Int
                if let alignValue = entity.xdata["dxf.alignH"],
                   case .int(let value) = alignValue {
                    alignH = value
                } else {
                    alignH = 0
                }
                let alignV: Int
                if let alignValue = entity.xdata["dxf.alignV"],
                   case .int(let value) = alignValue {
                    alignV = value
                } else {
                    alignV = 0
                }
                let width: Double?
                if let widthValue = entity.xdata["dxf.mtextWidth"],
                   case .double(let value) = widthValue {
                    width = value
                } else {
                    width = nil
                }

                includeRenderedTextBounds(
                    text: displayText,
                    position: .zero,
                    height: height,
                    rotation: 0,
                    style: style,
                    alignH: alignH,
                    alignV: alignV,
                    mtextWidth: width,
                    transform: entity.transform,
                    textXData: entity.xdata,
                    backgroundScale: entityBackgroundScale,
                    hasVisibleBackground: entityBackgroundUsesViewportColor || entityHasBackgroundColor,
                    into: &bounds)
                continue
            }

            var geometry: [CADPrimitive]
            var primitiveStyles: [Int: CADPrimitiveStyle]
            var primitiveXData: [Int: [String: XDataValue]]
            if let blockID = entity.blockID {
                guard let definedBlock = blockTable[blockID],
                      !definedBlock.isInternalTableDisplayBlock else { continue }
                // Xref fast path: cached shadow box instead of walking
                // potentially millions of primitives on the main thread.
                // Falls through to the walk only when visibility filtering
                // could shrink the box.
                if definedBlock.isXref, entity.arrayData == nil,
                   let effective = effectiveBlock(for: blockID) {
                    let needsWalk = visibleLayersOnly && effective.primitiveStyles.values.contains {
                        !CADPrimitiveVisibility.isVisible(style: $0, layersByName: layersByName)
                    }
                    if !needsWalk {
                        let localBox = effective.geometry.isEmpty
                            ? CADBlock.computeBoundingBox(
                                from: CADRendererBridge.unresolvedXrefPlaceholder(
                                    blockName: effective.name))
                            : effective.localBoundingBox
                        let worldBox = BoundingBox3D(
                            transforming: localBox, by: entity.transform)
                        bounds.include(worldBox.min)
                        bounds.include(worldBox.max)
                        continue
                    }
                }
                guard let block = effectiveBlock(for: blockID),
                      !block.geometry.isEmpty || !block.attributeDefinitions.isEmpty
                else { continue }
                geometry = block.geometry
                primitiveStyles = block.primitiveStyles
                primitiveXData = block.primitiveXData
                // Attribute value text participates in extents like any
                // other visible block member.
                if !block.attributeDefinitions.isEmpty {
                    for item in CADAttributeDisplay.styledPrimitivesWithXData(
                        definitions: block.attributeDefinitions,
                        values: entity.attributeValues) {
                        primitiveXData[geometry.count] = item.xdata
                        geometry.append(item.primitive)
                    }
                }
            } else {
                guard let localGeometry = entity.localGeometry,
                      !localGeometry.isEmpty else { continue }
                geometry = localGeometry
                primitiveStyles = [:]
                primitiveXData = [:]
            }

            let transforms: [Transform3D]
            if let array = entity.arrayData {
                let path = CADArrayPathResolver.points(
                    for: array,
                    containerTransform: entity.transform,
                    document: self)
                transforms = array.evaluatedInstances(pathPoints: path).map {
                    entity.transform.multiplying(by: $0.transform)
                }
            } else {
                transforms = [entity.transform]
            }

            for transform in transforms {
                for (index, primitive) in geometry.enumerated() {
                    if visibleLayersOnly,
                       !CADPrimitiveVisibility.isVisible(
                           style: primitiveStyles[index], layersByName: layersByName) {
                        continue
                    }
                    let primitiveStyle = primitiveStyles[index]
                    let backgroundScale = primitiveStyle?.textBackgroundScale
                        ?? entityBackgroundScale
                    let hasVisibleBackground =
                        primitiveStyle?.textBackgroundUsesViewportColor == true
                        || primitiveStyle?.textBackgroundColor != nil
                        || entityBackgroundUsesViewportColor
                        || entityHasBackgroundColor
                    includePrimitiveRenderBounds(
                        primitive,
                        transform: transform,
                        textXData: entity.blockID == nil
                            ? entity.xdata
                            : (primitiveXData[index] ?? [:]),
                        backgroundScale: backgroundScale,
                        hasVisibleBackground: hasVisibleBackground,
                        drawableImageNames: drawableImageNames,
                        into: &bounds)
                }
            }
        }

        let result = bounds.boundingBox

        if visibleLayersOnly {
            cachedVisibleBounds = result
            cachedVisibleBoundsValid = true
            cachedVisibleBoundsRevision = renderRevision
        } else {
            cachedAllBounds = result
            cachedAllBoundsValid = true
            cachedAllBoundsRevision = renderRevision
        }
        return result
        }
    }

    private func includePrimitiveRenderBounds(
        _ primitive: CADPrimitive,
        transform: Transform3D,
        textXData: [String: XDataValue],
        backgroundScale: Double?,
        hasVisibleBackground: Bool,
        drawableImageNames: Set<String> = [],
        into bounds: inout CADRenderBoundsAccumulator
    ) {
        func includeTransformed(_ points: [Vector3]) {
            for point in points {
                bounds.include(transform.transformPoint(point))
            }
        }

        switch primitive {
        case .point(let position, _):
            bounds.include(transform.transformPoint(position))

        case .line(let start, let end, _):
            bounds.include(transform.transformPoint(start))
            bounds.include(transform.transformPoint(end))

        case .rect(let origin, let size, _),
             .fillRect(let origin, let size, _):
            includeTransformed([
                origin,
                Vector3(x: origin.x + size.x, y: origin.y, z: origin.z),
                Vector3(x: origin.x + size.x, y: origin.y + size.y, z: origin.z),
                Vector3(x: origin.x, y: origin.y + size.y, z: origin.z),
            ])

        case .polygon(let points, _),
             .fillPolygon(let points, _):
            includeTransformed(points)

        case .polyline(let path, _):
            guard !path.isHatchBoundaryCarrier else { return }
            let hasCurves = !path.hatchEdges.isEmpty
                || path.vertices.contains { abs($0.bulge) > 1e-12 }
            let points = hasCurves
                ? path.tessellatedPoints(segmentsPerRadian: 16.0)
                : path.vertices.map { $0.position }
            includeTransformed(points)

        case .fillComplexPolygon(let outer, let holes, _),
             .gradient(let outer, let holes, _, _, _, _):
            includeTransformed(outer)
            for hole in holes { includeTransformed(hole) }

        case .circle(let center, let radius, _):
            includeConicBounds(
                center: center,
                axisX: Vector3(x: radius, y: 0, z: 0),
                axisY: Vector3(x: 0, y: radius, z: 0),
                transform: transform,
                into: &bounds)

        case .arc(let center, let radius, let startAngle, let endAngle, _):
            includeArcBounds(
                center: center,
                radius: radius,
                startAngle: startAngle,
                endAngle: endAngle,
                transform: transform,
                into: &bounds)

        case .spline(let controlPoints, let knots, let degree, let weights, _):
            guard !controlPoints.isEmpty else { return }
            let worldControlPoints = controlPoints.map { transform.transformPoint($0) }
            guard worldControlPoints.count >= 2 else {
                bounds.include(contentsOf: worldControlPoints)
                return
            }
            var minPoint = worldControlPoints[0]
            var maxPoint = worldControlPoints[0]
            for point in worldControlPoints.dropFirst() {
                minPoint.x = min(minPoint.x, point.x)
                minPoint.y = min(minPoint.y, point.y)
                minPoint.z = min(minPoint.z, point.z)
                maxPoint.x = max(maxPoint.x, point.x)
                maxPoint.y = max(maxPoint.y, point.y)
                maxPoint.z = max(maxPoint.z, point.z)
            }
            let diagonal = max((maxPoint - minPoint).magnitude, 1.0)
            let evaluated = NURBSEvaluator.evaluateAdaptiveByKnotSpans(
                degree: degree,
                knots: knots,
                controlPoints: worldControlPoints,
                weights: weights ?? Array(repeating: 1.0, count: worldControlPoints.count),
                chordTolerance: max(0.001, diagonal / 5000.0),
                maxDepth: 10,
                maxSegments: 4096)
            bounds.include(contentsOf: evaluated.isEmpty ? worldControlPoints : evaluated)

        case .penStroke(let vertices, _, _):
            let stabilization = PenStrokeStabilizationSettings.from(xdata: textXData)
            if stabilization.useSpline,
               let fit = PenStrokeSplineFitter.fit(
                vertices: vertices,
                settings: stabilization) {
                let worldControls = fit.controlVertices.map {
                    transform.transformPoint($0.position)
                }
                bounds.include(contentsOf: worldControls)
            } else {
                let worldPoints = vertices.map { transform.transformPoint($0.position) }
                bounds.include(contentsOf: worldPoints)
            }

        case .text(
            let position, let text, let height, let rotation, let style,
            let alignH, let alignV, let mtextWidth, _
        ):
            includeRenderedTextBounds(
                text: text,
                position: position,
                height: height,
                rotation: rotation,
                style: style,
                alignH: alignH,
                alignV: alignV,
                mtextWidth: mtextWidth,
                transform: transform,
                textXData: textXData,
                backgroundScale: backgroundScale,
                hasVisibleBackground: hasVisibleBackground,
                into: &bounds)

        case .ellipse(let center, let majorAxis, let minorRatio, _):
            let minorAxis = Vector3(
                x: -majorAxis.y * minorRatio,
                y: majorAxis.x * minorRatio,
                z: 0)
            includeConicBounds(
                center: center,
                axisX: majorAxis,
                axisY: minorAxis,
                transform: transform,
                into: &bounds)

        case .hatch(let boundary, _, _, _, _, _):
            includeTransformed(boundary)

        case .hatchPath(let boundary, let holes, _, _, _, _, _):
            includeTransformed(boundary.tessellatedPoints(segmentsPerRadian: 16.0))
            for hole in holes {
                includeTransformed(hole.tessellatedPoints(segmentsPerRadian: 16.0))
            }

        case .ray(let start, _, _):
            bounds.include(transform.transformPoint(start))

        case .xline(let point, _, _):
            bounds.include(transform.transformPoint(point))

        case .image(let insertion, let uAxis, let vAxis, let imageName, let clipBoundary, _):
            // Unresolved raster (missing file) renders nothing, so it must
            // not stretch zoom extents either. Repair via the xref palette.
            guard drawableImageNames.contains(imageName) else { break }
            if let clipBoundary, clipBoundary.count >= 2 {
                includeTransformed(clipBoundary)
            } else {
                includeTransformed([
                    insertion,
                    insertion + uAxis,
                    insertion + uAxis + vAxis,
                    insertion + vAxis,
                ])
            }

        case .table(let data, let origin, _):
            let size = DataTableTessellator.computeSize(data: data)
            includeTransformed([
                origin,
                Vector3(x: origin.x + size.width, y: origin.y, z: origin.z),
                Vector3(x: origin.x + size.width, y: origin.y + size.height, z: origin.z),
                Vector3(x: origin.x, y: origin.y + size.height, z: origin.z),
            ])
        }
    }

    private func includeConicBounds(
        center: Vector3,
        axisX: Vector3,
        axisY: Vector3,
        transform: Transform3D,
        into bounds: inout CADRenderBoundsAccumulator
    ) {
        let worldCenter = transform.transformPoint(center)
        let worldAxisX = transform.transformPoint(center + axisX) - worldCenter
        let worldAxisY = transform.transformPoint(center + axisY) - worldCenter
        let extentX = hypot(worldAxisX.x, worldAxisY.x)
        let extentY = hypot(worldAxisX.y, worldAxisY.y)
        let extentZ = hypot(worldAxisX.z, worldAxisY.z)
        bounds.include(Vector3(
            x: worldCenter.x - extentX,
            y: worldCenter.y - extentY,
            z: worldCenter.z - extentZ))
        bounds.include(Vector3(
            x: worldCenter.x + extentX,
            y: worldCenter.y + extentY,
            z: worldCenter.z + extentZ))
    }

    private func includeArcBounds(
        center: Vector3,
        radius: Double,
        startAngle: Double,
        endAngle: Double,
        transform: Transform3D,
        into bounds: inout CADRenderBoundsAccumulator
    ) {
        guard center.x.isFinite, center.y.isFinite, radius.isFinite,
              startAngle.isFinite, endAngle.isFinite, radius > 0 else { return }

        let twoPi = 2.0 * Double.pi
        let rawSweep = endAngle - startAngle
        if abs(rawSweep) >= twoPi - 1e-12 {
            includeConicBounds(
                center: center,
                axisX: Vector3(x: radius, y: 0, z: 0),
                axisY: Vector3(x: 0, y: radius, z: 0),
                transform: transform,
                into: &bounds)
            return
        }

        var sweep = rawSweep
        if sweep < 0 { sweep += twoPi }
        let worldCenter = transform.transformPoint(center)
        let worldAxisX = transform.transformPoint(
            Vector3(x: center.x + radius, y: center.y, z: center.z)) - worldCenter
        let worldAxisY = transform.transformPoint(
            Vector3(x: center.x, y: center.y + radius, z: center.z)) - worldCenter

        func positiveRemainder(_ value: Double) -> Double {
            let remainder = value.truncatingRemainder(dividingBy: twoPi)
            return remainder < 0 ? remainder + twoPi : remainder
        }
        func isOnSweep(_ angle: Double) -> Bool {
            positiveRemainder(angle - startAngle) <= sweep + 1e-12
        }
        func worldPoint(at angle: Double) -> Vector3 {
            worldCenter
                + worldAxisX * cos(angle)
                + worldAxisY * sin(angle)
        }

        var candidates = [startAngle, startAngle + sweep]
        let xExtremum = atan2(worldAxisY.x, worldAxisX.x)
        let yExtremum = atan2(worldAxisY.y, worldAxisX.y)
        let zExtremum = atan2(worldAxisY.z, worldAxisX.z)
        candidates.append(contentsOf: [
            xExtremum, xExtremum + Double.pi,
            yExtremum, yExtremum + Double.pi,
            zExtremum, zExtremum + Double.pi,
        ])
        for angle in candidates where isOnSweep(angle) {
            bounds.include(worldPoint(at: angle))
        }
    }

    private func includeRenderedTextBounds(
        text: String,
        position: Vector3,
        height: Double,
        rotation: Double,
        style: String?,
        alignH: Int,
        alignV: Int,
        mtextWidth: Double?,
        transform: Transform3D,
        textXData: [String: XDataValue],
        backgroundScale: Double?,
        hasVisibleBackground: Bool,
        into bounds: inout CADRenderBoundsAccumulator
    ) {
        let textStyle = CADTextStyle.resolve(style, in: textStyles)
        if CADFontManager.isTextSuppressedByMissingBigFont(
            style: style,
            textStyles: textStyles,
            xdata: textXData) {
            return
        }

        let heightOverride: Bool
        if let value = textXData["dxf.textHeightOverride"],
           case .int(let flag) = value {
            heightOverride = flag != 0
        } else {
            heightOverride = textXData["dxf.textEntityType"] != nil
        }
        let effectiveHeight =
            heightOverride || textStyle.fixedHeight <= 0
            ? height
            : textStyle.fixedHeight

        let isMText: Bool
        if let value = textXData["dxf.textEntityType"],
           case .string(let entityType) = value {
            isMText = entityType.uppercased() == "MTEXT"
        } else {
            isMText = mtextWidth != nil
        }

        let entityWidthFactor: Double
        if !isMText,
           let value = textXData["dxf.textWidthScale"],
           case .double(let width) = value,
           width > 0 {
            entityWidthFactor = width
        } else {
            entityWidthFactor = 1.0
        }
        let widthFactorOverride: Bool
        if !isMText,
           let value = textXData["dxf.textWidthScaleOverride"],
           case .int(let flag) = value {
            widthFactorOverride = flag != 0
        } else {
            widthFactorOverride = !isMText && abs(entityWidthFactor - 1.0) > 1e-12
        }
        let effectiveWidthFactor = widthFactorOverride
            ? entityWidthFactor
            : textStyle.widthFactor

        let entityOblique: Double
        if !isMText,
           let value = textXData["dxf.textOblique"],
           case .double(let angle) = value {
            entityOblique = angle
        } else {
            entityOblique = 0
        }
        let obliqueOverride: Bool
        if !isMText,
           let value = textXData["dxf.textObliqueOverride"],
           case .int(let flag) = value {
            obliqueOverride = flag != 0
        } else {
            obliqueOverride = !isMText && abs(entityOblique) > 1e-12
        }
        let effectiveOblique = obliqueOverride
            ? entityOblique
            : textStyle.obliqueAngle

        let textFitWidth: Double?
        if !isMText, let fw = textXData["dxf.textFitWidth"], case .double(let v) = fw, v > 0 { textFitWidth = v }
        else { textFitWidth = nil }
        let genFlags: Int = { if !isMText, let g = textXData["dxf.textGenerationFlags"], case .int(let v) = g { return v }; return 0 }()
        let mirrorX = !isMText && (genFlags & 2) != 0
        let mirrorY = !isMText && (genFlags & 4) != 0
        let isVertical: Bool = { if isMText, let d = textXData["dxf.mtextDirection"], case .int(let v) = d { return v == 3 }; return false }()
        let lineSpacing: Double = { if let s = textXData["dxf.mtextLineSpacing"], case .double(let v) = s, v > 0 { return v }; return 1.0 }()

        guard !text.isEmpty, effectiveHeight.isFinite, effectiveHeight > 0,
              rotation.isFinite else { return }

        let origin = transform.transformPoint(position)
        let localX = Vector3(x: cos(rotation), y: sin(rotation), z: 0)
        let localY = Vector3(x: -sin(rotation), y: cos(rotation), z: 0)
        let worldX = transform.transformPoint(position + localX) - origin
        let worldY = transform.transformPoint(position + localY) - origin
        let worldHeight = effectiveHeight * max(worldY.magnitude, 1e-12)
        // For Fit/Aligned TEXT the span doubles as the estimate width
        // (renderText still receives it separately as fitWidth).
        let worldWidth = (isMText ? mtextWidth : (textFitWidth ?? mtextWidth)).map { $0 * max(worldX.magnitude, 1e-12) }
        let worldFitWidth = textFitWidth.map { $0 * max(worldX.magnitude, 1e-12) }
        let worldRotation = atan2(worldX.y, worldX.x)
        let fontFile = CADFontManager.resolveTextStyleFont(
            styleName: style,
            textStyleFonts: textStyleFonts)

        if let font = CADFontManager.getOrLoadSHXFont(filename: fontFile) {
            let primitives = font.renderText(
                text,
                origin: origin,
                height: worldHeight,
                rotation: worldRotation,
                alignH: alignH,
                alignV: alignV,
                widthFactor: effectiveWidthFactor,
                obliqueAngle: effectiveOblique,
                maxWidth: worldWidth, fitWidth: worldFitWidth,
                mirrorX: mirrorX, mirrorY: mirrorY,
                vertical: isVertical, lineSpacingFactor: lineSpacing)
            for primitive in primitives {
                if case .line(let start, let end, _) = primitive {
                    bounds.include(start)
                    bounds.include(end)
                }
            }
        } else {
            includeEstimatedTextRectangle(
                text: text,
                origin: origin,
                height: worldHeight,
                rotation: worldRotation,
                alignH: alignH,
                alignV: alignV,
                mtextWidth: worldWidth,
                margin: 0,
                into: &bounds)
        }

        if let scale = backgroundScale,
           scale >= 1.0,
           hasVisibleBackground {
            includeEstimatedTextRectangle(
                text: text,
                origin: origin,
                height: worldHeight,
                rotation: worldRotation,
                alignH: alignH,
                alignV: alignV,
                mtextWidth: worldWidth,
                margin: max(0.0, (scale - 1.0) * worldHeight * 0.5),
                into: &bounds)
        }
    }

    private func includeEstimatedTextRectangle(
        text: String,
        origin: Vector3,
        height: Double,
        rotation: Double,
        alignH: Int,
        alignV: Int,
        mtextWidth: Double?,
        margin: Double,
        into bounds: inout CADRenderBoundsAccumulator
    ) {
        let textBounds = CADEntity.estimateTextLocalBounds(
            text: text,
            height: height,
            alignH: alignH,
            alignV: alignV,
            mtextWidth: mtextWidth)
        let cosRotation = cos(rotation)
        let sinRotation = sin(rotation)
        let corners = [
            (textBounds.minX - margin, textBounds.minY - margin),
            (textBounds.maxX + margin, textBounds.minY - margin),
            (textBounds.maxX + margin, textBounds.maxY + margin),
            (textBounds.minX - margin, textBounds.maxY + margin),
        ]
        for corner in corners {
            bounds.include(Vector3(
                x: origin.x + corner.0 * cosRotation - corner.1 * sinRotation,
                y: origin.y + corner.0 * sinRotation + corner.1 * cosRotation,
                z: origin.z))
        }
    }

    public func updateTransform(for handle: UUID, to newTransform: Transform3D) {
        pushUndo()
        guard var entity = entityRegistry[handle] else { return }
        entity.transform = newTransform
        entityRegistry[handle] = preparedEntityForStorage(entity)
        refreshPathArrays(dependingOn: handle)
        markEdited(regenerate: true)
        invalidateEntityGrid()
    }

    public func updateTransformLive(for handle: UUID, to newTransform: Transform3D) {
        guard var entity = entityRegistry[handle] else { return }
        entity.transform = newTransform
        entityRegistry[handle] = preparedEntityForStorage(entity)
        refreshPathArrays(dependingOn: handle)
        markEdited(regenerate: true)
    }

    public func moveEntity(handle: UUID, by delta: Vector3) {
        guard let entity = entityRegistry[handle] else { return }
        var newTransform = entity.transform
        newTransform.position = Vector3(
            x: entity.transform.position.x + delta.x,
            y: entity.transform.position.y + delta.y,
            z: entity.transform.position.z + delta.z
        )
        updateTransform(for: handle, to: newTransform)   // invalidates grid
    }

    /// Replaces a stored entity (same handle) under a single undo snapshot.
    /// Used by entmod and scripted commands that rewrite entity data.
    public func replaceEntity(_ entity: CADEntity) {
        documentLock.withLock {
            pushUndo()
            entityRegistry[entity.handle] = preparedEntityForStorage(entity)
            markEdited(regenerate: true)
            invalidateEntityGrid()
        }
    }

    public func updateLayer(for handle: UUID, to layerID: UUID) {
        pushUndo()
        guard var entity = entityRegistry[handle] else { return }
        entity.layerID = layerID
        entityRegistry[handle] = entity
        markEdited(regenerate: true)
        // Layer reassignment does not change geometry/position; no grid invalidation.
    }

    /// Bulk layer reassignment — pushes a single undo entry for all entities.
    public func reassignEntities(handles: Set<UUID>, to layerID: UUID) {
        guard !handles.isEmpty else { return }
        pushUndo()
        for handle in handles {
            guard var entity = entityRegistry[handle] else { continue }
            entity.layerID = layerID
            entityRegistry[handle] = entity
        }
        markEdited(regenerate: true)
        // Layer reassignment does not change geometry/position; no grid invalidation.
    }

    /// Update an entity's local geometry (for vertex drag finalization).
    public func updateEntityGeometry(for handle: UUID, geometry: [CADPrimitive]) {
        documentLock.withLock {
            pushUndo()
            guard var entity = entityRegistry[handle] else { return }
            entity.localGeometry = geometry
            entity.localBoundingBox = CADEntity.computeLocalBoundingBox(
                blockID: entity.blockID, localGeometry: geometry)
            entity.updateAnchorCache()   // anchors live in local space; geometry changed
            entityRegistry[handle] = entity
            refreshPathArrays(dependingOn: handle)
            markEdited(regenerate: true)
            invalidateEntityGrid()
        }
    }

    /// Update entity without pushing undo — for live property editing.
    public func updateEntityLive(_ entity: CADEntity) {
        documentLock.withLock {
            guard entityRegistry[entity.handle] != nil else { return }
            let updated = preparedEntityForStorage(entity)
            entityRegistry[updated.handle] = updated
            refreshPathArrays(dependingOn: updated.handle)
            // Don't invalidate grid or push undo.
            markEdited(regenerate: true)
        }
    }

    /// Update entity with undo.
    public func updateEntity(_ entity: CADEntity) {
        documentLock.withLock {
            pushUndo()
            guard entityRegistry[entity.handle] != nil else { return }
            let updated = preparedEntityForStorage(entity)
            entityRegistry[updated.handle] = updated
            refreshPathArrays(dependingOn: updated.handle)
            markEdited(regenerate: true)
            invalidateEntityGrid()
        }
    }

    public func updateEntities(_ entities: [CADEntity]) {
        documentLock.withLock {
            let existing = entities.filter { entityRegistry[$0.handle] != nil }
            guard !existing.isEmpty else { return }
            pushUndo()
            for entity in existing {
                let updated = preparedEntityForStorage(entity)
                entityRegistry[updated.handle] = updated
            }
            refreshPathArrays(dependingOn: Set(existing.map(\.handle)))
            markEdited(regenerate: true)
            invalidateEntityGrid()
        }
    }

    /// Update entity geometry without pushing undo — for live grip editing.
    /// The caller (finalizeVertexDrag) will push a single undo entry on mouse-up.
    public func updateEntityGeometryLive(for handle: UUID, geometry: [CADPrimitive]) {
        documentLock.withLock {
            guard var entity = entityRegistry[handle] else { return }
            entity.localGeometry = geometry
            entity.localBoundingBox = CADEntity.computeLocalBoundingBox(
                blockID: entity.blockID, localGeometry: geometry)
            // Refresh anchors here too: arcs/circles/splines never go through the
            // finalize path (gripEditedGeometryNeedsFinalize excludes them), so the
            // live write is the ONLY place their anchors can be kept in sync.
            entity.updateAnchorCache()
            entityRegistry[handle] = entity
            refreshPathArrays(dependingOn: handle)
            // Don't invalidate entity grid during live drag — only on finalize
        }
    }

    /// Update block geometry without pushing undo — for live grip editing.
    public func updateBlockGeometryLive(
        handle: UUID,
        geometry: [CADPrimitive],
        primitiveStyles: [Int: CADPrimitiveStyle]? = nil,
        primitiveXData: [Int: [String: XDataValue]]? = nil
    ) {
        guard blockTable[handle]?.isXref != true else { return }
        guard var block = blockTable[handle] else { return }
        block.geometry = geometry
        block.primitiveStyles = (primitiveStyles ?? block.primitiveStyles).filter {
            $0.key >= 0 && $0.key < geometry.count
        }
        block.primitiveXData = (primitiveXData ?? block.primitiveXData).filter {
            $0.key >= 0 && $0.key < geometry.count && !$0.value.isEmpty
        }
        block.updateBoundingBox()
        blockTable[handle] = block
        blockGridCache.removeValue(forKey: handle)
        let affectedHandles = entityRegistry.values
            .filter { $0.blockID == handle }
            .map(\.handle)
        for entityHandle in affectedHandles {
            if let entity = entityRegistry[entityHandle] {
                entityRegistry[entityHandle] = preparedEntityForStorage(entity)
            }
        }
        refreshPathArrays(dependingOn: Set(affectedHandles))
        invalidateEntityGrid()
    }

    public func setXData(for handle: UUID, key: String, value: XDataValue) {
        pushUndo()
        guard var entity = entityRegistry[handle] else { return }
        entity.xdata[key] = value
        entityRegistry[handle] = entity
        markEdited(regenerate: false)
        // xdata does not affect bounds; no grid invalidation.
    }

    /// Remove an XData key from an entity (reverting to layer default).
    public func removeXData(for handle: UUID, key: String) {
        pushUndo()
        guard var entity = entityRegistry[handle] else { return }
        entity.xdata.removeValue(forKey: key)
        entityRegistry[handle] = entity
        markEdited(regenerate: false)
    }

    /// Set the draw order for an entity. Pushes undo, marks dirty.
    /// Does not invalidate the spatial grid (draw order does not affect geometry).
    public func setDrawOrder(for handle: UUID, to drawOrder: Int) {
        pushUndo()
        guard var entity = entityRegistry[handle] else { return }
        entity.drawOrder = drawOrder
        entityRegistry[handle] = entity
        markEdited(regenerate: true)
    }

    // MARK: - Bulk XData Setters

    /// Set an XData key-value pair on all given entities in a single undo step.
    public func setXDataForAll(handles: Set<UUID>, key: String, value: XDataValue) {
        guard !handles.isEmpty else { return }
        pushUndo()
        for handle in handles {
            guard var entity = entityRegistry[handle] else { continue }
            entity.xdata[key] = value
            entityRegistry[handle] = entity
        }
        markEdited(regenerate: false)
    }

    /// Remove an XData key from all given entities in a single undo step.
    public func removeXDataForAll(handles: Set<UUID>, key: String) {
        guard !handles.isEmpty else { return }
        pushUndo()
        for handle in handles {
            guard var entity = entityRegistry[handle] else { continue }
            entity.xdata.removeValue(forKey: key)
            entityRegistry[handle] = entity
        }
        markEdited(regenerate: false)
    }

    /// Set the draw order on all given entities in a single undo step.
    public func setDrawOrderForAll(handles: Set<UUID>, to drawOrder: Int) {
        guard !handles.isEmpty else { return }
        pushUndo()
        for handle in handles {
            guard var entity = entityRegistry[handle] else { continue }
            entity.drawOrder = drawOrder
            entityRegistry[handle] = entity
        }
        markEdited(regenerate: true)
    }

    /// Set distinct draw orders from a handle→order map in a single undo step.
    /// Unknown handles are skipped. Used by draw-order commands, which must
    /// materialize explicit orders (fresh entities default to `Int.max`) and
    /// relocate a block while preserving visual order — all atomically.
    public func setDrawOrders(_ orders: [UUID: Int]) {
        guard !orders.isEmpty else { return }
        pushUndo()
        for (handle, order) in orders {
            guard var entity = entityRegistry[handle] else { continue }
            entity.drawOrder = order
            entityRegistry[handle] = entity
        }
        markEdited(regenerate: true)
    }

    /// Apply a full set of matchable properties to a single entity in one undo step.
    /// Used by MATCHPROP to copy all visual properties atomically.
    /// - Parameters:
    ///   - handle: The destination entity handle.
    ///   - layerID: Layer to assign.
    ///   - colorXData: If non-nil, sets dxf.color XData. If nil, removes dxf.color.
    ///   - lineWeightXData: If non-nil, sets dxf.lineWeight XData. If nil, removes dxf.lineWeight.
    ///   - lineTypeXData: If non-nil, sets dxf.lineType XData. If nil, removes dxf.lineType.
    ///   - drawOrder: Draw order value to set.
    public func applyMatchProperties(
        to handle: UUID,
        layerID: UUID,
        colorXData: XDataValue?,
        lineWeightXData: XDataValue?,
        lineTypeXData: XDataValue?,
        drawOrder: Int
    ) {
        guard var entity = entityRegistry[handle] else { return }
        pushUndo()
        entity.layerID = layerID
        if let cv = colorXData {
            entity.xdata["dxf.color"] = cv
        } else {
            entity.xdata.removeValue(forKey: "dxf.color")
        }
        if let lw = lineWeightXData {
            entity.xdata["dxf.lineWeight"] = lw
        } else {
            entity.xdata.removeValue(forKey: "dxf.lineWeight")
        }
        if let lt = lineTypeXData {
            entity.xdata["dxf.lineType"] = lt
        } else {
            entity.xdata.removeValue(forKey: "dxf.lineType")
        }
        entity.drawOrder = drawOrder
        entityRegistry[handle] = entity
        markEdited(regenerate: true)
    }

    /// Result to store after a live (per-mouse-event) transform, without
    /// the full storage prep. Pure transform changes leave local-space
    /// caches (`localBoundingBox`, anchors, pen fit points) untouched, and
    /// `transform`'s didSet already refreshed the world box. Array
    /// instances still go through the full prep because their cached path
    /// folds in the container transform.
    private func liveTransformedEntity(_ entity: CADEntity) -> CADEntity {
        if entity.arrayData == nil {
            return entity
        }
        return preparedEntityForStorage(entity)
    }

    // MARK: - Bulk Transforms

    public func moveEntities(handles: Set<UUID>, by delta: Vector3) {
        documentLock.withLock {
        let targets = handles.filter { entityRegistry[$0]?.isViewportProjected != true }
        guard !targets.isEmpty else { return }
        pushUndo()
        for handle in targets {
            guard var entity = entityRegistry[handle] else { continue }
            var t = entity.transform
            t.position = Vector3(
                x: t.position.x + delta.x,
                y: t.position.y + delta.y,
                z: t.position.z + delta.z
            )
            entity.transform = t
            entityRegistry[handle] = preparedEntityForStorage(entity)
        }
        refreshPathArrays(dependingOn: targets)
        markEdited(regenerate: true)
        invalidateEntityGrid()
        }
    }

    public func moveEntitiesLive(handles: Set<UUID>, by delta: Vector3) {
        let targets = handles.filter { entityRegistry[$0]?.isViewportProjected != true }
        guard !targets.isEmpty else { return }
        for handle in targets {
            guard var entity = entityRegistry[handle] else { continue }
            var t = entity.transform
            t.position = Vector3(
                x: t.position.x + delta.x,
                y: t.position.y + delta.y,
                z: t.position.z + delta.z
            )
            entity.transform = t
            entityRegistry[handle] = liveTransformedEntity(entity)
        }
        refreshPathArrays(dependingOn: targets)
        // Do not push undo or set isDirty. Handled on mouse-up.
    }

    public func rotateEntities(
        handles: Set<UUID>, around center: Vector3, angleDeltaRadians: Double
    ) {
        documentLock.withLock {
        let targets = handles.filter { entityRegistry[$0]?.isViewportProjected != true }
        guard !targets.isEmpty else { return }
        pushUndo()
        let cosR = cos(angleDeltaRadians)
        let sinR = sin(angleDeltaRadians)
        for handle in targets {
            guard var entity = entityRegistry[handle] else { continue }
            let pos = entity.transform.position
            let dx = pos.x - center.x
            let dy = pos.y - center.y
            var t = entity.transform
            t.position = Vector3(
                x: center.x + dx * cosR - dy * sinR,
                y: center.y + dx * sinR + dy * cosR,
                z: pos.z
            )
            t.rotation = entity.transform.rotation + angleDeltaRadians
            entity.transform = t
            entityRegistry[handle] = preparedEntityForStorage(entity)
        }
        refreshPathArrays(dependingOn: targets)
        markEdited(regenerate: true)
        invalidateEntityGrid()
        }
    }

    public func rotateEntitiesLive(
        handles: Set<UUID>, around center: Vector3, angleDeltaRadians: Double
    ) {
        let targets = handles.filter { entityRegistry[$0]?.isViewportProjected != true }
        guard !targets.isEmpty else { return }
        let cosR = cos(angleDeltaRadians)
        let sinR = sin(angleDeltaRadians)
        for handle in targets {
            guard var entity = entityRegistry[handle] else { continue }
            let pos = entity.transform.position
            let dx = pos.x - center.x
            let dy = pos.y - center.y
            var t = entity.transform
            t.position = Vector3(
                x: center.x + dx * cosR - dy * sinR,
                y: center.y + dx * sinR + dy * cosR,
                z: pos.z
            )
            t.rotation = entity.transform.rotation + angleDeltaRadians
            entity.transform = t
            entityRegistry[handle] = liveTransformedEntity(entity)
        }
        refreshPathArrays(dependingOn: targets)
    }

    public func scaleEntities(handles: Set<UUID>, around center: Vector3, factor: Double) {
        documentLock.withLock {
        guard factor > 0 else { return }
        let targets = handles.filter { entityRegistry[$0]?.isViewportProjected != true }
        guard !targets.isEmpty else { return }
        pushUndo()
        for handle in targets {
            guard var entity = entityRegistry[handle] else { continue }
            let pos = entity.transform.position
            let dx = pos.x - center.x
            let dy = pos.y - center.y
            var t = entity.transform
            t.position = Vector3(
                x: center.x + dx * factor,
                y: center.y + dy * factor,
                z: pos.z
            )
            t.scale = Vector3(
                x: t.scale.x * factor,
                y: t.scale.y * factor,
                z: t.scale.z * factor
            )
            entity.transform = t
            entityRegistry[handle] = preparedEntityForStorage(entity)
        }
        refreshPathArrays(dependingOn: targets)
        markEdited(regenerate: true)
        invalidateEntityGrid()
        }
    }

    public func scaleEntitiesLive(handles: Set<UUID>, around center: Vector3, factor: Double) {
        guard factor > 0 else { return }
        let targets = handles.filter { entityRegistry[$0]?.isViewportProjected != true }
        guard !targets.isEmpty else { return }
        for handle in targets {
            guard var entity = entityRegistry[handle] else { continue }
            let pos = entity.transform.position
            let dx = pos.x - center.x
            let dy = pos.y - center.y
            var t = entity.transform
            t.position = Vector3(
                x: center.x + dx * factor,
                y: center.y + dy * factor,
                z: pos.z
            )
            t.scale = Vector3(
                x: t.scale.x * factor,
                y: t.scale.y * factor,
                z: t.scale.z * factor
            )
            entity.transform = t
            entityRegistry[handle] = liveTransformedEntity(entity)
        }
        refreshPathArrays(dependingOn: targets)
    }

    // MARK: - MIRROR Command Support

    /// Outcome counts for one MIRROR apply pass.
    public struct MirrorOutcome: Sendable {
        /// Entities whose transform gained the mirror (edited in place or
        /// duplicated, depending on `eraseSource`).
        public var mirrored: Int = 0
        /// Editable entities skipped because their layer is locked.
        public var lockedSkipped: Int = 0
        /// Entities skipped as viewport-projected render copies.
        public var projectedSkipped: Int = 0
        /// Handles of the mirrored duplicates (copy path only; empty for erase).
        public var newHandles: [UUID] = []
    }

    /// Mirror a set of entities across an XY mirror line in one undo step.
    ///
    /// Each editable entity's transform is composed with the reflection via
    /// `multiplying(by:)` (`entity.transform = mirror * entity.transform`),
    /// exactly like `alignEntities`. With `eraseSource` the sources are
    /// transformed in place; otherwise `duplicateEntities` copies are
    /// reflected and added (named block definitions stay shared, anonymous
    /// `*` blocks are cloned). Viewport-projected entities are skipped and
    /// locked-layer entities are refused with a count, neither touching the
    /// document. Pushes exactly one undo entry when anything mirrors.
    ///
    /// - Parameters:
    ///   - handles: Entity handles to mirror.
    ///   - mirror: Reflection built by `CADGeometryMath.mirrorTransform`.
    ///   - eraseSource: `true` mirrors in place, `false` keeps sources.
    ///   - mirrText: The `MIRRTEXT` value (0 = keep text/attributes readable,
    ///     nonzero = true mirror including text and attributes).
    public func mirrorEntities(
        handles: Set<UUID>,
        mirror: Transform3D,
        eraseSource: Bool,
        mirrText: Int
    ) -> MirrorOutcome {
        return documentLock.withLock {
        var outcome = MirrorOutcome()
        var editable: [UUID] = []
        editable.reserveCapacity(handles.count)
        for handle in handles {
            guard let entity = entityRegistry[handle] else { continue }
            if entity.isViewportProjected {
                outcome.projectedSkipped += 1
                continue
            }
            if let layer = layer(for: entity.layerID), layer.isLocked {
                outcome.lockedSkipped += 1
                continue
            }
            editable.append(handle)
        }
        guard !editable.isEmpty else { return outcome }
        pushUndo()
        let keepReadable = mirrText == 0
        if eraseSource {
            for handle in editable {
                guard var entity = entityRegistry[handle] else { continue }
                let definitions = entity.blockID.flatMap { blockTable[$0]?.attributeDefinitions }
                Self.applyMirrorReflection(
                    to: &entity, mirror: mirror,
                    keepReadable: keepReadable, definitions: definitions)
                entityRegistry[handle] = preparedEntityForStorage(entity)
            }
            refreshPathArrays(dependingOn: Set(editable))
            outcome.mirrored = editable.count
        } else {
            let (copies, _, clonedBlocks) = duplicateEntities(handles: Set(editable))
            for block in clonedBlocks { blockTable[block.handle] = block }
            var newEntities: [CADEntity] = []
            newEntities.reserveCapacity(copies.count)
            for var copy in copies {
                let definitions = copy.blockID.flatMap { blockTable[$0]?.attributeDefinitions }
                Self.applyMirrorReflection(
                    to: &copy, mirror: mirror,
                    keepReadable: keepReadable, definitions: definitions)
                newEntities.append(copy)
            }
            for entity in newEntities {
                entityRegistry[entity.handle] = preparedEntityForStorage(entity)
            }
            refreshPathArrays(dependingOn: Set(newEntities.map(\.handle)))
            outcome.mirrored = newEntities.count
            outcome.newHandles = newEntities.map(\.handle)
        }
        markEdited(regenerate: true)
        invalidateEntityGrid()
        return outcome
        }
    }

    /// Compose the mirror into the entity transform, then (MIRRTEXT = 0)
    /// recompute local text/attribute rotations so the rendered text keeps
    /// its pre-mirror world direction (readable). Text inside block
    /// definitions is block graphics and mirrors fully, like AutoCAD.
    private static func applyMirrorReflection(
        to entity: inout CADEntity,
        mirror: Transform3D,
        keepReadable: Bool,
        definitions: [CADAttributeDefinition]?
    ) {
        let oldTransform = entity.transform
        let newTransform = mirror.multiplying(by: oldTransform)
        entity.transform = newTransform
        guard keepReadable else { return }
        if let prims = entity.localGeometry {
            entity.localGeometry = prims.map { prim in
                guard case .text(
                    let pos, let text, let height, let rotation, let style,
                    let alignH, let alignV, let mtextWidth, let color
                ) = prim else { return prim }
                let world = CADGeometryMath.worldDirection(
                    ofLocalAngle: rotation, at: pos, under: oldTransform)
                let readable = CADGeometryMath.readableRotation(
                    worldDirection: world, under: newTransform, at: pos) ?? rotation
                return .text(
                    position: pos, text: text, height: height, rotation: readable,
                    style: style, alignH: alignH, alignV: alignV,
                    mtextWidth: mtextWidth, color: color)
            }
        }
        if let definitions, !definitions.isEmpty {
            var values = entity.attributeValues
            for definition in definitions {
                let current = values[definition.key]?.rotation ?? definition.rotation
                let world = CADGeometryMath.worldDirection(
                    ofLocalAngle: current, at: definition.position, under: oldTransform)
                let readable = CADGeometryMath.readableRotation(
                    worldDirection: world, under: newTransform,
                    at: definition.position) ?? current
                if var existing = values[definition.key] {
                    existing.rotation = readable
                    values[definition.key] = existing
                } else {
                    values[definition.key] = CADAttributeValue(
                        value: definition.defaultValue, rotation: readable)
                }
            }
            entity.attributeValues = values
        }
    }

    // MARK: - STRETCH Command Support

    /// Outcome counts for one STRETCH apply pass.
    public struct StretchOutcome: Sendable {
        /// Entities whose local geometry was partially stretched.
        public var stretched: Int = 0
        /// Entities moved whole (individually picked or fully enclosed).
        public var movedWhole: Int = 0
        /// Editable entities left unchanged (no defining point enclosed).
        public var unchanged: Int = 0
        /// Editable entities skipped because their layer is locked.
        public var lockedSkipped: Int = 0
        /// Entities skipped as viewport-projected render copies.
        public var projectedSkipped: Int = 0
        /// Handles changed by this pass (stretched + moved whole).
        public var changedHandles: [UUID] = []
    }

    /// Stretch a set of entities by a world-space displacement in one undo step.
    ///
    /// Each entity is classified by `StretchGeometryEngine` against the
    /// captured crossing `regions`: individually picked handles (in
    /// `moveWhole`) and fully enclosed entities shift whole via their
    /// transform; partially enclosed stretchable geometry is rewritten
    /// locally (world-tested, inverse-mapped); whole-only types outside
    /// their base point stay put. Pushes exactly one undo entry when
    /// anything changes; a zero displacement (or an all-unchanged set) is a
    /// no-op that pushes nothing.
    ///
    /// - Parameters:
    ///   - handles: Entity handles to stretch.
    ///   - regions: Captured crossing regions (rects/polygons, world space).
    ///   - moveWhole: Handles that move whole regardless of containment
    ///     (individually picked entities).
    ///   - delta: World-space displacement.
    public func stretchEntities(
        handles: Set<UUID>,
        regions: [StretchRegion],
        moveWhole: Set<UUID>,
        by delta: Vector3
    ) -> StretchOutcome {
        return documentLock.withLock {
        var outcome = StretchOutcome()
        guard delta.magnitude > 1e-12 else { return outcome }
        var editable: [UUID] = []
        editable.reserveCapacity(handles.count)
        for handle in handles {
            guard let entity = entityRegistry[handle] else { continue }
            if entity.isViewportProjected {
                outcome.projectedSkipped += 1
                continue
            }
            if let layer = layer(for: entity.layerID), layer.isLocked {
                outcome.lockedSkipped += 1
                continue
            }
            editable.append(handle)
        }
        guard !editable.isEmpty else { return outcome }
        let preSnapshot = snapshot()
        var movedHandles: [UUID] = []
        var stretchedGeometry: [(UUID, [CADPrimitive])] = []
        for handle in editable {
            guard let entity = entityRegistry[handle] else { continue }
            switch StretchGeometryEngine.stretch(
                entity: entity, regions: regions,
                moveWhole: moveWhole.contains(handle), by: delta) {
            case .unchanged:
                outcome.unchanged += 1
            case .moveWhole:
                movedHandles.append(handle)
            case .stretched(let geometry):
                stretchedGeometry.append((handle, geometry))
            }
        }
        guard !movedHandles.isEmpty || !stretchedGeometry.isEmpty else {
            return outcome
        }
        pushUndo(preSnapshot)
        for handle in movedHandles {
            guard var entity = entityRegistry[handle] else { continue }
            var transform = entity.transform
            transform.position += delta
            entity.transform = transform
            entityRegistry[handle] = preparedEntityForStorage(entity)
        }
        for (handle, geometry) in stretchedGeometry {
            guard var entity = entityRegistry[handle] else { continue }
            entity.localGeometry = geometry
            entityRegistry[handle] = preparedEntityForStorage(entity)
        }
        let changed = Set(movedHandles + stretchedGeometry.map(\.0))
        refreshPathArrays(dependingOn: changed)
        outcome.stretched = stretchedGeometry.count
        outcome.movedWhole = movedHandles.count
        outcome.changedHandles = Array(changed)
        markEdited(regenerate: true)
        invalidateEntityGrid()
        return outcome
        }
    }

    // MARK: - BREAK / BREAKATPOINT Command Support

    /// Outcome counts for one BREAK / BREAKATPOINT apply pass.
    public struct BreakOutcome: Sendable {
        /// Entities whose geometry was split (1 when anything changed).
        public var broken: Int = 0
        /// Entities deleted because the span covered the whole object.
        public var removed: Int = 0
        /// Entities skipped because their layer is locked.
        public var lockedSkipped: Int = 0
        /// Entities skipped as viewport-projected render copies.
        public var projectedSkipped: Int = 0
        /// Handles changed by this pass (original + new second pieces).
        public var changedHandles: [UUID] = []
        /// Handles of newly created second pieces.
        public var newHandles: [UUID] = []
        /// True when the entity kind cannot be broken (fail-closed signal
        /// for scripted callers; interactive callers show `message`).
        public var rejected: Bool = false
        /// User-facing message (rejection reason or result summary).
        public var message: String?
    }

    /// Break one entity between two world points in a single undo step.
    ///
    /// The first point is projected onto the object; the span between the
    /// two (clamped) params is erased. The head piece keeps the original
    /// handle, layer, transform, draw order, and xdata (linetype/lineweight
    /// survive); the tail piece becomes a new entity copying those props.
    /// Equal points (BREAKATPOINT, or typed `@`) split with no gap.
    /// Unsupported kinds fail closed with a message and push no undo.
    ///
    /// - Parameters:
    ///   - handle: Entity to break.
    ///   - firstWorld: First break point (pick; projected onto the object).
    ///   - secondWorld: Second break point (a point beyond an end removes
    ///     that end).
    public func breakEntity(
        handle: UUID,
        firstWorld: Vector3,
        secondWorld: Vector3
    ) -> BreakOutcome {
        return documentLock.withLock {
        var outcome = BreakOutcome()
        guard let entity = entityRegistry[handle] else {
            outcome.message = "The object no longer exists."
            return outcome
        }
        if entity.isViewportProjected {
            outcome.projectedSkipped = 1
            outcome.message = "Viewport copies cannot be broken."
            return outcome
        }
        if let layer = layer(for: entity.layerID), layer.isLocked {
            outcome.lockedSkipped = 1
            outcome.message = "The object is on a locked layer."
            return outcome
        }
        switch BreakGeometryEngine.split(
            entity: entity,
            firstWorld: firstWorld,
            secondWorld: secondWorld)
        {
        case .reject(let message):
            outcome.rejected = true
            outcome.message = message
        case .unchanged:
            outcome.message = "Nothing broken."
        case .removeObject:
            removeEntities(handles: [handle])
            outcome.removed = 1
            outcome.changedHandles = [handle]
            outcome.message = "Erased the object."
        case .singlePiece(let prims):
            let preSnapshot = snapshot()
            guard var updated = entityRegistry[handle] else {
                outcome.message = "The object no longer exists."
                return outcome
            }
            updated.localGeometry = prims
            entityRegistry[handle] = preparedEntityForStorage(updated)
            refreshPathArrays(dependingOn: Set([handle]))
            pushUndo(preSnapshot)
            markEdited(regenerate: true)
            invalidateEntityGrid()
            outcome.broken = 1
            outcome.changedHandles = [handle]
            outcome.message = "Broke the object."
        case .twoPieces(let first, let second):
            let preSnapshot = snapshot()
            guard var updated = entityRegistry[handle] else {
                outcome.message = "The object no longer exists."
                return outcome
            }
            updated.localGeometry = first
            entityRegistry[handle] = preparedEntityForStorage(updated)
            let secondEntity = CADEntity(
                layerID: updated.layerID,
                localGeometry: second,
                transform: updated.transform,
                xdata: updated.xdata,
                drawOrder: updated.drawOrder)
            entityRegistry[secondEntity.handle] =
                preparedEntityForStorage(secondEntity)
            refreshPathArrays(dependingOn: Set([handle, secondEntity.handle]))
            pushUndo(preSnapshot)
            markEdited(regenerate: true)
            invalidateEntityGrid()
            outcome.broken = 1
            outcome.changedHandles = [handle, secondEntity.handle]
            outcome.newHandles = [secondEntity.handle]
            outcome.message = "Broke the object into two pieces."
        }
        return outcome
        }
    }

    // MARK: - ALIGN Command Support

    /// Apply a combined similarity transform (translate + rotate + optionally scale)
    /// to all selected entities in one undo step.
    ///
    /// Computes the 2D similarity transform from two source/destination point pairs
    /// and applies it to each entity's `Transform3D` via `multiplying(by:)`.
    ///
    /// - Parameters:
    ///   - handles: The set of entity handles to transform.
    ///   - s1: First source point (before transform).
    ///   - s2: Second source point (before transform).
    ///   - d1: First destination point (after transform).
    ///   - d2: Second destination point (after transform).
    ///   - scaleObjects: If `true`, scale proportionally based on source/dest length ratio.
    ///                   If `false`, only rotate (scale factor = 1).
    public func alignEntities(
        handles: Set<UUID>,
        sourcePoint1 s1: Vector3,
        sourcePoint2 s2: Vector3,
        destPoint1 d1: Vector3,
        destPoint2 d2: Vector3,
        scaleObjects: Bool
    ) {
        let targets = handles.filter { entityRegistry[$0]?.isViewportProjected != true }
        guard !targets.isEmpty else { return }
        pushUndo()

        let sv = Vector3(x: s2.x - s1.x, y: s2.y - s1.y, z: 0)
        let dv = Vector3(x: d2.x - d1.x, y: d2.y - d1.y, z: 0)
        let ls = sqrt(sv.x * sv.x + sv.y * sv.y)
        let ld = sqrt(dv.x * dv.x + dv.y * dv.y)

        // Handle edge cases
        if ls < 1e-9 {
            // Source points coincident — cannot compute rotation or scale.
            // Fall back to pure translation from S1→D1.
            let translation = Transform3D.translated(by: Vector3(x: d1.x - s1.x, y: d1.y - s1.y, z: 0))
            for handle in targets {
                guard var entity = entityRegistry[handle] else { continue }
                entity.transform = translation.multiplying(by: entity.transform)
                entityRegistry[handle] = preparedEntityForStorage(entity)
            }
            refreshPathArrays(dependingOn: targets)
            markEdited(regenerate: true)
            invalidateEntityGrid()
            return
        }

        if ld < 1e-9 {
            // Destination points coincident — pure move only.
            let translation = Transform3D.translated(by: Vector3(x: d1.x - s1.x, y: d1.y - s1.y, z: 0))
            for handle in targets {
                guard var entity = entityRegistry[handle] else { continue }
                entity.transform = translation.multiplying(by: entity.transform)
                entityRegistry[handle] = preparedEntityForStorage(entity)
            }
            refreshPathArrays(dependingOn: targets)
            markEdited(regenerate: true)
            invalidateEntityGrid()
            return
        }

        // Compute the combined transform: T = Translation(D1) × Scale × Rotation × Translation(-S1)
        let alpha = atan2(sv.y, sv.x)
        let beta = atan2(dv.y, dv.x)
        let theta = beta - alpha
        let sf = scaleObjects ? ld / ls : 1.0

        let s1ToOrigin = Transform3D.translated(by: Vector3(x: -s1.x, y: -s1.y, z: 0))
        let rotation = Transform3D.rotated(by: theta)
        let scaleMatrix = Transform3D.scaled(by: Vector3(x: sf, y: sf, z: 1))
        let originToD1 = Transform3D.translated(by: Vector3(x: d1.x, y: d1.y, z: 0))
        let finalTransform = originToD1.multiplying(by: scaleMatrix.multiplying(by: rotation.multiplying(by: s1ToOrigin)))

        for handle in targets {
            guard var entity = entityRegistry[handle] else { continue }
            entity.transform = finalTransform.multiplying(by: entity.transform)
            entityRegistry[handle] = preparedEntityForStorage(entity)
        }
        refreshPathArrays(dependingOn: targets)
        markEdited(regenerate: true)
        invalidateEntityGrid()
    }

    /// Atomically remove a set of entities and insert replacements in one undo step.
    /// Used by JOIN and similar commands that merge multiple entities into one.
    public func replaceWithAssociativeArray(
        sourceBlock: CADBlock,
        removing handles: Set<UUID>,
        arrayEntity: CADEntity
    ) {
        guard !handles.isEmpty else { return }
        pushUndo()
        blockTable[sourceBlock.handle] = sourceBlock
        for handle in handles { entityRegistry.removeValue(forKey: handle) }
        let prepared = preparedEntityForStorage(arrayEntity)
        entityRegistry[prepared.handle] = prepared
        markEdited(regenerate: true)
        invalidateEntityGrid()
    }

    @discardableResult
    public func replaceWithNonAssociativeArray(
        sourceBlock: CADBlock,
        removing handles: Set<UUID>,
        arrayEntity: CADEntity
    ) -> [UUID] {
        guard !handles.isEmpty,
              let array = arrayEntity.arrayData else { return [] }
        let path = CADArrayPathResolver.points(
            for: array,
            containerTransform: arrayEntity.transform,
            document: self)
        let instances = array.evaluatedInstances(pathPoints: path)
        guard !instances.isEmpty else { return [] }

        pushUndo()
        blockTable[sourceBlock.handle] = sourceBlock
        for handle in handles { entityRegistry.removeValue(forKey: handle) }

        var newHandles: [UUID] = []
        newHandles.reserveCapacity(instances.count)
        for instance in instances {
            var copy = CADEntity(
                layerID: arrayEntity.layerID,
                blockID: sourceBlock.handle,
                transform: arrayEntity.transform.multiplying(by: instance.transform),
                xdata: arrayEntity.xdata,
                drawOrder: arrayEntity.drawOrder)
            copy = preparedEntityForStorage(copy)
            entityRegistry[copy.handle] = copy
            newHandles.append(copy.handle)
        }
        markEdited(regenerate: true)
        invalidateEntityGrid()
        return newHandles
    }

    @discardableResult
    public func explodeAssociativeArray(handle: UUID) -> [UUID] {
        explodeEntities(handles: [handle])
    }

    @discardableResult
    public func explodeAssociativeArrays(handles sourceHandles: Set<UUID>) -> [UUID] {
        explodeEntities(handles: sourceHandles)
    }

    /// Explodes compound objects (rectangles, polylines, associative arrays, block references,
    /// dimensions, leaders, tables, and multi-primitive entities) into their component elements.
    @discardableResult
    public func explodeEntities(handles sourceHandles: Set<UUID>) -> [UUID] {
        guard !sourceHandles.isEmpty else { return [] }

        var handlesToRemove = Set<UUID>()
        var entitiesToAdd: [CADEntity] = []

        for handle in sourceHandles {
            guard let entity = entityRegistry[handle] else { continue }

            // 1. Associative Array
            if let array = entity.arrayData,
               let blockID = entity.blockID,
               blockTable[blockID] != nil {
                let path = CADArrayPathResolver.points(
                    for: array,
                    containerTransform: entity.transform,
                    document: self)
                let instances = array.evaluatedInstances(pathPoints: path)
                if !instances.isEmpty {
                    handlesToRemove.insert(entity.handle)
                    for instance in instances {
                        var copy = CADEntity(
                            layerID: entity.layerID,
                            blockID: blockID,
                            transform: entity.transform.multiplying(by: instance.transform),
                            xdata: entity.xdata,
                            drawOrder: entity.drawOrder)
                        copy.xdata.removeValue(forKey: "dxf.handle")
                        entitiesToAdd.append(copy)
                    }
                }
                continue
            }

            // 2. Block Reference (non-array)
            if let blockID = entity.blockID, entity.arrayData == nil {
                if blockTable[blockID]?.isXref == true { continue }
                guard let block = effectiveBlock(for: blockID),
                      !block.geometry.isEmpty || !block.attributeDefinitions.isEmpty
                else { continue }

                handlesToRemove.insert(entity.handle)
                for (index, prim) in block.geometry.enumerated() {
                    // Baked ATTDEF placeholders are replaced by live
                    // attribute text below once definitions exist.
                    if !block.attributeDefinitions.isEmpty,
                       case .string(let type) = block.primitiveXData[index]?["dxf.attributeType"],
                       type.caseInsensitiveCompare("ATTDEF") == .orderedSame {
                        continue
                    }
                    var layerID = entity.layerID
                    if let style = block.primitiveStyles[index],
                       let l = layersView.first(where: { $0.name == style.layerName }) {
                        layerID = l.handle
                    }
                    let transformed = CADGeometryMath.transformPrimitives([prim], by: entity.transform)
                    var xd = block.primitiveXData[index] ?? entity.xdata
                    xd.removeValue(forKey: "dxf.handle")
                    for tp in transformed {
                        let loose = CADEntity(
                            layerID: layerID,
                            localGeometry: [tp],
                            transform: .identity,
                            xdata: xd,
                            drawOrder: entity.drawOrder
                        )
                        entitiesToAdd.append(loose)
                    }
                }
                if !block.attributeDefinitions.isEmpty {
                    for item in CADAttributeDisplay.styledPrimitives(
                        definitions: block.attributeDefinitions,
                        values: entity.attributeValues) {
                        var layerID = entity.layerID
                        if let name = item.layerName,
                           let l = layersView.first(where: { $0.name == name }) {
                            layerID = l.handle
                        }
                        let transformed = CADGeometryMath.transformPrimitives(
                            [item.primitive], by: entity.transform)
                        for tp in transformed {
                            let loose = CADEntity(
                                layerID: layerID,
                                localGeometry: [tp],
                                transform: .identity,
                                xdata: entity.xdata,
                                drawOrder: entity.drawOrder
                            )
                            entitiesToAdd.append(loose)
                        }
                    }
                }
                continue
            }

            // 3. Loose Geometry / Compound Entities
            if let geometry = entity.localGeometry, !geometry.isEmpty {
                var decomposedPrimitives: [CADPrimitive] = []
                var canExplode = false

                if entity.dimensionMetadata != nil || entity.leaderData != nil {
                    canExplode = true
                }
                if geometry.count > 1 {
                    canExplode = true
                }

                for prim in geometry {
                    if let sub = CADDocument.explodePrimitive(prim, transform: entity.transform) {
                        decomposedPrimitives.append(contentsOf: sub)
                        canExplode = true
                    } else {
                        let transformed = CADGeometryMath.transformPrimitives([prim], by: entity.transform)
                        decomposedPrimitives.append(contentsOf: transformed)
                    }
                }

                if canExplode, !decomposedPrimitives.isEmpty {
                    handlesToRemove.insert(entity.handle)
                    var xd = entity.xdata
                    xd.removeValue(forKey: "dxf.handle")
                    xd.removeValue(forKey: "dxf.closed")
                    xd.removeValue(forKey: CADRegion.markerKey)

                    for prim in decomposedPrimitives {
                        let newEntity = CADEntity(
                            layerID: entity.layerID,
                            localGeometry: [prim],
                            transform: .identity,
                            xdata: xd,
                            drawOrder: entity.drawOrder
                        )
                        entitiesToAdd.append(newEntity)
                    }
                }
                continue
            }
        }

        guard !handlesToRemove.isEmpty, !entitiesToAdd.isEmpty else { return [] }

        pushUndo()
        for handle in handlesToRemove {
            entityRegistry.removeValue(forKey: handle)
        }
        var newHandles: [UUID] = []
        newHandles.reserveCapacity(entitiesToAdd.count)
        for entity in entitiesToAdd {
            let prepared = preparedEntityForStorage(entity)
            entityRegistry[prepared.handle] = prepared
            newHandles.append(prepared.handle)
        }
        markEdited(regenerate: true)
        invalidateEntityGrid()
        return newHandles
    }

    /// Decomposes a compound CADPrimitive into simpler primitives in world space, or nil if atomic.
    public static func explodePrimitive(
        _ prim: CADPrimitive,
        transform: Transform3D
    ) -> [CADPrimitive]? {
        switch prim {
        case .rect(let origin, let size, let color),
             .fillRect(let origin, let size, let color):
            let p0 = transform.transformPoint(origin)
            let p1 = transform.transformPoint(Vector3(x: origin.x + size.x, y: origin.y, z: origin.z))
            let p2 = transform.transformPoint(Vector3(x: origin.x + size.x, y: origin.y + size.y, z: origin.z))
            let p3 = transform.transformPoint(Vector3(x: origin.x, y: origin.y + size.y, z: origin.z))
            return [
                .line(start: p0, end: p1, color: color),
                .line(start: p1, end: p2, color: color),
                .line(start: p2, end: p3, color: color),
                .line(start: p3, end: p0, color: color)
            ]

        case .polygon(let points, let color),
             .fillPolygon(let points, let color):
            guard points.count >= 2 else { return nil }
            if points.count == 2 {
                let p0 = transform.transformPoint(points[0])
                let p1 = transform.transformPoint(points[1])
                return [.line(start: p0, end: p1, color: color)]
            }
            var lines: [CADPrimitive] = []
            lines.reserveCapacity(points.count)
            for i in 0..<points.count {
                let pA = transform.transformPoint(points[i])
                let pB = transform.transformPoint(points[(i + 1) % points.count])
                lines.append(.line(start: pA, end: pB, color: color))
            }
            return lines

        case .fillComplexPolygon(let outer, let holes, let color):
            var lines: [CADPrimitive] = []
            func addRing(_ ring: [Vector3]) {
                guard ring.count >= 2 else { return }
                for i in 0..<ring.count {
                    let pA = transform.transformPoint(ring[i])
                    let pB = transform.transformPoint(ring[(i + 1) % ring.count])
                    lines.append(.line(start: pA, end: pB, color: color))
                }
            }
            addRing(outer)
            for hole in holes { addRing(hole) }
            return lines.isEmpty ? nil : lines

        case .polyline(let path, let color):
            if !path.hatchEdges.isEmpty {
                var edgePrims: [CADPrimitive] = []
                for edge in path.hatchEdges {
                    let tEdge = edge.transformed(by: transform)
                    switch tEdge {
                    case .line(let s, let e):
                        edgePrims.append(.line(start: s, end: e, color: color))
                    case .circularArc(let c, let r, let sa, let sw):
                        let sA: Double
                        let eA: Double
                        if sw >= 0 {
                            sA = sa
                            eA = sa + sw
                        } else {
                            sA = sa + sw
                            eA = sa
                        }
                        edgePrims.append(.arc(center: c, radius: r, startAngle: sA, endAngle: eA, color: color))
                    case .ellipticalArc(let c, let u, let v, _, _):
                        let majorLen = u.magnitude
                        let minorRatio = majorLen > 1e-9 ? v.magnitude / majorLen : 1.0
                        edgePrims.append(.ellipse(center: c, majorAxis: u, minorRatio: minorRatio, color: color))
                    case .spline(let d):
                        edgePrims.append(.spline(controlPoints: d.controlPoints, knots: d.knots, degree: d.degree, weights: d.weights, color: color))
                    }
                }
                return edgePrims.isEmpty ? nil : edgePrims
            }

            guard path.segmentCount > 0 else { return nil }
            let tPath = path.transformed(by: transform)
            var segPrims: [CADPrimitive] = []
            for seg in 0..<tPath.segmentCount {
                if let arc = tPath.arcParameters(forSegment: seg) {
                    let sA: Double
                    let eA: Double
                    if arc.sweep >= 0 {
                        sA = arc.startAngle
                        eA = arc.startAngle + arc.sweep
                    } else {
                        sA = arc.startAngle + arc.sweep
                        eA = arc.startAngle
                    }
                    segPrims.append(.arc(center: arc.center, radius: arc.radius, startAngle: sA, endAngle: eA, color: color))
                } else {
                    let p1 = tPath.vertices[seg].position
                    let p2 = tPath.vertices[tPath.endVertexIndex(forSegment: seg)].position
                    segPrims.append(.line(start: p1, end: p2, color: color))
                }
            }
            return segPrims.isEmpty ? nil : segPrims

        case .table(let data, let origin, _):
            let tessellated = DataTableTessellator.explodeForDXF(data: data, origin: origin, transform: transform)
            return tessellated.isEmpty ? nil : tessellated

        case .hatch(let boundary, let pattern, let scale, let angle, let color, _):
            guard boundary.count >= 3 else { return nil }
            let adaptiveMinimumSpacing = DXFHatchGenerator.adaptiveMinimumSpacing(for: boundary)
            let nominalSpacing = DXFHatchGenerator.effectiveSpacing(patternName: pattern, scale: scale)
            let hatchLines = DXFHatchGenerator.generatePatternHatch(
                polygon: boundary,
                patternName: pattern,
                scale: scale,
                angleDegrees: angle * 180.0 / .pi,
                minimumSpacing: max(adaptiveMinimumSpacing, nominalSpacing))
            let colored = color != nil ? hatchLines.map { prim in
                if case .line(let s, let e, _) = prim { return CADPrimitive.line(start: s, end: e, color: color) }
                return prim
            } : hatchLines
            let transformed = CADGeometryMath.transformPrimitives(colored, by: transform)
            return transformed.isEmpty ? nil : transformed

        case .hatchPath(let boundary, let holes, let pattern, let scale, let angle, let color, _):
            let outerPts = boundary.tessellatedPoints()
            guard outerPts.count >= 3 else { return nil }
            let holePts = holes.map { $0.tessellatedPoints() }
            let adaptiveMinimumSpacing = DXFHatchGenerator.adaptiveMinimumSpacing(for: outerPts)
            let nominalSpacing = DXFHatchGenerator.effectiveSpacing(patternName: pattern, scale: scale)
            let hatchLines = DXFHatchGenerator.generatePatternHatch(
                outer: outerPts,
                holes: holePts,
                patternName: pattern,
                scale: scale,
                angleDegrees: angle * 180.0 / .pi,
                minimumSpacing: max(adaptiveMinimumSpacing, nominalSpacing))
            let colored = color != nil ? hatchLines.map { prim in
                if case .line(let s, let e, _) = prim { return CADPrimitive.line(start: s, end: e, color: color) }
                return prim
            } : hatchLines
            let transformed = CADGeometryMath.transformPrimitives(colored, by: transform)
            return transformed.isEmpty ? nil : transformed

        default:
            return nil
        }
    }

    public func replaceEntities(remove handles: Set<UUID>, add newEntities: [CADEntity]) {
        guard !handles.isEmpty || !newEntities.isEmpty else { return }
        pushUndo()
        for handle in handles {
            entityRegistry.removeValue(forKey: handle)
        }
        for entity in newEntities {
            let prepared = preparedEntityForStorage(entity)
            entityRegistry[prepared.handle] = prepared
        }
        markEdited(regenerate: true)
        invalidateEntityGrid()
    }

    public func removeEntities(handles: Set<UUID>) {
        documentLock.withLock {
            let targets = handles.filter { entityRegistry[$0]?.isViewportProjected != true }
            guard !targets.isEmpty else { return }
            pushUndo()
            let erased = targets.compactMap { entityRegistry[$0] }
            if !erased.isEmpty {
                oopsBuffer = erased
            }
            for handle in targets {
                entityRegistry.removeValue(forKey: handle)
            }
            markEdited(regenerate: true)
            invalidateEntityGrid()
        }
    }

    /// Replace all viewport-projected (derived) entities with fresh
    /// projections. Paper-space refresh only: pushes no undo and does not
    /// bump `editRevision`, so refreshing a sheet never dirties the file
    /// or becomes undoable. Missing layers/blocks referenced by the new
    /// projections are adopted by handle. Returns removed handles so the
    /// caller can prune selection state.
    @discardableResult
    public func replaceViewportProjectedEntities(
        with newProjected: [CADEntity],
        additionalLayers: [Layer] = [],
        additionalBlocks: [CADBlock] = []
    ) -> Set<UUID> {
        documentLock.withLock {
            for layer in additionalLayers where layerTable[layer.handle] == nil {
                layerTable[layer.handle] = layer
            }
            for block in additionalBlocks where blockTable[block.handle] == nil {
                blockTable[block.handle] = block
            }
            var removed: Set<UUID> = []
            for (handle, entity) in entityRegistry where entity.isViewportProjected {
                removed.insert(handle)
            }
            for handle in removed {
                entityRegistry.removeValue(forKey: handle)
            }
            for entity in newProjected {
                let prepared = preparedEntityForStorage(entity)
                entityRegistry[prepared.handle] = prepared
            }
            invalidateEntityGrid()
            markNeedsRegeneration()
            return removed
        }
    }

    // MARK: - Block Creation from Selected Entities

    /// Create a new block definition from the selected entities.
    /// Replaces the original entities with a single block instance at the collective center.
    /// - Returns: The newly created block, or nil if creation failed.
    @discardableResult
    public func createBlockFromEntities(handles: Set<UUID>, name: String) -> CADBlock? {
        let targets = handles.filter { entityRegistry[$0]?.isViewportProjected != true }
        guard !targets.isEmpty else { return nil }
        // Block geometry cannot contain a nested INSERT, so an xref in
        // the selection would be baked into the host file. Refuse.
        if targets.contains(where: { handle in
            guard let bid = entityRegistry[handle]?.blockID else { return false }
            return blockTable[bid]?.isXref == true
        }) {
            print("[Xref] Selection contains an external reference — Bind it before creating a block.")
            return nil
        }
        guard let center = collectiveCenter(for: targets) else { return nil }

        pushUndo()

        // Bake the selection into block-local space (relative to the
        // collective center), preserving per-primitive styles/xdata.
        let selected = targets.compactMap { entityRegistry[$0] }
        let baked = CADModelSpaceBaker.bake(
            entities: selected,
            layers: allLayers,
            blocks: allBlocks,
            basePoint: center)
        guard !baked.geometry.isEmpty else {
            // Pop the undo entry we just pushed and bail out
            _ = undoManager.popUndo(currentSnapshot: snapshot())
            return nil
        }

        // Create the block definition
        var block = CADBlock(
            name: name, geometry: baked.geometry,
            primitiveStyles: baked.primitiveStyles,
            primitiveXData: baked.primitiveXData)
        block.updateBoundingBox()
        blockTable[block.handle] = block

        // Remove the original entities
        for handle in handles {
            entityRegistry.removeValue(forKey: handle)
        }

        // Create a single block instance at the collective center
        // Use the first entity's layer, or the active layer
        let layerID = activeLayerID ?? layersView.first?.handle ?? UUID()
        let instance = CADEntity(
            layerID: layerID,
            blockID: block.handle,
            localGeometry: nil,
            transform: Transform3D.translated(by: center)
        )
        entityRegistry[instance.handle] = instance

        markEdited(regenerate: true)
        invalidateEntityGrid()
        return block
    }

    /// Lazily built local spatial grids for large internal blocks
    /// (xref shadows carry their own, built off-thread by the loader).
    private var blockGridCache: [UUID: CADBlockSpatialGrid] = [:]

    /// Spatial grid for hit/snap/rect queries over a block's effective
    /// geometry, or nil when the block is small enough to scan.
    public func spatialGrid(forBlock blockHandle: UUID) -> CADBlockSpatialGrid? {
        if let grid = xrefRuntimeStore?.spatialGrid(for: blockHandle) {
            return grid
        }
        if let cached = blockGridCache[blockHandle] { return cached }
        guard let block = effectiveBlock(for: blockHandle),
              block.geometry.count > CADBlockSpatialGrid.buildThreshold else { return nil }
        let grid = CADBlockSpatialGrid(primitives: block.geometry)
        blockGridCache[blockHandle] = grid
        return grid
    }

    public func spatialGrid(for entity: CADEntity) -> CADBlockSpatialGrid? {
        guard let bid = entity.blockID else { return nil }
        return spatialGrid(forBlock: bid)
    }

    /// Display-side block resolution: a loaded xref's shadow block when
    /// available, otherwise the document's own definition. Edit-side
    /// code (BEDIT, explode, geometry update) must use `block(for:)`.
    public func effectiveBlock(for handle: UUID) -> CADBlock? {
        documentLock.withLock {
            if let shadow = xrefRuntimeStore?.shadowBlock(for: handle) {
                return shadow
            }
            return blockTable[handle]
        }
    }

    public func resolvedGeometry(for entity: CADEntity) -> [CADPrimitive]? {
        documentLock.withLock {
            if let bid = entity.blockID, let block = effectiveBlock(for: bid) {
                return block.geometry
            }
            return entity.localGeometry
        }
    }

    /// Per-primitive styles aligned with `resolvedGeometry(for:)`
    /// (block styles for instances, empty for loose geometry).
    public func primitiveStyles(for entity: CADEntity) -> [Int: CADPrimitiveStyle] {
        documentLock.withLock {
            if let bid = entity.blockID, let block = effectiveBlock(for: bid) {
                return block.primitiveStyles
            }
            return [:]
        }
    }

        /// Per-primitive xdata aligned with `resolvedGeometry(for:)`
    /// (block xdata for instances, empty for loose geometry).
    public func primitiveXData(for entity: CADEntity) -> [Int: [String: XDataValue]] {
        documentLock.withLock {
            if let bid = entity.blockID, let block = effectiveBlock(for: bid) {
                return block.primitiveXData
            }
            return [:]
        }
    }

    /// Measurement context for SHX text bounds that match the rendered
    /// ink: style tables plus per-primitive xdata (block instances) with
    /// the entity xdata as the loose-geometry fallback.
    public func textBoundsContext(for entity: CADEntity) -> CADTextBoundsContext {
        CADTextBoundsContext(
            textStyleFonts: textStyleFonts,
            textStyles: textStyles,
            xdataByIndex: primitiveXData(for: entity),
            defaultXData: entity.xdata)
    }

    public func layersByUppercasedName() -> [String: Layer] {
        documentLock.withLock {
            if let cached = cachedLayersByUpper { return cached }
            let built = CADPrimitiveVisibility.layersByUppercasedName(layerTable.values)
            cachedLayersByUpper = built
            return built
        }
    }

    /// Per-primitive visibility aligned with `resolvedGeometry(for:)`, or
    /// nil when every primitive is trivially visible (no styled layers).
    public func primitiveVisibility(for entity: CADEntity) -> [Bool]? {
        guard let geometry = resolvedGeometry(for: entity), !geometry.isEmpty else { return nil }
        let styles = primitiveStyles(for: entity)
        guard styles.values.contains(where: { $0.effectiveLayerUppercased != nil }) else { return nil }
        let layersByName = layersByUppercasedName()
        return geometry.indices.map {
            CADPrimitiveVisibility.isVisible(style: styles[$0], layersByName: layersByName)
        }
    }

    /// Re-derive bounds/anchors for xref instances from current
    /// effective (shadow or placeholder) geometry. Called after xref
    /// load/unload/reload, undo restore, paste, and viewport projection.
    public func resyncXrefInstanceBounds(forBlock blockHandle: UUID? = nil) {
        documentLock.withLock {
        var changed = false
        for (handle, entity) in entityRegistry {
            guard let bid = entity.blockID,
                  blockHandle == nil || bid == blockHandle,
                  blockTable[bid]?.isXref == true,
                  entity.arrayData == nil else { continue }
            var copy = entity
            if let block = effectiveBlock(for: bid), !block.geometry.isEmpty {
                copy.localBoundingBox = block.localBoundingBox
                copy.updateAnchorCache(from: block.geometry)
            } else {
                let placeholder = CADRendererBridge.unresolvedXrefPlaceholder(
                    blockName: blockTable[bid]?.name ?? "")
                copy.localBoundingBox = CADBlock.computeBoundingBox(from: placeholder)
                copy.updateAnchorCache(from: placeholder)
            }
            entityRegistry[handle] = copy
            changed = true
        }
        if changed { invalidateEntityGrid() }
        }
    }

    /// After a media reference loads, sync instance geometry with the
    /// real file: PDF axes scale from placeholder to true page size,
    /// definition pixel sizes refresh. Runtime sync only — no undo
    /// entry, no dirty flag (mirrors resyncXrefInstanceBounds).
    public func resyncMediaInstanceBounds(forName name: String? = nil) {
        documentLock.withLock {
        guard let store = mediaRuntimeStore else { return }
        var changed = false
        for (handle, entity) in entityRegistry {
            guard var geometry = entity.localGeometry else { continue }
            var entityChanged = false
            for index in geometry.indices {
                guard case .image(_, let uAxis, let vAxis, let imageName, _, _) = geometry[index],
                      name == nil || imageName == name,
                      let entry = store.entry(forName: imageName),
                      entry.status.hasShadowGeometry else { continue }
                if entry.kind == .pdf,
                   var params = CADPdfUnderlayMetadata.value(from: entity),
                   let pageW = entry.pageWidthPoints, let pageH = entry.pageHeightPoints,
                   params.pageWidthPoints > 0, params.pageHeightPoints > 0,
                   abs(pageW - params.pageWidthPoints) > 1e-9
                    || abs(pageH - params.pageHeightPoints) > 1e-9 {
                    let uRatio = pageW / params.pageWidthPoints
                    let vRatio = pageH / params.pageHeightPoints
                    geometry[index] = geometry[index].withImageAxes(
                        uAxis: uAxis * uRatio, vAxis: vAxis * vRatio)
                    params.pageWidthPoints = pageW
                    params.pageHeightPoints = pageH
                    var copy = entity
                    CADPdfUnderlayMetadata.set(params, on: &copy)
                    entityRegistry[handle] = copy
                    entityChanged = true
                }
                if entry.kind == .image, let asset = entry.asset,
                   var def = imageDefinitions[imageName],
                   def.pixelWidth != asset.pixelWidth || def.pixelHeight != asset.pixelHeight {
                    def.pixelWidth = asset.pixelWidth
                    def.pixelHeight = asset.pixelHeight
                    imageDefinitions[imageName] = def
                }
            }
            if entityChanged, var copy = entityRegistry[handle] {
                copy.localGeometry = geometry
                copy.localBoundingBox = CADBlock.computeBoundingBox(from: geometry)
                copy.updateAnchorCache(from: geometry)
                entityRegistry[handle] = copy
                changed = true
            }
        }
        if changed { invalidateEntityGrid() }
        }
    }

    /// Merge dependent symbols from a loaded xref. Default VISRETAIN=1
    /// semantics: only missing symbols are added, host overrides survive
    /// reloads. With `resetExisting` (VISRETAIN=0), dependent layer
    /// properties are reset from the source file. Does not push undo or
    /// mark the document edited.
    public func mergeXrefDependentSymbols(
        layers: [Layer],
        textStyles: [String: CADTextStyle],
        dimensionStyles: [String: CADDimensionStyle],
        leaderStyles: [String: CADLeaderStyle],
        linetypePatterns: [String: [Double]],
        mlineStyles: [String: CADMlineStyle] = [:],
        resetExisting: Bool = false
    ) {
        let existingNames = Set(layerTable.values.map { $0.name.uppercased() })
        for layer in layers {
            if !existingNames.contains(layer.name.uppercased()) {
                layerTable[layer.handle] = layer
            } else if resetExisting,
                      let existing = allLayers.first(where: {
                          $0.name.caseInsensitiveCompare(layer.name) == .orderedSame
                      }) {
                var copy = layer
                // Preserve host identity handle; adopt source properties.
                copy = Layer(
                    handle: existing.handle, name: existing.name,
                    isVisible: layer.isVisible, transparency: layer.transparency, lineWeight: layer.lineWeight,
                    color: layer.color, lineType: layer.lineType,
                    isPlottable: layer.isPlottable,
                    plotStyleHandle: layer.plotStyleHandle)
                // Phase 1 parity: carry the canonical fields the legacy
                // reconstruction above does not set (frozen/locked/
                // freeze-in-new-VP flags, description, reconciled state,
                // transparency, color intent, plot-style name).
                copy.isFrozen = layer.isFrozen
                copy.freezeInNewViewports = layer.freezeInNewViewports
                copy.isLocked = layer.isLocked
                copy.layerDescription = layer.layerDescription
                copy.isReconciled = layer.isReconciled
                copy.colorSource = layer.colorSource
                copy.plotStyleName = layer.plotStyleName
                layerTable[existing.handle] = copy
            }
        }
        for (key, value) in textStyles where self.textStyles[key] == nil {
            self.textStyles[key] = value
        }
        for (key, value) in dimensionStyles where self.dimensionStyles[key] == nil {
            self.dimensionStyles[key] = value
        }
        for (key, value) in leaderStyles where self.leaderStyles[key] == nil {
            self.leaderStyles[key] = value
        }
        for (key, value) in linetypePatterns where self.linetypePatterns[key] == nil {
            self.linetypePatterns[key] = value
        }
        for (key, value) in mlineStyles where self.mlineStyles[key] == nil {
            self.mlineStyles[key] = value
        }
    }

    /// Owning xref block name for a dependent layer name
    /// ("SitePlan|Walls" → "SitePlan"), or nil when not dependent.
    public func xrefOwnerBlockName(forLayerName name: String) -> String? {
        guard let sep = name.firstIndex(of: "|") else { return nil }
        let prefix = String(name[..<sep])
        guard blockTable.values.contains(where: {
            $0.isXref && $0.name.caseInsensitiveCompare(prefix) == .orderedSame
        }) else { return nil }
        return prefix
    }

    public func isXrefDependentLayer(_ layer: Layer) -> Bool {
        xrefOwnerBlockName(forLayerName: layer.name) != nil
    }

    public func anyPrimitiveVisible(for entity: CADEntity, layersByName: [String: Layer]) -> Bool {
        guard let geometry = resolvedGeometry(for: entity), !geometry.isEmpty else { return false }
        let styles = primitiveStyles(for: entity)
        guard styles.values.contains(where: { $0.effectiveLayerUppercased != nil }) else { return true }
        return geometry.indices.contains {
            CADPrimitiveVisibility.isVisible(style: styles[$0], layersByName: layersByName)
        }
    }

    public func collectiveCenter(for handles: Set<UUID>) -> Vector3? {
        var minX = Double.infinity, minY = Double.infinity
        var maxX = -Double.infinity, maxY = -Double.infinity
        var any = false
        for handle in handles {
            guard let entity = entityRegistry[handle],
                let bb = entity.worldBoundingBox
            else { continue }
            minX = min(minX, bb.min.x)
            minY = min(minY, bb.min.y)
            maxX = max(maxX, bb.max.x)
            maxY = max(maxY, bb.max.y)
            any = true
        }
        return any
            ? Vector3(x: (minX + maxX) / 2.0, y: (minY + maxY) / 2.0, z: 0) : nil
    }

    // MARK: - DXF Import

    // MARK: - Constraint Operations

    public func addConstraint(_ constraint: CADConstraint) {
        pushUndo()
        constraintTable[constraint.handle] = constraint
        markEdited(regenerate: true)
    }

    public func removeConstraint(handle: UUID) {
        pushUndo()
        constraintTable.removeValue(forKey: handle)
        markEdited(regenerate: true)
    }

    public func constraint(for handle: UUID) -> CADConstraint? {
        constraintTable[handle]
    }

    public var allConstraints: [CADConstraint] { Array(constraintTable.values) }
    public var constraintCount: Int { constraintTable.count }
    public var constraintsView: Dictionary<UUID, CADConstraint>.Values { constraintTable.values }

    /// Constraints touching an entity, sorted by handle for determinism.
    public func constraintsAffecting(_ handle: UUID) -> [CADConstraint] {
        constraintTable.values.filter {
            $0.entityA == handle || $0.entityB == handle
        }.sorted { $0.handle.uuidString < $1.handle.uuidString }
    }

    /// CONSTRAINTBAR visibility. Session-only view state: never
    /// snapshotted, undone, or persisted (like isolation, it describes
    /// how to look, not what to save).
    public var showConstraintBadges: Bool = false

    /// World-space endpoints of every solver-eligible entity: loose
    /// (non-block) entities with exactly one `.line` in local geometry.
    public func solvableLines() -> [UUID: (a: Vector3, b: Vector3)] {
        var out: [UUID: (a: Vector3, b: Vector3)] = [:]
        for entity in entitiesView {
            guard entity.blockID == nil,
                  let geom = entity.localGeometry, geom.count == 1,
                  case .line(let a, let b, _) = geom[0] else { continue }
            out[entity.handle] = (
                a: entity.transform.transformPoint(a),
                b: entity.transform.transformPoint(b))
        }
        return out
    }

    /// Runs the line solver over all enabled constraints and writes the
    /// solved endpoints back (transforms preserved via inverse mapping)
    /// under a single undo snapshot. Returns the raw outcome so callers
    /// can report unsatisfied (conflicting/unsupported) constraints.
    @discardableResult
    public func solveConstraints(
        tolerance: Double = 1e-6, maxIterations: Int = 100
    ) -> ConstraintSolver.Outcome {
        let outcome = ConstraintSolver.solve(
            lines: solvableLines(), constraints: allConstraints,
            tolerance: tolerance, maxIterations: maxIterations)
        var colors: [UUID: ColorRGBA?] = [:]
        for entity in entitiesView {
            if case .line(_, _, let color) = entity.localGeometry?.first {
                colors[entity.handle] = color
            }
        }
        pushUndo()
        for (handle, ends) in outcome.lines {
            guard var entity = entityRegistry[handle],
                  entity.blockID == nil,
                  entity.localGeometry?.count == 1 else { continue }
            let inv = entity.transform.inverse()
            let geometry: [CADPrimitive] = [.line(
                start: inv.transformPoint(ends.a),
                end: inv.transformPoint(ends.b),
                color: colors[handle] ?? nil)]
            entity.localGeometry = geometry
            entity.localBoundingBox = CADEntity.computeLocalBoundingBox(
                blockID: entity.blockID, localGeometry: geometry)
            entity.updateAnchorCache()
            entityRegistry[handle] = preparedEntityForStorage(entity)
        }
        markEdited(regenerate: true)
        invalidateEntityGrid()
        return outcome
    }

    // MARK: - Solved Transforms

    /// Store the result of a constraint solve.
    public func setSolvedTransform(for handle: UUID, transform: Transform3D) {
        solvedTransforms[handle] = transform
    }

    /// Clear all solved transforms (e.g. after editing constraints).
    public func clearSolvedTransforms() {
        solvedTransforms.removeAll()
        markEdited(regenerate: false)
    }

    /// Bulk import layers, blocks, and entities without per-item undo snapshots.
    /// Used by the tab manager to load a DXF file cleanly.
    public func importLayersBlocksEntities(layers: [Layer], blocks: [CADBlock], entities: [CADEntity]) {
        // Guard against potentially corrupted data from DXF import
        guard layers.count < 100_000 else {
            print("[CADDocument] ERROR: refusing to import \(layers.count) layers (limit 100k)")
            return
        }
        guard blocks.count < 500_000 else {
            print("[CADDocument] ERROR: refusing to import \(blocks.count) blocks (limit 500k)")
            return
        }
        guard entities.count < 10_000_000 else {
            print("[CADDocument] ERROR: refusing to import \(entities.count) entities (limit 10M)")
            return
        }
        print("[CADDocument] importLayersBlocksEntities: \(layers.count) layers, \(blocks.count) blocks, \(entities.count) entities")

        // Pre-validate entity handles: duplicate handles can cause dictionary corruption
        var seenHandles = Set<UUID>()
        seenHandles.reserveCapacity(entities.count)
        for entity in entities {
            guard seenHandles.insert(entity.handle).inserted else {
                print("[CADDocument] WARNING: duplicate entity handle \(entity.handle), skipping")
                continue
            }
        }
        seenHandles.removeAll(keepingCapacity: true)

        entityRegistry.reserveCapacity(entities.count)
        for layer in layers { layerTable[layer.handle] = layer }
        if activeLayerID == nil, let first = layers.first { activeLayerID = first.handle }
        for block in blocks { blockTable[block.handle] = block }
        for entity in entities {
            let e = preparedEntityForStorage(entity)
            entityRegistry[e.handle] = e
        }
        print("[CADDocument] import complete: registry has \(entityRegistry.count) entities")
        markEdited(regenerate: true)
        rebuildEntityGrid()   // build eagerly so the first hover doesn't pay for it
    }

    @MainActor
    public func importDXF(url: URL) throws {
        let imported = try DXFImporter.importDXFViews(filePath: url.path)
        applyImportedViews(imported, sourceFileName: url.lastPathComponent)
    }

    /// Shared applicator for importer results (DXF directly, DWG via the
    /// configured DWGBackend through DWGFileIO).
    @MainActor
    private func applyImportedViews(_ imported: DXFImportResult, sourceFileName: String) {
        for font in Set(imported.textStyles.values.map(\.fontFile)) {
            CADFontManager.debugFontLookup(font)
        }

        self.textStyles = imported.textStyles.isEmpty ? ["Standard": .standard] : imported.textStyles
        self.linetypePatterns = imported.linetypePatterns
        self.dimensionStyles = imported.dimensionStyles.isEmpty ? ["Standard": .default] : imported.dimensionStyles
        self.mlineStyles = imported.mlineStyles.isEmpty ? ["Standard": .standard] : imported.mlineStyles
        if !mlineStyles.keys.contains(where: {
            $0.caseInsensitiveCompare(currentMlineStyleName) == .orderedSame
        }) {
            currentMlineStyleName = "Standard"
        }
        self.dxfRoundTripPayload = imported.roundTripPayload
        for layer in imported.layers { layerTable[layer.handle] = layer }
        if activeLayerID == nil, let first = imported.layers.first { activeLayerID = first.handle }
        for block in imported.blocks { blockTable[block.handle] = block }
        for entity in imported.entities {
            let prepared = preparedEntityForStorage(entity)
            entityRegistry[prepared.handle] = prepared
        }
        self.groups = Dictionary(
            uniqueKeysWithValues: imported.groups.map { ($0.name, $0) })
        self.paperSpaceLinetypeScale = imported.paperSpaceLinetypeScale
        markEdited(regenerate: true)
        rebuildEntityGrid()
        finalizeOpen(
            sourceFileName: sourceFileName,
            layoutName: imported.views.first?.name)
    }

    @MainActor
    public func importDXF(data: Data) throws {
        let tmpDir = FileManager.default.temporaryDirectory
        let tmpFile = tmpDir.appendingPathComponent("import_\(UUID().uuidString).dxf")
        try data.write(to: tmpFile)
        defer { try? FileManager.default.removeItem(at: tmpFile) }
        try importDXF(url: tmpFile)
    }

    @MainActor
    public func importDWG(url: URL) throws {
        let imported = try DWGFileIO.syncReadImport(url: url)
        applyImportedViews(imported, sourceFileName: url.lastPathComponent)
    }

    @MainActor
    public func importDWG(data: Data) throws {
        let tmpDir = FileManager.default.temporaryDirectory
        let tmpFile = tmpDir.appendingPathComponent("import_\(UUID().uuidString).dwg")
        try data.write(to: tmpFile)
        defer { try? FileManager.default.removeItem(at: tmpFile) }
        try importDWG(url: tmpFile)
    }

    /// Bulk import with full EAB metadata: layers, blocks, entities, constraints, solved transforms, and unit.
    /// Loads data without creating an undo entry (undo stack starts empty after file open).
    public func importEAB(
        layers: [Layer], blocks: [CADBlock], entities: [CADEntity],
        constraints: [CADConstraint] = [],
        solvedTransforms: [UUID: Transform3D] = [:],
        unit: CADUnit = .millimeter,
        textStyles: [String: CADTextStyle] = ["Standard": .standard],
        dimensionStyles: [String: CADDimensionStyle] = [:],
        leaderStyles: [String: CADLeaderStyle] = ["Standard": .standard],
        currentLeaderStyleName: String = "Standard",
        currentDimensionStyleName: String = "Standard",
        mlineStyles: [String: CADMlineStyle] = ["Standard": .standard],
        currentMlineStyleName: String = "Standard",
        linetypePatterns: [String: [Double]] = [:],
        globalLineTypeScale: Double = 1.0,
        autoContrastTrueColor: Bool = true,
        activeLayerID: UUID? = nil,
        imageStore: [String: CADImageAsset] = [:],
        xrefHostFolder: String? = nil,
        unloadedXrefs: Set<UUID> = [],
        imageDefinitions: [CADImageDefinition] = [],
        pdfDefinitions: [CADPdfDefinition] = [],
        groups: [CADGroup] = [],
        insertionBase: Vector3 = .zero
    ) {
        self.unit = unit
        // Group names arrive from files; duplicates (or case-variants of
        // the same name) keep the first instead of trapping the import.
        self.groups = Dictionary(groups.map { ($0.name, $0) },
                                 uniquingKeysWith: { first, _ in first })
        self.insertionBase = insertionBase
        self.xrefSourceFolder = xrefHostFolder
        self.eabUnloadedXrefHandles = unloadedXrefs
        self.textStyles = textStyles.isEmpty ? ["Standard": .standard] : textStyles
        self.dimensionStyles = dimensionStyles.isEmpty ? ["Standard": .default] : dimensionStyles
        self.leaderStyles = leaderStyles.isEmpty ? ["Standard": .standard] : leaderStyles
        self.currentLeaderStyleName = self.leaderStyles.keys.first(where: { $0.caseInsensitiveCompare(currentLeaderStyleName) == .orderedSame }) ?? "Standard"
        self.currentDimensionStyleName = self.dimensionStyles.keys.first(where: { $0.caseInsensitiveCompare(currentDimensionStyleName) == .orderedSame }) ?? "Standard"
        self.mlineStyles = mlineStyles.isEmpty ? ["Standard": .standard] : mlineStyles
        self.currentMlineStyleName = self.mlineStyles.keys.first(where: { $0.caseInsensitiveCompare(currentMlineStyleName) == .orderedSame }) ?? "Standard"
        self.linetypePatterns = linetypePatterns
        self.globalLineTypeScale = globalLineTypeScale
        self.autoContrastTrueColor = autoContrastTrueColor
        self.imageStore = imageStore
        importMediaDefinitions(image: imageDefinitions, pdf: pdfDefinitions)
        for layer in layers { layerTable[layer.handle] = layer }
        if let activeID = activeLayerID {
            self.activeLayerID = activeID
        } else if self.activeLayerID == nil, let first = layers.first {
            self.activeLayerID = first.handle
        }
        for block in blocks { blockTable[block.handle] = block }
        for constraint in constraints { constraintTable[constraint.handle] = constraint }
        self.solvedTransforms = solvedTransforms
        for entity in entities {
            var e = entity
            if let bid = e.blockID, let block = blockTable[bid] {
                e.localBoundingBox = block.localBoundingBox
                e.updateAnchorCache(from: block.geometry)
            }
            entityRegistry[e.handle] = e
        }
        savedRevision = editRevision  // freshly loaded — not dirty
        needsRegeneration = true
        rebuildEntityGrid()
    }

    public func importEAB(
        layers: [Layer], blocks: [CADBlock], entities: [CADEntity],
        constraints: [CADConstraint] = [],
        solvedTransforms: [UUID: Transform3D] = [:],
        unit: CADUnit = .millimeter,
        textStyleFonts: [String: String],
        dimensionStyles: [String: CADDimensionStyle] = [:],
        leaderStyles: [String: CADLeaderStyle] = ["Standard": .standard],
        currentLeaderStyleName: String = "Standard",
        currentDimensionStyleName: String = "Standard",
        linetypePatterns: [String: [Double]] = [:],
        globalLineTypeScale: Double = 1.0,
        autoContrastTrueColor: Bool = true,
        activeLayerID: UUID? = nil,
        imageStore: [String: CADImageAsset] = [:]
    ) {
        let styles = Dictionary(uniqueKeysWithValues: textStyleFonts.map { name, font in
            (name, CADTextStyle(name: name, fontFile: font).normalized)
        })
        importEAB(
            layers: layers,
            blocks: blocks,
            entities: entities,
            constraints: constraints,
            solvedTransforms: solvedTransforms,
            unit: unit,
            textStyles: styles.isEmpty ? ["Standard": .standard] : styles,
            dimensionStyles: dimensionStyles,
            leaderStyles: leaderStyles,
            currentLeaderStyleName: currentLeaderStyleName,
            currentDimensionStyleName: currentDimensionStyleName,
            linetypePatterns: linetypePatterns,
            globalLineTypeScale: globalLineTypeScale,
            autoContrastTrueColor: autoContrastTrueColor,
            activeLayerID: activeLayerID,
            imageStore: imageStore)
    }

    // MARK: - Snapshot / Restore

    public func snapshot(
        dxfRoundTripPayloadFallback: DXFRoundTripPayload? = nil
    ) -> CADDocumentSnapshot {
        return documentLock.withLock {
        // Validate internal dictionaries haven't been corrupted
        let entityCount = entityRegistry.count
        let layerCount = layerTable.count
        _ = blockTable.count
        guard entityCount < 10_000_000 else {
            print("[CADDocument] FATAL: entityRegistry.count = \(entityCount) — possible memory corruption, refusing snapshot")
            return CADDocumentSnapshot(
                layers: [:], blocks: [:], entities: [:], constraints: [:],
                solvedTransforms: [:], activeLayerID: nil, unit: unit,
                textStyles: ["Standard": .standard], dimensionStyles: ["Standard": .default],
                leaderStyles: ["Standard": .standard], currentLeaderStyleName: "Standard", linetypePatterns: [:],
                imageAssetNames: [])
        }
        guard layerCount < 100_000 else {
            print("[CADDocument] FATAL: layerTable.count = \(layerCount) — possible memory corruption")
            return CADDocumentSnapshot(
                layers: [:], blocks: [:], entities: [:], constraints: [:],
                solvedTransforms: [:], activeLayerID: nil, unit: unit,
                textStyles: ["Standard": .standard], dimensionStyles: ["Standard": .default],
                leaderStyles: ["Standard": .standard], currentLeaderStyleName: "Standard", linetypePatterns: [:],
                imageAssetNames: [])
        }

        // Collect asset names from all entities and blocks
        var names = Set<String>()
        for entity in entityRegistry.values {
            if let geom = entity.localGeometry {
                for prim in geom {
                    if case .image(_, _, _, let name, _, _) = prim {
                        names.insert(name)
                    }
                }
            }
        }
        for block in blockTable.values {
            for prim in block.geometry {
                if case .image(_, _, _, let name, _, _) = prim {
                    names.insert(name)
                }
            }
        }
        return CADDocumentSnapshot(
            layers: layerTable, blocks: blockTable,
            entities: entityRegistry, constraints: constraintTable,
            solvedTransforms: solvedTransforms,
            activeLayerID: activeLayerID, unit: unit,
            textStyles: textStyles,
            dimensionStyles: dimensionStyles,
            leaderStyles: leaderStyles,
            currentLeaderStyleName: currentLeaderStyleName,
            currentDimensionStyleName: currentDimensionStyleName,
            mlineStyles: mlineStyles,
            currentMlineStyleName: currentMlineStyleName,
            linetypePatterns: linetypePatterns,
            globalLineTypeScale: globalLineTypeScale,
            paperSpaceLinetypeScale: paperSpaceLinetypeScale,
            pstyleMode: pstyleMode,
            autoContrastTrueColor: autoContrastTrueColor,
            pointDisplayMode: pointDisplayMode,
            pointDisplaySize: pointDisplaySize,
            fillMode: fillMode,
            dxfRoundTripPayload: dxfRoundTripPayload ?? dxfRoundTripPayloadFallback,
            imageAssetNames: names,
            xrefFadePercent: xrefFadePercent,
            layerDisplay: LayerDisplayOptions(
                lockFadePercent: lockedLayerFadePercent,
                transparencyShown: transparencyDisplayEnabled,
                lineweightsShown: lineweightDisplayEnabled),
            imageDefinitions: imageDefinitions,
            pdfDefinitions: pdfDefinitions,
            availableImageAssetNames: Set(imageStore.keys),
            layoutSettings: layoutSettings,
            plotSettings: plotSettings,
            isolatedHiddenHandles: isolatedHiddenHandles,
            groups: groups,
            viewportOverrides: viewportLayerOverrides,
            storedViewportDefinitions: storedViewportDefinitions,
            layerStates: layerStates,
            layerFilters: layerFilters
        )
        }
    }

    /// Snapshot for rendering / PDF / save: loaded xref shadow blocks
    /// replace their (empty) descriptor blocks. Undo must use the pure
    /// `snapshot()` — shadow geometry is runtime state, and the DXF/EAB
    /// writers skip descriptor-block bodies regardless.
    public func renderSnapshot(
        dxfRoundTripPayloadFallback: DXFRoundTripPayload? = nil
    ) -> CADDocumentSnapshot {
        documentLock.withLock {
            let base = snapshot(dxfRoundTripPayloadFallback: dxfRoundTripPayloadFallback)
        var blocks = base.blocks
        var merged = false
        if let store = xrefRuntimeStore {
            for (handle, block) in blocks where block.isXref {
                if let shadow = store.shadowBlock(for: handle) {
                    blocks[handle] = shadow
                    merged = true
                }
            }
        }
        var available = base.availableImageAssetNames
        if let mediaRuntimeStore {
            let loadedNames = Set(mediaRuntimeStore.loadedAssets().keys)
            if !loadedNames.isSubset(of: available) {
                available.formUnion(loadedNames)
                merged = true
            }
        }
        guard merged else { return base }
        return CADDocumentSnapshot(
            layers: base.layers, blocks: blocks, entities: base.entities,
            constraints: base.constraints, solvedTransforms: base.solvedTransforms,
            activeLayerID: base.activeLayerID, unit: base.unit,
            textStyles: base.textStyles, dimensionStyles: base.dimensionStyles,
            leaderStyles: base.leaderStyles,
            currentLeaderStyleName: base.currentLeaderStyleName,
            currentDimensionStyleName: base.currentDimensionStyleName,
            mlineStyles: base.mlineStyles,
            currentMlineStyleName: base.currentMlineStyleName,
            linetypePatterns: base.linetypePatterns,
            globalLineTypeScale: base.globalLineTypeScale,
            paperSpaceLinetypeScale: base.paperSpaceLinetypeScale,
            pstyleMode: base.pstyleMode,
            autoContrastTrueColor: base.autoContrastTrueColor,
            pointDisplayMode: base.pointDisplayMode,
            pointDisplaySize: base.pointDisplaySize,
            fillMode: base.fillMode,
            dxfRoundTripPayload: base.dxfRoundTripPayload,
            imageAssetNames: base.imageAssetNames,
            xrefFadePercent: base.xrefFadePercent,
            layerDisplay: base.layerDisplay,
            imageDefinitions: base.imageDefinitions,
            pdfDefinitions: base.pdfDefinitions,
            availableImageAssetNames: available,
            layoutSettings: base.layoutSettings,
            plotSettings: base.plotSettings,
            isolatedHiddenHandles: base.isolatedHiddenHandles,
            groups: base.groups,
            viewportOverrides: base.viewportOverrides,
            storedViewportDefinitions: base.storedViewportDefinitions,
            layerStates: base.layerStates,
            layerFilters: base.layerFilters)
        }
    }

    /// Build a save-specific snapshot that includes referenced image assets.
    /// Image names are collected from all entities AND all blocks (including nested).
    public func buildSaveSnapshot(
        viewName: String,
        viewKind: DXFDrawingViewKind,
        cameraState: CameraState,
        dxfRoundTripPayloadFallback: DXFRoundTripPayload? = nil,
        sourceFolderPath: String? = nil,
        unloadedXrefHandles: Set<UUID> = []
    ) -> SaveDocumentSnapshot {
        let docSnap = renderSnapshot(
            dxfRoundTripPayloadFallback: dxfRoundTripPayloadFallback)
        // Collect referenced image names from entities and blocks
        var referencedNames = docSnap.imageAssetNames
        for block in blockTable.values {
            for prim in block.geometry {
                if case .image(_, _, _, let name, _, _) = prim { referencedNames.insert(name) }
            }
        }
        let imageAssets = imageStore.filter { referencedNames.contains($0.key) }
        return SaveDocumentSnapshot(
            viewName: viewName, viewKind: viewKind,
            cameraState: cameraState, docSnapshot: docSnap,
            imageAssets: imageAssets,
            sourceFolderPath: sourceFolderPath ?? xrefSourceFolder,
            unloadedXrefHandles: unloadedXrefHandles
        )
    }

    public func restore(from snapshot: CADDocumentSnapshot) {
        documentLock.withLock {
        blockGridCache.removeAll()
        layerTable = snapshot.layers
        blockTable = snapshot.blocks
        entityRegistry = snapshot.entities
        constraintTable = snapshot.constraints
        solvedTransforms = snapshot.solvedTransforms
        activeLayerID = snapshot.activeLayerID
        unit = snapshot.unit
        textStyles = snapshot.textStyles
        dimensionStyles = snapshot.dimensionStyles
        leaderStyles = snapshot.leaderStyles
        currentLeaderStyleName = snapshot.currentLeaderStyleName
        currentDimensionStyleName = snapshot.currentDimensionStyleName
        mlineStyles = snapshot.mlineStyles
        currentMlineStyleName = snapshot.currentMlineStyleName
        linetypePatterns = snapshot.linetypePatterns
        globalLineTypeScale = snapshot.globalLineTypeScale
        paperSpaceLinetypeScale = snapshot.paperSpaceLinetypeScale
        pstyleMode = snapshot.pstyleMode
        lockedLayerFadePercent = snapshot.layerDisplay.lockFadePercent
        transparencyDisplayEnabled = snapshot.layerDisplay.transparencyShown
        lineweightDisplayEnabled = snapshot.layerDisplay.lineweightsShown
        autoContrastTrueColor = snapshot.autoContrastTrueColor
        dxfRoundTripPayload = snapshot.dxfRoundTripPayload
        imageDefinitions = snapshot.imageDefinitions
        pdfDefinitions = snapshot.pdfDefinitions
        layoutSettings = snapshot.layoutSettings
        plotSettings = snapshot.plotSettings
        groups = snapshot.groups
        viewportLayerOverrides = snapshot.viewportOverrides
        storedViewportDefinitions = snapshot.storedViewportDefinitions
        layerStates = snapshot.layerStates
        layerFilters = snapshot.layerFilters
        // Prune image assets no longer referenced by any entity after restore
        pruneUnreferencedImageAssets()
        resyncXrefInstanceBounds()
        resyncMediaInstanceBounds()
        markEdited(regenerate: true)
        invalidateEntityGrid()   // entity set changed wholesale; rebuild lazily on next hit-test
        }
    }

    public func undo() {
        documentLock.withLock {
            let currentSnapshot = snapshot()
            guard let prev = undoManager.popUndo(currentSnapshot: currentSnapshot) else { return }
            restore(from: prev)
        }
    }

    public func redo() {
        documentLock.withLock {
            let currentSnapshot = snapshot()
            guard let next = undoManager.popRedo(currentSnapshot: currentSnapshot) else { return }
            restore(from: next)
        }
    }
    public func pushUndo() { documentLock.withLock { undoManager.pushUndoGrouped(snapshot()) } }

    /// Records a snapshot captured before an interactive live edit.
    public func pushUndo(_ snapshot: CADDocumentSnapshot) {
        undoManager.pushUndoGrouped(snapshot)
    }
}