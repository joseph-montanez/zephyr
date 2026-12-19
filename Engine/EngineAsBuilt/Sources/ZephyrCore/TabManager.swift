import Foundation

// =========================================================================
// MARK: - CameraState
// =========================================================================

/// Per-tab camera state — offset, zoom, and rotation.
/// Stored on each `DocumentTab` and restored on tab switch.
public struct CameraState: Sendable {
    public var offsetX: Double
    public var offsetY: Double
    public var zoom: Double
    public var rotation: Double

    public static let `default` = CameraState(offsetX: 0, offsetY: 0, zoom: 1.0, rotation: 0)

    public init(offsetX: Double, offsetY: Double, zoom: Double, rotation: Double) {
        self.offsetX = offsetX
        self.offsetY = offsetY
        self.zoom = zoom
        self.rotation = rotation
    }
}

// =========================================================================
// MARK: - TabBarActivationPolicy
// =========================================================================

/// Decides whether a tab-bar item should activate its document tab.
///
/// ImGui's `BeginTabItem` returns true every frame for the item it keeps
/// selected internally. That is not, by itself, a user action when the
/// model-active tab is floated and therefore omitted from the main tab bar:
/// the last docked item can remain "visible" indefinitely. In that state only
/// an actual item click may activate a docked tab.
public enum TabBarActivationPolicy {
    public static func shouldActivateTab(
        isActive: Bool,
        tabItemClicked: Bool,
        tabItemVisible: Bool,
        activeTabIsFloated: Bool,
        forceSelectingNewTab: Bool = false
    ) -> Bool {
        !isActive && (tabItemClicked || (tabItemVisible && !activeTabIsFloated && !forceSelectingNewTab))
    }
}

// =========================================================================
// MARK: - DocumentTab
// =========================================================================

/// Per-view selection snapshot, saved/restored across tab and view
/// switches (mirrors `CameraState`) so each document keeps its own
/// selection — including while shown passively in a float/split view.
public struct SelectionState: Equatable, Sendable {
    public var selectedHandles: Set<UUID> = []
    public var lastSelectedHandle: UUID? = nil
    public var selectedLeaderContentHandle: UUID? = nil

    public init(
        selectedHandles: Set<UUID> = [],
        lastSelectedHandle: UUID? = nil,
        selectedLeaderContentHandle: UUID? = nil
    ) {
        self.selectedHandles = selectedHandles
        self.lastSelectedHandle = lastSelectedHandle
        self.selectedLeaderContentHandle = selectedLeaderContentHandle
    }

    public static let empty = SelectionState()
}

/// Snapshot of the active drawing space (AutoCAD TILEMODE / CVPORT / CTAB).
/// Phase 1 maps the split-document model onto AutoCAD spaces: the Model
/// view is TILEMODE 1 with the single model viewport (CVPORT 2); a sheet
/// view is TILEMODE 0 in paper space (CVPORT 1). Floating model space
/// inside a sheet viewport (CVPORT 2+ while TILEMODE 0) lands in a later
/// phase. Sendable so the Lisp eval task can read it without a MainActor hop.
public struct DrawingSpaceState: Sendable, Equatable {
    public var tileMode: Int
    public var currentViewportID: Int
    public var currentLayoutName: String
    /// Paper layout names only (AutoCAD `(layoutlist)` shape; Model excluded).
    public var paperLayoutNames: [String]

    public init(
        tileMode: Int,
        currentViewportID: Int,
        currentLayoutName: String,
        paperLayoutNames: [String]
    ) {
        self.tileMode = tileMode
        self.currentViewportID = currentViewportID
        self.currentLayoutName = currentLayoutName
        self.paperLayoutNames = paperLayoutNames
    }

    /// Headless single-document default: Model space, no paper layouts.
    public static let modelOnly = DrawingSpaceState(
        tileMode: 1,
        currentViewportID: 2,
        currentLayoutName: "Model",
        paperLayoutNames: [])
}

/// A single drawing tab — owns a `CADDocument` and associated file metadata.
public struct DrawingView {
    public var name: String
    public var kind: DXFDrawingViewKind
    public var document: CADDocument
    public var cameraState: CameraState
    public var selectionState: SelectionState = .empty
    public var backgroundColor: ColorRGBA?
    public var layoutSettings: CADLayoutSettings? {
        get { document.layoutSettings }
        set { document.layoutSettings = newValue }
    }
    public var autoContrastTrueColor: Bool {
        get { document.autoContrastTrueColor }
        set { document.autoContrastTrueColor = newValue }
    }

    public init(
        name: String,
        kind: DXFDrawingViewKind,
        document: CADDocument,
        cameraState: CameraState = .default,
        backgroundColor: ColorRGBA? = nil,
        autoContrastTrueColor: Bool = true
    ) {
        self.name = name
        self.kind = kind
        self.document = document
        self.cameraState = cameraState
        self.backgroundColor = backgroundColor
        self.document.autoContrastTrueColor = autoContrastTrueColor
    }
}

public struct DocumentTab {
    /// Unique identifier for UI state tracking
    public let id: UUID = UUID()
    /// The CAD data model for this tab.
    public var drawingViews: [DrawingView]
    public var activeViewIndex: Int = 0
    public var document: CADDocument {
        get { drawingViews[activeViewIndex].document }
        set {
            drawingViews[activeViewIndex].document = newValue
            if let payload = newValue.dxfRoundTripPayload {
                dxfRoundTripPayload = payload
            }
        }
    }
    /// The file this document was opened from / last saved to. Nil for unsaved "Untitled" docs.
    public var fileURL: URL?
    /// Display name shown in the tab bar.
    public var displayName: String
    /// DXF version used for manual DXF saves. New tabs default to AutoCAD 2018.
    public var dxfVersion: DXFVersion
    /// File-level DXF records shared by model space and every layout.
    /// Kept at tab scope so switching/replacing a drawing view cannot discard them.
    public var dxfRoundTripPayload: DXFRoundTripPayload?
    /// The drawing's saved `*ACTIVE` Model-space view (`DXFImportResult.modelSavedView`).
    /// The open flow restores it when the overlap gate passes, else zooms to
    /// extents. Nil for EAB/new tabs (EAB carries its own per-view cameras).
    public var initialModelView: SavedModelView?
    /// Per-tab camera state (zoom, pan, rotation). Preserved across tab switches.
    public var cameraState: CameraState {
        get { drawingViews[activeViewIndex].cameraState }
        set { drawingViews[activeViewIndex].cameraState = newValue }
    }

    /// Per-view selection, preserved across tab/view switches.
    public var selectionState: SelectionState {
        get { drawingViews[activeViewIndex].selectionState }
        set { drawingViews[activeViewIndex].selectionState = newValue }
    }

    /// If this tab is currently in block editing mode, the ID of the block being edited.
    public var editingBlockID: UUID?
    /// The original document before entering block edit mode.
    public var parentDocument: CADDocument?
    /// True while this tab lives in its own OS window instead of the main tab bar.
    /// Runtime UI state only — never persisted to disk.
    public var isFloated: Bool = false
    /// True while a background load owns this tab's content. The placeholder
    /// document is empty and must not be saved, autosaved, edited, or used for
    /// block editing until the commit swaps in the real drawing views.
    /// Runtime UI state only — never persisted to disk.
    public var isDocumentLoading: Bool = false

    /// External-reference runtime state shared by all view documents.
    public let xrefStore = XrefRuntimeStore()

    /// Referenced-media (image/PDF underlay) runtime state.
    public let mediaStore = MediaReferenceStore()

    /// Drawing-scoped named page setups (ACAD_PLOTSETTINGS). Per-layout
    /// association rides each view's `plotSettings.pageSetupName`.
    public var namedPageSetups: [CADNamedPageSetup] = []
    public var customScaleFactors: [Double] = []
    /// Last plot settings used by PLOT (`Start with: <Previous plot>`).
    public var lastPlotSettings: CADPlotSettings? = nil

    public init(document: CADDocument = CADDocument(),
                fileURL: URL? = nil,
                displayName: String = "Untitled",
                dxfVersion: DXFVersion = .preferredExport,
                dxfRoundTripPayload: DXFRoundTripPayload? = nil,
                editingBlockID: UUID? = nil,
                parentDocument: CADDocument? = nil,
                cameraState: CameraState = .default,
                drawingViews: [DrawingView]? = nil,
                isFloated: Bool = false,
                namedPageSetups: [CADNamedPageSetup] = [],
                customScaleFactors: [Double] = []) {
        self.drawingViews = drawingViews ?? [
            DrawingView(name: "Model", kind: .model, document: document, cameraState: cameraState)
        ]
        self.fileURL = fileURL
        self.displayName = displayName
        let resolvedPayload = dxfRoundTripPayload
            ?? self.drawingViews.compactMap { $0.document.dxfRoundTripPayload }.first
        self.dxfRoundTripPayload = resolvedPayload
        if let rawVersion = resolvedPayload?.sourceAcadVersion,
           let sourceVersion = DXFVersion(rawValue: rawVersion),
           sourceVersion != .unknown {
            self.dxfVersion = sourceVersion
        } else {
            self.dxfVersion = dxfVersion
        }
        self.editingBlockID = editingBlockID
        self.parentDocument = parentDocument
        self.isFloated = isFloated
        self.namedPageSetups = namedPageSetups
        self.customScaleFactors = customScaleFactors
        for view in self.drawingViews {
            view.document.xrefRuntimeStore = xrefStore
            view.document.mediaRuntimeStore = mediaStore
        }
    }

    /// True when any model or layout view in this tab has unsaved changes.
    public var hasUnsavedChanges: Bool {
        drawingViews.contains { $0.document.hasUnsavedChanges }
    }

    /// Reconcile layer tables across this tab's drawing views so a layer
    /// property edit (color, visibility, linetype, ...) made in one view
    /// also applies in the others. Layers are drawing-global in AutoCAD;
    /// each view document keeps its own copy, so without this a change in
    /// Model would never reach Layout1 (stale colors/visibility on sheets,
    /// in saves, and in publish snapshots).
    /// Source of truth is the active view's document. Merge is by handle
    /// (see `CADDocument.adoptLayers`): sibling-only layers are kept.
    /// No-op while the block editor is active (the active document is a
    /// temporary block-editing session, not the drawing's layer table).
    public func reconcileLayersFromActiveView() {
        guard editingBlockID == nil else { return }
        guard drawingViews.indices.contains(activeViewIndex) else { return }
        let source = drawingViews[activeViewIndex].document
        for (index, view) in drawingViews.enumerated() where index != activeViewIndex {
            view.document.adoptLayers(from: source)
        }
    }

    /// Build an immutable snapshot for background save.
    /// Captures all drawing views, image assets, and their current edit revisions.
    public func buildSaveSnapshot(formatVersion: UInt32 = 7,
                                   appVersion: String = "Zephyr 1.0") -> SaveTabSnapshot {
        let viewEditRevisions = drawingViews.map { $0.document.editRevision }
        let payload = dxfRoundTripPayload
            ?? drawingViews.compactMap { $0.document.dxfRoundTripPayload }.first
        let viewSnapshots = drawingViews.map { view in
            view.document.buildSaveSnapshot(
                viewName: view.name,
                viewKind: view.kind,
                cameraState: view.cameraState,
                dxfRoundTripPayloadFallback: payload,
                sourceFolderPath: fileURL?.deletingLastPathComponent().path
            )
        }
        return SaveTabSnapshot(
            tabID: id,
            drawingViews: viewSnapshots,
            fileURL: fileURL,
            displayName: displayName,
            editRevision: viewEditRevisions[activeViewIndex],
            viewEditRevisions: viewEditRevisions,
            formatVersion: formatVersion,
            appVersion: appVersion,
            activeViewIndex: activeViewIndex,
            namedPageSetups: namedPageSetups,
            customScaleFactors: customScaleFactors
        )
    }
}

// MARK: - Custom drawing scale list (Phase 4 step 27)

public extension TabManager {
    /// Add a custom scale factor (paper units per drawing unit).
    /// Duplicates (within tolerance) and non-finite values are rejected.
    @discardableResult
    func addCustomScaleFactor(_ factor: Double) -> Bool {
        guard var tab = activeTab else { return false }
        guard factor.isFinite, factor > 0 else { return false }
        if tab.customScaleFactors.contains(where: { abs($0 - factor) <= max(1e-9, abs($0) * 1e-9) }) {
            return false
        }
        tab.customScaleFactors.append(factor)
        tab.customScaleFactors.sort()
        tabs[activeIndex].customScaleFactors = tab.customScaleFactors
        onActiveTabChanged?()
        return true
    }

    /// Remove a custom scale factor by 1-based list index.
    @discardableResult
    func removeCustomScaleFactor(atOneBasedIndex index: Int) -> Bool {
        guard var tab = activeTab else { return false }
        guard index >= 1, index <= tab.customScaleFactors.count else { return false }
        tab.customScaleFactors.remove(at: index - 1)
        tabs[activeIndex].customScaleFactors = tab.customScaleFactors
        onActiveTabChanged?()
        return true
    }

    /// Drop all custom scales (back to the canonical 0–32 table).
    func resetCustomScaleFactors() {
        guard activeTab != nil else { return }
        tabs[activeIndex].customScaleFactors = []
        onActiveTabChanged?()
    }

    /// Display label for a custom factor (`Custom 1:50` / `Custom 2:1`).
    static func customScaleLabel(for factor: Double) -> String {
        if factor < 1 {
            return "Custom 1:\(String(format: "%.4g", 1 / factor))"
        }
        return "Custom \(String(format: "%.4g", factor)):1"
    }
}

// =========================================================================
// MARK: - TabManager
// =========================================================================
// MARK: - SaveProgressState
// =========================================================================

public enum SaveStatus: Equatable {
    case saving
    case autosaving
    case committing
    case failed(String)
}

public struct SaveProgressState {
    public var progress: Float = 0
    public var statusText: String = ""
    public var status: SaveStatus = .saving
    public var saveID: UUID          // generation token — stale completions are dropped
    public var isAutosave: Bool = false
    public var failedAt: Date? = nil  // timestamp for error fade-out

    public init(progress: Float = 0, statusText: String = "",
                status: SaveStatus = .saving, saveID: UUID,
                isAutosave: Bool = false, failedAt: Date? = nil) {
        self.progress = progress
        self.statusText = statusText
        self.status = status
        self.saveID = saveID
        self.isAutosave = isAutosave
        self.failedAt = failedAt
    }
}

// =========================================================================
// MARK: - Background document load state
// =========================================================================

/// Coarse phase of a background document load, for status text.
public enum DocumentLoadPhase: String, Sendable, Equatable {
    case queued
    case converting
    case parsing
    case building
    case finishing
}

public enum DocumentLoadStatus: Equatable {
    case loading
    case failed(String)
}

public struct DocumentLoadState {
    public var phase: DocumentLoadPhase = .queued
    public var progress: Float = 0
    public var statusText: String = ""
    public var status: DocumentLoadStatus = .loading
    public var loadID: UUID          // generation token — stale completions are dropped
    public var sourceURL: URL
    public var fileKind: String      // "DXF" | "DWG" | "EAB"

    public init(phase: DocumentLoadPhase = .queued, progress: Float = 0,
                statusText: String = "", status: DocumentLoadStatus = .loading,
                loadID: UUID, sourceURL: URL, fileKind: String) {
        self.phase = phase
        self.progress = progress
        self.statusText = statusText
        self.status = status
        self.loadID = loadID
        self.sourceURL = sourceURL
        self.fileKind = fileKind
    }
}

// =========================================================================

private struct PendingLoadKey: Hashable, Sendable {
    let tabID: UUID
    let loadID: UUID
}

private struct PendingLoadProgress: Sendable {
    let progress: Float
    let phase: DocumentLoadPhase
    let statusText: String
}

/// Assembled off the main thread, installed on it. `BuiltDocument` is not
/// Sendable (it owns `CADDocument`s); the box is `@unchecked Sendable` and is
/// safe because the documents are uniquely owned by the load task until the
/// MainActor commit publishes them, global import state is lock-guarded
/// (`DXFProfile`, `DXFHatchGenerator`, `DXFEntityConverter`,
/// `CADFontManager`, `HatchPatternLibrary`), and loads are serialized
/// (concurrency 1) by `DocumentLoadGate`.
private struct BuiltDocument {
    var drawingViews: [DrawingView]
    var namedPageSetups: [CADNamedPageSetup]
    var customScaleFactors: [Double]
    var initialModelView: SavedModelView?
}

private final class BuiltDocumentBox: @unchecked Sendable {
    let built: BuiltDocument
    init(_ built: BuiltDocument) { self.built = built }
}

private struct PendingLoadCompletion: Sendable {
    let tabID: UUID
    let loadID: UUID
    let box: BuiltDocumentBox?
    let errorMessage: String?
    let cancelled: Bool
}

/// Serializes heavy load work (ODA + parse + assembly) to concurrency 1 so
/// parallel large opens cannot multiply peak memory. Async semaphore (not a
/// `run(op:)` wrapper: `await` inside an actor method yields the actor and
/// would interleave). The heavy work runs on the caller's executor between
/// `acquire` and `release`; progress and completion delivery bypass the gate
/// via the lock-guarded pending queues.
private actor DocumentLoadGate {
    static let shared = DocumentLoadGate()
    private var holders = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if holders == 0 {
            holders = 1
            return
        }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            waiters.append(c)
        }
    }

    func release() {
        if !waiters.isEmpty {
            waiters.removeFirst().resume()
        } else {
            holders = 0
        }
    }
}

// =========================================================================

private struct PendingSaveKey: Hashable, Sendable {
    let tabID: UUID
    let saveID: UUID
}

private struct PendingSaveCompletion: Sendable {
    let tabID: UUID
    let saveID: UUID
    let snapshot: SaveTabSnapshot
    let targetURL: URL
    let isAutosave: Bool
    let isExport: Bool
    let dxfVersion: DXFVersion
    let success: Bool
    let errorMessage: String?
}

/// Manages a list of `DocumentTab`s and tracks which one is active.
/// The engine delegates to the active tab for all CAD operations.
@MainActor
public final class TabManager {
    /// All open tabs.
    public private(set) var tabs: [DocumentTab] = []
    /// Index of the currently active tab. Always valid when `tabs` is non-empty.
    public private(set) var activeIndex: Int = 0

    /// Callback invoked when the active tab changes (after the switch).
    /// Engine uses this to clear selection and trigger regeneration.
    public var onActiveTabChanged: (() -> Void)? = nil
    /// Record last-used plot settings (`Start with: <Previous plot>`).
    public func recordLastPlotSettings(_ settings: CADPlotSettings) {
        guard activeIndex >= 0, activeIndex < tabs.count else { return }
        tabs[activeIndex].lastPlotSettings = settings
    }

    /// When true, creating a layout requests the Page Setup dialog
    /// (mirrors "Display when creating a new layout"; seeded from UserSettings).
    public var autoOpenPageSetupForNewLayouts: Bool = false
    /// Fired after `createLayout` when `autoOpenPageSetupForNewLayouts`.
    public var onRequestPageSetup: (() -> Void)? = nil

    /// Callback invoked when a tab is closed.
    public var onTabClosed: ((Int) -> Void)? = nil

    /// Callback invoked with the closed tab's ID (unlike `onTabClosed`, this
    /// stays valid when the last tab is replaced by a fresh untitled tab).
    public var onTabClosedID: ((UUID) -> Void)? = nil

    /// Callback invoked when a dirty tab needs user confirmation before closing.
    public var onTabCloseConfirmationRequested: ((UUID) -> Void)? = nil

    /// Callback invoked with the file path after a drawing opens in a tab.
    /// Wired by the engine for SSLOCATE/SSMAUTOOPEN sheet-set association.
    public var onDrawingOpened: ((String) -> Void)? = nil

    /// Sheet-set hint stamped on DXF/DWG save (`AcSheetSetData` NOD hint).
    /// Arguments are the target file path and the active layout name.
    /// Wired by the engine from the open sheet sets; nil = no association.
    public var sheetSetHintProvider: (@MainActor (String, String?) -> DXFSheetSetHint?)? = nil

    /// Testable seam behind the openTab/openEAB success paths.
    public func notifyDrawingOpened(path: String) {
        onDrawingOpened?(path)
    }

    /// Callback invoked to get the viewport's background color for exports.
    public var getBackgroundColor: (() -> ColorRGBA)? = nil

    /// Callback that captures the engine's current camera state.
    /// Used by `switchToTab` to save camera state to the departing tab.
    public var captureCameraState: (() -> CameraState)?
    /// Callback that applies a camera state to the engine.
    /// Used by `switchToTab` to restore camera state from the incoming tab.
    public var applyCameraState: ((CameraState) -> Void)?

    /// Selection counterparts of the camera callbacks: capture on the
    /// departing tab/view, apply on the incoming one.
    public var captureSelectionState: (() -> SelectionState)?
    public var applySelectionState: ((SelectionState) -> Void)?

    /// Fired after a block editor session is entered (document already swapped,
    /// extra height cleared). Wired by the engine to auto frame the block
    /// geometry (AutoCAD BEDIT-like zoom-extents) so the user is not left with
    /// an empty viewport when the definition lives far from the last view.
    public var onBlockEditorEntered: (() -> Void)? = nil

    // MARK: - Save State (per-tab, background-save)

    /// In-flight save tasks keyed by tab ID.
    private var saveTasksByTabID: [UUID: (task: Task<Void, Never>, saveID: UUID)] = [:]
    /// Progress/status for each tab's current (or most recent) save.
    public private(set) var saveStateByTabID: [UUID: SaveProgressState] = [:]

    private nonisolated(unsafe) var pendingSaveProgress: [PendingSaveKey: Float] = [:]
    private nonisolated(unsafe) var pendingSaveCompletions: [PendingSaveCompletion] = []
    private let pendingSaveLock = NSLock()

    /// Computed — the active tab's in-flight save state, for the status bar.
    public var activeSaveState: SaveProgressState? {
        guard let id = activeTab?.id else { return nil }
        return saveStateByTabID[id]
    }

    // MARK: - Load State (per-tab, background-load)

    /// In-flight load tasks keyed by tab ID.
    private var loadTasksByTabID: [UUID: (task: Task<Void, Never>, loadID: UUID)] = [:]
    /// Progress/status for each tab's current (or most recent) load.
    public private(set) var loadStateByTabID: [UUID: DocumentLoadState] = [:]

    private nonisolated(unsafe) var pendingLoadProgress: [PendingLoadKey: PendingLoadProgress] = [:]
    private nonisolated(unsafe) var pendingLoadCompletions: [PendingLoadCompletion] = []
    private let pendingLoadLock = NSLock()

    /// Tab ID awaiting an auto-switch once the UI is idle (a drag, pan, or
    /// active command was running when its load committed). Drained in
    /// `applyPendingLoadUpdates` when `isIdleForTabSwitch` allows.
    private var pendingLoadSwitchTabID: UUID? = nil

    /// Fired after a background load commits its drawing views (tab already
    /// switched or pending). Wired by the engine to frame the initial view.
    public var onDocumentLoadCommitted: ((UUID) -> Void)? = nil

    /// True when no drag/pan/active command would be disrupted by a tab
    /// switch. Wired by the engine; nil (e.g. headless tests) means switch
    /// immediately.
    public var isIdleForTabSwitch: (() -> Bool)? = nil

    /// Computed — the active tab's in-flight load state, for the UI.
    public var activeLoadState: DocumentLoadState? {
        guard let id = activeTab?.id else { return nil }
        return loadStateByTabID[id]
    }

    /// True when the tab with this ID is still loading its document.
    public func isLoadingTab(id: UUID) -> Bool {
        loadStateByTabID[id] != nil
    }

    /// True when the active tab is still loading its document.
    public var isActiveTabLoading: Bool {
        guard let id = activeTab?.id else { return false }
        return loadStateByTabID[id] != nil
    }

    // MARK: - Computed Properties

    /// The active tab, or nil if no tabs are open.
    public var activeTab: DocumentTab? {
        guard activeIndex >= 0, activeIndex < tabs.count else { return nil }
        return tabs[activeIndex]
    }

    /// The active tab's CAD document, or a default empty one if no tabs exist.
    public var activeDocument: CADDocument {
        get {
            guard let tab = activeTab else {
                // Should never happen — we always maintain at least one tab.
                return CADDocument()
            }
            return tab.document
        }
    }

    /// The active tab's file URL (for Save operations).
    public var activeFileURL: URL? {
        activeTab?.fileURL
    }

    public var activeViewName: String? {
        guard let tab = activeTab else { return nil }
        return tab.drawingViews[tab.activeViewIndex].name
    }

    public var activeViewBackgroundColor: ColorRGBA? {
        guard let tab = activeTab else { return nil }
        return tab.drawingViews[tab.activeViewIndex].backgroundColor
    }

    public var availableViews: [(name: String, kind: DXFDrawingViewKind)] {
        guard let tab = activeTab else { return [] }
        return tab.drawingViews.map { ($0.name, $0.kind) }
    }

    // MARK: - Drawing space (TILEMODE / CVPORT / CTAB)

    /// Kind of the active drawing view, or nil when no tab is open.
    public var activeViewKind: DXFDrawingViewKind? {
        guard let tab = activeTab else { return nil }
        return tab.drawingViews[tab.activeViewIndex].kind
    }

    /// True while a sheet (paper-space) view is active.
    public var isPaperSpace: Bool {
        activeViewKind == .sheet
    }

    /// AutoCAD TILEMODE: 1 on the Model view, 0 on a sheet view.
    public var tileMode: Int {
        isPaperSpace ? 0 : 1
    }

    /// AutoCAD CVPORT: 2 (the single model viewport) on the Model
    /// view, 1 (overall paper-space viewport) on a sheet, or the
    /// floating viewport id while in floating model space.
    public var currentViewportID: Int {
        if let floatingViewportID, isPaperSpace { return floatingViewportID }
        return isPaperSpace ? 1 : 2
    }

    /// True while floating model space (MSPACE inside a sheet viewport)
    /// is active.
    public var isFloatingModelSpace: Bool {
        floatingViewportID != nil && isPaperSpace
    }

    /// Paper layout names in tab order (Model excluded, `(layoutlist)` shape).
    public var paperLayoutNames: [String] {
        availableViews.filter { $0.kind == .sheet }.map { $0.name }
    }

    /// Immutable space snapshot for off-main consumers (Lisp sysvars).
    public var spaceState: DrawingSpaceState {
        DrawingSpaceState(
            tileMode: tileMode,
            currentViewportID: currentViewportID,
            currentLayoutName: activeViewName ?? "Model",
            paperLayoutNames: paperLayoutNames)
    }

    /// Whether the active tab has unsaved changes.
    public var activeIsDirty: Bool {
        activeTab?.hasUnsavedChanges ?? false
    }

    @discardableResult
    public func setActiveDXFVersion(_ version: DXFVersion) -> Bool {
        guard activeIndex >= 0, activeIndex < tabs.count else { return false }
        tabs[activeIndex].dxfVersion = version
        DXFVersion.preferredExport = version
        return true
    }

    // MARK: - Tab Lifecycle

    /// Create a new blank (untitled) tab and switch to it.
    /// - Returns: The index of the newly created tab.
    @discardableResult
    public func addTab(_ tab: DocumentTab) -> Int {
        tabs.append(tab)
        let idx = tabs.count - 1
        switchToTab(at: idx)
        return idx
    }

    public func newTab() -> Int {
        let doc = CADDocument()
        // Bulk-import a single "0" layer (single undo snapshot, not per-layer)
        doc.importLayersBlocksEntities(
            layers: [Layer(name: "0", color: .white)],
            blocks: [],
            entities: []
        )
        doc.savedRevision = doc.editRevision  // blank docs aren't dirty until modified

        let tab = DocumentTab(document: doc, fileURL: nil, displayName: "Untitled")
        tabs.append(tab)
        kickXrefLoads(for: tab)
        let idx = tabs.count - 1
        switchToTab(at: idx)
        return idx
    }

    /// Open a DXF, DWG or EAB file in a new tab (auto-detects format from extension).
    /// - Parameter url: The file URL to import.
    /// - Throws: `DXFImportError`, `DWGImportError` or `EABError` if parsing fails.
    @discardableResult
    public func openTab(url: URL) throws -> Int {
        print("[TabManager] openTab: \(url.lastPathComponent)")
        let ext = url.pathExtension.lowercased()
        if ext == "eab" {
            return try openEAB(url: url)
        }
        if ext == "dwg" {
            let imported = try DWGFileIO.syncReadImport(url: url)
            print("[TabManager] DWG import: \(imported.layers.count) layers, \(imported.blocks.count) blocks, \(imported.entities.count) entities")

            return appendImportedTab(
                imported: imported,
                sourceFileName: url.lastPathComponent,
                fileURL: url)
        }
        print("[TabManager] Importing DXF...")
        let imported = try DXFImporter.importDXFViews(filePath: url.path)
        print("[TabManager] DXF imported: \(imported.layers.count) layers, \(imported.blocks.count) blocks, \(imported.entities.count) entities, \(imported.views.count) views")

        return appendImportedTab(
            imported: imported,
            sourceFileName: url.lastPathComponent,
            fileURL: url)
    }

    /// Shared funnel: assemble tab-ready views from an import result and append
    /// a new tab. Used by the synchronous `openTab` and by the background-load
    /// commit (which assembles off-thread and installs here on the MainActor).
    private func appendImportedTab(
        imported: DXFImportResult,
        sourceFileName: String,
        fileURL: URL
    ) -> Int {
        for font in Set(imported.textStyles.values.map(\.fontFile)) {
            CADFontManager.debugFontLookup(font)
        }

        let drawingViews = DrawingViewFactory.makeDrawingViews(
            from: imported, sourceFileName: sourceFileName)
        var tab = DocumentTab(
            document: drawingViews[0].document,
            fileURL: fileURL,
            displayName: sourceFileName,
            drawingViews: drawingViews,
            namedPageSetups: imported.namedPageSetups
        )
        tab.initialModelView = imported.modelSavedView
        tabs.append(tab)
        kickXrefLoads(for: tab)
        let idx = tabs.count - 1
        switchToTab(at: idx)
        notifyDrawingOpened(path: fileURL.path)
        return idx
    }

    public func indexOfTab(id: UUID) -> Int? {
        tabs.firstIndex { $0.id == id }
    }

    /// Request closing a tab. Dirty tabs are deferred to the UI confirmation callback.
    @discardableResult
    public func requestCloseTab(at index: Int) -> Bool {
        guard index >= 0, index < tabs.count else { return false }
        let tab = tabs[index]
        if tab.hasUnsavedChanges {
            onTabCloseConfirmationRequested?(tab.id)
            return false
        }
        return closeTab(at: index)
    }

    /// Request closing the active tab, respecting unsaved-change confirmation.
    @discardableResult
    public func requestCloseActiveTab() -> Bool {
        requestCloseTab(at: activeIndex)
    }

    /// Close the tab at the given index without prompting.
    /// - Returns: True if the tab was closed or replaced by a clean untitled tab.
    @discardableResult
    public func closeTab(at index: Int) -> Bool {
        guard index >= 0, index < tabs.count else { return false }

        // Cancel any in-flight save or load for this tab before removing it.
        let tabID = tabs[index].id
        if tabs.count == 1 {
            cancelSave(for: tabID, reason: .close)
            cancelLoad(for: tabID, reason: .close)
            let doc = CADDocument()
            doc.importLayersBlocksEntities(
                layers: [Layer(name: "0", color: .white)],
                blocks: [],
                entities: []
            )
            doc.savedRevision = doc.editRevision
            tabs[0] = DocumentTab(document: doc, fileURL: nil, displayName: "Untitled")
            activeIndex = 0
            applySelectionState?(.empty)
            onActiveTabChanged?()
            onTabClosed?(index)
            onTabClosedID?(tabID)
            return true
        }

        cancelSave(for: tabID, reason: .close)
        cancelLoad(for: tabID, reason: .close)

        let wasActive = (index == activeIndex)
        tabs.remove(at: index)

        // Adjust activeIndex
        if wasActive {
            // If closing the active tab, activate the one that slid into its place
            // or the one before it if it was the last tab.
            if index >= tabs.count {
                activeIndex = tabs.count - 1
            } else {
                activeIndex = index
            }
            // Restore camera state from newly active tab (camera was already saved
            // to the departed tab on the last `switchToTab` away from it).
            if let apply = applyCameraState {
                apply(tabs[activeIndex].cameraState)
            }
            if let apply = applySelectionState {
                apply(tabs[activeIndex].selectionState)
            }
            onActiveTabChanged?()
        } else if index < activeIndex {
            activeIndex -= 1
        }

        onTabClosed?(index)
        onTabClosedID?(tabID)
        return true
    }

    // MARK: - Float State

    /// The tab with the given ID, or nil when unknown.
    public func tab(for id: UUID) -> DocumentTab? {
        guard let index = indexOfTab(id: id) else { return nil }
        return tabs[index]
    }

    /// Whether the tab with the given ID is currently floated into its own window.
    public func isFloated(id: UUID) -> Bool {
        guard let index = indexOfTab(id: id) else { return false }
        return tabs[index].isFloated
    }

    /// Mark a tab floated or docked. Order is preserved so dock-back restores
    /// the tab to its original bar position.
    /// - Returns: False when the ID is unknown.
    @discardableResult
    public func setFloated(id: UUID, _ floated: Bool) -> Bool {
        guard let index = indexOfTab(id: id) else { return false }
        tabs[index].isFloated = floated
        return true
    }

    /// IDs of all currently floated tabs, in bar order.
    public var floatedTabIDs: [UUID] {
        tabs.filter(\.isFloated).map(\.id)
    }

    /// Docked tab that should take over the main canvas (or a split pane)
    /// when `id` leaves it by floating: the next docked tab to the right —
    /// the one that visually slides into its place — else the nearest
    /// docked tab to the left. Picking the first docked tab instead made
    /// floating the last of three tabs jump the main window back to tab 1
    /// instead of staying on tab 2.
    public func nearestDockedTabID(replacing id: UUID) -> UUID? {
        guard let index = indexOfTab(id: id) else {
            return tabs.first(where: { !$0.isFloated })?.id
        }
        for candidate in tabs[(index + 1)...] where !candidate.isFloated {
            return candidate.id
        }
        for candidate in tabs[..<index].reversed() where !candidate.isFloated {
            return candidate.id
        }
        return nil
    }

    /// Close the active tab.
    @discardableResult
    public func closeActiveTab() -> Bool {
        closeTab(at: activeIndex)
    }

    /// Switch to the tab at the given index.
    /// Saves the engine's current camera state to the departing tab, then restores
    /// the incoming tab's camera state before firing `onActiveTabChanged`.
    /// Start loading any not-yet-attempted xrefs in a tab (called once
    /// when the tab is created; later switches are no-ops for these).
    public func kickXrefLoads(for tab: DocumentTab) {
        let settings = UserSettings.load()
        tab.xrefStore.apply(settings: settings)
        let documents = tab.drawingViews.map(\.document)
        for doc in documents { doc.xrefFadePercent = settings.xrefFadePercent }
        // Keep the shared store wired even if a view document was swapped.
        for doc in documents where doc.xrefRuntimeStore !== tab.xrefStore {
            doc.xrefRuntimeStore = tab.xrefStore
        }
        for doc in documents where doc.mediaRuntimeStore !== tab.mediaStore {
            doc.mediaRuntimeStore = tab.mediaStore
        }
        XrefLoader.loadAllPending(
            store: tab.xrefStore,
            documents: documents,
            hostFolder: tab.fileURL?.deletingLastPathComponent().path)
        tab.mediaStore.apply(settings: settings)
        MediaLoader.loadAllPending(
            store: tab.mediaStore,
            documents: documents,
            hostFolder: tab.fileURL?.deletingLastPathComponent().path)
    }

    public func switchToTab(at index: Int) {
        if ProcessInfo.processInfo.environment["ZEPHYR_DEBUG_RENDERWAKE"] != nil {
            print("[RenderWake] switchToTab from=\(activeIndex) to=\(index) tabs=\(tabs.count) name=\(tabs.indices.contains(index) ? tabs[index].displayName : "?")")
        }
        guard index >= 0, index < tabs.count, index != activeIndex else { return }
        // Space-transition teardown: floated handles belong to the departing
        // model document and must never leak into another tab/view.
        floatingViewportID = nil
        clearFloatingState()
        // Propagate the departing tab's layer edits to its sibling views so
        // a later return (or save) sees current layer properties everywhere.
        tabs[activeIndex].reconcileLayersFromActiveView()
        // Save camera + selection state to departing tab
        if let capture = captureCameraState, activeIndex < tabs.count {
            tabs[activeIndex].cameraState = capture()
        }
        if let capture = captureSelectionState, activeIndex < tabs.count {
            tabs[activeIndex].selectionState = capture()
        }
        activeIndex = index
        // Sibling layouts cache projections: reproject the incoming sheet
        // when the shared model moved while another view was active.
        refreshActiveSheetProjectionsIfNeeded()
        // Restore camera + selection state from incoming tab
        if let apply = applyCameraState {
            apply(tabs[activeIndex].cameraState)
        }
        if let apply = applySelectionState {
            apply(tabs[activeIndex].selectionState)
        }
        onActiveTabChanged?()
    }

    // MARK: - Drawing Views

    @discardableResult
    public func switchToView(at index: Int) -> Bool {
        guard activeIndex >= 0, activeIndex < tabs.count,
              index >= 0, index < tabs[activeIndex].drawingViews.count else { return false }
        floatingViewportID = nil
        clearFloatingState()
        // Layer tables are drawing-global: propagate the departing view's
        // layer edits (color, visibility, ...) to sibling views first so
        // every layout renders current layer properties.
        tabs[activeIndex].reconcileLayersFromActiveView()
        if index == tabs[activeIndex].activeViewIndex {
            // Same-view activation still refreshes derived geometry so a
            // scripted PSPACE after a model edit converges without a tab hop.
            refreshActiveSheetProjectionsIfNeeded()
            // Re-apply the pruned snapshot so a live selection manager
            // drops handles replaced by the refresh.
            applySelectionState?(tabs[activeIndex].selectionState)
            return true
        }
        if let capture = captureCameraState {
            tabs[activeIndex].cameraState = capture()
        }
        if let capture = captureSelectionState {
            tabs[activeIndex].selectionState = capture()
        }
        tabs[activeIndex].activeViewIndex = index
        refreshActiveSheetProjectionsIfNeeded()
        applyCameraState?(tabs[activeIndex].cameraState)
        applySelectionState?(tabs[activeIndex].selectionState)
        onActiveTabChanged?()
        return true
    }

    /// Rebuild the active sheet's derived viewport projections from the
    /// tab's current model geometry. No-op unless a sheet view is active.
    /// Undo-free and revision-free: refreshing never dirties the file.
    /// Stale derived handles are pruned from the saved selection snapshot
    /// so a restored selection cannot reference replaced copies.
    public func refreshActiveSheetProjections() {
        guard let tab = activeTab else { return }
        let activeView = tab.drawingViews[tab.activeViewIndex]
        guard activeView.kind == .sheet else { return }
        guard let modelView = tab.drawingViews.first(where: { $0.kind == .model }) else { return }
        let sheetDoc = activeView.document
        let modelDoc = modelView.document
        let cache = effectiveProjectionCache(for: sheetDoc)
        guard !cache.isEmpty else { return }
        let modelEntities = Array(modelDoc.entitiesView)
        let xrefBlockIDs = Set(modelDoc.allBlocks.filter(\.isXref).map(\.handle))
        let projected = DXFImporter.projectedEntities(
            modelEntities: modelEntities,
            cache: cache,
            xrefBlockIDs: xrefBlockIDs)
        // Layer properties (color, visibility, ...) are drawing-global:
        // refresh everything the model changed since import, not just layers
        // the sheet never saw. Render-only: never dirties the file.
        sheetDoc.adoptLayers(from: modelDoc)
        let missingBlocks = modelDoc.allBlocks.filter { sheetDoc.block(for: $0.handle) == nil }
        let removed = sheetDoc.replaceViewportProjectedEntities(
            with: projected,
            additionalLayers: [],
            additionalBlocks: missingBlocks)
        let key = sheetKey(for: sheetDoc)
        lastProjectedModelRevisionBySheet[key] = modelDoc.editRevision
        lastProjectedViewportSignatureBySheet[key] = viewportSignatureForSheet(sheetDoc)
        guard !removed.isEmpty else { return }
        var snapshot = tab.drawingViews[tab.activeViewIndex].selectionState
        snapshot.selectedHandles.subtract(removed)
        if let last = snapshot.lastSelectedHandle, removed.contains(last) {
            snapshot.lastSelectedHandle = nil
        }
        if let leader = snapshot.selectedLeaderContentHandle, removed.contains(leader) {
            snapshot.selectedLeaderContentHandle = nil
        }
        tabs[activeIndex].drawingViews[tab.activeViewIndex].selectionState = snapshot
    }

    // MARK: - Floating viewports (Phase 3)

    /// Explicit per-sheet viewport definitions. Keyed by the sheet
    /// document's identity. Once a sheet is edited (scale/center/twist/
    /// on-off) or gains an MVIEW viewport, the stored list becomes the
    /// source of truth so an OFF viewport (zero projections, no xdata
    /// trace) survives refresh. Nil means "derive from projected xdata".
    /// Viewport picked via `selectViewport(at:)` per sheet document.
    private var selectedViewportBySheet: [ObjectIdentifier: Int] = [:]
    /// Floating model-space session (MSPACE inside a sheet viewport).
    /// Edit session: selection/creation route to the tab model document
    /// through the viewport transform. Cleared on any view/tab switch
    /// and by PSPACE.
    public private(set) var floatingViewportID: Int? = nil
    /// Model handles selected while floated. Lives outside per-view
    /// `SelectionState` so sheet restore can never resurrect model handles.
    public var floatingSelection: Set<UUID> = []
    /// Model handle hovered while floated. Rendered by the MSPACE overlay;
    /// `interaction.hoveredEntityHandle` stays nil so sheet highlight skips.
    public var floatingHoverHandle: UUID? = nil
    /// Last model `editRevision` projected into each sheet document.
    /// Guards sibling-layout reproject on view/tab activation.
    private var lastProjectedModelRevisionBySheet: [ObjectIdentifier: UInt64] = [:]
    /// Last viewport-definition signature projected per sheet.
    private var lastProjectedViewportSignatureBySheet: [ObjectIdentifier: String] = [:]

    private func sheetKey(for sheetDoc: CADDocument) -> ObjectIdentifier {
        ObjectIdentifier(sheetDoc)
    }

    /// Viewport definitions for a sheet: stored overrides when edited,
    /// otherwise derived from projected xdata. Empty when the sheet has
    /// no viewport information.
    public func sheetViewports(for sheetDoc: CADDocument) -> [DXFImporter.SheetViewport] {
        // Document-stored definitions (including OFF viewports that leave
        // no projected trace) are the truth once present; legacy sheets
        // without stored definitions derive from projected-entity xdata.
        if !sheetDoc.storedViewportDefinitions.isEmpty { return sheetDoc.storedViewportDefinitions }
        let cache = DXFImporter.sheetProjectionCache(from: Array(sheetDoc.entitiesView))
        return cache.exactViewports
    }

    /// Viewport definitions for the active sheet, or [] when no sheet view
    /// is active.
    /// VPLAYER backing: frozen layer names per floating viewport of the
    /// active sheet. Nil when no sheet view is active. Handles resolve
    /// through the sheet document so the report uses live layer names.
    public func viewportFrozenLayerReport() -> [(id: Int, frozenLayers: [String])]? {
        guard let tab = activeTab else { return nil }
        let view = tab.drawingViews[tab.activeViewIndex]
        guard view.kind == .sheet else { return nil }
        let doc = view.document
        var report: [(id: Int, frozenLayers: [String])] = []
        for viewport in sheetViewports(for: doc) {
            let handles = (doc.viewportLayerOverrides[viewport.stableID] ?? [:])
                .filter { $0.value.frozen }
                .compactMap { UUID(uuidString: $0.key) }
            let names = handles.compactMap { doc.layer(for: $0)?.name }.sorted()
            report.append((id: viewport.id, frozenLayers: names))
        }
        return report
    }

    /// VPLAYER RESET: drop every layer override for one floating viewport
    /// of the active sheet. False when no sheet is active or the id is
    /// unknown.
    @discardableResult
    public func resetViewportLayers(viewportID id: Int) -> Bool {
        guard let tab = activeTab else { return false }
        let view = tab.drawingViews[tab.activeViewIndex]
        guard view.kind == .sheet else { return false }
        guard let viewport = sheetViewports(for: view.document).first(where: { $0.id == id }) else {
            return false
        }
        view.document.clearViewportOverrides(forViewport: viewport.stableID)
        return true
    }

    public func activeSheetViewports() -> [DXFImporter.SheetViewport] {
        guard let tab = activeTab else { return [] }
        let view = tab.drawingViews[tab.activeViewIndex]
        guard view.kind == .sheet else { return [] }
        return sheetViewports(for: view.document)
    }

    /// Usable (on + valid, non-system) floating viewports on the active sheet.
    public func activeUsableViewports() -> [DXFImporter.SheetViewport] {
        activeSheetViewports().filter { $0.isUsable && !$0.isSystemViewport }
    }

    // MARK: - Layout lifecycle (Phase 4)

    /// Default paper for `createLayout`: Letter landscape, stored in mm.
    public static let defaultNewLayoutSettings = CADLayoutSettings(
        paperName: "Letter",
        paperWidthMM: 279.4, paperHeightMM: 215.9,
        plotPaperUnits: 1)

    public func layoutNameTaken(_ name: String) -> Bool {
        guard let tab = activeTab else { return false }
        let needle = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return tab.drawingViews.contains {
            $0.name.caseInsensitiveCompare(needle) == .orderedSame
        }
    }

    private func layoutIndex(named name: String) -> Int? {
        guard let tab = activeTab else { return nil }
        let needle = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return tab.drawingViews.firstIndex {
            $0.name.caseInsensitiveCompare(needle) == .orderedSame
        }
    }

    private func nextLayoutName() -> String {
        var n = 1
        while layoutNameTaken("Layout\(n)") { n += 1 }
        return "Layout\(n)"
    }

    /// Create a new sheet layout with default Letter paper and one viewport
    /// fitting current model extents (when the model is non-empty). The new
    /// sheet becomes active. Returns false when the name is blank/taken.
    @discardableResult
    public func createLayout(named name: String? = nil) -> Bool {
        guard activeTab != nil else { return false }
        let resolved = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let finalName = resolved.isEmpty ? nextLayoutName() : resolved
        guard !finalName.isEmpty, !layoutNameTaken(finalName) else { return false }
        guard let tab = activeTab else { return false }
        let modelView = tab.drawingViews.first(where: { $0.kind == .model })
        let doc = CADDocument()
        if let modelDoc = modelView?.document {
            doc.importLayersBlocksEntities(
                layers: modelDoc.allLayers, blocks: modelDoc.allBlocks, entities: [])
            doc.textStyles = modelDoc.textStyles
            doc.linetypePatterns = modelDoc.linetypePatterns
            doc.dimensionStyles = modelDoc.dimensionStyles
            doc.leaderStyles = modelDoc.leaderStyles
            doc.paperSpaceLinetypeScale = modelDoc.paperSpaceLinetypeScale
        }
        let settings = Self.defaultNewLayoutSettings
        doc.layoutSettings = settings
        doc.unit = .millimeter
        doc.plotSettings = CADPlotSettings(
            paperName: settings.paperName,
            paperWidthMM: settings.paperWidthMM,
            paperHeightMM: settings.paperHeightMM,
            marginLM: settings.marginLM,
            marginBM: settings.marginBM,
            marginRM: settings.marginRM,
            marginTM: settings.marginTM,
            plotPaperUnits: settings.plotPaperUnits,
            plotRotation: settings.plotRotation)
        tabs[activeIndex].drawingViews.append(DrawingView(
            name: finalName, kind: .sheet, document: doc))
        doc.savedRevision = doc.editRevision
        let newIndex = tabs[activeIndex].drawingViews.count - 1
        guard switchToView(at: newIndex) else { return false }
        if autoOpenPageSetupForNewLayouts { onRequestPageSetup?() }
        // Full-sheet frame from the sheet's own overlay paper rect (world
        // coords), so a new layout's viewport, projections, and paper outline
        // coincide even when the sheet carries plot origin/scale settings.
        // Falls back to the origin-anchored media rect when the sheet has no
        // usable paper size yet.
        let frame: (x1: Double, y1: Double, x2: Double, y2: Double)
        if let ps = doc.plotSettings,
           let rects = PaperSheetGeometry.overlayRects(for: ps) {
            frame = (rects.paper.minX, -rects.paper.maxY,
                     rects.paper.maxX, -rects.paper.minY)
        } else {
            frame = (0, 0, settings.paperWidthMM, settings.paperHeightMM)
        }
        _ = createSheetViewport(
            paperX1: frame.x1, paperY1: frame.y1,
            paperX2: frame.x2, paperY2: frame.y2)
        return true
    }

    /// Apply plot settings to a view (Phase 1 test hook until the Page
    /// Setup dialog lands in Phase 2). Syncs the lightweight paper view,
    /// marks the document edited (persist + regen), and returns false for
    /// unknown views. The canvas sheet overlay reads the live document each
    /// frame, so the sheet re-renders immediately (e.g. Letter → A3 landscape).
    @discardableResult
    public func applyPlotSettings(_ settings: CADPlotSettings, toViewNamed name: String? = nil) -> Bool {
        guard let tab = activeTab else { return false }
        let index: Int?
        if let name {
            index = layoutIndex(named: name)
        } else {
            index = tab.activeViewIndex
        }
        guard let idx = index, tab.drawingViews.indices.contains(idx) else { return false }
        let isModelView = tab.drawingViews[idx].kind == .model
        let doc = tab.drawingViews[idx].document
        doc.plotSettings = settings
        doc.layoutSettings = settings.layoutSettings
        if !isModelView {
            doc.unit = (settings.plotPaperUnits == 0) ? .inch : .millimeter
        }
        doc.markEdited()
        onActiveTabChanged?()
        return true
    }

    /// Rename a sheet layout. The Model view cannot be renamed and names
    /// must stay unique (case-insensitive). Returns false otherwise.
    @discardableResult
    public func renameLayout(from oldName: String, to newName: String) -> Bool {
        guard let index = layoutIndex(named: oldName) else { return false }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !layoutNameTaken(trimmed) else { return false }
        guard tabs[activeIndex].drawingViews[index].kind == .sheet else { return false }
        tabs[activeIndex].drawingViews[index].name = trimmed
        onActiveTabChanged?()
        return true
    }

    /// Delete a sheet layout. The Model view and the last remaining view
    /// cannot be deleted. The Model view becomes active when the active
    /// sheet is deleted.
    @discardableResult
    public func deleteLayout(named name: String) -> Bool {
        guard let index = layoutIndex(named: name) else { return false }
        guard tabs[activeIndex].drawingViews.count > 1 else { return false }
        let doomed = tabs[activeIndex].drawingViews[index]
        guard doomed.kind == .sheet else { return false }
        selectedViewportBySheet.removeValue(forKey: sheetKey(for: doomed.document))
        tabs[activeIndex].drawingViews.remove(at: index)
        var active = tabs[activeIndex].activeViewIndex
        if index < active {
            active -= 1
        } else if index == active {
            active = min(active, tabs[activeIndex].drawingViews.count - 1)
        }
        tabs[activeIndex].activeViewIndex = max(0, active)
        refreshActiveSheetProjections()
        onActiveTabChanged?()
        return true
    }

    /// Copy a sheet layout (paper geometry, viewport definitions, groups,
    /// settings) under a new name. Derived projections rebuild live from
    /// the model on activation. The copy becomes active.
    @discardableResult
    public func copyLayout(from sourceName: String, to newName: String) -> Bool {
        guard let index = layoutIndex(named: sourceName) else { return false }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !layoutNameTaken(trimmed) else { return false }
        guard tabs[activeIndex].drawingViews[index].kind == .sheet else { return false }
        let sourceDoc = tabs[activeIndex].drawingViews[index].document
        let copy = CADDocument()
        copy.restore(from: sourceDoc.snapshot())
        copy.savedRevision = copy.editRevision
        if let selected = selectedViewportBySheet[sheetKey(for: sourceDoc)] {
            selectedViewportBySheet[sheetKey(for: copy)] = selected
        }
        tabs[activeIndex].drawingViews.append(DrawingView(
            name: trimmed, kind: .sheet, document: copy))
        let newIndex = tabs[activeIndex].drawingViews.count - 1
        return switchToView(at: newIndex)
    }

    // MARK: - Named page setups (Phase 2, Decision 4)

    /// Reserved characters for page-setup names (mirrors symbol-name rules).
    public static let reservedPageSetupCharacters = CharacterSet(charactersIn: "<>/:\";?*|=`,")

    /// Validate a candidate setup name: non-blank, no reserved characters,
    /// unique among named setups (case-insensitive). Returns an error string.
    public func validatePageSetupName(_ name: String, ignoring existing: String? = nil) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "Name cannot be blank." }
        if trimmed.rangeOfCharacter(from: Self.reservedPageSetupCharacters) != nil {
            return "Name cannot contain <>/:\";?*|=`, characters."
        }
        guard let tab = activeTab else { return "No active drawing." }
        if tab.namedPageSetups.contains(where: {
            $0.name.caseInsensitiveCompare(trimmed) == .orderedSame
                && (existing == nil || $0.name.caseInsensitiveCompare(existing!) != .orderedSame)
        }) { return "A page setup named '\(trimmed)' already exists." }
        return nil
    }

    /// Create a named setup from explicit settings. The setup's stored
    /// `pageSetupName` is normalized to `name`.
    @discardableResult
    public func createNamedSetup(name: String, from settings: CADPlotSettings,
                                  isModelType: Bool = false) -> Bool {
        guard activeTab != nil else { return false }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard validatePageSetupName(trimmed) == nil else { return false }
        var stored = settings
        stored.pageSetupName = trimmed
        tabs[activeIndex].namedPageSetups.append(
            CADNamedPageSetup(name: trimmed, settings: stored, isModelType: isModelType))
        onActiveTabChanged?()
        return true
    }

    /// Rename a named setup (and re-point bound views' Code-1 names).
    @discardableResult
    public func renameNamedSetup(from oldName: String, to newName: String) -> Bool {
        guard let tab = activeTab else { return false }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard validatePageSetupName(trimmed, ignoring: oldName) == nil else { return false }
        guard let idx = tab.namedPageSetups.firstIndex(where: {
            $0.name.caseInsensitiveCompare(oldName) == .orderedSame
        }) else { return false }
        tabs[activeIndex].namedPageSetups[idx].name = trimmed
        tabs[activeIndex].namedPageSetups[idx].settings.pageSetupName = trimmed
        for viewIdx in tabs[activeIndex].drawingViews.indices {
            let doc = tabs[activeIndex].drawingViews[viewIdx].document
            if doc.plotSettings?.pageSetupName.caseInsensitiveCompare(oldName) == .orderedSame {
                doc.plotSettings?.pageSetupName = trimmed
                doc.markEdited()
            }
        }
        onActiveTabChanged?()
        return true
    }

    /// View names (layouts and Model) currently bound to a named setup (for delete guards).
    public func layoutsBound(to setupName: String) -> [String] {
        guard let tab = activeTab else { return [] }
        return tab.drawingViews.filter {
            $0.document.plotSettings?.pageSetupName.caseInsensitiveCompare(setupName) == .orderedSame
        }.map(\.name)
    }

    /// Delete a named setup. Refused while any view (layout or Model) is bound to it
    /// (AutoCAD warns; v1 blocks with the bound-layout list).
    /// Returns false when missing or in use.
    @discardableResult
    public func deleteNamedSetup(named name: String) -> Bool {
        guard let tab = activeTab else { return false }
        guard tab.namedPageSetups.contains(where: {
            $0.name.caseInsensitiveCompare(name) == .orderedSame
        }) else { return false }
        guard layoutsBound(to: name).isEmpty else { return false }
        tabs[activeIndex].namedPageSetups.removeAll {
            $0.name.caseInsensitiveCompare(name) == .orderedSame
        }
        onActiveTabChanged?()
        return true
    }

    /// Apply a named setup to a view (layout or Model): copies all fields and
    /// records the association in plot Code 1 (`pageSetupName`). One undoable
    /// step on the view's document. The setup ModelType bit must match the
    /// target space (strict scoping); Model targets keep their drawing unit.
    /// Direct view edits keep the name (divergence allowed); editing the
    /// setup itself propagates (see `updateNamedSetup`).
    @discardableResult
    public func applyNamedSetupToLayout(_ setupName: String, layoutName: String) -> Bool {
        guard let tab = activeTab else { return false }
        guard let setup = tab.namedPageSetups.first(where: {
            $0.name.caseInsensitiveCompare(setupName) == .orderedSame
        }) else { return false }
        guard let idx = layoutIndex(named: layoutName),
              tab.drawingViews.indices.contains(idx) else { return false }
        let isModelTarget = tab.drawingViews[idx].kind == .model
        guard setup.isModelType == isModelTarget else { return false }
        let doc = tab.drawingViews[idx].document
        var applied = setup.settings
        applied.pageSetupName = setup.name
        doc.undoManager.pushUndo(doc.snapshot())
        doc.plotSettings = applied
        doc.layoutSettings = applied.layoutSettings
        if !isModelTarget {
            doc.unit = (applied.plotPaperUnits == 0) ? .inch : .millimeter
        }
        doc.markEdited()
        onActiveTabChanged?()
        return true
    }

    /// Update a named setup and propagate to all bound views of the same space
    /// (AutoCAD behavior per Decision 4). Each bound view gets one undoable step.
    @discardableResult
    public func updateNamedSetup(name: String, with settings: CADPlotSettings) -> Bool {
        guard let tab = activeTab else { return false }
        guard let idx = tab.namedPageSetups.firstIndex(where: {
            $0.name.caseInsensitiveCompare(name) == .orderedSame
        }) else { return false }
        var stored = settings
        stored.pageSetupName = tab.namedPageSetups[idx].name
        let setupIsModel = tabs[activeIndex].namedPageSetups[idx].isModelType
        tabs[activeIndex].namedPageSetups[idx].settings = stored
        for viewIdx in tabs[activeIndex].drawingViews.indices {
            let isModelView = tabs[activeIndex].drawingViews[viewIdx].kind == .model
            guard isModelView == setupIsModel else { continue }
            let doc = tabs[activeIndex].drawingViews[viewIdx].document
            if doc.plotSettings?.pageSetupName.caseInsensitiveCompare(name) == .orderedSame {
                doc.undoManager.pushUndo(doc.snapshot())
                doc.plotSettings = stored
                doc.layoutSettings = stored.layoutSettings
                if !isModelView {
                    doc.unit = (stored.plotPaperUnits == 0) ? .inch : .millimeter
                }
                doc.markEdited()
            }
        }
        onActiveTabChanged?()
        return true
    }

    /// Viewport picked by the user on the active sheet (via
    /// `selectViewport(at:)`), falling back to the first usable viewport.
    /// Nil when the active sheet has no usable viewport.
    public func activeViewport() -> DXFImporter.SheetViewport? {
        let usable = activeUsableViewports()
        guard !usable.isEmpty else { return nil }
        if let floatingViewportID, isPaperSpace,
           let floating = usable.first(where: { $0.id == floatingViewportID }) {
            return floating
        }
        guard let tab = activeTab else { return usable[0] }
        let key = sheetKey(for: tab.drawingViews[tab.activeViewIndex].document)
        if let selected = selectedViewportBySheet[key],
           let match = usable.first(where: { $0.id == selected }) { return match }
        return usable[0]
    }

    /// Enter floating model space in one viewport (MSPACE / double-click
    /// inside the frame). Returns the viewport id, or nil when there is no
    /// usable viewport. Entering the same viewport again is a no-op.
    @discardableResult
    public func enterFloatingModelSpace(id: Int? = nil) -> Int? {
        guard isPaperSpace else { return nil }
        let target: Int?
        if let id { target = id }
        else { target = activeViewport()?.id }
        guard let target,
              let viewport = activeUsableViewports()
                .first(where: { $0.id == target }) else { return nil }
        floatingViewportID = viewport.id
        selectedViewportBySheet[sheetKey(for: activeTab!.drawingViews[activeTab!.activeViewIndex].document)] = viewport.id
        return viewport.id
    }

    /// Leave floating model space (PSPACE / double-click outside).
    public func exitFloatingModelSpace() {
        floatingViewportID = nil
        clearFloatingState()
    }

    /// The viewport currently floated, if any.
    public func floatingViewport() -> DXFImporter.SheetViewport? {
        guard let floatingViewportID, isPaperSpace else { return nil }
        return activeUsableViewports().first(where: { $0.id == floatingViewportID })
    }

    /// Pick the topmost floating viewport whose paper frame contains
    /// `(x, y)` (sheet coordinates). Records the pick as the sheet's
    /// selected viewport and returns it. Nil when none contains the point.
    @discardableResult
    public func selectViewport(atPaperPoint x: Double, _ y: Double) -> DXFImporter.SheetViewport? {
        guard let tab = activeTab else { return nil }
        let view = tab.drawingViews[tab.activeViewIndex]
        guard view.kind == .sheet else { return nil }
        let candidates = sheetViewports(for: view.document)
            .filter { $0.isUsable && !$0.isSystemViewport && $0.containsPaperPoint(x: x, y: y) }
            .sorted { $0.id > $1.id }
        guard let pick = candidates.first else { return nil }
        selectedViewportBySheet[sheetKey(for: view.document)] = pick.id
        return pick
    }

    /// Border/corner-only viewport pick for single-click selection and drag
    /// arming. Interior clicks stay free for sheet geometry (callouts,
    /// leaders, notes); interior entry to MSPACE still uses
    /// `selectViewport(atPaperPoint:)` on double-click.
    @discardableResult
    public func selectViewportBorder(atPaperPoint x: Double, _ y: Double, tolerance: Double) -> DXFImporter.SheetViewport? {
        guard let tab = activeTab else { return nil }
        let view = tab.drawingViews[tab.activeViewIndex]
        guard view.kind == .sheet else { return nil }
        let tol = max(tolerance, 0)
        let candidates = sheetViewports(for: view.document)
            .filter { $0.isUsable && !$0.isSystemViewport && isNearViewportBorder($0, x: x, y: y, tolerance: tol) }
            .sorted { $0.id > $1.id }
        guard let pick = candidates.first else { return nil }
        selectedViewportBySheet[sheetKey(for: view.document)] = pick.id
        return pick
    }

    /// True when the paper point lies within `tolerance` of a viewport
    /// frame corner. Corners start a resize drag; edges start a move drag.
    public func isNearViewportCorner(_ viewport: DXFImporter.SheetViewport, x: Double, y: Double, tolerance: Double) -> Bool {
        let rect = viewport.paperRect
        let tol = max(tolerance, 0)
        let corners = [
            (rect.minX, rect.minY), (rect.maxX, rect.minY),
            (rect.maxX, rect.maxY), (rect.minX, rect.maxY),
        ]
        return corners.contains {
            abs(x - $0.0) <= tol && abs(y - $0.1) <= tol
        }
    }

    /// Live viewport frame update without pushing undo (drag preview).
    /// Commits through `updateActiveSheetViewport` (single undo) on release.
    /// Returns false when no sheet is active or the id is unknown.
    @discardableResult
    public func updateViewportFrameLive(
        id: Int,
        paperCenter: (x: Double, y: Double)? = nil,
        paperSize: (width: Double, height: Double)? = nil
    ) -> Bool {
        guard let tab = activeTab else { return false }
        let index = tab.activeViewIndex
        let view = tab.drawingViews[index]
        guard view.kind == .sheet else { return false }
        var viewports = sheetViewports(for: view.document)
        guard let slot = viewports.firstIndex(where: { $0.id == id }) else { return false }
        var edited = viewports[slot]
        if let center = paperCenter { edited = edited.withPaperCenter(x: center.x, y: center.y) }
        if let size = paperSize {
            guard size.width > 1e-9, size.height > 1e-9 else { return false }
            edited = edited.withPaperSize(width: size.width, height: size.height)
        }
        viewports[slot] = edited
        view.document.storedViewportDefinitions = viewports
        refreshActiveSheetProjections()
        return true
    }

    /// True when the paper point lies within `tolerance` of the viewport
    /// frame border (edges or corners). Used for border-only picking so
    /// interior clicks pass through to sheet geometry.
    public func isNearViewportBorder(_ viewport: DXFImporter.SheetViewport, x: Double, y: Double, tolerance: Double) -> Bool {
        let rect = viewport.paperRect
        let tol = max(tolerance, 0)
        let insideOuter = x >= rect.minX - tol && x <= rect.maxX + tol
            && y >= rect.minY - tol && y <= rect.maxY + tol
        guard insideOuter else { return false }
        let insideInner = x >= rect.minX + tol && x <= rect.maxX - tol
            && y >= rect.minY + tol && y <= rect.maxY - tol
        return !insideInner
    }

    // MARK: - MSPACE edit space (in-place viewport editing)

    /// Resolved edit target while floated: the tab model document plus the
    /// viewport transform pair and paper clip rect. Nil when not floated.
    public struct EditSpaceContext: Sendable {
        public var viewportID: Int
        public var modelToPaper: Transform3D
        public var paperToModel: Transform3D
        public var clipMinX: Double
        public var clipMinY: Double
        public var clipMaxX: Double
        public var clipMaxY: Double
        public var viewportScale: Double
        public var viewportLocked: Bool
    }

    /// Edit context for the floated viewport, or nil in PSPACE/Model.
    public func editSpaceContext() -> EditSpaceContext? {
        guard let viewport = floatingViewport() else { return nil }
        let modelToPaper = viewport.modelToPaperTransform
        let rect = viewport.paperRect
        return EditSpaceContext(
            viewportID: viewport.id,
            modelToPaper: modelToPaper,
            paperToModel: modelToPaper.inverse(),
            clipMinX: rect.minX, clipMinY: rect.minY,
            clipMaxX: rect.maxX, clipMaxY: rect.maxY,
            viewportScale: viewport.scale,
            viewportLocked: viewport.isLocked)
    }

    /// Model document backing MSPACE edits, or nil when not floated.
    public func modelDocumentForFloatingEdit() -> CADDocument? {
        guard isFloatingModelSpace, let tab = activeTab else { return nil }
        return tab.drawingViews.first(where: { $0.kind == .model })?.document
    }

    /// Paper point mapped into model space through the floated viewport.
    public func paperToModelPoint(paperX: Double, paperY: Double) -> (x: Double, y: Double)? {
        guard let ctx = editSpaceContext() else { return nil }
        let mapped = ctx.paperToModel.transformPoint(Vector3(x: paperX, y: paperY, z: 0))
        return (mapped.x, mapped.y)
    }

    /// Model point mapped into paper space through the floated viewport.
    public func modelToPaperPoint(modelX: Double, modelY: Double) -> (x: Double, y: Double)? {
        guard let ctx = editSpaceContext() else { return nil }
        let mapped = ctx.modelToPaper.transformPoint(Vector3(x: modelX, y: modelY, z: 0))
        return (mapped.x, mapped.y)
    }

    /// Paper drag delta mapped into a model delta (inverse linear part:
    /// rotation un-twisted, scale divided out, no translation).
    public func paperDeltaToModelDelta(dx: Double, dy: Double) -> (dx: Double, dy: Double)? {
        guard let ctx = editSpaceContext() else { return nil }
        let origin = ctx.paperToModel.transformPoint(Vector3(x: 0, y: 0, z: 0))
        let moved = ctx.paperToModel.transformPoint(Vector3(x: dx, y: dy, z: 0))
        return (moved.x - origin.x, moved.y - origin.y)
    }

    /// Clamp a paper-space selection rect to the floated viewport clip.
    /// Returns nil when the rect misses the viewport entirely.
    public func clampedPaperRectForFloating(minX: Double, minY: Double, maxX: Double, maxY: Double) -> (minX: Double, minY: Double, maxX: Double, maxY: Double)? {
        guard let ctx = editSpaceContext() else { return nil }
        let clampedMinX = max(min(minX, maxX), ctx.clipMinX)
        let clampedMaxX = min(max(minX, maxX), ctx.clipMaxX)
        let clampedMinY = max(min(minY, maxY), ctx.clipMinY)
        let clampedMaxY = min(max(minY, maxY), ctx.clipMaxY)
        guard clampedMaxX > clampedMinX, clampedMaxY > clampedMinY else { return nil }
        return (clampedMinX, clampedMinY, clampedMaxX, clampedMaxY)
    }

    /// Paper-rect corners mapped into a model-space quad (twist-safe).
    /// Feed directly to `CADLassoSelect` for floated window/crossing pick.
    public func modelQuadForPaperRect(minX: Double, minY: Double, maxX: Double, maxY: Double) -> [Vector3]? {
        guard let ctx = editSpaceContext() else { return nil }
        let corners = [
            Vector3(x: minX, y: minY, z: 0),
            Vector3(x: maxX, y: minY, z: 0),
            Vector3(x: maxX, y: maxY, z: 0),
            Vector3(x: minX, y: maxY, z: 0),
        ]
        return corners.map { ctx.paperToModel.transformPoint($0) }
    }

    /// Drop floated model handles that no longer exist (undo/redo/refresh).
    public func pruneFloatingSelection() {
        guard let modelDoc = modelDocumentForFloatingEdit() else {
            if !floatingSelection.isEmpty { floatingSelection.removeAll() }
            floatingHoverHandle = nil
            return
        }
        floatingSelection = floatingSelection.filter { modelDoc.entity(for: $0) != nil }
        if let hover = floatingHoverHandle, modelDoc.entity(for: hover) == nil {
            floatingHoverHandle = nil
        }
    }

    /// Clear all floated edit state (selection + hover). Called on every
    /// space transition so model handles never leak into paper operations.
    public func clearFloatingState() {
        if !floatingSelection.isEmpty { floatingSelection.removeAll() }
        floatingHoverHandle = nil
    }

    /// Undo the model document while floated, then reproject the sheet and
    /// prune stale floating handles. No-op when not floated.
    public func undoFloatingEdit() {
        guard let modelDoc = modelDocumentForFloatingEdit() else { return }
        modelDoc.undo()
        refreshActiveSheetProjections()
        pruneFloatingSelection()
    }

    /// Redo the model document while floated, then reproject and prune.
    public func redoFloatingEdit() {
        guard let modelDoc = modelDocumentForFloatingEdit() else { return }
        modelDoc.redo()
        refreshActiveSheetProjections()
        pruneFloatingSelection()
    }

    /// Viewport-definition signature for dirty tracking.
    private func viewportSignatureForSheet(_ sheetDoc: CADDocument) -> String {
        sheetViewports(for: sheetDoc)
            .map { "\($0.id):\($0.status):\($0.paperWidth):\($0.paperHeight):\($0.viewHeight):\($0.viewTargetX):\($0.viewTargetY):\($0.twistAngle)" }
            .sorted()
            .joined(separator: "|")
    }

    /// Reproject only when the model revision or viewport definitions moved
    /// since the last projection of this sheet. Records the new watermark.
    public func refreshActiveSheetProjectionsIfNeeded() {
        guard let tab = activeTab else { return }
        let activeView = tab.drawingViews[tab.activeViewIndex]
        guard activeView.kind == .sheet else { return }
        guard let modelView = tab.drawingViews.first(where: { $0.kind == .model }) else { return }
        let key = sheetKey(for: activeView.document)
        let modelRevision = modelView.document.editRevision
        let signature = viewportSignatureForSheet(activeView.document)
        if lastProjectedModelRevisionBySheet[key] == modelRevision
            && lastProjectedViewportSignatureBySheet[key] == signature {
            return
        }
        refreshActiveSheetProjections()
        lastProjectedModelRevisionBySheet[key] = modelRevision
        lastProjectedViewportSignatureBySheet[key] = signature
    }

    /// Record the current model revision as projected (called after edits
    /// that already refreshed). Keeps sibling-switch checks honest.
    public func markActiveSheetProjected() {
        guard let tab = activeTab else { return }
        let activeView = tab.drawingViews[tab.activeViewIndex]
        guard activeView.kind == .sheet else { return }
        guard let modelView = tab.drawingViews.first(where: { $0.kind == .model }) else { return }
        let key = sheetKey(for: activeView.document)
        lastProjectedModelRevisionBySheet[key] = modelView.document.editRevision
        lastProjectedViewportSignatureBySheet[key] = viewportSignatureForSheet(activeView.document)
    }

    /// Point pick while floated: paper point mapped into the model document
    /// and tested with a scale-corrected threshold. Returns nil outside the
    /// viewport clip. Projected copies are never consulted; the model
    /// document owns the result.
    public func floatingHitTest(paperX: Double, paperY: Double, paperThreshold: Double) -> UUID? {
        guard let ctx = editSpaceContext(),
              let modelDoc = modelDocumentForFloatingEdit() else { return nil }
        guard paperX >= ctx.clipMinX, paperX <= ctx.clipMaxX,
              paperY >= ctx.clipMinY, paperY <= ctx.clipMaxY else { return nil }
        guard let model = paperToModelPoint(paperX: paperX, paperY: paperY) else { return nil }
        let modelThreshold = paperThreshold / max(ctx.viewportScale, 1e-9)
        return CADHitTesting.hitTest(
            worldX: model.x, worldY: model.y,
            document: modelDoc,
            threshold: modelThreshold)
    }

    /// Window/crossing pick while floated. The paper rect is clamped to the
    /// viewport clip, mapped to a model-space quad (twist-safe), and tested
    /// with `CADLassoSelect` so twisted viewports select correctly.
    /// `isWindow` selects the AutoCAD drag-direction style.
    public func floatingBoxSelect(
        paperMinX: Double, paperMinY: Double,
        paperMaxX: Double, paperMaxY: Double,
        isWindow: Bool
    ) -> Set<UUID> {
        guard let ctx = editSpaceContext(),
              let modelDoc = modelDocumentForFloatingEdit() else { return [] }
        guard let clamped = clampedPaperRectForFloating(
            minX: paperMinX, minY: paperMinY, maxX: paperMaxX, maxY: paperMaxY),
              let quad = modelQuadForPaperRect(
                minX: clamped.minX, minY: clamped.minY,
                maxX: clamped.maxX, maxY: clamped.maxY) else { return [] }
        _ = ctx
        let style: CADSelectionManager.RectSelectStyle = isWindow ? .window : .crossing
        return CADLassoSelect.handlesInPolygon(
            worldPoints: quad, document: modelDoc, style: style)
    }

    /// Commit paper-space entities as model geometry through the floated
    /// viewport. Each entity keeps its local geometry; its transform is
    /// pre-multiplied by the inverse viewport projection. One undo step,
    /// then reproject + prune. Returns false when not floated.
    @discardableResult
    public func commitPaperEntitiesAsModel(_ entities: [CADEntity]) -> Bool {
        guard let ctx = editSpaceContext(),
              let modelDoc = modelDocumentForFloatingEdit(),
              !entities.isEmpty else { return false }
        let inverse = ctx.paperToModel
        var mapped: [CADEntity] = []
        mapped.reserveCapacity(entities.count)
        for entity in entities {
            mapped.append(CADEntity(
                layerID: entity.layerID,
                blockID: entity.blockID,
                localGeometry: entity.localGeometry,
                dimensionMetadata: entity.dimensionMetadata,
                leaderData: entity.leaderData,
                arrayData: entity.arrayData,
                transform: inverse.multiplying(by: entity.transform),
                xdata: entity.xdata,
                drawOrder: entity.drawOrder,
                localBoundingBox: entity.localBoundingBox,
                anchorPoints: entity.anchorPoints))
        }
        modelDoc.adoptLayers(from: activeTab?.drawingViews.first(
            where: { $0.kind == .sheet })?.document ?? modelDoc)
        let missingBlocks: [CADBlock]
        if let sheetDoc = activeTab?.drawingViews.first(
            where: { $0.kind == .sheet })?.document {
            missingBlocks = sheetDoc.allBlocks.filter { modelDoc.block(for: $0.handle) == nil }
        } else {
            missingBlocks = []
        }
        if !missingBlocks.isEmpty {
            modelDoc.importLayersBlocksEntities(layers: [], blocks: missingBlocks, entities: [])
        }
        modelDoc.addEntities(mapped)
        refreshActiveSheetProjections()
        markActiveSheetProjected()
        return true
    }

    /// Dimension target while floated: the model document plus a paper->model
    /// point mapper. In PSPACE/Model the mapper is identity and the doc is
    /// the active view's document. Lets every dimension command share one
    /// input-mapping pattern instead of duplicating viewport math.
    public func dimensionTarget(
        activeDoc: CADDocument
    ) -> (doc: CADDocument, map: (Vector3) -> Vector3, isFloating: Bool) {
        if isFloatingModelSpace,
           let modelDoc = modelDocumentForFloatingEdit(),
           let ctx = editSpaceContext() {
            let inverse = ctx.paperToModel
            return (modelDoc, { inverse.transformPoint($0) }, true)
        }
        return (activeDoc, { $0 }, false)
    }

    /// Finish a floated dimension commit: reproject sibling layouts.
    public func finishFloatingDimensionCommit(wasFloating: Bool) {
        guard wasFloating else { return }
        refreshActiveSheetProjections()
        markActiveSheetProjected()
    }

    /// Paper distance mapped into model space (divides out viewport scale;
    /// rotation preserves distance). Identity when not floated.
    public func mapPaperDistanceToModel(_ paperDist: Double) -> Double {
        guard let ctx = editSpaceContext() else { return paperDist }
        return paperDist / max(ctx.viewportScale, 1e-9)
    }

    /// Rewrite one viewport definition on the active sheet and re-project.
    /// One undo step. Returns false when no sheet is active or the id is unknown.
    @discardableResult
    public func updateActiveSheetViewport(
        id: Int,
        status: Int? = nil,
        scale: Double? = nil,
        viewTarget: (x: Double, y: Double)? = nil,
        twistDegrees: Double? = nil,
        locked: Bool? = nil,
        paperCenter: (x: Double, y: Double)? = nil,
        paperSize: (width: Double, height: Double)? = nil
    ) -> Bool {
        guard let tab = activeTab else { return false }
        let index = tab.activeViewIndex
        let view = tab.drawingViews[index]
        guard view.kind == .sheet else { return false }
        var viewports = sheetViewports(for: view.document)
        guard let slot = viewports.firstIndex(where: { $0.id == id }) else { return false }
        var edited = viewports[slot]
        if let status { edited = edited.withStatus(status) }
        if let scale { edited = edited.withScale(scale) }
        if let target = viewTarget { edited = edited.withViewTarget(x: target.x, y: target.y) }
        if let twist = twistDegrees { edited = edited.withTwistDegrees(twist) }
        if let locked { edited = edited.withLocked(locked) }
        if let center = paperCenter { edited = edited.withPaperCenter(x: center.x, y: center.y) }
        if let size = paperSize { edited = edited.withPaperSize(width: size.width, height: size.height) }
        viewports[slot] = edited
        view.document.pushUndo()
        view.document.storedViewportDefinitions = viewports
        refreshActiveSheetProjections()
        return true
    }

    /// Delete one floating viewport from the active sheet (one undo step).
    /// Its projections are removed and its layer overrides are dropped.
    @discardableResult
    public func deleteActiveSheetViewport(id: Int) -> Bool {
        guard let tab = activeTab else { return false }
        let index = tab.activeViewIndex
        let view = tab.drawingViews[index]
        guard view.kind == .sheet else { return false }
        var viewports = sheetViewports(for: view.document)
        guard let slot = viewports.firstIndex(where: { $0.id == id }) else { return false }
        let doomed = viewports.remove(at: slot)
        view.document.pushUndo()
        view.document.storedViewportDefinitions = viewports
        view.document.clearViewportOverrides(forViewport: doomed.stableID)
        if selectedViewportBySheet[sheetKey(for: view.document)] == id {
            selectedViewportBySheet[sheetKey(for: view.document)] =
                viewports.first(where: { $0.isUsable && !$0.isSystemViewport })?.id
        }
        refreshActiveSheetProjections()
        return true
    }

    /// Lock/unlock one floating viewport (one undo step).
    @discardableResult
    public func setViewportLocked(id: Int, locked: Bool) -> Bool {
        updateActiveSheetViewport(id: id, locked: locked)
    }

    /// Move the paper frame of one viewport to a new sheet center (one undo step).
    @discardableResult
    public func moveActiveSheetViewport(id: Int, toPaperCenter center: (x: Double, y: Double)) -> Bool {
        updateActiveSheetViewport(id: id, paperCenter: center)
    }

    /// Resize the paper frame of one viewport (one undo step).
    @discardableResult
    public func resizeActiveSheetViewport(id: Int, width: Double, height: Double) -> Bool {
        updateActiveSheetViewport(id: id, paperSize: (width: width, height: height))
    }

    /// The user-picked viewport id for the active sheet, if any.
    public func selectedViewportID() -> Int? {
        guard let tab = activeTab else { return nil }
        let view = tab.drawingViews[tab.activeViewIndex]
        guard view.kind == .sheet else { return nil }
        return selectedViewportBySheet[sheetKey(for: view.document)]
    }

    /// Create a rectangular floating viewport on the active sheet from two
    /// paper corners. Fits current model extents by default. Returns the
    /// new viewport id, or nil when no sheet is active or the rect is
    /// degenerate.
    /// Freeze (or thaw) a layer in one floating viewport of the active
    /// sheet (VPFREEZE). The layer is resolved case-insensitively in the
    /// sheet document; the delta is stored under the viewport's stable key
    /// so it survives refresh, save, and DXF round-trips. Projections are
    /// not rebuilt (geometry is cached; visibility resolves at render).
    /// Returns false when no sheet is active or id/layer is unknown.
    @discardableResult
    public func setViewportLayerFrozen(
        viewportID id: Int, layerNamed layerName: String, frozen: Bool
    ) -> Bool {
        guard let tab = activeTab else { return false }
        let view = tab.drawingViews[tab.activeViewIndex]
        guard view.kind == .sheet else { return false }
        guard let viewport = sheetViewports(for: view.document).first(where: { $0.id == id }) else {
            return false
        }
        guard let layer = view.document.findLayer(named: layerName) else { return false }
        view.document.setViewportLayerFrozen(
            viewportID: viewport.stableID, layer: layer.handle, frozen: frozen)
        return true
    }

    /// Create a rectangular floating viewport from two sheet corners.
    /// Corners are Zephyr world/display coordinates (Y-negated): the same
    /// frame mouse picks, `selectViewport(atPaperPoint:)`, and `MVIEW ?`
    /// report in. Storage converts to DXF-frame once (see
    /// `insertSheetViewport`); callers must not pre-negate.
    public func createSheetViewport(
        paperX1: Double, paperY1: Double, paperX2: Double, paperY2: Double
    ) -> Int? {
        guard let tab = activeTab else { return nil }
        let index = tab.activeViewIndex
        let view = tab.drawingViews[index]
        guard view.kind == .sheet else { return nil }
        let paperWidth = abs(paperX2 - paperX1)
        let paperHeight = abs(paperY2 - paperY1)
        guard paperWidth > 1e-9, paperHeight > 1e-9 else { return nil }
        guard let modelView = tab.drawingViews.first(where: { $0.kind == .model }) else { return nil }
        // Fit current model extents into the new frame.
        var modelBounds: BoundingBox3D? = nil
        for entity in modelView.document.entitiesView {
            guard !entity.isViewportProjected,
                  let box = entity.worldBoundingBox else { continue }
            modelBounds = modelBounds.map { $0.union(with: box) } ?? box
        }
        let modelCenterX: Double
        let modelCenterY: Double
        let viewHeight: Double
        if let bounds = modelBounds,
           bounds.max.x - bounds.min.x > 1e-9,
           bounds.max.y - bounds.min.y > 1e-9 {
            modelCenterX = bounds.center.x
            modelCenterY = bounds.center.y
            let modelW = bounds.max.x - bounds.min.x
            let modelH = bounds.max.y - bounds.min.y
            let fitScale = min(paperWidth / modelW, paperHeight / modelH) * 0.9
            viewHeight = paperHeight / max(fitScale, 1e-9)
        } else {
            modelCenterX = 0
            modelCenterY = 0
            viewHeight = paperHeight
        }
        // World-frame center in, DXF-frame storage out (negated once inside
        // insertSheetViewport, matching imported VIEWPORT entities).
        return insertSheetViewport(
            paperCenterXUp: (paperX1 + paperX2) / 2.0,
            paperCenterYUp: (paperY1 + paperY2) / 2.0,
            paperWidth: paperWidth, paperHeight: paperHeight,
            modelCenterX: modelCenterX, modelCenterY: modelCenterY,
            viewHeight: viewHeight)
    }

    /// Place a named model view on the active sheet at an exact scale
    /// (place-on-sheet viewport half; xref attach composes separately via
    /// `XrefManager.attach`). The paper frame sizes itself from the view
    /// bounds (`paper = model / scale`), centered on `paperCenter`, and
    /// the viewport shows exactly the named-view span, so the plotted
    /// scale is precisely 1:`scaleDenominator`. Returns the viewport id.
    public func placeNamedView(
        paperCenterXUp: Double, paperCenterYUp: Double,
        modelCenterX: Double, modelCenterY: Double,
        modelWidth: Double, modelHeight: Double,
        scaleDenominator: Double
    ) -> Int? {
        guard scaleDenominator > 1e-9,
              modelWidth > 1e-9, modelHeight > 1e-9 else { return nil }
        return insertSheetViewport(
            paperCenterXUp: paperCenterXUp, paperCenterYUp: paperCenterYUp,
            paperWidth: modelWidth / scaleDenominator,
            paperHeight: modelHeight / scaleDenominator,
            modelCenterX: modelCenterX, modelCenterY: modelCenterY,
            viewHeight: modelHeight)
    }

    /// One-shot place-on-sheet: attach the model file as an xref (reusing an
    /// existing definition of the same file), insert one instance at the model
    /// origin when none exists, and place the named-view span on the active
    /// sheet at an exact scale. The viewport shows the instance through the
    /// projection's xref-instance rule. Returns (blockHandle, viewportID).
    /// The active view must be a sheet; geometry is validated before attaching.
    @discardableResult
    public func placeSheetView(
        modelFileURL: URL,
        isOverlay: Bool = false,
        modelCenterX: Double, modelCenterY: Double,
        modelWidth: Double, modelHeight: Double,
        paperCenterXUp: Double, paperCenterYUp: Double,
        scaleDenominator: Double
    ) throws -> (blockHandle: UUID, viewportID: Int) {
        guard scaleDenominator > 1e-9,
              modelWidth > 1e-9, modelHeight > 1e-9 else {
            throw SheetViewPlaceError.invalidGeometry
        }
        guard let tab = activeTab else { throw SheetViewPlaceError.noActiveTab }
        guard let modelView = tab.drawingViews.first(where: { $0.kind == .model }) else {
            throw SheetViewPlaceError.noActiveTab
        }
        let modelDoc = modelView.document
        let documents = tab.drawingViews.map(\.document)
        let hostFolder = tab.fileURL?.deletingLastPathComponent().path
        let (block, unitScale, _) = try XrefManager.attach(
            store: tab.xrefStore, documents: documents,
            activeDocument: modelDoc, fileURL: modelFileURL,
            isOverlay: isOverlay, pathType: XrefSysvars.refPathType,
            hostFolder: hostFolder)
        let instances = XrefPalettePolicy.instanceCounts(documents: documents)[block.handle] ?? 0
        if instances == 0 {
            let layerID = modelDoc.activeLayerID
                ?? modelDoc.allLayers.first?.handle ?? UUID()
            modelDoc.addEntity(CADEntity(
                layerID: layerID, blockID: block.handle,
                transform: DrawingFileInsert.insertionTransform(
                    point: .zero, scaleX: unitScale, scaleY: unitScale, rotationDegrees: 0)))
        }
        guard let viewportID = placeNamedView(
            paperCenterXUp: paperCenterXUp, paperCenterYUp: paperCenterYUp,
            modelCenterX: modelCenterX, modelCenterY: modelCenterY,
            modelWidth: modelWidth, modelHeight: modelHeight,
            scaleDenominator: scaleDenominator) else {
            throw SheetViewPlaceError.invalidGeometry
        }
        return (block.handle, viewportID)
    }

    /// Place a callout/label block instance on the active sheet at a paper
    /// point (Y-up paper coordinates - the same frame PLACEVIEW and MVIEW
    /// SELECT speak). The block resolves case-insensitively in the sheet
    /// document with the INSERT *-prefix/internal filter; attributes come
    /// from `resolveAttributes` over the block's definitions and land
    /// ATTSYNC-clean (caller values preserved, missing tags defaulted).
    /// Returns the entity handle.
    @discardableResult
    public func placeSheetCallout(
        blockName: String,
        paperX: Double, paperY: Double,
        resolveAttributes: ([CADAttributeDefinition]) -> [String: CADAttributeValue] = { _ in [:] }
    ) throws -> UUID {
        guard let tab = activeTab else { throw SheetViewPlaceError.noActiveTab }
        let view = tab.drawingViews[tab.activeViewIndex]
        guard view.kind == .sheet else { throw SheetViewPlaceError.noActiveTab }
        let sheetDoc = view.document
        guard let block = sheetDoc.allBlocks.first(where: {
            $0.name.caseInsensitiveCompare(blockName) == .orderedSame
                && !$0.name.hasPrefix("*")
                && !$0.isInternalTableDisplayBlock
        }) else { throw SheetViewPlaceError.unknownBlock(blockName) }
        let layerID = sheetDoc.activeLayerID
            ?? sheetDoc.allLayers.first?.handle ?? UUID()
        var entity = CADEntity(
            layerID: layerID,
            blockID: block.handle,
            transform: DrawingFileInsert.insertionTransform(
                point: Vector3(x: paperX, y: paperY, z: 0),
                scaleX: 1, scaleY: 1, rotationDegrees: 0))
        entity.attributeValues = CADAttributeSync.apply(
            definitions: block.attributeDefinitions,
            to: resolveAttributes(block.attributeDefinitions))
        sheetDoc.addEntity(entity)
        return entity.handle
    }

    /// Errors for `placeSheetView` (attach errors pass through as-is).
    public enum SheetViewPlaceError: Error, CustomStringConvertible {
        case noActiveTab
        case invalidGeometry
        case unknownBlock(String)
        public var description: String {
            switch self {
            case .noActiveTab: return "Place on sheet needs an open drawing with a model and a sheet view."
            case .invalidGeometry: return "Place on sheet needs a positive scale and a non-empty view span."
            case .unknownBlock(let name): return "Block \"" + name + "\" is not defined in the active sheet."
            }
        }
    }

    /// Shared SheetViewport insertion tail (create + place paths).
    /// Inputs are world/display coordinates; storage keeps the DXF-frame
    /// (Y-up) value, exactly like imported VIEWPORT entities, so `paperRect`
    /// (world) and the DXF/EAB writers all agree.
    private func insertSheetViewport(
        paperCenterXUp: Double, paperCenterYUp: Double,
        paperWidth: Double, paperHeight: Double,
        modelCenterX: Double, modelCenterY: Double,
        viewHeight: Double
    ) -> Int? {
        guard let tab = activeTab else { return nil }
        let index = tab.activeViewIndex
        let view = tab.drawingViews[index]
        guard view.kind == .sheet else { return nil }
        guard paperWidth > 1e-9, paperHeight > 1e-9, viewHeight > 1e-9 else { return nil }
        guard let modelView = tab.drawingViews.first(where: { $0.kind == .model }) else { return nil }
        var viewports = sheetViewports(for: view.document)
        let nextID = max(1, viewports.map(\.id).max() ?? 1) + 1
        // Viewport frames live on a reserved non-plotting layer
        // (AutoCAD `Defpoints` convention) so the frame never prints.
        let frameLayerName = ensureViewportFrameLayer(in: view.document)
        let viewport = DXFImporter.SheetViewport(
            paperCenterX: paperCenterXUp, paperCenterY: -paperCenterYUp,
            paperWidth: paperWidth, paperHeight: paperHeight,
            status: nextID, id: nextID,
            viewCenterX: 0, viewCenterY: 0,
            viewTargetX: modelCenterX, viewTargetY: modelCenterY,
            viewHeight: viewHeight, twistAngle: 0,
            layerName: frameLayerName,
            stableID: ViewportIdentity.makeStableID())
        viewports.append(viewport)
        viewports.sort { $0.id < $1.id }
        view.document.pushUndo()
        view.document.storedViewportDefinitions = viewports
        selectedViewportBySheet[sheetKey(for: view.document)] = nextID
        let frozenHandles = modelView.document.allLayers
            .filter { $0.freezeInNewViewports }
            .map { $0.handle }
        if !frozenHandles.isEmpty {
            view.document.setViewportLayersFrozen(
                viewportID: viewport.stableID, layers: frozenHandles, frozen: true)
        }
        refreshActiveSheetProjections()
        return nextID
    }


    /// Return the viewport-frame layer name for a sheet, creating a
    /// non-plotting `Defpoints` layer when the sheet has none yet.
    /// The user's existing `Defpoints` layer name is reused verbatim.
    private func ensureViewportFrameLayer(in sheetDoc: CADDocument) -> String {
        if let existing = sheetDoc.findLayer(named: "Defpoints") { return existing.name }
        let layer = Layer(
            name: "Defpoints",
            isVisible: true,
            isPlottable: false)
        sheetDoc.addLayer(layer)
        return "Defpoints"
    }

    /// Effective viewport definitions for `refreshActiveSheetProjections`:
    /// stored overrides when present, else derived from projected xdata.
    private func effectiveProjectionCache(
        for sheetDoc: CADDocument
    ) -> DXFImporter.SheetProjectionCache {
        if !sheetDoc.storedViewportDefinitions.isEmpty {
            var cache = DXFImporter.SheetProjectionCache()
            cache.exactViewports = sheetDoc.storedViewportDefinitions
            return cache
        }
        return DXFImporter.sheetProjectionCache(from: Array(sheetDoc.entitiesView))
    }

    /// Move entities between spaces through a viewport transform (CHSPACE).
    /// Paper -> Model when a sheet view is active: every non-derived paper
    /// entity in `handles` is inverse-transformed into the tab's model
    /// document. Model -> Sheet when a model view is active: moves to the
    /// tab's first sheet through its first usable viewport. Missing
    /// layers/blocks are adopted by the destination. Returns moved count.
    @discardableResult
    public func chspace(handles: Set<UUID>) -> Int {
        guard let tab = activeTab else { return 0 }
        let view = tab.drawingViews[tab.activeViewIndex]
        if view.kind == .sheet {
            guard let modelView = tab.drawingViews.first(where: { $0.kind == .model }),
                  let viewport = activeViewport() ?? activeUsableViewports().first
            else { return 0 }
            let sheetDoc = view.document
            let modelDoc = modelView.document
            let inverse = viewport.modelToPaperTransform.inverse()
            let movers = handles.compactMap { sheetDoc.entity(for: $0) }
                .filter { !$0.isViewportProjected }
            guard !movers.isEmpty else { return 0 }
            var moved: [CADEntity] = []
            moved.reserveCapacity(movers.count)
            for entity in movers {
                moved.append(CADEntity(
                    layerID: entity.layerID,
                    blockID: entity.blockID,
                    localGeometry: entity.localGeometry,
                    dimensionMetadata: entity.dimensionMetadata,
                    leaderData: entity.leaderData,
                    arrayData: entity.arrayData,
                    transform: inverse.multiplying(by: entity.transform),
                    xdata: entity.xdata,
                    drawOrder: entity.drawOrder,
                    localBoundingBox: entity.localBoundingBox,
                    anchorPoints: entity.anchorPoints))
            }
            modelDoc.adoptLayers(from: sheetDoc)
            let missingBlocks = sheetDoc.allBlocks.filter { modelDoc.block(for: $0.handle) == nil }
            if !missingBlocks.isEmpty {
                modelDoc.importLayersBlocksEntities(
                    layers: [], blocks: missingBlocks, entities: [])
            }
            modelDoc.addEntities(moved)
            sheetDoc.removeEntities(handles: Set(movers.map(\.handle)))
            refreshActiveSheetProjections()
            return movers.count
        } else {
            guard let sheetIndex = tab.drawingViews.firstIndex(where: { $0.kind == .sheet })
            else { return 0 }
            let modelDoc = view.document
            let sheetDoc = tab.drawingViews[sheetIndex].document
            let viewports = sheetViewports(for: sheetDoc)
                .filter { $0.isUsable && !$0.isSystemViewport }
            guard let viewport = viewports.first else { return 0 }
            let movers = handles.compactMap { modelDoc.entity(for: $0) }
                .filter { !$0.isViewportProjected }
            guard !movers.isEmpty else { return 0 }
            let forward = viewport.modelToPaperTransform
            var moved: [CADEntity] = []
            moved.reserveCapacity(movers.count)
            for entity in movers {
                moved.append(CADEntity(
                    layerID: entity.layerID,
                    blockID: entity.blockID,
                    localGeometry: entity.localGeometry,
                    dimensionMetadata: entity.dimensionMetadata,
                    leaderData: entity.leaderData,
                    arrayData: entity.arrayData,
                    transform: forward.multiplying(by: entity.transform),
                    xdata: entity.xdata,
                    drawOrder: entity.drawOrder,
                    localBoundingBox: entity.localBoundingBox,
                    anchorPoints: entity.anchorPoints))
            }
            sheetDoc.adoptLayers(from: modelDoc)
            let missingBlocks = modelDoc.allBlocks.filter { sheetDoc.block(for: $0.handle) == nil }
            if !missingBlocks.isEmpty {
                sheetDoc.importLayersBlocksEntities(
                    layers: [], blocks: missingBlocks, entities: [])
            }
            sheetDoc.addEntities(moved)
            modelDoc.removeEntities(handles: Set(movers.map(\.handle)))
            return movers.count
        }
    }

    @discardableResult
    public func switchToView(named name: String) -> Bool {
        guard let tab = activeTab else { return false }
        let needle = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let oneBasedIndex = Int(needle),
           oneBasedIndex >= 1, oneBasedIndex <= tab.drawingViews.count {
            return switchToView(at: oneBasedIndex - 1)
        }
        guard let index = tab.drawingViews.firstIndex(where: {
            $0.name.caseInsensitiveCompare(needle) == .orderedSame
                || ($0.kind == .model
                    && ["MODEL", "2D", "2D VIEW"].contains(needle.uppercased()))
        }) else { return false }
        return switchToView(at: index)
    }

    @discardableResult
    public func cycleView(direction: Int = 1, sheetsOnly: Bool = false) -> Bool {
        guard let tab = activeTab, !tab.drawingViews.isEmpty else { return false }
        let candidates = tab.drawingViews.indices.filter {
            !sheetsOnly || tab.drawingViews[$0].kind == .sheet
        }
        guard !candidates.isEmpty else { return false }
        let currentPosition = candidates.firstIndex(of: tab.activeViewIndex)
        let nextPosition: Int
        if let currentPosition {
            nextPosition = (currentPosition + direction % candidates.count + candidates.count)
                % candidates.count
        } else {
            nextPosition = direction >= 0 ? 0 : candidates.count - 1
        }
        return switchToView(at: candidates[nextPosition])
    }

    /// Switch to the Model view (MODEL / MSPACE in Phase 1; true floating
    /// model space inside a sheet viewport lands in a later phase).
    /// Returns true when a model view is active afterwards (including when
    /// it already was); false only when the tab has no model view.
    @discardableResult
    public func switchToModelSpace() -> Bool {
        floatingViewportID = nil
        clearFloatingState()
        guard let tab = activeTab,
              let index = tab.drawingViews.firstIndex(where: { $0.kind == .model })
        else { return false }
        return switchToView(at: index)
    }

    /// Switch to paper space (PSPACE): stay put when a sheet is already
    /// active, otherwise activate the first sheet view. Returns false when
    /// the drawing has no sheet layouts (caller reports it honestly).
    @discardableResult
    public func switchToPaperSpace() -> Bool {
        // PSPACE from MSPACE tears down the floating edit session. Callers
        // that need command cancellation do it at the engine layer; the
        // model handles here must never survive the transition.
        floatingViewportID = nil
        clearFloatingState()
        guard let tab = activeTab else { return false }
        if tab.drawingViews[tab.activeViewIndex].kind == .sheet { return true }
        guard let index = tab.drawingViews.firstIndex(where: { $0.kind == .sheet })
        else { return false }
        return switchToView(at: index)
    }

    // MARK: - Tab Reordering

    /// Move the tab at `from` to position `to`.
    /// The destination is clamped into range; the same tab stays active
    /// (resolved by identity, since indices shift). Camera state is stored
    /// per tab, so no save/restore is needed.
    /// - Returns: False when `from` is out of range; true otherwise
    ///   (including a no-op move to the tab's own position).
    /// Bumped whenever tab order actually changes. ImGui's tab bar
    /// keeps its own visual order and only re-sorts it when a tab is
    /// added or its Reorderable flag toggles, so the UI layer watches
    /// this counter to force a re-sort after a model reorder.
    public private(set) var tabOrderGeneration: UInt64 = 0

    @discardableResult
    public func moveTab(from: Int, to: Int) -> Bool {
        guard from >= 0, from < tabs.count else { return false }
        let clampedTo = max(0, min(to, tabs.count - 1))
        guard clampedTo != from else { return true }
        let activeID = tabs[activeIndex].id
        let tab = tabs.remove(at: from)
        tabs.insert(tab, at: clampedTo)
        if let newActive = tabs.firstIndex(where: { $0.id == activeID }) {
            activeIndex = newActive
        }
        tabOrderGeneration &+= 1
        return true
    }

    /// Move the active tab one position left.
    /// - Returns: False when the active tab is already first.
    @discardableResult
    public func moveActiveTabLeft() -> Bool {
        guard activeIndex > 0 else { return false }
        return moveTab(from: activeIndex, to: activeIndex - 1)
    }

    /// Move the active tab one position right.
    /// - Returns: False when the active tab is already last.
    @discardableResult
    public func moveActiveTabRight() -> Bool {
        guard activeIndex < tabs.count - 1 else { return false }
        return moveTab(from: activeIndex, to: activeIndex + 1)
    }

    // MARK: - Tab Cycling

    /// Switch to the next (direction > 0) or previous tab, wrapping around.
    /// - Returns: False when there are no tabs.
    @discardableResult
    public func cycleTab(direction: Int = 1) -> Bool {
        guard !tabs.isEmpty else { return false }
        let count = tabs.count
        let next = (activeIndex + direction % count + count) % count
        switchToTab(at: next)
        return true
    }

    // MARK: - Block Editor Operations

    private enum BlockEditorMetadata {
        static let hadPrimitiveStyle = "zephyr.blockEditor.hadPrimitiveStyle"
        static let colorByBlock = "zephyr.blockEditor.colorByBlock"
        static let lineTypeByBlock = "zephyr.blockEditor.lineTypeByBlock"
        static let lineWeightByBlock = "zephyr.blockEditor.lineWeightByBlock"
    }

    private func blockEditorHex(_ color: ColorRGBA) -> String {
        String(format: "#%02X%02X%02X", color.r, color.g, color.b)
    }

    private func blockEditorFlag(_ xdata: [String: XDataValue], _ key: String) -> Bool {
        guard case .int(let value) = xdata[key] else { return false }
        return value != 0
    }

    private func makeBlockEditorEntity(
        primitive: CADPrimitive,
        primitiveStyle: CADPrimitiveStyle?,
        primitiveXData: [String: XDataValue],
        primitiveIndex: Int,
        layerIDsByName: [String: UUID],
        fallbackLayerID: UUID
    ) -> CADEntity {
        let styleLayerName = primitiveStyle?.layerName?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let layerID = styleLayerName.flatMap {
            layerIDsByName[$0.uppercased()]
        } ?? fallbackLayerID

        var xdata = primitiveXData
        xdata[BlockEditorMetadata.hadPrimitiveStyle] = .int(primitiveStyle == nil ? 0 : 1)

        if let style = primitiveStyle {
            xdata[BlockEditorMetadata.colorByBlock] = .int(style.isColorByBlock ? 1 : 0)
            xdata[BlockEditorMetadata.lineTypeByBlock] = .int(style.isLineTypeByBlock ? 1 : 0)
            xdata[BlockEditorMetadata.lineWeightByBlock] = .int(style.isLineWeightByBlock ? 1 : 0)

            if let color = style.color {
                xdata["dxf.color"] = .string(blockEditorHex(color))
            }
            if let opacity = style.opacity {
                xdata["dxf.opacity"] = .double(opacity)
            }
            if let lineType = style.lineType {
                let normalized = lineType.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                if !normalized.isEmpty && normalized != "BYLAYER" && normalized != "BYBLOCK" {
                    xdata["dxf.lineType"] = .string(lineType)
                }
            }
            if let lineWeight = style.lineWeight {
                xdata["dxf.lineWeight"] = .double(lineWeight)
            }
            if let lineTypeScale = style.lineTypeScale {
                xdata["dxf.lineTypeScale"] = .double(lineTypeScale)
            }
            if let geomWidth = style.geomWidth {
                xdata["dxf.polylineWidth"] = .double(geomWidth)
            }
            if let plotStyleHandle = style.plotStyleHandle {
                xdata["dxf.plotStyleHandle"] = .string(plotStyleHandle)
            }
            if let backgroundScale = style.textBackgroundScale {
                xdata["dxf.mtextBackgroundScale"] = .double(backgroundScale)
            }
            xdata["dxf.mtextBackgroundUsesViewportColor"] = .int(
                style.textBackgroundUsesViewportColor ? 1 : 0)
            if let backgroundColor = style.textBackgroundColor {
                xdata["dxf.mtextBackgroundColor"] = .string(blockEditorHex(backgroundColor))
                if backgroundColor.a < 255 {
                    xdata["dxf.mtextBackgroundOpacity"] = .double(
                        Double(backgroundColor.a) / 255.0)
                }
            }
        }

        var localGeometry = [primitive]
        var transform = Transform3D.identity

        if case .text(
            let position, let text, let height, let rotation, let textStyle,
            let alignH, let alignV, let mtextWidth, let color
        ) = primitive {
            localGeometry = [.text(
                position: .zero,
                text: text,
                height: height,
                rotation: 0,
                style: textStyle,
                alignH: alignH,
                alignV: alignV,
                mtextWidth: mtextWidth,
                color: color)]
            transform = .translated(by: position)
            if rotation != 0 {
                transform = transform.multiplying(by: .rotated(by: rotation))
            }

            if let color, xdata["dxf.color"] == nil {
                xdata["dxf.color"] = .string(blockEditorHex(color))
            }
            xdata["dxf.text"] = .string(text)
            xdata["dxf.textHeight"] = .double(height)
            if let textStyle {
                xdata["dxf.textStyle"] = .string(textStyle)
            }
            xdata["dxf.alignH"] = .int(alignH)
            xdata["dxf.alignV"] = .int(alignV)
            if let mtextWidth {
                xdata["dxf.mtextWidth"] = .double(mtextWidth)
            }
        }

        return CADEntity(
            handle: UUID(),
            layerID: layerID,
            blockID: nil,
            localGeometry: localGeometry,
            transform: transform,
            xdata: xdata,
            drawOrder: primitiveIndex)
    }

    private func blockPrimitiveStyle(
        from entity: CADEntity,
        in document: CADDocument
    ) -> CADPrimitiveStyle? {
        let hadPrimitiveStyle = blockEditorFlag(
            entity.xdata, BlockEditorMetadata.hadPrimitiveStyle)
        let layerName = document.layer(for: entity.layerID)?.name

        let color: ColorRGBA?
        if case .string(let hex) = entity.xdata["dxf.color"] {
            color = ColorRGBA(hex: hex)
        } else {
            color = nil
        }

        let lineType: String?
        if case .string(let value) = entity.xdata["dxf.lineType"] {
            lineType = value
        } else if blockEditorFlag(entity.xdata, BlockEditorMetadata.lineTypeByBlock) {
            lineType = "BYBLOCK"
        } else if hadPrimitiveStyle {
            lineType = "BYLAYER"
        } else {
            lineType = nil
        }

        let lineWeight: Double?
        if case .double(let value) = entity.xdata["dxf.lineWeight"] {
            lineWeight = value
        } else {
            lineWeight = nil
        }

        let lineTypeScale: Double?
        if case .double(let value) = entity.xdata["dxf.lineTypeScale"] {
            lineTypeScale = value
        } else {
            lineTypeScale = nil
        }

        let geomWidth: Double?
        if case .double(let value) = entity.xdata["dxf.polylineWidth"] {
            geomWidth = value
        } else {
            geomWidth = nil
        }

        let opacity: Double?
        if case .double(let value) = entity.xdata["dxf.opacity"] {
            opacity = value
        } else {
            opacity = nil
        }

        let plotStyleHandle: String?
        if case .string(let value) = entity.xdata["dxf.plotStyleHandle"] {
            plotStyleHandle = value
        } else {
            plotStyleHandle = nil
        }

        let textBackgroundScale: Double?
        if case .double(let value) = entity.xdata["dxf.mtextBackgroundScale"] {
            textBackgroundScale = value
        } else {
            textBackgroundScale = nil
        }

        var textBackgroundColor: ColorRGBA?
        if case .string(let hex) = entity.xdata["dxf.mtextBackgroundColor"],
           let parsed = ColorRGBA(hex: hex) {
            if case .double(let value) = entity.xdata["dxf.mtextBackgroundOpacity"] {
                textBackgroundColor = ColorRGBA(
                    r: parsed.r,
                    g: parsed.g,
                    b: parsed.b,
                    a: UInt8(min(255.0, max(0.0, value) * 255.0)))
            } else {
                textBackgroundColor = parsed
            }
        }

        let textBackgroundUsesViewportColor: Bool
        if case .int(let value) = entity.xdata["dxf.mtextBackgroundUsesViewportColor"] {
            textBackgroundUsesViewportColor = value != 0
        } else {
            textBackgroundUsesViewportColor = false
        }

        let hasNonZeroLayer = layerName.map {
            $0.caseInsensitiveCompare("0") != .orderedSame
        } ?? false
        let hasStyleData = hadPrimitiveStyle
            || hasNonZeroLayer
            || color != nil
            || blockEditorFlag(entity.xdata, BlockEditorMetadata.colorByBlock)
            || lineType != nil
            || lineWeight != nil
            || blockEditorFlag(entity.xdata, BlockEditorMetadata.lineWeightByBlock)
            || lineTypeScale != nil
            || geomWidth != nil
            || opacity != nil
            || plotStyleHandle != nil
            || textBackgroundScale != nil
            || textBackgroundColor != nil
            || textBackgroundUsesViewportColor

        guard hasStyleData else { return nil }

        return CADPrimitiveStyle(
            layerName: layerName,
            color: color,
            isColorByBlock: blockEditorFlag(
                entity.xdata, BlockEditorMetadata.colorByBlock),
            lineType: lineType,
            isLineTypeByBlock: blockEditorFlag(
                entity.xdata, BlockEditorMetadata.lineTypeByBlock),
            lineWeight: lineWeight,
            isLineWeightByBlock: blockEditorFlag(
                entity.xdata, BlockEditorMetadata.lineWeightByBlock),
            lineTypeScale: lineTypeScale,
            geomWidth: geomWidth,
            opacity: opacity,
            plotStyleHandle: plotStyleHandle,
            textBackgroundScale: textBackgroundScale,
            textBackgroundColor: textBackgroundColor,
            textBackgroundUsesViewportColor: textBackgroundUsesViewportColor)
    }

    private func blockPrimitiveXData(
        from entity: CADEntity,
        primitive: CADPrimitive
    ) -> [String: XDataValue] {
        var xdata = entity.xdata
        xdata.removeValue(forKey: BlockEditorMetadata.hadPrimitiveStyle)
        xdata.removeValue(forKey: BlockEditorMetadata.colorByBlock)
        xdata.removeValue(forKey: BlockEditorMetadata.lineTypeByBlock)
        xdata.removeValue(forKey: BlockEditorMetadata.lineWeightByBlock)

        // The caller bakes entity.transform into the primitive (height
        // included); the fit span must scale with it.
        if case .double(let fitWidth)? = xdata["dxf.textFitWidth"], fitWidth > 0 {
            let s = entity.transform.scale
            let mag = (abs(s.x) + abs(s.y)) * 0.5
            if mag > 1e-12, abs(mag - 1) > 1e-12 {
                xdata["dxf.textFitWidth"] = .double(fitWidth * mag)
            }
        }

        if entity.transform != .identity {
            xdata.removeValue(forKey: "dxf.hatchScale")
            xdata.removeValue(forKey: "dxf.hatchAngle")
            xdata.removeValue(forKey: "dxf.hatchPatternLines")
        }

        if case .text(
            _, let text, let height, _, let style,
            let alignH, let alignV, let mtextWidth, _
        ) = primitive {
            if case .string(let raw) = xdata["dxf.mtextRaw"],
               DXFEntityConverter.cleanMTextFormatting(raw) != text {
                xdata.removeValue(forKey: "dxf.mtextRaw")
            }
            xdata["dxf.text"] = .string(text)
            xdata["dxf.textHeight"] = .double(height)
            if let style {
                xdata["dxf.textStyle"] = .string(style)
            } else {
                xdata.removeValue(forKey: "dxf.textStyle")
            }
            xdata["dxf.alignH"] = .int(alignH)
            xdata["dxf.alignV"] = .int(alignV)
            if let mtextWidth {
                xdata["dxf.mtextWidth"] = .double(mtextWidth)
            } else {
                xdata.removeValue(forKey: "dxf.mtextWidth")
            }
        }

        return xdata
    }

    public var editingArrayHandle: UUID? {
        guard let tab = activeTab,
              let blockID = tab.editingBlockID,
              let parentDocument = tab.parentDocument else { return nil }
        return parentDocument.entitiesView.first {
            $0.blockID == blockID && $0.arrayData != nil
        }?.handle
    }

    /// Enters block editor mode for the given block ID.
    /// Pass `shadow` to edit an xref in place (REFEDIT): the session
    /// materializes the loaded shadow geometry instead of the (empty)
    /// host definition, and REFCLOSE saves back to the xref file.
    public func enterBlockEditor(blockID: UUID, shadow: CADBlock? = nil) {
        guard var tab = activeTab else { return }
        guard tab.editingBlockID == nil else { return }
        guard let block = tab.document.block(for: blockID) else { return }
        guard !block.isXref || shadow != nil else {
            print("[Xref] '\(block.name)' is an external reference — open the source file to edit it, or Bind it first.")
            return
        }
        let source = shadow ?? block

        let tempDoc = CADDocument()
        let layers = tab.document.allLayers
        let layerIDsByName = Dictionary(
            layers.map { ($0.name.uppercased(), $0.handle) },
            uniquingKeysWith: { first, _ in first })
        let fallbackLayerID = layerIDsByName["0"]
            ?? tab.document.activeLayerID
            ?? layers.first?.handle
            ?? UUID()

        tempDoc.activeLayerID = tab.document.activeLayerID ?? fallbackLayerID
        tempDoc.unit = tab.document.unit
        tempDoc.textStyles = tab.document.textStyles
        tempDoc.dimensionStyles = tab.document.dimensionStyles
        tempDoc.leaderStyles = tab.document.leaderStyles
        tempDoc.currentLeaderStyleName = tab.document.currentLeaderStyleName
        tempDoc.linetypePatterns = tab.document.linetypePatterns
        tempDoc.imageStore = tab.document.imageStore

        let tempEntities = source.geometry.enumerated().map { index, primitive in
            makeBlockEditorEntity(
                primitive: primitive,
                primitiveStyle: source.primitiveStyles[index],
                primitiveXData: source.primitiveXData[index] ?? [:],
                primitiveIndex: index,
                layerIDsByName: layerIDsByName,
                fallbackLayerID: fallbackLayerID)
        }

        tempDoc.importLayersBlocksEntities(
            layers: layers,
            blocks: tab.document.allBlocks,
            entities: tempEntities)
        tempDoc.savedRevision = tempDoc.editRevision

        tab.parentDocument = tab.document
        tab.document = tempDoc
        tab.editingBlockID = blockID
        tabs[activeIndex] = tab

        onActiveTabChanged?()
        // Auto-frame the block geometry like AutoCAD BEDIT (zoom extents).
        // The engine wires this to zoomExtents(); deferred so the swapped
        // temp document is the bounds source.
        onBlockEditorEntered?()
    }

    /// Exits block editor mode.
    public func exitBlockEditor(saveChanges: Bool) {
        guard var tab = activeTab else { return }
        guard let blockID = tab.editingBlockID, let parentDoc = tab.parentDocument else { return }

        // Xref sessions never write back through the block table:
        // shadow geometry reaches the file only via REFCLOSE save-back.
        let isXrefSession = parentDoc.block(for: blockID)?.isXref == true
        if saveChanges, !isXrefSession {
            var newPrimitives: [CADPrimitive] = []
            var newPrimitiveStyles: [Int: CADPrimitiveStyle] = [:]
            var newPrimitiveXData: [Int: [String: XDataValue]] = [:]
            let orderedEntities = tab.document.entitiesView.sorted { lhs, rhs in
                if lhs.drawOrder != rhs.drawOrder {
                    return lhs.drawOrder < rhs.drawOrder
                }
                return lhs.handle.uuidString < rhs.handle.uuidString
            }

            for entity in orderedEntities {
                guard let geometry = entity.resolvedGeometry(in: tab.document) else { continue }
                let transformedGeometry = entity.transform == .identity
                    ? geometry
                    : CADGeometryMath.transformPrimitives(geometry, by: entity.transform)
                let primitiveStyle = blockPrimitiveStyle(from: entity, in: tab.document)

                for primitive in transformedGeometry {
                    let index = newPrimitives.count
                    newPrimitives.append(primitive)
                    if let primitiveStyle {
                        newPrimitiveStyles[index] = primitiveStyle
                    }
                    let primitiveXData = blockPrimitiveXData(
                        from: entity,
                        primitive: primitive)
                    if !primitiveXData.isEmpty {
                        newPrimitiveXData[index] = primitiveXData
                    }
                }
            }

            parentDoc.pushUndo()
            parentDoc.updateBlockGeometryLive(
                handle: blockID,
                geometry: newPrimitives,
                primitiveStyles: newPrimitiveStyles,
                primitiveXData: newPrimitiveXData)
            parentDoc.markEdited(regenerate: true)
            parentDoc.invalidateEntityGrid()
        }

        // The visible document object changes on both Save and Discard.
        // Discard does not edit the parent, but render contexts are still
        // holding the temporary block-editor document and must rebuild.
        parentDoc.markNeedsRegeneration()
        tab.document = parentDoc
        tab.parentDocument = nil
        tab.editingBlockID = nil
        tabs[activeIndex] = tab

        onActiveTabChanged?()
    }


    // MARK: - Save Operations

    /// Save the active tab to its associated file. If the tab has no file URL,
    /// this is a no-op — the caller should use `startSaveActiveTabAs(url:)` instead.
    /// - Throws: `TabError` if no file URL or block editor is active.
    public func saveActiveTab() throws {
        guard let tab = activeTab else { throw TabError.noActiveTab }
        if tab.editingBlockID != nil {
            throw TabError.cannotSaveWhileInBlockEditor
        }
        guard let fileURL = tab.fileURL else {
            throw TabError.noFileURL
        }
        try saveActiveTabAs(url: fileURL, dxfVersion: tab.dxfVersion)
    }

    /// Save the active tab to a new file URL (sync, legacy — blocks UI).
    /// Auto-detects format from file extension (.eab → binary, .dwg → DWG, .dxf → DXF).
    /// - Throws: `DXFExportError`, `DWGExportError` or `EABError` if writing fails.
    public func saveActiveTabAs(url: URL, dxfVersion: DXFVersion = .defaultExport) throws {
        guard var tab = activeTab else { throw TabError.noActiveTab }
        // Layer edits made in the active view must reach sibling views before
        // the multi-view writers (EAB/DXF/DWG) snapshot every document.
        tab.reconcileLayersFromActiveView()
        if tab.editingBlockID != nil {
            throw TabError.cannotSaveWhileInBlockEditor
        }
        let ext = url.pathExtension.lowercased()
        // Sheet-set association for DXF/DWG saves (stamped as `AcSheetSetData`).
        let activeLayoutName: String? = tab.drawingViews.indices.contains(tab.activeViewIndex)
            ? tab.drawingViews[tab.activeViewIndex].name : nil
        let saveHint = (ext == "dxf" || ext == "dwg")
            ? sheetSetHintProvider?(url.path, activeLayoutName) : nil
        if ext == "eab" {
            try EABWriter.write(views: tab.drawingViews, to: url,
                                namedSetups: tab.namedPageSetups,
                                scaleList: tab.customScaleFactors)
        } else if ext == "pdf" {
            let activeView = tab.drawingViews[tab.activeViewIndex]
            let bg = activeView.backgroundColor ?? getBackgroundColor?()
            try PDFExporter.export(document: tab.document, to: url, backgroundColor: bg)
        } else if ext == "dwg" {
            warnAboutDXFXrefTargets(tab: tab, url: url)
            try DWGFileIO.syncWriteDWGViews(
                views: tab.drawingViews, to: url, dxfVersion: dxfVersion, sheetSetHint: saveHint,
                tileMode: tab.drawingViews[tab.activeViewIndex].kind == .sheet ? 0 : 1,
                psltscale: tab.drawingViews[tab.activeViewIndex].document.paperSpaceLinetypeScale,
                namedSetups: tab.namedPageSetups)
        } else {
            try DXFExporter.export(
                views: tab.drawingViews, to: url, dxfVersion: dxfVersion, sheetSetHint: saveHint,
                tileMode: tab.drawingViews[tab.activeViewIndex].kind == .sheet ? 0 : 1,
                psltscale: tab.drawingViews[tab.activeViewIndex].document.paperSpaceLinetypeScale,
                namedSetups: tab.namedPageSetups)
        }
        tab.fileURL = url
        tab.displayName = url.lastPathComponent
        if ext == "dxf" { tab.dxfVersion = dxfVersion }
        tab.document.savedRevision = tab.document.editRevision  // sync save — no race
        tabs[activeIndex] = tab
    }

    // MARK: - Async Save Operations

    /// Manual save (Ctrl+S). Cancels any in-flight save for this tab and starts a new one.
    public func startSaveActiveTab() {
        guard let tab = activeTab, tab.editingBlockID == nil else { return }
        if let fileURL = tab.fileURL {
            startSave(tab: tab, to: fileURL, isAutosave: false, dxfVersion: tab.dxfVersion)
        } else {
            // No file URL — caller should open the Save As browser
        }
    }

    /// Manual save-as (Ctrl+Shift+S, file browser). Cancel-and-restart if already saving.
    public func startSaveActiveTabAs(url: URL, dxfVersion: DXFVersion = .defaultExport) {
        guard let tab = activeTab, tab.editingBlockID == nil else { return }
        startSave(tab: tab, to: url, isAutosave: false, dxfVersion: dxfVersion)
    }

    /// Export the active tab's active view to PDF without touching the
    /// tab's file association: fileURL, display name, and saved revision
    /// are left alone. Status and error reporting reuse the save slot.
    public func startExportPDFActiveTab(
        url: URL,
        options: PDFExporter.PDFExportOptions = .default
    ) {
        guard let tab = activeTab, tab.editingBlockID == nil else { return }
        startSave(tab: tab, to: url, isAutosave: false, dxfVersion: tab.dxfVersion,
                  isExport: true, exportOptions: options)
    }

    /// Autosave triggered by the timer. Does NOT update fileURL, displayName, or savedRevision.
    public func startAutosave(tabID: UUID) {
        guard let idx = tabs.firstIndex(where: { $0.id == tabID }),
              tabs[idx].editingBlockID == nil else { return }
        let tab = tabs[idx]
        guard let url = autosaveURL(for: tabID) else { return }
        startSave(tab: tab, to: url, isAutosave: true, dxfVersion: tab.dxfVersion)
    }

    /// Cancel an in-flight save for a tab.
    /// - Parameters:
    ///   - tabID: The tab whose save should be cancelled.
    ///   - reason: `.restart` replaces state immediately (no flicker); `.close` removes state entirely.
    public func cancelSave(for tabID: UUID, reason: SaveCancelReason) {
        saveTasksByTabID[tabID]?.task.cancel()
        if case .close = reason {
            saveStateByTabID.removeValue(forKey: tabID)
        }
        saveTasksByTabID.removeValue(forKey: tabID)
    }

    /// Validate saveID and mark the state as `.committing`. Returns false if saveID doesn't match.
    public func beginCommit(tabID: UUID, saveID: UUID) -> Bool {
        guard let state = saveStateByTabID[tabID], state.saveID == saveID else { return false }
        saveStateByTabID[tabID]?.status = .committing
        saveStateByTabID[tabID]?.statusText = "Finishing..."
        return true
    }

    /// Clear the save error state for the active tab (called by StatusBarUI after fade-out).
    public func clearSaveError() {
        guard let id = activeTab?.id, let state = saveStateByTabID[id],
              case .failed = state.status else { return }
        saveStateByTabID.removeValue(forKey: id)
    }

    /// Compute the autosave URL for a tab.
    public func autosaveURL(for tabID: UUID) -> URL? {
        guard let idx = tabs.firstIndex(where: { $0.id == tabID }) else { return nil }
        let tab = tabs[idx]
        if let fileURL = tab.fileURL {
            return fileURL
                .deletingLastPathComponent()
                .appendingPathComponent(fileURL.deletingPathExtension().lastPathComponent + ".autosave.eab")
        }
        // Untitled docs: save to Application Support
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let autosaveDir = appSupport.appendingPathComponent("Zephyr/Autosave")
        try? FileManager.default.createDirectory(at: autosaveDir, withIntermediateDirectories: true)
        return autosaveDir.appendingPathComponent("Untitled-\(tabID.uuidString).autosave.eab")
    }

    // MARK: - Save Implementation

    /// AutoCAD only displays DWG external references. When saving a
    /// host as DWG whose xrefs point at DXF files, warn — the
    /// references stay intact for Zephyr but will not resolve in
    /// AutoCAD until the targets are converted to DWG.
    private func warnAboutDXFXrefTargets(tab: DocumentTab, url: URL) {
        guard url.pathExtension.lowercased() == "dwg" else { return }
        var seen = Set<String>()
        var names: [String] = []
        for view in tab.drawingViews {
            for block in view.document.allBlocks {
                guard let descriptor = block.xrefDescriptor,
                      descriptor.savedPath.lowercased().hasSuffix(".dxf"),
                      seen.insert(block.name.uppercased()).inserted else { continue }
                names.append(block.name)
            }
        }
        guard !names.isEmpty else { return }
        print("[Xref] Saving as DWG: xref(s) \(names.joined(separator: ", ")) reference DXF files. AutoCAD only resolves DWG xrefs — convert the target files to DWG for AutoCAD compatibility.")
    }

    private func startSave(
        tab: DocumentTab,
        to url: URL,
        isAutosave: Bool,
        dxfVersion: DXFVersion,
        isExport: Bool = false,
        exportOptions: PDFExporter.PDFExportOptions = .default
    ) {
        // A loading placeholder owns no real content: saving it would persist
        // (or autosave-recover) an empty document over the source file.
        guard loadStateByTabID[tab.id] == nil else { return }
        // See saveActiveTabAs: reconcile before the background snapshot.
        tab.reconcileLayersFromActiveView()
        if !isAutosave, !isExport { warnAboutDXFXrefTargets(tab: tab, url: url) }
        let saveID = UUID()
        cancelSave(for: tab.id, reason: .restart)
        let snapshot = tab.buildSaveSnapshot()
        let activeView = tab.drawingViews[tab.activeViewIndex]
        let backgroundColor = activeView.backgroundColor ?? getBackgroundColor?()
        let status: SaveStatus = isAutosave ? .autosaving : .saving
        let statusText: String
        if isAutosave {
            statusText = "Autosaving..."
        } else if isExport {
            statusText = "Exporting..."
        } else {
            statusText = "Saving..."
        }
        saveStateByTabID[tab.id] = SaveProgressState(
            progress: 0, statusText: statusText,
            status: status, saveID: saveID,
            isAutosave: isAutosave
        )

        let task = Task.detached { [weak self] in
            guard let self else { return }
            await self.performBackgroundSave(
                snapshot: snapshot, saveID: saveID,
                targetURL: url, isAutosave: isAutosave,
                dxfVersion: dxfVersion,
                backgroundColor: backgroundColor,
                isExport: isExport,
                exportOptions: exportOptions
            )
        }
        saveTasksByTabID[tab.id] = (task, saveID)
    }

    nonisolated private func publishSaveProgress(
        tabID: UUID,
        saveID: UUID,
        progress: Float
    ) {
        let key = PendingSaveKey(tabID: tabID, saveID: saveID)
        pendingSaveLock.withLock {
            pendingSaveProgress[key] = progress
        }
    }

    nonisolated private func publishSaveCompletion(_ completion: PendingSaveCompletion) {
        pendingSaveLock.withLock {
            pendingSaveProgress.removeValue(
                forKey: PendingSaveKey(tabID: completion.tabID, saveID: completion.saveID)
            )
            pendingSaveCompletions.append(completion)
        }
    }

    @discardableResult
    public func applyPendingSaveUpdates() -> Bool {
        let pending = pendingSaveLock.withLock { () -> (
            progress: [PendingSaveKey: Float],
            completions: [PendingSaveCompletion]
        ) in
            let result = (pendingSaveProgress, pendingSaveCompletions)
            pendingSaveProgress.removeAll(keepingCapacity: true)
            pendingSaveCompletions.removeAll(keepingCapacity: true)
            return result
        }

        var changed = false

        for (key, progress) in pending.progress {
            guard saveStateByTabID[key.tabID]?.saveID == key.saveID else { continue }
            saveStateByTabID[key.tabID]?.progress = progress
            changed = true
        }

        for completion in pending.completions {
            guard saveStateByTabID[completion.tabID]?.saveID == completion.saveID else { continue }
            if completion.success {
                _ = beginCommit(tabID: completion.tabID, saveID: completion.saveID)
            }
            finishSave(
                tabID: completion.tabID,
                saveID: completion.saveID,
                snapshot: completion.snapshot,
                targetURL: completion.targetURL,
                isAutosave: completion.isAutosave,
                isExport: completion.isExport,
                dxfVersion: completion.dxfVersion,
                success: completion.success,
                errorMessage: completion.errorMessage
            )
            changed = true
        }

        return changed
    }

    nonisolated private func performBackgroundSave(
        snapshot: SaveTabSnapshot, saveID: UUID,
        targetURL: URL, isAutosave: Bool,
        dxfVersion: DXFVersion,
        backgroundColor: ColorRGBA?,
        isExport: Bool = false,
        exportOptions: PDFExporter.PDFExportOptions = .default
    ) async {
        let ext = targetURL.pathExtension.lowercased()
        do {
            try Task.checkCancellation()

            let progressHandler: ((Float) -> Void)? = { [weak self] progress in
                self?.publishSaveProgress(
                    tabID: snapshot.tabID,
                    saveID: saveID,
                    progress: progress
                )
            }

            let snapshotTileMode: Int = {
                let i = (snapshot.activeViewIndex >= 0
                    && snapshot.activeViewIndex < snapshot.drawingViews.count)
                    ? snapshot.activeViewIndex : 0
                return snapshot.drawingViews[i].viewKind == .sheet ? 0 : 1
            }()
            let snapshotPsltscale: Int = {
                let i = (snapshot.activeViewIndex >= 0
                    && snapshot.activeViewIndex < snapshot.drawingViews.count)
                    ? snapshot.activeViewIndex : 0
                return snapshot.drawingViews[i].docSnapshot.paperSpaceLinetypeScale
            }()

            // Sheet-set association for DXF/DWG saves (see saveActiveTabAs).
            // The detached save task is non-isolated, so the MainActor
            // provider hop is explicit here.
            let snapshotLayoutIndex = (snapshot.activeViewIndex >= 0
                && snapshot.activeViewIndex < snapshot.drawingViews.count)
                ? snapshot.activeViewIndex : 0
            let snapshotLayoutName: String? = snapshot.drawingViews.indices.contains(snapshotLayoutIndex)
                ? snapshot.drawingViews[snapshotLayoutIndex].viewName : nil
            let snapshotHint: DXFSheetSetHint? = (ext == "dxf" || ext == "dwg")
                ? await MainActor.run { sheetSetHintProvider?(targetURL.path, snapshotLayoutName) } : nil
            if ext == "eab" {
                try EABWriter.write(
                    snapshots: snapshot.drawingViews,
                    to: targetURL,
                    progress: progressHandler,
                    namedSetups: snapshot.namedPageSetups,
                    scaleList: snapshot.customScaleFactors
                )
            } else if ext == "pdf" {
                let viewIndex = (snapshot.activeViewIndex >= 0 && snapshot.activeViewIndex < snapshot.drawingViews.count)
                    ? snapshot.activeViewIndex
                    : 0
                let viewSnap = snapshot.drawingViews[viewIndex]
                try PDFExporter.export(
                    snapshot: viewSnap.docSnapshot,
                    to: targetURL,
                    backgroundColor: backgroundColor,
                    progress: progressHandler,
                    options: exportOptions
                )
            } else if ext == "dwg" {
                try await DWGFileIO.asyncWriteDWGSnapshots(
                    snapshots: snapshot.drawingViews,
                    to: targetURL,
                    dxfVersion: dxfVersion, sheetSetHint: snapshotHint,
                    tileMode: snapshotTileMode,
                    psltscale: snapshotPsltscale,
                    progress: progressHandler,
                    namedSetups: snapshot.namedPageSetups,
                )
            } else {
                try DXFExporter.export(
                    snapshots: snapshot.drawingViews,
                    to: targetURL,
                    dxfVersion: dxfVersion, sheetSetHint: snapshotHint,
                    tileMode: snapshotTileMode,
                    psltscale: snapshotPsltscale,
                    progress: progressHandler,
                    namedSetups: snapshot.namedPageSetups,
                )
            }

            try Task.checkCancellation()
            publishSaveCompletion(PendingSaveCompletion(
                tabID: snapshot.tabID,
                saveID: saveID,
                snapshot: snapshot,
                targetURL: targetURL,
                isAutosave: isAutosave,
                isExport: isExport,
                dxfVersion: dxfVersion,
                success: true,
                errorMessage: nil
            ))
        } catch is CancellationError {
            publishSaveCompletion(PendingSaveCompletion(
                tabID: snapshot.tabID,
                saveID: saveID,
                snapshot: snapshot,
                targetURL: targetURL,
                isAutosave: isAutosave,
                isExport: isExport,
                dxfVersion: dxfVersion,
                success: false,
                errorMessage: nil
            ))
        } catch {
            publishSaveCompletion(PendingSaveCompletion(
                tabID: snapshot.tabID,
                saveID: saveID,
                snapshot: snapshot,
                targetURL: targetURL,
                isAutosave: isAutosave,
                isExport: isExport,
                dxfVersion: dxfVersion,
                success: false,
                errorMessage: error.localizedDescription
            ))
        }
    }

    @MainActor
    private func finishSave(tabID: UUID, saveID: UUID, snapshot: SaveTabSnapshot,
                             targetURL: URL, isAutosave: Bool,
                             isExport: Bool = false,
                             dxfVersion: DXFVersion, success: Bool,
                             errorMessage: String? = nil) {
        guard saveStateByTabID[tabID]?.saveID == saveID else { return }
        saveTasksByTabID.removeValue(forKey: tabID)

        if success {
            if !isAutosave, !isExport {
                // Manual save: update file metadata and mark saved
                if let idx = tabs.firstIndex(where: { $0.id == tabID }) {
                    tabs[idx].fileURL = targetURL
                    tabs[idx].displayName = targetURL.lastPathComponent
                    if targetURL.pathExtension.lowercased() == "dxf" {
                        tabs[idx].dxfVersion = dxfVersion
                    }
                    for viewIndex in tabs[idx].drawingViews.indices {
                        let revision = snapshot.viewEditRevisions.indices.contains(viewIndex)
                            ? snapshot.viewEditRevisions[viewIndex]
                            : snapshot.editRevision
                        tabs[idx].drawingViews[viewIndex].document.markSaved(upTo: revision)
                        tabs[idx].drawingViews[viewIndex].document.markNeedsRegeneration()
                    }
                    // The host may have moved (SaveAs): unresolved
                    // relative xref paths get another chance.
                    XrefLoader.retryUnresolved(
                        store: tabs[idx].xrefStore,
                        documents: tabs[idx].drawingViews.map(\.document),
                        hostFolder: targetURL.deletingLastPathComponent().path)
                }
            }
            saveStateByTabID.removeValue(forKey: tabID)
        } else {
            if isAutosave {
                // Autosave failure: silent, clear state
                saveStateByTabID.removeValue(forKey: tabID)
                print("[Autosave] failed for tab \(tabID): \(errorMessage ?? "unknown")")
            } else {
                // Manual save failure: show error in status bar for ~3 seconds
                saveStateByTabID[tabID] = SaveProgressState(
                    progress: 0,
                    statusText: "Save failed: \(errorMessage ?? "unknown")",
                    status: .failed(errorMessage ?? "unknown"),
                    saveID: saveID,
                    isAutosave: false,
                    failedAt: Date()
                )
            }
        }
    }

    public enum SaveCancelReason { case restart, close }

    /// Open an EAB (Zephyr Binary) file in a new tab and switch to it.
    /// - Parameter url: The .eab file URL.
    /// - Throws: `EABError` if parsing fails.
    @discardableResult
    public func openEAB(url: URL) throws -> Int {
        let views = try EABReader.readViews(from: url)
        let data = (try? Data(contentsOf: url)) ?? Data()
        let namedSetups = (try? EABReader.readNamedPageSetups(from: data)) ?? []
        let scaleList = (try? EABReader.readScaleList(from: data)) ?? []
        let displayName = url.lastPathComponent
        // Mark documents as clean (just loaded) and needing regeneration
        for view in views {
            view.document.savedRevision = view.document.editRevision
            view.document.needsRegeneration = true
        }
        // DocumentTab will use the first view as active, but holds all views.
        let tab = DocumentTab(
            document: views.first?.document ?? CADDocument(),
            fileURL: url,
            displayName: displayName,
            drawingViews: views,
            namedPageSetups: namedSetups,
            customScaleFactors: scaleList
        )
        tabs.append(tab)
        kickXrefLoads(for: tab)
        let newIndex = tabs.count - 1
        switchToTab(at: newIndex)
        notifyDrawingOpened(path: url.path)
        return newIndex
    }

    /// Mark the active tab as dirty.
    public func markActiveDirty() {
        guard let tab = activeTab else { return }
        // A loading placeholder owns no real content yet; marking it edited
        // would both dirty an empty document and arm a close confirmation for
        // a tab whose commit is about to replace it.
        guard !isLoadingTab(id: tab.id) else { return }
        tab.document.markEdited(regenerate: true)
    }

    // MARK: - Background document load

    /// Open a DXF, DWG or EAB file in a new tab without blocking the UI.
    /// A placeholder tab appears (and becomes active) immediately; the ODA
    /// conversion, parse, and view assembly run off the main thread,
    /// serialized to concurrency 1. On completion the real drawing views are
    /// installed and the tab auto-switches back when the UI is idle.
    /// - Returns: The new tab's ID for progress tracking.
    @discardableResult
    public func startLoad(url: URL) -> UUID {
        let ext = url.pathExtension.lowercased()
        let kind = ext == "dwg" ? "DWG" : (ext == "eab" ? "EAB" : "DXF")
        let doc = CADDocument()
        doc.importLayersBlocksEntities(
            layers: [Layer(name: "0", color: .white)],
            blocks: [],
            entities: []
        )
        doc.savedRevision = doc.editRevision  // placeholder is never dirty
        var tab = DocumentTab(document: doc, fileURL: url, displayName: url.lastPathComponent)
        tab.isDocumentLoading = true
        let tabID = tab.id
        let loadID = UUID()
        tabs.append(tab)
        let idx = tabs.count - 1
        loadStateByTabID[tabID] = DocumentLoadState(
            phase: .queued, progress: 0, statusText: "Queued…",
            loadID: loadID, sourceURL: url, fileKind: kind
        )
        switchToTab(at: idx)
        let task: Task<Void, Never> = Task.detached { [weak self] in
            guard let self else { return }
            await self.performBackgroundLoad(tabID: tabID, loadID: loadID, url: url)
        }
        loadTasksByTabID[tabID] = (task, loadID)
        return tabID
    }

    /// Why a reload did or did not start (for command-line feedback).
    public enum ReloadOutcome: Equatable {
        /// Background re-read started; content swaps in on commit.
        case started(fileName: String)
        /// Active tab has no backing file (Untitled / no tabs).
        case noFile
        /// Active tab has unsaved edits; reloading would discard them.
        case unsavedChanges
        /// A load is already in flight for the active tab.
        case alreadyLoading
        /// The block editor owns the active document.
        case blockEditorActive
    }

    /// Camera/view snapshot taken at reload start. `cameras` is nilled
    /// once applied in `finishLoad`; the entry then remains only as
    /// the skip-initial-framing marker until the tab switch completes.
    private struct ReloadViewRestore {
        var cameras: [CameraState]?
        var activeViewIndex: Int
    }
    private var pendingReloadRestoreByTabID: [UUID: ReloadViewRestore] = [:]

    /// Re-read the active tab's file from disk in place (same tab,
    /// same position), reusing the background-load pipeline. The old
    /// content stays visible until the commit swaps in fresh drawing
    /// views; per-view cameras and the active view index carry over
    /// so A/B comparisons (e.g. DWG backend toggles) keep the user's
    /// framing. Refuses when the tab has unsaved edits.
    @discardableResult
    public func reloadActiveTabFromDisk() -> ReloadOutcome {
        guard let tab = activeTab, let url = tab.fileURL else { return .noFile }
        guard tab.editingBlockID == nil else { return .blockEditorActive }
        guard !isLoadingTab(id: tab.id) else { return .alreadyLoading }
        guard !tab.hasUnsavedChanges else { return .unsavedChanges }

        let idx = activeIndex
        // Fold the live camera into the active view before snapshotting
        // (same capture a departing tab gets in `switchToTab`).
        if let capture = captureCameraState {
            tabs[idx].cameraState = capture()
        }
        pendingReloadRestoreByTabID[tab.id] = ReloadViewRestore(
            cameras: tabs[idx].drawingViews.map(\.cameraState),
            activeViewIndex: tabs[idx].activeViewIndex)

        let ext = url.pathExtension.lowercased()
        let kind = ext == "dwg" ? "DWG" : (ext == "eab" ? "EAB" : "DXF")
        let tabID = tab.id
        let loadID = UUID()
        tabs[idx].isDocumentLoading = true
        loadStateByTabID[tabID] = DocumentLoadState(
            phase: .queued, progress: 0, statusText: "Reloading…",
            loadID: loadID, sourceURL: url, fileKind: kind)
        let task: Task<Void, Never> = Task.detached { [weak self] in
            guard let self else { return }
            await self.performBackgroundLoad(tabID: tabID, loadID: loadID, url: url)
        }
        loadTasksByTabID[tabID] = (task, loadID)
        return .started(fileName: url.lastPathComponent)
    }

    public enum LoadCancelReason { case close, quit }

    /// Cancel an in-flight load for a tab.
    public func cancelLoad(for tabID: UUID, reason: LoadCancelReason) {
        pendingReloadRestoreByTabID.removeValue(forKey: tabID)
        loadTasksByTabID[tabID]?.task.cancel()
        if case .close = reason {
            loadStateByTabID.removeValue(forKey: tabID)
            if pendingLoadSwitchTabID == tabID { pendingLoadSwitchTabID = nil }
        }
        loadTasksByTabID.removeValue(forKey: tabID)
    }

    /// Cancel every in-flight load (application shutdown). Terminating the
    /// tasks also terminates any running ODA child via its cancellation
    /// handler, so no converter orphan survives quit.
    public func cancelAllLoads() {
        for entry in loadTasksByTabID.values { entry.task.cancel() }
        loadTasksByTabID.removeAll()
        pendingReloadRestoreByTabID.removeAll()
        pendingLoadSwitchTabID = nil
    }

    /// Drain pending load progress and completions (called once per frame from
    /// the main loop, beside `applyPendingSaveUpdates`). Commits ready
    /// drawings, auto-switches to loaded tabs when idle, and surfaces
    /// per-tab failures.
    @discardableResult
    public func applyPendingLoadUpdates() -> Bool {
        let pending = pendingLoadLock.withLock { () -> (
            progress: [PendingLoadKey: PendingLoadProgress],
            completions: [PendingLoadCompletion]
        ) in
            let result = (pendingLoadProgress, pendingLoadCompletions)
            pendingLoadProgress.removeAll(keepingCapacity: true)
            pendingLoadCompletions.removeAll(keepingCapacity: true)
            return result
        }

        var changed = false

        for (key, prog) in pending.progress {
            guard loadStateByTabID[key.tabID]?.loadID == key.loadID else { continue }
            loadStateByTabID[key.tabID]?.progress = prog.progress
            loadStateByTabID[key.tabID]?.phase = prog.phase
            loadStateByTabID[key.tabID]?.statusText = prog.statusText
            changed = true
        }

        for completion in pending.completions {
            guard loadStateByTabID[completion.tabID]?.loadID == completion.loadID else { continue }
            if completion.cancelled {
                loadTasksByTabID.removeValue(forKey: completion.tabID)
                // The tab is gone (close) or quitting: drop the state only
                // when the tab itself is gone; a live tab keeps waiting.
                if tabs.firstIndex(where: { $0.id == completion.tabID }) == nil {
                    loadStateByTabID.removeValue(forKey: completion.tabID)
                }
            } else if let box = completion.box {
                finishLoad(
                    tabID: completion.tabID,
                    loadID: completion.loadID,
                    box: box)
            } else {
                failLoad(
                    tabID: completion.tabID,
                    loadID: completion.loadID,
                    message: completion.errorMessage ?? "unknown error")
            }
            changed = true
        }

        // Deferred auto-switch: a load committed while a drag, pan, or active
        // command was running waits here until `isIdleForTabSwitch` allows.
        if let pendingID = pendingLoadSwitchTabID {
            if let idx = tabs.firstIndex(where: { $0.id == pendingID }) {
                if isIdleForTabSwitch?() ?? true {
                    pendingLoadSwitchTabID = nil
                    switchToTab(at: idx)
                    // Reloads keep the restored framing instead of the
                    // engine's initial-view framing.
                    if pendingReloadRestoreByTabID.removeValue(forKey: pendingID) == nil {
                        onDocumentLoadCommitted?(pendingID)
                    }
                    changed = true
                }
            } else {
                pendingLoadSwitchTabID = nil
            }
        }

        return changed
    }

    nonisolated private func publishLoadProgress(
        tabID: UUID,
        loadID: UUID,
        progress: Float,
        phase: DocumentLoadPhase,
        statusText: String
    ) {
        let key = PendingLoadKey(tabID: tabID, loadID: loadID)
        pendingLoadLock.withLock {
            pendingLoadProgress[key] = PendingLoadProgress(
                progress: progress, phase: phase, statusText: statusText)
        }
    }

    nonisolated private func publishLoadCompletion(_ completion: PendingLoadCompletion) {
        pendingLoadLock.withLock {
            pendingLoadProgress.removeValue(
                forKey: PendingLoadKey(tabID: completion.tabID, loadID: completion.loadID)
            )
            pendingLoadCompletions.append(completion)
        }
    }

    nonisolated private func performBackgroundLoad(tabID: UUID, loadID: UUID, url: URL) async {
        do {
            try Task.checkCancellation()
            await DocumentLoadGate.shared.acquire()
            let box: BuiltDocumentBox
            do {
                try Task.checkCancellation()
                box = try await buildLoadedDocument(tabID: tabID, loadID: loadID, url: url)
            } catch {
                await DocumentLoadGate.shared.release()
                throw error
            }
            await DocumentLoadGate.shared.release()
            try Task.checkCancellation()
            publishLoadCompletion(PendingLoadCompletion(
                tabID: tabID, loadID: loadID, box: box,
                errorMessage: nil, cancelled: false
            ))
        } catch is CancellationError {
            publishLoadCompletion(PendingLoadCompletion(
                tabID: tabID, loadID: loadID, box: nil,
                errorMessage: nil, cancelled: true
            ))
        } catch {
            publishLoadCompletion(PendingLoadCompletion(
                tabID: tabID, loadID: loadID, box: nil,
                errorMessage: error.localizedDescription, cancelled: false
            ))
        }
    }

    /// Heavy load work: runs on the detached task's executor between gate
    /// acquire/release (concurrency 1). Assembles fully-wired drawing views —
    /// including bounds/anchor caches, the spatial grid, and FIELD evaluation —
    /// so the MainActor commit is a pointer swap.
    nonisolated private func buildLoadedDocument(
        tabID: UUID, loadID: UUID, url: URL
    ) async throws -> BuiltDocumentBox {
        let ext = url.pathExtension.lowercased()
        if ext == "eab" {
            publishLoadProgress(
                tabID: tabID, loadID: loadID, progress: 0.1,
                phase: .parsing, statusText: "Reading binary drawing…")
            try Task.checkCancellation()
            let data = try Data(contentsOf: url)
            try Task.checkCancellation()
            let views = try EABReader.readViews(from: data)
            for view in views {
                view.document.finalizeOpen(
                    sourceFileName: url.lastPathComponent, layoutName: view.name)
            }
            let namedSetups = (try? EABReader.readNamedPageSetups(from: data)) ?? []
            let scaleList = (try? EABReader.readScaleList(from: data)) ?? []
            for view in views {
                view.document.savedRevision = view.document.editRevision
                view.document.needsRegeneration = true
            }
            publishLoadProgress(
                tabID: tabID, loadID: loadID, progress: 0.9,
                phase: .finishing, statusText: "Finishing…")
            return BuiltDocumentBox(BuiltDocument(
                drawingViews: views,
                namedPageSetups: namedSetups,
                customScaleFactors: scaleList,
                initialModelView: nil))
        }

        let imported: DXFImportResult
        if ext == "dwg" {
            publishLoadProgress(
                tabID: tabID, loadID: loadID, progress: 0.05,
                phase: .converting, statusText: "Converting DWG…")
            imported = try await DWGFileIO.asyncReadImport(url: url)
        } else {
            try Task.checkCancellation()
            publishLoadProgress(
                tabID: tabID, loadID: loadID, progress: 0.1,
                phase: .parsing, statusText: "Parsing drawing…")
            imported = try DXFImporter.importDXFViews(filePath: url.path)
        }
        print("[TabManager] Background import: \(imported.layers.count) layers, \(imported.blocks.count) blocks, \(imported.entities.count) entities, \(imported.views.count) views")

        try Task.checkCancellation()
        publishLoadProgress(
            tabID: tabID, loadID: loadID, progress: 0.6,
            phase: .building, statusText: "Building drawing…")
        for font in Set(imported.textStyles.values.map(\.fontFile)) {
            CADFontManager.debugFontLookup(font)
        }
        let drawingViews = DrawingViewFactory.makeDrawingViews(
            from: imported, sourceFileName: url.lastPathComponent)
        for view in drawingViews {
            view.document.savedRevision = view.document.editRevision
            view.document.needsRegeneration = true
        }
        publishLoadProgress(
            tabID: tabID, loadID: loadID, progress: 0.9,
            phase: .finishing, statusText: "Finishing…")
        return BuiltDocumentBox(BuiltDocument(
            drawingViews: drawingViews,
            namedPageSetups: imported.namedPageSetups,
            customScaleFactors: [],
            initialModelView: imported.modelSavedView))
    }

    @MainActor
    private func finishLoad(tabID: UUID, loadID: UUID, box: BuiltDocumentBox) {
        guard loadStateByTabID[tabID]?.loadID == loadID,
              let idx = tabs.firstIndex(where: { $0.id == tabID }) else { return }
        loadTasksByTabID.removeValue(forKey: tabID)
        let built = box.built
        // Wire the tab-scoped runtime stores into the fresh documents
        // (mirrors `DocumentTab.init`).
        for view in built.drawingViews {
            view.document.xrefRuntimeStore = tabs[idx].xrefStore
            view.document.mediaRuntimeStore = tabs[idx].mediaStore
        }
        tabs[idx].drawingViews = built.drawingViews
        tabs[idx].namedPageSetups = built.namedPageSetups
        tabs[idx].customScaleFactors = built.customScaleFactors
        tabs[idx].initialModelView = built.initialModelView
        tabs[idx].isDocumentLoading = false
        // Reload commit: carry the pre-reload per-view cameras and the
        // active view over to the fresh views so the user's framing
        // survives the content swap. The restore entry remains
        // (cameras nilled) as the skip-initial-framing marker until
        // the tab switch below (or its deferred twin) completes.
        let isReload = pendingReloadRestoreByTabID[tabID] != nil
        if var restore = pendingReloadRestoreByTabID[tabID] {
            floatingViewportID = nil
            clearFloatingState()
            if let cameras = restore.cameras {
                for (viewIndex, camera) in cameras.enumerated()
                where viewIndex < tabs[idx].drawingViews.count {
                    tabs[idx].drawingViews[viewIndex].cameraState = camera
                }
            }
            if !tabs[idx].drawingViews.isEmpty {
                tabs[idx].activeViewIndex = min(
                    max(restore.activeViewIndex, 0),
                    tabs[idx].drawingViews.count - 1)
            }
            restore.cameras = nil
            pendingReloadRestoreByTabID[tabID] = restore
            // The live camera never moved for the already-active tab;
            // record it as the active view's stored camera so a later
            // tab switch restores what the user is actually seeing.
            if idx == activeIndex, let capture = captureCameraState {
                tabs[idx].cameraState = capture()
            }
        }
        if let payload = built.drawingViews.compactMap({ $0.document.dxfRoundTripPayload }).first {
            tabs[idx].dxfRoundTripPayload = payload
            if let rawVersion = payload.sourceAcadVersion,
               let sourceVersion = DXFVersion(rawValue: rawVersion),
               sourceVersion != .unknown {
                tabs[idx].dxfVersion = sourceVersion
            }
        }
        loadStateByTabID.removeValue(forKey: tabID)
        kickXrefLoads(for: tabs[idx])
        if let fileURL = tabs[idx].fileURL {
            notifyDrawingOpened(path: fileURL.path)
        }
        // Auto-switch when loaded; defer while the user is mid-gesture or a
        // command is active so the switch cannot strand in-progress input.
        if isIdleForTabSwitch?() ?? true {
            switchToTab(at: idx)
            if isReload {
                // Reloads keep the restored framing instead of the
                // engine's initial-view framing.
                pendingReloadRestoreByTabID.removeValue(forKey: tabID)
            } else {
                onDocumentLoadCommitted?(tabID)
            }
        } else {
            pendingLoadSwitchTabID = tabID
        }
    }

    @MainActor
    private func failLoad(tabID: UUID, loadID: UUID, message: String) {
        guard loadStateByTabID[tabID]?.loadID == loadID,
              tabs.firstIndex(where: { $0.id == tabID }) != nil else { return }
        loadTasksByTabID.removeValue(forKey: tabID)
        // A failed RELOAD leaves the pre-reload content in place:
        // un-gate the tab so it stays editable instead of showing a
        // failed placeholder over a good document.
        if pendingReloadRestoreByTabID.removeValue(forKey: tabID) != nil,
           let idx = tabs.firstIndex(where: { $0.id == tabID }) {
            tabs[idx].isDocumentLoading = false
            loadStateByTabID.removeValue(forKey: tabID)
            print("[TabManager] Reload failed for \(tabID), keeping current content: \(message)")
            return
        }
        // The placeholder stays (still gated via `isDocumentLoading`) so the
        // failure is visible in the tab bar instead of silently vanishing.
        loadStateByTabID[tabID]?.status = .failed(message)
        loadStateByTabID[tabID]?.statusText = "Load failed: \(message)"
        print("[TabManager] Background load failed for \(tabID): \(message)")
    }

    // MARK: - Error Types

    public enum TabError: Error {
        case noFileURL
        case noActiveTab
        case cannotSaveWhileInBlockEditor
    }
}









