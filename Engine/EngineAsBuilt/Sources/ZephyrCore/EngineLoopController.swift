import Foundation

import ImGui

import SwiftSDL



// =========================================================================

// MARK: - SnapArbitration

//

// Pure per-frame snap-choice helpers, factored out of computeSnap so the

// arbitration is unit-testable without a full engine harness. The discrete

// anchor/intersection pass runs once per mouse-motion; these helpers decide

// how that result combines with the extension/on-curve fallbacks and the

// active command's in-progress drawing points.

// =========================================================================

@MainActor

internal enum SnapArbitration {

    /// Carry the already-computed discrete result forward when nothing else

    /// claimed the cursor. A transient `.nearest` (narrow extension or

    /// on-curve) is NOT seeded: the wide fallback re-evaluates those stages.

    /// Returns the snap that should stand as current (possibly unchanged).

    static func seedDiscrete(current: SnapResult?, discrete: SnapResult?) -> SnapResult? {

        guard current == nil,

              let discrete,

              discrete.anchor.isDiscreteTarget else { return current }

        return discrete

    }



    /// Compete an in-progress command's drawing vertices and segment

    /// midpoints against the current best snap. Strictly closer wins; ties

    /// keep the current best — matching computeSnap's long-standing rule

    /// that entity snaps beat coincident drawing points.

    /// Polar/ortho reference for an in-progress grip drag. Vertex and
    /// midpoint grips stretch geometry away from the grip's original
    /// position, so that origin is the displacement reference (AutoCAD
    /// measures grip-stretch polar angles from the base point). Every other
    /// grip kind keeps legacy behavior (nil): rotation and corner grips do
    /// their own center-based math, and whole-entity moves must not acquire
    /// a polar reference mid-drag.
    static func gripStretchReferencePoint(
        gripActive: Bool,
        gripType: CADSelectionManager.GripType,
        gripStart: Vector3?
    ) -> Vector3? {
        guard gripActive, let start = gripStart else { return nil }
        switch gripType {
        case .vertex, .midpoint:
            return start
        default:
            return nil
        }
    }

    static func competeDrawingPoints(

        _ drawingPts: [Vector3],

        best: SnapResult?,

        bestDist: Double,

        cursorX: Double,

        cursorY: Double

    ) -> SnapResult? {

        var winner = best

        var winnerDist = bestDist

        for (i, pt) in drawingPts.enumerated() {

            let dx = cursorX - pt.x

            let dy = cursorY - pt.y

            let dist = sqrt(dx * dx + dy * dy)

            if dist < winnerDist {

                winnerDist = dist

                winner = SnapResult(

                    entityHandle: PhrostEngine.drawingSnapSentinel,

                    anchor: .vertex(localPosition: pt, index: i),

                    worldPos: pt)

            }

        }

        if drawingPts.count >= 2 {

            for i in 0..<(drawingPts.count - 1) {

                let a = drawingPts[i]

                let b = drawingPts[i + 1]

                let midX = (a.x + b.x) * 0.5

                let midY = (a.y + b.y) * 0.5

                let dx = cursorX - midX

                let dy = cursorY - midY

                let dist = sqrt(dx * dx + dy * dy)

                if dist < winnerDist {

                    winnerDist = dist

                    winner = SnapResult(

                        entityHandle: PhrostEngine.drawingSnapSentinel,

                        anchor: .midpoint(localPosition: Vector3(x: midX, y: midY, z: 0), segmentIndex: i),

                        worldPos: Vector3(x: midX, y: midY, z: 0))

                }

            }

        }

        return winner

    }

}



// =========================================================================

// MARK: - EngineLoopController

//

// Replaces Engine+Loop.swift. Handles the main application loop, frame 

// pacing, conditional rendering, and delegates tool mouse handlers.

// =========================================================================

@MainActor

// One context's deferred render work, sampled without mutating state.

/// Plain value type for unit tests.

// RenderGate snapshot type (see RenderGate below).

internal struct RenderContextWorkSnapshot: Sendable {

    var regenInFlight: Bool = false

    var vertexBuildInFlight: Bool = false

    var pendingVertexSwap: Bool = false

    var generationMismatch: Bool = false

    var bridgePending: Bool = false

    var vertexCacheStale: Bool = false



    var needsRender: Bool {

        regenInFlight || vertexBuildInFlight || pendingVertexSwap

            || generationMismatch || bridgePending || vertexCacheStale

    }

}



@MainActor

internal enum RenderGate {

    /// Sample one context. Check-only: never launches, applies, or clears.

    static func snapshot(for ctx: WindowRenderContext, atlasGeneration: Int? = nil) -> RenderContextWorkSnapshot {

        let mutStale = (ctx.cachedMutationGen != ctx.geometry.mutationGeneration)

            && (ctx.cachedMutationGen >= 0 || ctx.geometry.primitiveCount > 0)

        let atlasStale: Bool

        if let currentAtlasGen = atlasGeneration {

            atlasStale = (ctx.builtAtlasGeneration != currentAtlasGen)

                && (!ctx.vertexChunks.isEmpty || ctx.geometry.primitiveCount > 0)

        } else {

            atlasStale = false

        }

        return RenderContextWorkSnapshot(

            regenInFlight: ctx.regenInFlight != nil,

            vertexBuildInFlight: ctx.vbInFlightToken != nil,

            pendingVertexSwap: ctx.pendingSwapResult != nil,

            generationMismatch: ctx.regenGeneration != ctx.appliedGeneration,

            bridgePending: ctx.bridge.hasPendingWork,

            vertexCacheStale: mutStale || atlasStale

        )

    }



    /// True when any sampled context holds unrendered work.

    static func anyContextNeedsRender(

        _ snapshots: [RenderContextWorkSnapshot]

    ) -> Bool {

        snapshots.contains { $0.needsRender }

    }



    /// Generation mismatch during active Lisp evaluation is expected (the

    /// launch is intentionally deferred in `ensureContextRegenerated`), so

    /// it must not alone hold the loop at full rate. The loop still revives

    /// within one idle wait after evaluation ends via the 16 ms cadence.

    static func generationMismatchCounts(

        isLispActivelyEvaluating: Bool

    ) -> Bool {

        !isLispActivelyEvaluating

    }

}



@MainActor

public final class EngineLoopController {

    

    private unowned let engine: PhrostEngine

    private let hoverCoordinator: CADHoverCoordinator

    

    public init(engine: PhrostEngine) {

        self.engine = engine

        self.hoverCoordinator = CADHoverCoordinator(engine: engine)

    }



    /// Env-gated diagnostics for the wake predicate. `ZEPHYR_DEBUG_RENDERWAKE=1`

    /// logs when a render is scheduled solely for deferred render work

    /// (pending swap, generation mismatch, bridge work, or a visible

    /// document flag) with no input budget and no interaction active.

    internal static let debugRenderWakeEnabled: Bool =

        ProcessInfo.processInfo.environment["ZEPHYR_DEBUG_RENDERWAKE"] != nil



    private var lastWakeLogTicks: UInt64 = 0



    /// Documents a rendered frame will actually service: the active

    /// document, each split pane's shown tab, and each float window's

    /// hosted tab. Flags on invisible tabs/views are excluded so an

    /// invisible tab's xref completion can't hold the loop awake.

    internal func visibleDocuments() -> [CADDocument] {

        var docs: [CADDocument] = [engine.document]

        var seen: Set<ObjectIdentifier> = [ObjectIdentifier(engine.document)]

        func add(_ doc: CADDocument) {

            let id = ObjectIdentifier(doc)

            if seen.insert(id).inserted { docs.append(doc) }

        }

        for leaf in engine.mainPanes.leaves() {

            if case .leaf(_, let tabID) = leaf,

               let tabID,

               let tab = engine.tabManager.tab(for: tabID) {

                add(tab.document)

            }

        }

        for aux in engine.windowManager.auxWindows {

            if let hosted = aux.hostedTabID,

               let tab = engine.tabManager.tab(for: hosted) {

                add(tab.document)

            }

        }

        return docs

    }



    /// All contexts a frame renders, de-duplicated by identity. The

    /// primary context is listed explicitly so a not-yet-adopted primary

    /// is covered; after adoption it also appears in `secondaryCtxs`.

    internal func allContexts() -> [WindowRenderContext] {

        var contexts: [WindowRenderContext] = [engine.renderer.primaryCtx]

        var seen: Set<ObjectIdentifier> = [ObjectIdentifier(engine.renderer.primaryCtx)]

        for ctx in engine.renderer.secondaryCtxs.values {

            if seen.insert(ObjectIdentifier(ctx)).inserted { contexts.append(ctx) }

        }

        for ctx in engine.renderer.paneCtxs.values {

            if seen.insert(ObjectIdentifier(ctx)).inserted { contexts.append(ctx) }

        }

        return contexts

    }



    /// Bounded hands-off evidence: which new terms caused this wake.

    private func wakeLogIfNeeded(active: Bool, framesToRender: Int) {

        guard Self.debugRenderWakeEnabled, active, framesToRender <= 0 else { return }

        let interaction = engine.interaction

        let interactive =

            interaction.dragActive || interaction.panActive || interaction.touchPanActive

            || engine.camera.isAnimating

            || engine.commandProcessor.activeCommand != nil

            || engine.commandProcessor.activeFeatureCommand != nil

            || engine.commandProcessor.commandLineActive

            || engine.tabManager.saveStateByTabID.count > 0

            || engine.tabManager.loadStateByTabID.count > 0

        guard !interactive else { return }

        let now = SDL_GetTicks()

        guard now &- lastWakeLogTicks >= 1000 else { return }

        lastWakeLogTicks = now

        let snaps = allContexts().map { RenderGate.snapshot(for: $0, atlasGeneration: engine.renderer.unifiedAtlas.generation) }

        let hasSwap = snaps.contains { $0.pendingVertexSwap }

        let hasMismatch = snaps.contains { $0.generationMismatch }

        let hasBridge = snaps.contains { $0.bridgePending }

        let hasVisibleFlag = visibleDocuments().contains { $0.needsRegeneration }

        let hasInflight = snaps.contains { $0.regenInFlight || $0.vertexBuildInFlight }

        let hasStale = snaps.contains { $0.vertexCacheStale }

        print("[RenderWake] deferred-work render swap=\(hasSwap) mismatch=\(hasMismatch) bridge=\(hasBridge) visibleFlag=\(hasVisibleFlag) inflight=\(hasInflight) stale=\(hasStale)")

    }



    /// Fresh evaluation of whether a frame is needed. Called both before

    /// the wait (to decide whether to sleep) and after polling (to decide

    /// whether to render), so changes delivered mid-wait (dialog

    /// callbacks, RunLoop tasks, save updates) are never one iteration

    /// stale.

    internal func currentIsActionActive() -> Bool {

        let interaction = engine.interaction

        let saveStateCount = engine.tabManager.saveStateByTabID.count

        let loadStateCount = engine.tabManager.loadStateByTabID.count

        let isLispEvaluating = engine.commandProcessor.isLispActivelyEvaluating

        let contexts = allContexts()

        let snaps = contexts.map { RenderGate.snapshot(for: $0, atlasGeneration: engine.renderer.unifiedAtlas.generation) }

        var contextNeedsRender = RenderGate.anyContextNeedsRender(snaps)

        if isLispEvaluating,

           snaps.allSatisfy({ $0.generationMismatch && !$0.regenInFlight && !$0.vertexBuildInFlight && !$0.pendingVertexSwap && !$0.bridgePending && !$0.vertexCacheStale }) {

            // Mismatch alone must not hold the loop at full rate while Lisp

            // is evaluating; the 16 ms idle cadence revives it at the end.

            contextNeedsRender = false

        }

        let visibleFlag = visibleDocuments().contains { $0.needsRegeneration }

        return interaction.dragActive || interaction.panActive || interaction.touchPanActive

            || engine.camera.isAnimating

            || engine.commandProcessor.activeCommand != nil

            || engine.commandProcessor.activeFeatureCommand != nil

            || engine.commandProcessor.commandLineActive

            || visibleFlag

            || contextNeedsRender

            || (engine.ribbonLoader?.hasPendingWork == true)

            || saveStateCount > 0

            || loadStateCount > 0

    }



    // MARK: - Main Loop



    /// The main application loop. Handles frame pacing, event polling,

    /// conditional rendering (lazy loop), and camera updates.

    ///

    /// Event polling is delegated to an `EngineInputHandler` instance to

    /// keep the main loop focused on frame timing rather than input dispatch.

    public func run(updateBlock: (() -> Void)? = nil) {

        var frameCount: Int = 0

        var lastTickNs: UInt64 = SDL_GetTicksNS()

        let targetMs: Double = 1000.0 / 60.0



        // Create the input handler once and reuse it for the lifetime of the loop.

        let inputHandler = EngineInputHandler(engine: engine)

        engine.activateInitialWindowForInput()



        // The core of the "Lazy Loop": Determines if the engine should render.

        // Starts at 5 to ensure initial ImGui setup frames render cleanly.

        var framesToRender: Int = 5

        var lastSaveStateCount = engine.tabManager.saveStateByTabID.count

        var lastLoadStateCount = engine.tabManager.loadStateByTabID.count



        while engine.running {

            let frameStart: UInt64 = SDL_GetTicks()



            if engine.tabManager.applyPendingSaveUpdates() {

                framesToRender = max(framesToRender, 5)

            }

            if engine.tabManager.applyPendingLoadUpdates() {

                framesToRender = max(framesToRender, 5)

            }



            let nowNs = SDL_GetTicksNS()

            // Clamp to 0.0001. If the frame took < 1ms, give ImGui a tiny

            // fractional time step so it bypasses the DeltaTime > 0.0f assertion.

            let deltaSec = max(Double(nowNs &- lastTickNs) / 1_000_000_000.0, 0.0001)

            lastTickNs = nowNs



            // 1. Thread Sleeping:

            // If the application is idle, put the thread to sleep until an event

            // is fired or 16ms elapses. This drops idle CPU/GPU usage to near 0%.

            let saveStateCount = engine.tabManager.saveStateByTabID.count

            if saveStateCount != lastSaveStateCount {

                framesToRender = max(framesToRender, 5)

                lastSaveStateCount = saveStateCount

            }

            let loadStateCount = engine.tabManager.loadStateByTabID.count

            if loadStateCount != lastLoadStateCount {

                framesToRender = max(framesToRender, 5)

                lastLoadStateCount = loadStateCount

            }

            // Deferred render work sampled fresh via RenderGate

            // (pre-wait below, post-poll for the render decision).

            

            let preActive = currentIsActionActive()

            #if os(macOS)
            // First-launch focus recovery: re-request activation while the
            // main window never gained focus. Throttled and bounded by
            // MacOSFocusPolicy — stops once focus arrives or the user is
            // clearly working elsewhere.
            engine.macOSRetryInitialActivationIfNeeded()
            #endif

            if framesToRender <= 0 && !preActive {

                SDL_WaitEventTimeout(nil, 16)

            }



            // 2. Poll Events and check if interaction occurred

            let eventsProcessed = inputHandler.pollEvents()

            if eventsProcessed > 0 {

                framesToRender = 5

            }



            // Flush deferred pointer motion once per frame: a burst of

            // motion events costs a single hover+snap evaluation at the

            // latest position instead of one pass per SDL event. Motion

            // over a UI panel clears auto-hover instead of refreshing it.

            if inputHandler.lastMotionWasOverUI {

                _ = inputHandler.consumePendingMotion()

                CADHoverCoordinator.clearAutoHover(in: engine.interaction)

            } else if let motion = inputHandler.consumePendingMotion() {

                handleToolMouseMotion(x: motion.x, y: motion.y)

            }



            let dialogCallbacksProcessed = NativeFileDialog.drainPendingCallbacks()

            if dialogCallbacksProcessed > 0 {

                framesToRender = max(framesToRender, 5)

            }



            let hadActiveFeatureCommand = engine.commandProcessor.activeFeatureCommand != nil



            #if canImport(Foundation)

            RunLoop.main.run(until: Date())

            #endif



            if hadActiveFeatureCommand && engine.commandProcessor.activeFeatureCommand == nil {

                framesToRender = max(framesToRender, 5)

            }



            // 2b. Execute any deferred native dialog request.

            //     SDL_ShowOpenFileDialog / SDL_ShowSaveFileDialog must be called

            //     from the event-processing phase, not during ImGui rendering.

            if let request = engine.pendingDialogRequest {

                engine.pendingDialogRequest = nil

                framesToRender = max(framesToRender, 5)

                request()

            }



            engine.camera.updateFollow(spriteManager: engine.spriteManager)

            if engine.camera.stepAnimation(deltaSec: deltaSec) {

                framesToRender = max(framesToRender, 2)

            }



            // Autosave tick

            engine._autosaveAccumulator += deltaSec

            let autosaveIntervalSec = engine.autosaveIntervalMinutes * 60.0

            if engine._autosaveAccumulator >= autosaveIntervalSec {

                var anyStarted = false

                for tab in engine.tabManager.tabs where tab.hasUnsavedChanges {

                    guard engine.tabManager.saveStateByTabID[tab.id] == nil else { continue }

                    guard engine.tabManager.loadStateByTabID[tab.id] == nil else { continue }

                    engine.tabManager.startAutosave(tabID: tab.id)

                    anyStarted = true

                }

                if anyStarted || engine.tabManager.tabs.allSatisfy({ !$0.hasUnsavedChanges }) {

                    engine._autosaveAccumulator = 0

                } else {

                    engine._autosaveAccumulator = autosaveIntervalSec * 0.9

                }

            }



            // Xref change-detection poll (stat runs off-thread).

            engine._xrefPollAccumulator += deltaSec

            if XrefSysvars.xrefNotify != 0,

               engine._xrefPollAccumulator >= engine.xrefNotifyIntervalMinutes * 60.0 {

                engine._xrefPollAccumulator = 0

                for tab in engine.tabManager.tabs {

                    XrefLoader.checkForChanges(

                        store: tab.xrefStore,

                        documents: tab.drawingViews.map(\.document))

                    MediaLoader.checkForChanges(

                        store: tab.mediaStore,

                        documents: tab.drawingViews.map(\.document))

                }

            }



            updateBlock?()



            // 3. Conditional Rendering (re-sampled after polling so

            // mid-wait completions are never one iteration stale).

            let postActive = currentIsActionActive()

            wakeLogIfNeeded(active: postActive, framesToRender: framesToRender)



            if framesToRender > 0 || postActive {

                engine.renderer.render(deltaSec: deltaSec)

                if framesToRender > 0 {

                    framesToRender -= 1

                }

                if engine.renderer.consumeFollowUpRender() {

                    framesToRender = max(framesToRender, 3)

                }

            }



            let frameWorkEnd = SDL_GetTicks()

            let frameTime = Double(frameWorkEnd &- frameStart)

            let sleepMs = targetMs - frameTime



            if sleepMs > 0 && !engine.camera.isAnimating && (framesToRender > 0 || postActive) {

                SDL_Delay(UInt32(sleepMs))

            }

            frameCount &+= 1

        }

    }



    // MARK: - Selection Debug (env-gated)



    /// True when ZEPHYR_DEBUG_SELECTION is set in the environment. Enables

    /// one-line state-transition logs from the tool mouse handlers.

    internal static let selectionDebugEnabled: Bool =

        ProcessInfo.processInfo.environment["ZEPHYR_DEBUG_SELECTION"] != nil



    internal func selectionDebug(_ message: @autoclosure () -> String) {

        if Self.selectionDebugEnabled {

            FileHandle.standardError.write(Data("[SELDEBUG] \(message())\n".utf8))

        }

    }



    // MARK: - Tool Mouse Handlers



    // Extracted from Engine+Loop.swift

    // MARK: - Selection Cycling resolution



    /// Opens the Selection list for `hits` (already sorted topmost-first)

    /// and defers the click until the user picks a row. Choosing a row

    /// replays through `applyIdlePick` / `applyObjectSelectionPick`, so a

    /// deferred click behaves exactly like a direct click on that entity.

    func openSelectionList(

        hits: [(handle: UUID, label: String)],

        worldX: Double, worldY: Double,

        screenX: Float, screenY: Float,

        threshold: Double,

        shiftHeld: Bool,

        isSelectingObjects: Bool

    ) {

        let interaction = engine.interaction

        var items: [EngineInteractionManager.PickerPopupHit] = []

        items.reserveCapacity(hits.count)

        for hit in hits {

            guard let entity = engine.document.entity(for: hit.handle) else { continue }

            let locked = engine.document.layer(for: entity.layerID)?.isLocked ?? false

            var label = hit.label

            // Nested-member hint: when the top-level pick is a block INSERT,

            // name the member primitive under the cursor (e.g. Block V21GGL_BOTTOM

            // -> HATCH) so interior hatch clicks read as hatch-backed, not lost.

            if entity.blockID != nil,

               let nested = CADHitTesting.nestedHit(

                   for: entity,

                   worldX: worldX, worldY: worldY,

                   document: engine.document, threshold: threshold),

               let geom = engine.document.resolvedGeometry(for: entity),

               geom.indices.contains(nested.primitiveIndex) {

                let member = geom[nested.primitiveIndex]

                let memberName: String? = switch member {

                case .hatch, .hatchPath: "HATCH"

                case .fillPolygon, .fillComplexPolygon, .fillRect, .gradient: "SOLID"

                default: nil

                }

                if let memberName, !label.contains(memberName) {

                    label += " -> " + memberName

                }

            }

            items.append(EngineInteractionManager.PickerPopupHit(

                handle: hit.handle,

                label: label,

                color: CADSelectionCyclingLabels.effectiveColor(

                    for: entity, document: engine.document),

                isLocked: locked))

        }

        interaction.popupHitList = items

        interaction.popupScreenX = screenX

        interaction.popupScreenY = screenY

        interaction.popupNeedsOpen = true

        interaction.popupHoverHandle = nil

        interaction.popupKeyboardIndex = 0

        interaction.pickerOpenedOnMouseDown = true

        interaction.pendingPickContext = EngineInteractionManager.PendingPick(

            worldX: worldX, worldY: worldY,

            threshold: threshold,

            shiftHeld: shiftHeld,

            isSelectingObjects: isSelectingObjects,

            screenX: screenX, screenY: screenY,

            windowID: interaction.gestureWindowID,

            tabID: interaction.gestureTabID)

        interaction.pendingPickContext?.initialSelection = engine.cadSelection.selectedHandles

        interaction.clearHoverCycle()

        selectionDebug("DOWN branch=open-picker count=\(items.count)")

    }



    /// True for vertex/midpoint grips generated from a block

    /// reference's nested geometry. Dimension and leader grips are

    /// sparse, purpose-built handles and keep normal priority.

    private func isBlockMemberGrip(

        _ gripHit: CADSelectionManager.CadGripInfo

    ) -> Bool {

        switch gripHit.grip {

        case .vertex, .midpoint:

            guard let entity = engine.document.entity(for: gripHit.handle),

                  entity.blockID != nil,

                  entity.dimensionMetadata == nil,

                  entity.leaderData == nil else { return false }

            return true

        default:

            return false

        }

    }



    /// Consumes an armed Shift+Space cycle when the cycled entity is still

    /// under the cursor. Returns true when the click was consumed, in which

    /// case the caller must return without opening the list.

    @discardableResult

    func consumeHoverCycle(

        worldX: Double, worldY: Double,

        threshold: Double,

        screenX: Float, screenY: Float,

        shiftHeld: Bool

    ) -> Bool {

        let interaction = engine.interaction

        guard SelectionCyclingSettings.isEnabled,

              interaction.hasActiveHoverCycle,

              let cycled = interaction.cycledHandle,

              let entity = engine.document.entity(for: cycled)

        else { return false }

        let point = Vector3(x: worldX, y: worldY, z: 0)

        guard CADHitTesting.hitEntity(

            entity, point: point, threshold: threshold,

            document: engine.document,

            simplifyComplexBlocks: engine.simplifyComplexBlocks)

        else {

            interaction.clearHoverCycle()

            return false

        }

        interaction.clearHoverCycle()

        if engine.commandProcessor.isSelectingObjects {

            engine.commandProcessor.applyObjectSelectionPick(cycled)

        } else {

            applyIdlePick(

                handle: cycled, worldX: worldX, worldY: worldY,

                screenX: screenX, screenY: screenY,

                shiftHeld: shiftHeld, isDoubleClick: false)

        }

        return true

    }



    /// Per-entity handling for an idle (noun-selection) click, shared by

    /// direct canvas clicks and deferred Selection-list row choices.

    /// `isDoubleClick` arrives precomputed: canvas double-click timing for

    /// direct clicks, row double-click for list choices.

    func applyIdlePick(

        handle: UUID,

        worldX wx: Double, worldY wy: Double,

        screenX x: Float, screenY y: Float,

        shiftHeld: Bool,

        isDoubleClick: Bool

    ) {

        let interaction = engine.interaction

        let hitEntity = engine.document.entity(for: handle)

        let leaderContentHit = hitEntity.map {

            isLeaderContentHit(entity: $0, worldX: wx, worldY: wy)

        } ?? false

        let now = SDL_GetTicks()



        if let entity = engine.document.entity(for: handle),

           DataTableEditor.payload(in: entity) != nil {

            if interaction.tableCellEditorActive {

                DataTableEditor.commitCellEditing(engine: engine)

            }



            let wasSelectedTable = engine.cadSelection.selectedCount == 1

                && engine.cadSelection.isSelected(handle)

                && interaction.selectedTableHandle == handle

            if !wasSelectedTable {

                engine.cadSelection.select(handle)

                interaction.selectTable(handle: handle)

                interaction.lastClickTime = now

                interaction.lastClickedHandle = handle

                interaction.lastClickScreenX = x

                interaction.lastClickScreenY = y

                return

            }



            engine.cadSelection.addToSelection(handle)

            let worldPoint = Vector3(x: wx, y: wy, z: 0)

            if let cellHit = DataTableEditor.cellHit(

                handle: handle,

                worldPoint: worldPoint,

                document: engine.document) {

                interaction.selectTableCell(

                    handle: handle,

                    address: cellHit.address,

                    extending: shiftHeld && interaction.selectedTableHandle == handle)

                if isDoubleClick {

                    DataTableEditor.beginCellEditing(

                        handle: handle,

                        address: cellHit.address,

                        engine: engine)

                }

            } else {

                interaction.selectTable(handle: handle)

                if isDoubleClick {

                    engine.setPanel(\.dataTablePanelVisible, to: true)

                }

            }



            if isDoubleClick {

                interaction.lastClickTime = 0

                interaction.lastClickedHandle = nil

            } else {

                interaction.lastClickTime = now

                interaction.lastClickedHandle = handle

                interaction.lastClickScreenX = x

                interaction.lastClickScreenY = y

            }

            return

        }



        if isDoubleClick {

            if let entity = hitEntity,

               let leaderData = entity.leaderData?.value {

                interaction.lastClickTime = 0

                interaction.lastClickedHandle = nil

                if leaderContentHit && leaderData.contentType == .mtext {

                    engine.cadSelection.selectLeaderContent(handle)

                    engine.commandProcessor.executeCommand("DDEDIT")

                } else {

                    engine.cadSelection.select(handle)

                    engine.setPanel(\.showPropertiesPanel, to: true)

                }

                return

            }

            if let entity = hitEntity,

               let blockID = entity.blockID {

                // Skip internal table display blocks (*T blocks)

                if let block = engine.document.block(for: blockID),

                   block.isInternalTableDisplayBlock {

                    interaction.lastClickTime = 0

                    interaction.lastClickedHandle = nil

                    return

                }

                if entity.dimensionMetadata != nil {

                    interaction.lastClickTime = 0

                    interaction.lastClickedHandle = nil

                    engine.cadSelection.clearSelection()

                    engine.cadSelection.addToSelection(handle)

                    engine.commandProcessor.executeCommand("DDEDIT")

                    return

                } else {

                    interaction.lastClickTime = 0

                    interaction.lastClickedHandle = nil

                    engine.tabManager.enterBlockEditor(blockID: blockID)

                    engine.cadSelection.clearSelection()

                    return

                }

            }

            if let entity = engine.document.entity(for: handle),

               entity.xdata["dxf.text"] != nil {

                interaction.lastClickTime = 0

                interaction.lastClickedHandle = nil

                engine.cadSelection.clearSelection()

                engine.cadSelection.addToSelection(handle)

                engine.commandProcessor.executeCommand("DDEDIT")

                return

            }

        }

        interaction.lastClickTime = now

        interaction.lastClickedHandle = handle

        interaction.lastClickScreenX = x

        interaction.lastClickScreenY = y



        if shiftHeld {

            engine.cadSelection.removeFromSelection(handle)

        } else if hitEntity?.leaderData != nil && leaderContentHit {

            engine.cadSelection.selectLeaderContent(handle)

        } else {

            engine.cadSelection.addToSelection(handle)

        }

    }



    internal func handleToolMouseDown(x: Float, y: Float) {

        let interaction = engine.interaction

        let snapMgr = engine.snap

        let (wx, wy) = engine.camera.screenToWorld(screenX: x, screenY: y, windowWidth: engine.windowWidth, windowHeight: engine.windowHeight)

        let shiftHeld = (engine.io != nil) ? engine.io.pointee.KeyShift : false

        selectionDebug("DOWN-ENTRY x=\(x) y=\(y) rectActive=\(interaction.rectSelectActive) lassoActive=\(interaction.lassoActive) cmd=\(engine.commandProcessor.activeCommand ?? "nil")")



        // Click-away dismisses an open Selection list: the press is consumed

        // so it never arms a window/lasso selection underneath the popup.

        // (Presses inside the popup never reach here: ImGui captures them.)

        if !interaction.popupHitList.isEmpty || interaction.popupNeedsOpen {

            interaction.clearPickerPopup()

            interaction.clearHoverCycle()

            selectionDebug("DOWN x=\(x) y=\(y) branch=dismiss-picker-popup")

            return

        }



        if interaction.lassoActive {

            // A second press while a lasso is somehow still active (missed

            // mouse-up) discards the stale gesture rather than committing it.

            cancelLassoSelection()

            interaction.rectSelectActive = false

            interaction.rectSelectPreviewHandles.removeAll()

            return

        }



        if interaction.rectSelectActive {
            // A rect-armed second click can still be a double-click aimed
            // at a viewport: MSPACE entry/exit wins over committing a
            // zero-size box. Entity double-clicks never reach here (they
            // return through the hit path), so this only fires on empty
            // paper.
            let rectVpDoubleClick = interaction.lastClickTime != 0
                && (SDL_GetTicks() - interaction.lastClickTime) < 400
                && abs(x - interaction.lastClickScreenX) < 8
                && abs(y - interaction.lastClickScreenY) < 8
            if rectVpDoubleClick,
               engine.tabManager.isPaperSpace,
               engine.commandProcessor.activeFeatureCommand == nil,
               engine.commandProcessor.activeCommand == nil {
                let interiorPicked = engine.tabManager.selectViewport(atPaperPoint: wx, wy)
                if let interiorPicked, engine.tabManager.floatingViewportID != interiorPicked.id,
                   let id = engine.tabManager.enterFloatingModelSpace(id: interiorPicked.id) {
                    interaction.rectSelectActive = false
                    interaction.rectSelectPreviewHandles.removeAll()
                    interaction.lassoActive = false
                    interaction.lassoPointsWorld.removeAll()
                    interaction.pendingViewportFrameDrag = nil
                    interaction.viewportFrameDrag = nil
                    print("[CAD] MSPACE: floating model space in viewport \(id).")
                    return
                } else if interiorPicked == nil, engine.tabManager.isFloatingModelSpace {
                    engine.tabManager.exitFloatingModelSpace()
                    engine.commandProcessor.finishFeatureCommand(engine: engine)
                    interaction.rectSelectActive = false
                    interaction.rectSelectPreviewHandles.removeAll()
                    interaction.lassoActive = false
                    interaction.lassoPointsWorld.removeAll()
                    interaction.pendingViewportFrameDrag = nil
                    interaction.viewportFrameDrag = nil
                    print("[CAD] PSPACE: paper space.")
                    return
                }
            }

            selectionDebug("DOWN x=\(x) y=\(y) branch=commit-armed-box")

            interaction.rectSelectActive = false

            interaction.rectSelectPreviewHandles.removeAll()

            let minX = min(interaction.rectSelectStartX, interaction.rectSelectCurrentX)

            let minY = min(interaction.rectSelectStartY, interaction.rectSelectCurrentY)

            let maxX = max(interaction.rectSelectStartX, interaction.rectSelectCurrentX)

            let maxY = max(interaction.rectSelectStartY, interaction.rectSelectCurrentY)

            let w = maxX - minX

            let h = maxY - minY

            if w > 0 || h > 0 {
                // Floated MSPACE: clamp to the viewport clip and test the
                // inverse-mapped quad with lasso semantics (twist-safe).
                if engine.tabManager.isFloatingModelSpace {
                    let isWindow = x >= interaction.rectSelectScreenStartX
                    let picked = engine.tabManager.floatingBoxSelect(
                        paperMinX: minX, paperMinY: minY,
                        paperMaxX: maxX, paperMaxY: maxY,
                        isWindow: isWindow)
                    switch interaction.cadRectSelectMode {
                    case .replace:
                        engine.tabManager.floatingSelection = picked
                    case .add:
                        engine.tabManager.floatingSelection.formUnion(picked)
                    case .subtract:
                        engine.tabManager.floatingSelection.subtract(picked)
                    }
                    return
                }

                let style: CADSelectionManager.RectSelectStyle =

                    (x >= interaction.rectSelectScreenStartX) ? .window : .crossing

                engine.cadSelection.selectInRect(

                    worldX: minX, worldY: minY,

                    worldW: w, worldH: h,

                    document: engine.document,

                    mode: interaction.cadRectSelectMode, style: style)

                if engine.commandProcessor.isSelectingObjects {

                    engine.commandProcessor.updateObjectSelectionPrompt()

                }

            }

            return

        }



        if engine.commandProcessor.activeCommand != nil {

            snapMgr.lockedSnap = nil

            if engine.commandProcessor.isSelectingObjects {

                let threshold = 8.0 / max(engine.camera.zoom, 0.001)

                if consumeHoverCycle(

                    worldX: wx, worldY: wy, threshold: threshold,

                    screenX: x, screenY: y, shiftHeld: shiftHeld) {

                    return

                }

                if SelectionCyclingSettings.showsList {

                    let hits = engine.cadSelection.allHitsAt(

                        worldX: wx, worldY: wy,

                        document: engine.document,

                        threshold: threshold,

                        simplifyComplexBlocks: engine.simplifyComplexBlocks)

                    if SelectionCyclingResolver.shouldOpenList(

                        hitCount: hits.count,

                        mode: SelectionCyclingSettings.value,

                        hasActiveCycle: engine.interaction.hasActiveHoverCycle) {

                        openSelectionList(

                            hits: hits, worldX: wx, worldY: wy,

                            screenX: x, screenY: y,

                            threshold: threshold,

                            shiftHeld: shiftHeld,

                            isSelectingObjects: true)

                        return

                    }

                }

                if engine.cadSelection.hitTest(

                    worldX: wx,

                    worldY: wy,

                    document: engine.document,

                    threshold: threshold,

                    simplifyComplexBlocks: engine.simplifyComplexBlocks

                ) != nil {

                    engine.commandProcessor.handleObjectSelectionClick(worldX: wx, worldY: wy)

                } else {

                    interaction.rectSelectActive = true

                    interaction.rectSelectScreenStartX = x

                    interaction.rectSelectStartX = wx

                    interaction.rectSelectStartY = wy

                    interaction.rectSelectCurrentX = wx

                    interaction.rectSelectCurrentY = wy

                    interaction.cadRectSelectMode = shiftHeld ? .subtract : .add

                    interaction.mouseDownScreenX = x

                    interaction.mouseDownScreenY = y

                }

                return

            }

            if let snap = snapMgr.currentSnapResult {

                engine.commandProcessor.handleCommandClick(worldX: snap.worldPos.x, worldY: snap.worldPos.y)

            } else {

                engine.commandProcessor.handleCommandClick(worldX: wx, worldY: wy)

            }

            return

        }



        // Route to active feature command (if any). Use snapped coords when available.

        if let featureCmd = engine.commandProcessor.activeFeatureCommand {

            let snapWX: Double

            let snapWY: Double

            if let snap = snapMgr.currentSnapResult {

                snapWX = snap.worldPos.x

                snapWY = snap.worldPos.y

            } else {

                snapWX = wx

                snapWY = wy

            }

            // Clear OTRACK tracking points on click (point placed).

            snapMgr.lockedSnap = nil

            engine.snap.snapTrackingEngine.clear()

            snapMgr.lastPolarResult = nil

            let result = featureCmd.handleMouseClick(worldX: snapWX, worldY: snapWY, engine: engine, processor: engine.commandProcessor)

            if result == .finished {

                snapMgr.currentSnapResult = nil

                engine.commandProcessor.finishFeatureCommand(engine: engine)

            }

            return

        }



        let cam = engine.camera.currentTransform(windowWidth: engine.windowWidth, windowHeight: engine.windowHeight)

        

        let testX: Float

        let testY: Float

        if let snap = snapMgr.currentSnapResult {

            let sp = EngineCameraManager.worldToScreen(worldX: snap.worldPos.x, worldY: snap.worldPos.y, cam: cam)

            testX = sp.x

            testY = sp.y

        } else {

            testX = x

            testY = y

        }

        

        if beginTableBoundaryDragIfNeeded(worldX: wx, worldY: wy) {

            return

        }



        // Floated MSPACE grip hit: enumerate model grips for the floating
        // selection, map model world -> paper -> screen, pick nearest.
        let floatingGripHit: CADSelectionManager.CadGripInfo? = {
            guard engine.tabManager.isFloatingModelSpace,
                  let ctx = engine.tabManager.editSpaceContext(),
                  let modelDoc = engine.tabManager.modelDocumentForFloatingEdit(),
                  !engine.tabManager.floatingSelection.isEmpty else { return nil }
            let grips = CADGripSystem.getAllGrips(
                document: modelDoc, cam: cam,
                simplifyComplexBlocks: engine.simplifyComplexBlocks,
                selectedHandles: engine.tabManager.floatingSelection,
                gripObjectLimit: engine.gripObjectMax)
            var best: CADSelectionManager.CadGripInfo? = nil
            var bestDist = Float.infinity
            for g in grips {
                let paper = ctx.modelToPaper.transformPoint(g.worldPos)
                let s = EngineCameraManager.worldToScreen(worldX: paper.x, worldY: paper.y, cam: cam)
                let dx = Double(s.x - testX)
                let dy = Double(s.y - testY)
                let dist = Float(sqrt(dx * dx + dy * dy))
                if dist <= 10.0 && dist < bestDist {
                    bestDist = dist
                    best = CADSelectionManager.CadGripInfo(
                        handle: g.handle, grip: g.grip,
                        screenPos: s,
                        worldPos: paper,
                        screenDirection: g.screenDirection)
                }
            }
            return best
        }()
        if let floatingHit = floatingGripHit {
            interaction.gripActive = true
            interaction.gripHandle = floatingHit.handle
            interaction.gripType = floatingHit.grip
            interaction.gripUndoSnapshot = engine.tabManager.modelDocumentForFloatingEdit()?.snapshot()
            interaction.dragLastWorldX = floatingHit.worldPos.x
            interaction.dragLastWorldY = floatingHit.worldPos.y
            interaction.dragTotalWorldX = 0
            interaction.dragTotalWorldY = 0
            interaction.gripDragAccumRotation = 0
            interaction.gripDragAccumScale = 1.0
            interaction.resetGripVertexEditMode()
            interaction.gripAppliedWorldPosition = floatingHit.worldPos
            interaction.gripStartWorldPosition = floatingHit.worldPos
            return
        }

        if let gripHit = engine.cadSelection.gripHitTest(

            screenX: testX, screenY: testY, document: engine.document, cam: cam,

            simplifyComplexBlocks: engine.simplifyComplexBlocks)

        {

            // A selected block reference carpets its area with one grip

            // per nested vertex/midpoint (584 on the screenshot INSERT).

            // In a genuine pile those grips must not preempt the

            // Selection list, or disambiguation is unreachable exactly

            // where objects overlap. Loose and special grips keep

            // priority; block-member grips still drag when the click

            // is unambiguous (single hit, cycling off, or mode 1).

            if isBlockMemberGrip(gripHit),

               SelectionCyclingSettings.showsList {

                let gripPileThreshold = 6.0 / engine.camera.zoom

                let gripPileHits = engine.cadSelection.allHitsAt(

                    worldX: wx, worldY: wy, document: engine.document,

                    threshold: gripPileThreshold,

                    simplifyComplexBlocks: engine.simplifyComplexBlocks)

                if SelectionCyclingResolver.shouldOpenListBeforeGrip(

                    isBlockMemberGrip: true,

                    hitCount: gripPileHits.count,

                    mode: SelectionCyclingSettings.value,

                    hasActiveCycle: interaction.hasActiveHoverCycle) {

                    openSelectionList(

                        hits: gripPileHits, worldX: wx, worldY: wy,

                        screenX: x, screenY: y,

                        threshold: gripPileThreshold,

                        shiftHeld: shiftHeld,

                        isSelectingObjects: false)

                    return

                }

            }

            interaction.gripActive = true

            interaction.gripHandle = gripHit.handle

            interaction.gripType = gripHit.grip

            interaction.gripUndoSnapshot = engine.document.snapshot()

            interaction.dragLastWorldX = gripHit.worldPos.x

            interaction.dragLastWorldY = gripHit.worldPos.y

            interaction.dragTotalWorldX = 0

            interaction.dragTotalWorldY = 0

            interaction.gripDragAccumRotation = 0

            interaction.gripDragAccumScale = 1.0

            interaction.resetGripVertexEditMode()

            interaction.gripAppliedWorldPosition = gripHit.worldPos

            interaction.gripStartWorldPosition = gripHit.worldPos



            if case .vertex(let entityHandle, let index) = gripHit.grip,

               index < 1000,

               let constraint = CADGripSystem.lengthenConstraint(

                    for: entityHandle,

                    vertexIndex: index,

                    document: engine.document) {

                interaction.gripLengthenAnchor = constraint.anchor

                interaction.gripLengthenAxis = constraint.axis

            }



            if case .rotation = gripHit.grip,

                let center = engine.cadSelection.collectiveCenter(document: engine.document)

            {

                interaction.dragStartAngle = atan2(wy - center.y, wx - center.x)

            }

            if case .corner = gripHit.grip,

                let center = engine.cadSelection.collectiveCenter(document: engine.document)

            {

                interaction.dragStartDistance = sqrt(

                    (wx - center.x) * (wx - center.x) + (wy - center.y) * (wy - center.y))

            }

            return

        }



        let idleThreshold = 6.0 / engine.camera.zoom

        // An armed Shift+Space cycle wins over the list, even in mode 2:

        // the user already chose which stacked entity they want.

        if consumeHoverCycle(

            worldX: wx, worldY: wy, threshold: idleThreshold,

            screenX: x, screenY: y, shiftHeld: shiftHeld) {

            return

        }

        if SelectionCyclingSettings.showsList {

            let pileHits = engine.cadSelection.allHitsAt(

                worldX: wx, worldY: wy, document: engine.document,

                threshold: idleThreshold,

                simplifyComplexBlocks: engine.simplifyComplexBlocks)

            if SelectionCyclingResolver.shouldOpenList(

                hitCount: pileHits.count,

                mode: SelectionCyclingSettings.value,

                hasActiveCycle: engine.interaction.hasActiveHoverCycle) {

                openSelectionList(

                    hits: pileHits, worldX: wx, worldY: wy,

                    screenX: x, screenY: y,

                    threshold: idleThreshold,

                    shiftHeld: shiftHeld,

                    isSelectingObjects: false)

                return

            }

        }



        // Floated MSPACE: point-pick the model document through the viewport.
        // Paper point outside the clip falls through to sheet handling so a
        // single click outside never strands the user; double-click outside
        // exits via the paper-space arm below.
        if engine.tabManager.isFloatingModelSpace,
           let ctx = engine.tabManager.editSpaceContext() {
            let insideClip = wx >= ctx.clipMinX && wx <= ctx.clipMaxX
                && wy >= ctx.clipMinY && wy <= ctx.clipMaxY
            if insideClip,
               let floatingHandle = engine.tabManager.floatingHitTest(
                paperX: wx, paperY: wy, paperThreshold: idleThreshold) {
                let now = SDL_GetTicks()
                let dx = abs(x - interaction.lastClickScreenX)
                let dy = abs(y - interaction.lastClickScreenY)
                let isDoubleClick = interaction.lastClickedHandle == floatingHandle
                    && (now - interaction.lastClickTime) < 400
                    && dx < 8 && dy < 8
                // Model-handle selection lives outside the sheet
                // SelectionState; shift toggles, plain click replaces.
                if shiftHeld {
                    if engine.tabManager.floatingSelection.contains(floatingHandle) {
                        engine.tabManager.floatingSelection.remove(floatingHandle)
                    } else {
                        engine.tabManager.floatingSelection.insert(floatingHandle)
                    }
                } else {
                    engine.tabManager.floatingSelection = [floatingHandle]
                }
                engine.tabManager.floatingHoverHandle = nil
                interaction.lastClickTime = now
                interaction.lastClickedHandle = floatingHandle
                interaction.lastClickScreenX = x
                interaction.lastClickScreenY = y
                _ = isDoubleClick
                return
            } else if insideClip {
                // Empty model click inside the clip arms box select so
                // press-drag and click-click window selection keep working
                // in MSPACE. The commit paths route to floatingBoxSelect;
                // replace mode clears on commit, so don't clear here.
                interaction.lastClickTime = SDL_GetTicks()
                interaction.lastClickedHandle = nil
                interaction.lastClickScreenX = x
                interaction.lastClickScreenY = y
                interaction.rectSelectActive = true
                interaction.rectSelectScreenStartX = x
                interaction.rectSelectStartX = wx
                interaction.rectSelectStartY = wy
                interaction.rectSelectCurrentX = wx
                interaction.rectSelectCurrentY = wy
                interaction.cadRectSelectMode = shiftHeld ? .subtract : .add
                interaction.mouseDownScreenX = x
                interaction.mouseDownScreenY = y
                return
            }
            // Outside the clip: fall through to sheet PSPACE handling.
        }

        let hitHandle = engine.cadSelection.hitTest(

            worldX: wx, worldY: wy, document: engine.document,

            threshold: idleThreshold,

            simplifyComplexBlocks: engine.simplifyComplexBlocks)



        if let handle = hitHandle {

            let now = SDL_GetTicks()

            let dx = abs(x - interaction.lastClickScreenX)

            let dy = abs(y - interaction.lastClickScreenY)

            let isDoubleClick = interaction.lastClickedHandle == handle

                && (now - interaction.lastClickTime) < 400

                && dx < 8

                && dy < 8

            applyIdlePick(

                handle: handle, worldX: wx, worldY: wy,

                screenX: x, screenY: y,

                shiftHeld: shiftHeld, isDoubleClick: isDoubleClick)

            return

        }



        // Paper space: double-click toggles floating model space. The
        // second empty click must see the first click's timing, so the
        // empty-paper arm records `now` instead of clearing the timer
        // (entity double-clicks stay safe: they compare the handle).
        let nowTicks = SDL_GetTicks()

        let vpDoubleClick = interaction.lastClickTime != 0

            && (nowTicks - interaction.lastClickTime) < 400

            && abs(x - interaction.lastClickScreenX) < 8

            && abs(y - interaction.lastClickScreenY) < 8

        interaction.lastClickTime = nowTicks

        interaction.lastClickedHandle = nil

        interaction.lastClickScreenX = x

        interaction.lastClickScreenY = y



        // Paper space: a click that hits no entity may still land inside a

        // floating viewport frame. Record the pick (default viewport for

        // ZOOM XP / CHSPACE) and report it once per change; rect-select

        // still arms below exactly as before.

        if engine.tabManager.isPaperSpace {
            // Single-click viewport selection is border/corner-only so
            // interior clicks stay free for sheet geometry (callouts,
            // leaders, notes). Double-click entry still uses the interior
            // test below.
            let borderTolerance = 8.0 / max(engine.camera.zoom, 0.001)
            let previous = engine.tabManager.activeViewport()?.id
            let borderPicked = engine.tabManager.selectViewportBorder(
                atPaperPoint: wx, wy, tolerance: borderTolerance)
            if let borderPicked, borderPicked.id != previous {
                print("[CAD] Selected viewport \(borderPicked.detailDescription)")
            }
            // Border/corner press arms a viewport frame drag (PSPACE only,
            // no feature command running). Corners resize, edges move.
            // The drag activates past the press threshold; a plain click
            // keeps the border selection recorded above.
            if let frame = borderPicked,
               !vpDoubleClick,
               !engine.tabManager.isFloatingModelSpace,
               engine.commandProcessor.activeFeatureCommand == nil,
               engine.commandProcessor.activeCommand == nil {
                let rect = frame.paperRect
                let isCorner = engine.tabManager.isNearViewportCorner(
                    frame, x: wx, y: wy, tolerance: borderTolerance)
                let mode: EngineInteractionManager.ViewportFrameDragMode =
                    isCorner ? .resize : .move
                // Resize anchors at the opposite corner so the grabbed
                // corner tracks the cursor; move drags the whole frame.
                let anchorX: Double
                let anchorY: Double
                if isCorner {
                    let midX = (rect.minX + rect.maxX) * 0.5
                    let midY = (rect.minY + rect.maxY) * 0.5
                    anchorX = wx < midX ? rect.maxX : rect.minX
                    anchorY = wy < midY ? rect.maxY : rect.minY
                } else {
                    anchorX = (rect.minX + rect.maxX) * 0.5
                    anchorY = (rect.minY + rect.maxY) * 0.5
                }
                interaction.pendingViewportFrameDrag = EngineInteractionManager.ViewportFrameDragState(
                    viewportID: frame.id,
                    mode: mode,
                    startPaperX: wx,
                    startPaperY: wy,
                    origCenterX: (rect.minX + rect.maxX) * 0.5,
                    origCenterY: (rect.minY + rect.maxY) * 0.5,
                    origWidth: rect.maxX - rect.minX,
                    origHeight: rect.maxY - rect.minY,
                    anchorPaperX: anchorX,
                    anchorPaperY: anchorY,
                    undoSnapshot: engine.document.snapshot(),
                    sheetDoc: engine.document)
                interaction.mouseDownScreenX = x
                interaction.mouseDownScreenY = y
                interaction.dragLastScreenX = x
                interaction.dragLastScreenY = y
                return
            }
            if vpDoubleClick {
                let interiorPicked = engine.tabManager.selectViewport(atPaperPoint: wx, wy)
                if let interiorPicked, engine.tabManager.floatingViewportID != interiorPicked.id,
                   let id = engine.tabManager.enterFloatingModelSpace(id: interiorPicked.id) {
                    print("[CAD] MSPACE: floating model space in viewport \(id).")
                    return
                } else if interiorPicked == nil, engine.tabManager.isFloatingModelSpace {
                    engine.tabManager.exitFloatingModelSpace()
                    // Space-transition teardown: in-flight feature commands
                    // and floating handles must not survive PSPACE return.
                    engine.commandProcessor.finishFeatureCommand(engine: engine)
                    print("[CAD] PSPACE: paper space.")
                    return
                }
            }
        }



        interaction.rectSelectActive = true

        interaction.rectSelectScreenStartX = x

        interaction.rectSelectStartX = wx

        interaction.rectSelectStartY = wy

        interaction.rectSelectCurrentX = wx

        interaction.rectSelectCurrentY = wy

        interaction.cadRectSelectMode = shiftHeld ? .subtract : .add

        interaction.mouseDownScreenX = x

        interaction.mouseDownScreenY = y

        selectionDebug("DOWN x=\(x) y=\(y) branch=arm-box rectActive=true")

    }



    internal func handleToolMouseUp(x: Float, y: Float) {

        // Route releases to the active feature command first (mirrors

        // handleToolMouseDown): press-and-hold commands end their drag here.

        // .continue falls through to the default handling below; anything

        // else consumes the release.

        if let featureCmd = engine.commandProcessor.activeFeatureCommand {

            let (uwx, uwy) = engine.camera.screenToWorld(screenX: x, screenY: y, windowWidth: engine.windowWidth, windowHeight: engine.windowHeight)

            let upResult = featureCmd.handleMouseUp(worldX: uwx, worldY: uwy, engine: engine, processor: engine.commandProcessor)

            if upResult == .finished {

                engine.commandProcessor.finishFeatureCommand(engine: engine)

                return

            }

            if upResult == .handled || upResult == .consumed {

                return

            }

        }

        let interaction = engine.interaction

        // Viewport frame drag commit: exactly one undo step when the frame
        // moved; a plain border click keeps the selection and clears state.
        if interaction.viewportFrameDrag != nil || interaction.pendingViewportFrameDrag != nil {
            if let frameDrag = interaction.viewportFrameDrag, frameDrag.moved {
                frameDrag.sheetDoc.pushUndo(frameDrag.undoSnapshot)
                frameDrag.sheetDoc.markEdited(regenerate: true)
            }
            interaction.viewportFrameDrag = nil
            interaction.pendingViewportFrameDrag = nil
            engine.snap.currentSnapResult = nil
            return
        }

        // The release of the press that opened the Selection list is

        // consumed: opening the list never starts a drag or commits anything.

        if interaction.pickerOpenedOnMouseDown {

            interaction.pickerOpenedOnMouseDown = false

            return

        }

        if interaction.lassoActive {

            // Press-and-drag release: commit the freeform lasso polygon —

            // unless the whole path fits in a tiny bbox, which was a slipping

            // click (trackpad / HiDPI), not a deliberate drag. In that case

            // the box stays armed at the original corner (click semantics).

            let points = interaction.lassoPointsWorld

            interaction.lassoActive = false

            interaction.lassoPointsWorld.removeAll()

            var isDeliberateDrag = false

            if points.count >= 3 {

                let (minX, minY, maxX, maxY) = CADLassoSelect.boundingBox(points)

                let extentDevicePx = hypot(maxX - minX, maxY - minY) * engine.camera.zoom

                let intentDevicePx = 24.0 * Double(max(engine.currentDpiScale, 1.0))

                isDeliberateDrag = extentDevicePx > intentDevicePx

                selectionDebug("UP-LASSO pts=\(points.count) extentPx=\(extentDevicePx) intentPx=\(intentDevicePx) deliberate=\(isDeliberateDrag)")

            }

            if isDeliberateDrag {

                interaction.rectSelectActive = false

                interaction.rectSelectPreviewHandles.removeAll()

                let style = CADSelectionManager.styleForDrag(

                    startScreenX: interaction.lassoScreenStartX, currentScreenX: x)

                engine.cadSelection.selectInPolygon(

                    worldPoints: points,

                    document: engine.document,

                    mode: interaction.cadRectSelectMode, style: style)

                if engine.commandProcessor.isSelectingObjects {

                    engine.commandProcessor.updateObjectSelectionPrompt()

                }

            }

            return

        }

        if interaction.rectSelectActive, !interaction.dragActive, !interaction.gripActive {

            let dx = x - interaction.mouseDownScreenX

            let dy = y - interaction.mouseDownScreenY

            let dist = hypot(dx, dy)

            // Threshold is in logical pixels; event coords are device pixels

            // (2x on a 200%-scaled display), so scale it before comparing.

            let threshPx = interaction.pressDragThresholdPixels * max(engine.currentDpiScale, 1.0)

            if !interaction.allowPressAndDragLasso && dist > threshPx {

                // Press-drag release with lasso disabled (rectangle-drag mode):

                // commit the rectangle. With lasso enabled a release never

                // commits a rectangle by itself — only a formed lasso (>= 3

                // points, handled above) commits — so a click that slips a

                // few pixels between press and release still ARMS the first

                // corner instead of committing a tiny box and disarming.

                selectionDebug("UP x=\(x) y=\(y) dist=\(dist) threshPx=\(threshPx) branch=commit-drag")

                interaction.rectSelectActive = false

                interaction.rectSelectPreviewHandles.removeAll()

                let (releaseWX, releaseWY) = engine.camera.screenToWorld(screenX: x, screenY: y, windowWidth: engine.windowWidth, windowHeight: engine.windowHeight)

                if let commit = CADRectSelect.commitRect(

                    startX: interaction.rectSelectStartX, startY: interaction.rectSelectStartY,

                    currentX: releaseWX, currentY: releaseWY,

                    screenStartX: interaction.rectSelectScreenStartX, screenX: x) {

                    // Floated MSPACE: clamp to the viewport clip and test
                    // the inverse-mapped quad (twist-safe).
                    if engine.tabManager.isFloatingModelSpace {
                        let isWindow = commit.style == .window
                        let picked = engine.tabManager.floatingBoxSelect(
                            paperMinX: commit.minX, paperMinY: commit.minY,
                            paperMaxX: commit.minX + commit.worldW,
                            paperMaxY: commit.minY + commit.worldH,
                            isWindow: isWindow)
                        switch interaction.cadRectSelectMode {
                        case .replace:
                            engine.tabManager.floatingSelection = picked
                        case .add:
                            engine.tabManager.floatingSelection.formUnion(picked)
                        case .subtract:
                            engine.tabManager.floatingSelection.subtract(picked)
                        }
                    } else {
                        engine.cadSelection.selectInRect(

                            worldX: commit.minX,

                            worldY: commit.minY,

                            worldW: commit.worldW,

                            worldH: commit.worldH,

                            document: engine.document,

                            mode: interaction.cadRectSelectMode,

                            style: commit.style)

                        if engine.commandProcessor.isSelectingObjects {

                            engine.commandProcessor.updateObjectSelectionPrompt()

                        }
                    }

                }

            } else {

                selectionDebug("UP x=\(x) y=\(y) dist=\(dist) threshPx=\(threshPx) branch=keep-armed")

            }

            // Otherwise this was a click: keep the box active so the next

            // click sets the opposite corner (click-move-click).

            return

        }

        if let tableDrag = interaction.tableBoundaryDrag {

            if tableDrag.moved {

                engine.document.pushUndo(tableDrag.undoSnapshot)

                engine.document.invalidateEntityGrid()

                engine.document.markEdited(regenerate: true)

                engine.tabManager.markActiveDirty()

            }

            interaction.tableBoundaryDrag = nil

            interaction.hoveredTableBoundary = nil

            return

        }

        if interaction.gripActive {

            let moved = interaction.dragTotalWorldX != 0 || interaction.dragTotalWorldY != 0

            switch interaction.gripType {

            case .vertex(let entityHandle, let index):

                if RevCloudGripIndex.vertexIndex(from: index) != nil {

                    engine.document.invalidateEntityGrid()

                    engine.geometryManager.buildSpatialGridIfNeeded()

                } else if CADLeaderGripIndex.target(for: index) != nil {

                    engine.document.invalidateEntityGrid()

                    engine.geometryManager.buildSpatialGridIfNeeded()

                } else if index < 1000 {

                    engine.cadBridge.vertexEditor.endVertexDirectEdit(

                        handle: entityHandle, vertexIndex: index)

                    engine.document.invalidateEntityGrid()

                    engine.geometryManager.buildSpatialGridIfNeeded()

                }

            case .midpoint(let entityHandle, let aIndex, let bIndex):

                if RevCloudGripIndex.vertexIndex(from: aIndex) == nil

                    || RevCloudGripIndex.vertexIndex(from: bIndex) == nil {

                    engine.cadBridge.vertexEditor.endVertexDirectEdit(

                        handle: entityHandle, vertexIndex: aIndex)

                    engine.cadBridge.vertexEditor.endVertexDirectEdit(

                        handle: entityHandle, vertexIndex: bIndex)

                }

                engine.document.invalidateEntityGrid()

                engine.geometryManager.buildSpatialGridIfNeeded()

            default:

                break

            }

            if moved, let snapshot = interaction.gripUndoSnapshot {
                // Floated grip commit: single undo on the model document,
                // then reproject and prune the floating pile.
                if engine.tabManager.isFloatingModelSpace,
                   let modelDoc = engine.tabManager.modelDocumentForFloatingEdit() {
                    modelDoc.pushUndo(snapshot)
                    modelDoc.markEdited(regenerate: true)
                    engine.tabManager.refreshActiveSheetProjections()
                    engine.tabManager.markActiveSheetProjected()
                    engine.tabManager.pruneFloatingSelection()
                } else {
                    engine.document.pushUndo(snapshot)
                    if let handle = interaction.gripHandle {
                        interaction.pendingPreviewHandles = [handle]
                        interaction.pendingPreviewIsBulkDrag = false
                    }
                    engine.document.markEdited(regenerate: true)
                }
            }

            interaction.cachedGripGeneration = -1

            interaction.gripActive = false

            interaction.gripHandle = nil

            interaction.gripUndoSnapshot = nil

            interaction.gripStartWorldPosition = nil

            interaction.resetGripVertexEditMode()

            

            engine.snap.currentSnapResult = nil

            engine.snap.snapTrackingEngine.clear()

            engine.snap.lastPolarResult = nil

        }

        if interaction.dragActive {
            let moved = interaction.dragTotalWorldX != 0 || interaction.dragTotalWorldY != 0
            interaction.dragActive = false
            // Floated MSPACE: commit the live model move, reproject, and keep
            // the floating handles for continued editing.
            if engine.tabManager.isFloatingModelSpace,
               let modelDoc = engine.tabManager.modelDocumentForFloatingEdit(),
               !engine.tabManager.floatingSelection.isEmpty, moved {
                if let snapshot = interaction.dragUndoSnapshot {
                    modelDoc.pushUndo(snapshot)
                } else {
                    modelDoc.pushUndo()
                }
                modelDoc.markEdited(regenerate: true)
                engine.tabManager.refreshActiveSheetProjections()
                engine.tabManager.markActiveSheetProjected()
                engine.tabManager.pruneFloatingSelection()
            } else if engine.cadSelection.hasSelection && moved {
                // Push the pre-drag snapshot captured when dragActive first became true.
                // The live transform mutations are already applied; this records the
                // original state so a single undo restores the entities to where they
                // were before the drag started.
                if let snapshot = interaction.dragUndoSnapshot {
                    engine.document.pushUndo(snapshot)
                } else {
                    engine.document.pushUndo()
                }
                interaction.pendingPreviewHandles = engine.cadSelection.selectedHandles
                interaction.pendingPreviewIsBulkDrag = true
                engine.document.markEdited(regenerate: true)
            }

            interaction.dragUndoSnapshot = nil

            

            engine.snap.currentSnapResult = nil

            engine.snap.snapTrackingEngine.clear()

            engine.snap.lastPolarResult = nil

        }

    }



    /// Advances the Selection Cycling hover pile (Shift+Space). Returns true

    /// when a cycle step ran and the key press is consumed.

    func cycleSelectionAtHover() -> Bool {

        hoverCoordinator.advanceCycle()

    }



    /// Discards an in-progress lasso path without changing the selection.

    internal func cancelLassoSelection() {

        engine.interaction.lassoActive = false

        engine.interaction.lassoPointsWorld.removeAll()

        engine.interaction.rectSelectPreviewHandles.removeAll()

    }



    /// Appends the cursor to the lasso path (decimated to ~2 device-px steps).

    private func appendLassoPoint(worldX wx: Double, worldY wy: Double, screenX x: Float, screenY y: Float) {

        let interaction = engine.interaction

        let dx = x - interaction.lassoLastScreenX

        let dy = y - interaction.lassoLastScreenY

        if hypot(dx, dy) >= 2 {

            interaction.lassoPointsWorld.append(Vector3(x: wx, y: wy, z: 0))

            interaction.lassoLastScreenX = x

            interaction.lassoLastScreenY = y

        }

    }



    internal func handleToolMouseMotion(x: Float, y: Float) {

        let interaction = engine.interaction

        let (wx, wy) = engine.camera.screenToWorld(screenX: x, screenY: y, windowWidth: engine.windowWidth, windowHeight: engine.windowHeight)

        let isLeftDown = (engine.io != nil) ? engine.io.pointee.MouseDown.0 : false



        // Heal state if SDL missed a mouse up event (e.g., releasing outside window)

        if (interaction.dragActive || interaction.gripActive || interaction.lassoActive || interaction.tableBoundaryDrag != nil || interaction.viewportFrameDrag != nil || interaction.pendingViewportFrameDrag != nil) && !isLeftDown {

            handleToolMouseUp(x: x, y: y)

        }

        // Viewport frame drag: activate past threshold, live-update the
        // stored definition without pushing undo per move.
        if engine.tabManager.isPaperSpace,
           !engine.tabManager.isFloatingModelSpace {
            if interaction.viewportFrameDrag == nil,
               var pending = interaction.pendingViewportFrameDrag, isLeftDown {
                let threshPx = interaction.pressDragThresholdPixels * max(engine.currentDpiScale, 1.0)
                if hypot(x - interaction.mouseDownScreenX, y - interaction.mouseDownScreenY) > threshPx {
                    pending.moved = true
                    interaction.viewportFrameDrag = pending
                    interaction.pendingViewportFrameDrag = nil
                }
            }
            if var frameDrag = interaction.viewportFrameDrag, isLeftDown {
                let dx = wx - frameDrag.startPaperX
                let dy = wy - frameDrag.startPaperY
                if abs(dx) > 1e-9 || abs(dy) > 1e-9 { frameDrag.moved = true }
                switch frameDrag.mode {
                case .move:
                    engine.tabManager.updateViewportFrameLive(
                        id: frameDrag.viewportID,
                        paperCenter: (x: frameDrag.origCenterX + dx,
                                      y: frameDrag.origCenterY + dy))
                case .resize:
                    // Corner drag anchored at the opposite corner: the
                    // grabbed corner tracks the cursor exactly.
                    let newMinX = min(frameDrag.anchorPaperX, wx)
                    let newMaxX = max(frameDrag.anchorPaperX, wx)
                    let newMinY = min(frameDrag.anchorPaperY, wy)
                    let newMaxY = max(frameDrag.anchorPaperY, wy)
                    let newW = max(newMaxX - newMinX, 1e-6)
                    let newH = max(newMaxY - newMinY, 1e-6)
                    let newCX = (newMinX + newMaxX) * 0.5
                    let newCY = (newMinY + newMaxY) * 0.5
                    engine.tabManager.updateViewportFrameLive(
                        id: frameDrag.viewportID,
                        paperCenter: (x: newCX, y: newCY),
                        paperSize: (width: newW, height: newH))
                }
                interaction.viewportFrameDrag = frameDrag
                return
            }
        }



        if var tableDrag = interaction.tableBoundaryDrag,

           let entity = engine.document.entity(for: tableDrag.handle) {

            let localPoint = entity.transform.inverse().transformPoint(Vector3(x: wx, y: wy, z: 0))

            let delta = localPoint - tableDrag.startLocalPoint

            DataTableEditor.applyBoundaryResize(

                handle: tableDrag.handle,

                boundary: tableDrag.boundary,

                originalData: tableDrag.originalData,

                deltaLocal: delta,

                engine: engine,

                live: true)

            tableDrag.moved = tableDrag.moved || abs(delta.x) > 1e-9 || abs(delta.y) > 1e-9

            interaction.tableBoundaryDrag = tableDrag

            return

        }



        computeSnap(worldX: wx, worldY: wy)

        let snapWX = engine.snap.currentSnapResult?.worldPos.x ?? wx

        let snapWY = engine.snap.currentSnapResult?.worldPos.y ?? wy



        if engine.commandProcessor.activeCommand != nil {

            if !engine.commandProcessor.isSelectingObjects {

                if let snap = engine.snap.currentSnapResult {

                    engine.commandProcessor.handleCommandMotion(worldX: snap.worldPos.x, worldY: snap.worldPos.y)

                } else {

                    engine.commandProcessor.handleCommandMotion(worldX: wx, worldY: wy)

                }

            }

        }



        if interaction.dragActive {
            let dx = snapWX - interaction.dragLastWorldX
            let dy = snapWY - interaction.dragLastWorldY
            interaction.dragLastWorldX = snapWX
            interaction.dragLastWorldY = snapWY
            interaction.dragTotalWorldX += dx
            interaction.dragTotalWorldY += dy
            // Floated MSPACE: drag moves model entities by the inverse-mapped
            // delta so a paper drag tracks the viewport scale/twist.
            if engine.tabManager.isFloatingModelSpace,
               let modelDoc = engine.tabManager.modelDocumentForFloatingEdit(),
               let modelDelta = engine.tabManager.paperDeltaToModelDelta(dx: dx, dy: dy),
               !engine.tabManager.floatingSelection.isEmpty {
                modelDoc.moveEntitiesLive(
                    handles: modelDoc.centerLinkedHandles(following: engine.tabManager.floatingSelection),
                    by: Vector3(x: modelDelta.dx, y: modelDelta.dy, z: 0))
                return
            }
            if engine.cadSelection.hasSelection {
                engine.cadSelection.moveAllSelectedLive(by: Vector3(x: dx, y: dy, z: 0), document: engine.document)
            }
            return
        }



        if interaction.gripActive {
            var dx = snapWX - interaction.dragLastWorldX
            var dy = snapWY - interaction.dragLastWorldY
            interaction.dragLastWorldX = snapWX
            interaction.dragLastWorldY = snapWY
            // Floated MSPACE grip mapping: paper cursor/delta -> model.
            // Document operations below must use `gripDoc`/`gSnap`/`gDelta`
            // so vertex, dimension, leader, array, rotate, scale, and move
            // drags all edit the model document.
            let floatingGrip = engine.tabManager.isFloatingModelSpace
            let gripDoc: CADDocument = {
                if floatingGrip,
                   let modelDoc = engine.tabManager.modelDocumentForFloatingEdit() {
                    return modelDoc
                }
                return engine.document
            }()
            let gSnap: (x: Double, y: Double) = {
                if floatingGrip,
                   let m = engine.tabManager.paperToModelPoint(paperX: snapWX, paperY: snapWY) {
                    return m
                }
                return (snapWX, snapWY)
            }()
            let gDelta: (dx: Double, dy: Double) = {
                if floatingGrip,
                   let m = engine.tabManager.paperDeltaToModelDelta(dx: dx, dy: dy) {
                    return m
                }
                return (dx, dy)
            }()



            if case .vertex(_, let index) = interaction.gripType,

               index < 1000,

               let previous = interaction.gripAppliedWorldPosition {

                var target = Vector3(x: snapWX, y: snapWY, z: previous.z)



                if interaction.gripVertexEditMode == .lengthen,

                   let anchor = interaction.gripLengthenAnchor,

                   let axis = interaction.gripLengthenAxis {

                    let cursorFromAnchor = Vector3(

                        x: snapWX - anchor.x,

                        y: snapWY - anchor.y,

                        z: 0)

                    let distanceAlongAxis = cursorFromAnchor.x * axis.x

                        + cursorFromAnchor.y * axis.y

                    target = Vector3(

                        x: anchor.x + axis.x * distanceAlongAxis,

                        y: anchor.y + axis.y * distanceAlongAxis,

                        z: previous.z)

                }



                dx = target.x - previous.x

                dy = target.y - previous.y

                interaction.gripAppliedWorldPosition = target

            }



            interaction.dragTotalWorldX += dx

            interaction.dragTotalWorldY += dy



            // ── Dimension grip drag: update metadata and regenerate block geometry ──

            if case .vertex(let entityHandle, let index) = interaction.gripType,

               index >= 1000, index <= 1002,

               let entity = gripDoc.entity(for: entityHandle),

               let box = entity.dimensionMetadata,

               let bid = entity.blockID {

                var metadata = box.value

                let worldPos: Vector3

                if engine.snap.currentSnapResult != nil {

                    worldPos = Vector3(x: gSnap.x, y: gSnap.y, z: 0)

                } else if floatingGrip,
                          let m = engine.tabManager.paperToModelPoint(
                            paperX: interaction.dragLastWorldX,
                            paperY: interaction.dragLastWorldY) {
                    worldPos = Vector3(x: m.x, y: m.y, z: 0)

                } else {

                    worldPos = Vector3(

                        x: interaction.dragLastWorldX,

                        y: interaction.dragLastWorldY, z: 0)

                }

                let newPos = entity.transform.inverse().transformPoint(worldPos)

                switch index {

                case 1000: metadata.defPoint = newPos       // dimension line position

                case 1001: metadata.defPoint2 = newPos       // first extension line origin

                case 1002: metadata.defPoint3 = newPos       // second extension line origin

                default: break

                }

                // Update text midpoint for linear/aligned dimensions

                if case .linearOrRotated = metadata.type, let p2 = metadata.defPoint3 {

                    let dimStart: Vector3, dimEnd: Vector3

                    let midX = (metadata.defPoint2.x + p2.x) / 2.0

                    let midY = (metadata.defPoint2.y + p2.y) / 2.0

                    let distX = abs(metadata.defPoint.x - midX)

                    let distY = abs(metadata.defPoint.y - midY)

                    if distY > distX {

                        dimStart = Vector3(x: metadata.defPoint2.x, y: metadata.defPoint.y, z: 0)

                        dimEnd = Vector3(x: p2.x, y: metadata.defPoint.y, z: 0)

                    } else {

                        dimStart = Vector3(x: metadata.defPoint.x, y: metadata.defPoint2.y, z: 0)

                        dimEnd = Vector3(x: metadata.defPoint.x, y: p2.y, z: 0)

                    }

                    metadata.textMidpoint = Vector3(x: (dimStart.x + dimEnd.x) / 2.0, y: (dimStart.y + dimEnd.y) / 2.0, z: 0)

                } else if case .aligned = metadata.type, let p2 = metadata.defPoint3 {

                    let dir = Vector3(x: cos(metadata.rotationAngle), y: sin(metadata.rotationAngle), z: 0)

                    let perp = Vector3(x: -dir.y, y: dir.x, z: 0).normalized

                    let v = Vector3(x: metadata.defPoint.x - metadata.defPoint2.x, y: metadata.defPoint.y - metadata.defPoint2.y, z: 0)

                    let offset = v.x * perp.x + v.y * perp.y

                    let dimStart = Vector3(x: metadata.defPoint2.x + perp.x * offset, y: metadata.defPoint2.y + perp.y * offset, z: 0)

                    let dimEnd = Vector3(x: p2.x + perp.x * offset, y: p2.y + perp.y * offset, z: 0)

                    metadata.textMidpoint = Vector3(x: (dimStart.x + dimEnd.x) / 2.0, y: (dimStart.y + dimEnd.y) / 2.0, z: 0)

                } else if case .radius = metadata.type {

                    // arcPoint (defPoint2) moved — slide text along radial line from center

                    let center = metadata.defPoint

                    let dir = Vector3(x: metadata.defPoint2.x - center.x, y: metadata.defPoint2.y - center.y, z: 0).normalized

                    let dist = hypot(metadata.textMidpoint.x - center.x, metadata.textMidpoint.y - center.y)

                    metadata.textMidpoint = Vector3(x: center.x + dir.x * dist, y: center.y + dir.y * dist, z: 0)

                } else if case .diameter = metadata.type {

                    // Recompute direction from updated endpoints

                    let dir = Vector3(x: metadata.defPoint2.x - metadata.defPoint.x, y: metadata.defPoint2.y - metadata.defPoint.y, z: 0).normalized

                    let mid = Vector3(x: (metadata.defPoint.x + metadata.defPoint2.x) / 2.0, y: (metadata.defPoint.y + metadata.defPoint2.y) / 2.0, z: 0)

                    let dist = hypot(metadata.textMidpoint.x - mid.x, metadata.textMidpoint.y - mid.y)

                    metadata.textMidpoint = Vector3(x: mid.x + dir.x * dist, y: mid.y + dir.y * dist, z: 0)

                } else if case .arcLength = metadata.type, let center = metadata.defPoint4 {

                    // arc grip (defPoint) moved — change dimRadius, text follows proportionally

                    let newRadius = hypot(metadata.defPoint.x - center.x, metadata.defPoint.y - center.y)

                    // Compute text angle relative to center

                    let textAngle = atan2(metadata.textMidpoint.y - center.y, metadata.textMidpoint.x - center.x)

                    // Keep text at same angle but at new radius

                    metadata.textMidpoint = Vector3(x: center.x + cos(textAngle) * newRadius, y: center.y + sin(textAngle) * newRadius, z: 0)

                }

                // Recompute measurement

                if case .linearOrRotated = metadata.type, let p2 = metadata.defPoint3 {

                    metadata.measurement = hypot(metadata.defPoint2.x - p2.x, metadata.defPoint2.y - p2.y)

                } else if case .aligned = metadata.type, let p2 = metadata.defPoint3 {

                    metadata.measurement = hypot(metadata.defPoint2.x - p2.x, metadata.defPoint2.y - p2.y)

                } else if case .radius = metadata.type {

                    metadata.measurement = hypot(metadata.defPoint2.x - metadata.defPoint.x, metadata.defPoint2.y - metadata.defPoint.y)

                } else if case .diameter = metadata.type {

                    metadata.measurement = hypot(metadata.defPoint2.x - metadata.defPoint.x, metadata.defPoint2.y - metadata.defPoint.y)

                }

                // Regenerate dimension primitives

                let style = gripDoc.resolvedDimensionStyle(for: metadata)

                let color = DimensionPrimitives.resolvedColor(for: entity, in: gripDoc)

                let newPrimitives = DimensionPrimitives.generatePrimitives(for: metadata, style: style, color: color)

                gripDoc.updateBlockGeometryLive(handle: bid, geometry: newPrimitives)

                // Update entity metadata (live, no undo yet)

                var updatedEntity = entity

                updatedEntity.dimensionMetadata = CADDimensionMetadataBox(metadata)

                updatedEntity.localBoundingBox = gripDoc.block(for: bid)?.localBoundingBox ?? updatedEntity.localBoundingBox

                gripDoc.updateEntityLive(updatedEntity)

                return

            }



            // ── Dimension center grip drag: slide text along the dimension line ──

            if case .center = interaction.gripType,

               let gripHandle = interaction.gripHandle,

               let entity = gripDoc.entity(for: gripHandle),

               let box = entity.dimensionMetadata,

               let bid = entity.blockID {

                var metadata = box.value

                let worldCursor = Vector3(x: gSnap.x, y: gSnap.y, z: 0)

                let cursor = entity.transform.inverse().transformPoint(worldCursor)

                // Project cursor onto the dimension line axis so text stays on the line

                var constrainedTextMid = metadata.textMidpoint

                if case .linearOrRotated = metadata.type, let p2 = metadata.defPoint3 {

                    let midX = (metadata.defPoint2.x + p2.x) / 2.0

                    let midY = (metadata.defPoint2.y + p2.y) / 2.0

                    let isHorizontal = abs(metadata.defPoint.y - midY) > abs(metadata.defPoint.x - midX)

                    if isHorizontal {

                        // Horizontal dimension line — constrain Y, slide X

                        constrainedTextMid = Vector3(x: cursor.x, y: metadata.defPoint.y, z: 0)

                    } else {

                        // Vertical dimension line — constrain X, slide Y

                        constrainedTextMid = Vector3(x: metadata.defPoint.x, y: cursor.y, z: 0)

                    }

                } else if case .aligned = metadata.type, let p2 = metadata.defPoint3 {

                    // Project cursor onto the oblique dimension line axis

                    let dir = Vector3(x: p2.x - metadata.defPoint2.x, y: p2.y - metadata.defPoint2.y, z: 0).normalized

                    let perp = Vector3(x: -dir.y, y: dir.x, z: 0).normalized

                    // Current perpendicular offset from the line

                    let v = Vector3(x: metadata.textMidpoint.x - metadata.defPoint2.x, y: metadata.textMidpoint.y - metadata.defPoint2.y, z: 0)

                    let offset = v.x * perp.x + v.y * perp.y

                    // Project cursor onto the axis, then add the perpendicular offset

                    let cv = Vector3(x: cursor.x - metadata.defPoint2.x, y: cursor.y - metadata.defPoint2.y, z: 0)

                    let projT = cv.x * dir.x + cv.y * dir.y

                    constrainedTextMid = Vector3(

                        x: metadata.defPoint2.x + dir.x * projT + perp.x * offset,

                        y: metadata.defPoint2.y + dir.y * projT + perp.y * offset, z: 0)

                } else if case .radius = metadata.type {

                    // Constrain text along the radial line from center to arcPoint

                    let center = metadata.defPoint

                    let dir = Vector3(x: metadata.defPoint2.x - center.x, y: metadata.defPoint2.y - center.y, z: 0).normalized

                    let cv = Vector3(x: cursor.x - center.x, y: cursor.y - center.y, z: 0)

                    let projT = cv.x * dir.x + cv.y * dir.y

                    constrainedTextMid = Vector3(x: center.x + dir.x * projT, y: center.y + dir.y * projT, z: 0)

                } else if case .diameter = metadata.type {

                    // Constrain text along the diameter line direction

                    let dir = Vector3(x: metadata.defPoint2.x - metadata.defPoint.x, y: metadata.defPoint2.y - metadata.defPoint.y, z: 0).normalized

                    let mid = Vector3(x: (metadata.defPoint.x + metadata.defPoint2.x) / 2.0, y: (metadata.defPoint.y + metadata.defPoint2.y) / 2.0, z: 0)

                    let cv = Vector3(x: cursor.x - mid.x, y: cursor.y - mid.y, z: 0)

                    let projT = cv.x * dir.x + cv.y * dir.y

                    constrainedTextMid = Vector3(x: mid.x + dir.x * projT, y: mid.y + dir.y * projT, z: 0)

                } else if case .arcLength = metadata.type, let center = metadata.defPoint4 {

                    // Constrain text to slide along the arc at current dimRadius

                    let dimRadius = hypot(metadata.defPoint.x - center.x, metadata.defPoint.y - center.y)

                    let cursorAngle = atan2(cursor.y - center.y, cursor.x - center.x)

                    constrainedTextMid = Vector3(x: center.x + cos(cursorAngle) * dimRadius, y: center.y + sin(cursorAngle) * dimRadius, z: 0)

                }

                metadata.textMidpoint = constrainedTextMid

                let style = gripDoc.resolvedDimensionStyle(for: metadata)

                let color = DimensionPrimitives.resolvedColor(for: entity, in: gripDoc)

                let newPrimitives = DimensionPrimitives.generatePrimitives(for: metadata, style: style, color: color)

                gripDoc.updateBlockGeometryLive(handle: bid, geometry: newPrimitives)

                var updatedEntity = entity

                updatedEntity.dimensionMetadata = CADDimensionMetadataBox(metadata)

                gripDoc.updateEntityLive(updatedEntity)

                return

            }



            if applyRevisionCloudGripDrag(

                worldX: gSnap.x,

                worldY: gSnap.y,

                deltaX: gDelta.dx,

                deltaY: gDelta.dy) {

                return

            }



            if case .vertex(let entityHandle, let index) = interaction.gripType,

               let leaderTarget = CADLeaderGripIndex.target(for: index),

               let entity = gripDoc.entity(for: entityHandle),

               var leaderData = entity.leaderData?.value {

                let worldPoint = Vector3(x: gSnap.x, y: gSnap.y, z: 0)

                let localPoint = entity.transform.inverse().transformPoint(worldPoint)



                switch leaderTarget {

                case .content:

                    let delta = localPoint - leaderData.contentPosition

                    leaderData.contentPosition = localPoint

                    if let base = leaderData.contentBasePosition {

                        leaderData.contentBasePosition = base + delta

                    }

                    for branchIndex in leaderData.branches.indices {

                        guard let lastIndex = leaderData.branches[branchIndex].vertices.indices.last else {

                            continue

                        }

                        leaderData.branches[branchIndex].vertices[lastIndex] =

                            leaderData.branches[branchIndex].vertices[lastIndex] + delta

                    }



                case .vertex(let branchIndex, let vertexIndex):

                    guard leaderData.branches.indices.contains(branchIndex),

                          leaderData.branches[branchIndex].vertices.indices.contains(vertexIndex) else {

                        return

                    }

                    leaderData.branches[branchIndex].vertices[vertexIndex] = localPoint

                }



                var updatedEntity = entity

                updatedEntity.leaderData = CADLeaderDataBox(leaderData)

                updatedEntity = gripDoc.regeneratedLeaderEntity(updatedEntity)

                gripDoc.updateEntityLive(updatedEntity)

                interaction.gripAppliedWorldPosition = worldPoint

                return

            }



            if applyRectangularArrayGripDrag(worldX: gSnap.x, worldY: gSnap.y) {

                return

            }



            if case .vertex(let entityHandle, let index) = interaction.gripType {

                engine.cadBridge.moveVertexDirect(

                    handle: entityHandle,

                    vertexIndex: index,

                    by: (gDelta.dx, gDelta.dy),

                    in: engine.geometryManager,

                    document: gripDoc,

                    spriteManager: engine.spriteManager)

                return

            }



            if case .midpoint(let entityHandle, let aIndex, let bIndex) = interaction.gripType {

                engine.cadBridge.moveVertexDirect(

                    handle: entityHandle,

                    vertexIndex: aIndex,

                    by: (gDelta.dx, gDelta.dy),

                    in: engine.geometryManager,

                    document: gripDoc,

                    spriteManager: engine.spriteManager)

                engine.cadBridge.moveVertexDirect(

                    handle: entityHandle,

                    vertexIndex: bIndex,

                    by: (gDelta.dx, gDelta.dy),

                    in: engine.geometryManager,

                    document: gripDoc,

                    spriteManager: engine.spriteManager)

                return

            }

            // Floated center comes from the floating model pile; sheet
            // selection center would be empty/wrong while floated.
            let gripCenter: Vector3? = {
                if floatingGrip,
                   let modelDoc = engine.tabManager.modelDocumentForFloatingEdit() {
                    return modelDoc.collectiveCenter(for: engine.tabManager.floatingSelection)
                }
                return engine.cadSelection.collectiveCenter(document: engine.document)
            }()

            if let center = gripCenter {

                if interaction.gripType == .rotation {

                    let newAngle = atan2(gSnap.y - center.y, gSnap.x - center.x)

                    let da = newAngle - interaction.dragStartAngle

                    interaction.dragStartAngle = newAngle

                    interaction.gripDragAccumRotation += da

                    if floatingGrip,
                       let modelDoc = engine.tabManager.modelDocumentForFloatingEdit() {
                        modelDoc.rotateEntitiesLive(
                            handles: modelDoc.centerLinkedHandles(
                                following: engine.tabManager.floatingSelection),
                            around: center, angleDeltaRadians: da)
                    } else {
                        engine.cadSelection.rotateAllSelectedLive(around: center, angleDeltaRadians: da, document: engine.document)
                    }

                } else if case .corner = interaction.gripType {

                    let newDist = sqrt((gSnap.x - center.x)*(gSnap.x - center.x) + (gSnap.y - center.y)*(gSnap.y - center.y))

                    if interaction.dragStartDistance > 1e-9 {

                        let scaleFactor = newDist / interaction.dragStartDistance

                        interaction.dragStartDistance = newDist

                        interaction.gripDragAccumScale *= scaleFactor

                        if floatingGrip,
                           let modelDoc = engine.tabManager.modelDocumentForFloatingEdit() {
                            modelDoc.scaleEntitiesLive(
                                handles: engine.tabManager.floatingSelection,
                                around: center, factor: scaleFactor)
                        } else {
                            engine.cadSelection.scaleAllSelectedLive(around: center, factor: scaleFactor, document: engine.document)
                        }

                    }

                } else {

                    if floatingGrip,
                       let modelDoc = engine.tabManager.modelDocumentForFloatingEdit(),
                       let h = interaction.gripHandle {
                        modelDoc.moveEntitiesLive(
                            handles: [h], by: Vector3(x: gDelta.dx, y: gDelta.dy, z: 0))
                    } else {
                        engine.document.moveEntitiesLive(handles: [interaction.gripHandle!], by: Vector3(x: dx, y: dy, z: 0))
                    }

                }

            }

            return

        }



        if interaction.rectSelectActive {

            interaction.rectSelectCurrentX = wx

            interaction.rectSelectCurrentY = wy

            // Press-and-drag disambiguation: a press on empty space that moves

            // while held becomes a drag gesture, not a box corner.

            if !interaction.lassoActive && isLeftDown &&

               !interaction.dragActive && !interaction.gripActive {

                let mdx = x - interaction.mouseDownScreenX

                let mdy = y - interaction.mouseDownScreenY

                // Threshold is in logical pixels; event coords are device pixels.

                let threshPx = interaction.pressDragThresholdPixels * max(engine.currentDpiScale, 1.0)

                if hypot(mdx, mdy) > threshPx,

                   interaction.allowPressAndDragLasso {

                    // Convert the box corner into a freeform lasso path.

                    interaction.lassoActive = true

                    interaction.lassoScreenStartX = interaction.rectSelectScreenStartX

                    interaction.lassoPointsWorld = [

                        Vector3(x: interaction.rectSelectStartX, y: interaction.rectSelectStartY, z: 0),

                        Vector3(x: wx, y: wy, z: 0),

                    ]

                    interaction.lassoLastScreenX = x

                    interaction.lassoLastScreenY = y

                }

                // With lasso disabled the rectangle keeps rubber-banding and

                // is committed on release (see handleToolMouseUp).

            }

            if interaction.lassoActive {

                appendLassoPoint(worldX: wx, worldY: wy, screenX: x, screenY: y)

            }

            return

        }



        let shiftHeld = (engine.io != nil) ? engine.io.pointee.KeyShift : false



        if isLeftDown && !shiftHeld && engine.commandProcessor.activeCommand == nil && engine.commandProcessor.activeFeatureCommand == nil {

            let dx = abs(x - interaction.dragLastScreenX)

            let dy = abs(y - interaction.dragLastScreenY)

            if !interaction.dragActive && (dx > 3 || dy > 3) {
                // Floated MSPACE drag starts from the floating model pile.
                if engine.tabManager.isFloatingModelSpace,
                   let modelDoc = engine.tabManager.modelDocumentForFloatingEdit(),
                   !engine.tabManager.floatingSelection.isEmpty {
                    let paperThreshold = 6.0 / engine.camera.zoom
                    if let h = engine.tabManager.floatingHitTest(
                        paperX: wx, paperY: wy, paperThreshold: paperThreshold),
                       engine.tabManager.floatingSelection.contains(h) {
                        interaction.dragActive = true
                        interaction.dragUndoSnapshot = modelDoc.snapshot()
                        interaction.dragLastWorldX = wx
                        interaction.dragLastWorldY = wy
                        interaction.dragTotalWorldX = 0
                        interaction.dragTotalWorldY = 0
                    }
                } else if engine.cadSelection.hasSelection {
                    let hoverHandle = engine.cadSelection.hitTest(
                        worldX: wx, worldY: wy, document: engine.document,
                        threshold: 6.0 / engine.camera.zoom,
                        simplifyComplexBlocks: engine.simplifyComplexBlocks)
                    if let h = hoverHandle, engine.cadSelection.selectedHandles.contains(h) {
                        interaction.dragActive = true
                        interaction.dragUndoSnapshot = engine.document.snapshot()
                        interaction.dragLastWorldX = wx
                        interaction.dragLastWorldY = wy
                        interaction.dragTotalWorldX = 0
                        interaction.dragTotalWorldY = 0
                    }
                }
            }

        }



        interaction.dragLastScreenX = x

        interaction.dragLastScreenY = y

        updateHoveredTableBoundary(worldX: wx, worldY: wy)



        hoverCoordinator.update(

            worldX: wx,

            worldY: wy,

            screenX: x,

            screenY: y)



        if let featureCmd = engine.commandProcessor.activeFeatureCommand {

            featureCmd.handleMouseMotion(worldX: snapWX, worldY: snapWY, engine: engine, processor: engine.commandProcessor)

        }

    }



    private func isLeaderContentHit(

        entity: CADEntity,

        worldX: Double,

        worldY: Double

    ) -> Bool {

        guard let data = entity.leaderData?.value else { return false }

        let style = data.styleOverrides

            ?? engine.document.leaderStyle(named: data.styleName)

            ?? .standard

        let localPoint = entity.transform.inverse().transformPoint(

            Vector3(x: worldX, y: worldY, z: 0))

        let scale = entity.transform.scale

        let localTolerance = (8.0 / max(engine.camera.zoom, 0.001))

            / max(abs(scale.x), abs(scale.y), 0.001)

        return CADLeaderGeometry.contentHitTest(

            data: data,

            style: style,

            localPoint: localPoint,

            tolerance: localTolerance,

            blockResolver: { name in

                engine.document.allBlocks.first {

                    $0.name.caseInsensitiveCompare(name) == .orderedSame

                }

            })

    }



    private func beginTableBoundaryDragIfNeeded(worldX: Double, worldY: Double) -> Bool {

        let interaction = engine.interaction

        guard engine.commandProcessor.activeCommand == nil,

              engine.commandProcessor.activeFeatureCommand == nil,

              engine.cadSelection.selectedCount == 1,

              let handle = engine.cadSelection.lastSelectedHandle,

              engine.cadSelection.isSelected(handle),

              let entity = engine.document.entity(for: handle),

              let table = DataTableEditor.payload(in: entity) else { return false }



        let localPoint = entity.transform.inverse().transformPoint(Vector3(x: worldX, y: worldY, z: 0))

        let scale = entity.transform.scale

        let worldTolerance = 6.0 / max(engine.camera.zoom, 0.001)

        let toleranceX = worldTolerance / max(abs(scale.x), 0.001)

        let toleranceY = worldTolerance / max(abs(scale.y), 0.001)

        guard let boundary = DataTableTessellator.boundaryHitTest(

            data: table.data,

            origin: table.origin,

            localPoint: localPoint,

            toleranceX: toleranceX,

            toleranceY: toleranceY) else { return false }



        if interaction.tableCellEditorActive {

            DataTableEditor.commitCellEditing(engine: engine)

        }

        interaction.tableBoundaryDrag = EngineInteractionManager.DataTableBoundaryDragState(

            handle: handle,

            boundary: boundary,

            startLocalPoint: localPoint,

            originalData: table.data,

            undoSnapshot: engine.document.snapshot())

        interaction.hoveredTableBoundary = boundary

        return true

    }



    private func updateHoveredTableBoundary(worldX: Double, worldY: Double) {

        let interaction = engine.interaction

        guard interaction.tableBoundaryDrag == nil,

              engine.commandProcessor.activeCommand == nil,

              engine.commandProcessor.activeFeatureCommand == nil,

              engine.cadSelection.selectedCount == 1,

              let handle = engine.cadSelection.lastSelectedHandle,

              let entity = engine.document.entity(for: handle),

              let table = DataTableEditor.payload(in: entity) else {

            interaction.hoveredTableBoundary = nil

            return

        }

        let localPoint = entity.transform.inverse().transformPoint(Vector3(x: worldX, y: worldY, z: 0))

        let scale = entity.transform.scale

        let worldTolerance = 6.0 / max(engine.camera.zoom, 0.001)

        interaction.hoveredTableBoundary = DataTableTessellator.boundaryHitTest(

            data: table.data,

            origin: table.origin,

            localPoint: localPoint,

            toleranceX: worldTolerance / max(abs(scale.x), 0.001),

            toleranceY: worldTolerance / max(abs(scale.y), 0.001))

    }



    private func computeSnap(worldX: Double, worldY: Double) {

        // Full snap logic from Engine+Loop.swift, adapted to use engine.snap...

        let snapMgr = engine.snap

        let interaction = engine.interaction

        

        let shouldSnap = (engine.commandProcessor.activeFeatureCommand?.isSnappingEnabled ?? false)

            || (engine.commandProcessor.activeCommand == "MOVE" && !engine.commandProcessor.isSelectingObjects)

            || interaction.gripActive

            || (interaction.dragActive && engine.cadSelection.hasSelection)



        guard shouldSnap else {

            snapMgr.currentSnapResult = nil

            snapMgr.lastPolarResult = nil

            snapMgr.lockedSnap = nil

            engine.snap.snapTrackingEngine.clear()

            return

        }

        // Floated MSPACE: discrete object snap against the model document.
        // Paper cursor maps to model, the model threshold divides out the
        // viewport scale, and the hit maps back to paper so command previews
        // and the snap indicator stay in sheet space. Tracking/extension
        // passes stay paper-space for now (follow-up).
        if engine.tabManager.isFloatingModelSpace,
           let ctx = engine.tabManager.editSpaceContext(),
           let modelDoc = engine.tabManager.modelDocumentForFloatingEdit(),
           let model = engine.tabManager.paperToModelPoint(paperX: worldX, paperY: worldY) {
            let modelThreshold = snapMgr.snapAcquisitionThreshold(cameraZoom: engine.camera.zoom) / max(ctx.viewportScale, 1e-9)
            var candidates: [CADEntity] = []
            if let handles = modelDoc.entityHandlesInWorldRect(
                minX: model.x - modelThreshold, minY: model.y - modelThreshold,
                maxX: model.x + modelThreshold, maxY: model.y + modelThreshold) {
                for h in handles {
                    guard let e = modelDoc.entity(for: h),
                          !e.isViewportProjected,
                          let layer = modelDoc.layer(for: e.layerID),
                          LayerAccess.isSnappable(layer),
                          !modelDoc.isIsolatedHidden(e.handle) else { continue }
                    candidates.append(e)
                }
            } else {
                candidates = modelDoc.withEntities { $0.filter {
                    guard !$0.isViewportProjected,
                          let layer = modelDoc.layer(for: $0.layerID),
                          LayerAccess.isSnappable(layer),
                          !modelDoc.isIsolatedHidden($0.handle) else { return false }
                    guard let wbb = $0.worldBoundingBox else { return false }
                    return wbb.expanded(by: modelThreshold).contains(Vector3(x: model.x, y: model.y, z: 0))
                } }
            }
            if let hit = engine.snap.snapEngine.nearestSnap(
                worldX: model.x, worldY: model.y,
                entities: candidates,
                threshold: modelThreshold,
                resolveGeometry: { modelDoc.resolvedGeometry(for: $0) },
                spatialGrid: { modelDoc.spatialGrid(for: $0) }) {
                let paperPos = ctx.modelToPaper.transformPoint(hit.worldPos)
                snapMgr.currentSnapResult = SnapResult(
                    entityHandle: hit.entityHandle,
                    anchor: hit.anchor,
                    worldPos: paperPos)
                snapMgr.applyStickyLockIfNeeded(snapMgr.currentSnapResult!)
            } else {
                snapMgr.currentSnapResult = nil
            }
            snapMgr.lastPolarResult = nil
            snapMgr.lockedSnap = nil
            return
        }



        let acquireThreshold = snapMgr.snapAcquisitionThreshold(cameraZoom: engine.camera.zoom)

        let releaseThreshold = snapMgr.snapReleaseThreshold(cameraZoom: engine.camera.zoom)

        let ppwu = engine.camera.zoom

        let now = SDL_GetTicks()

        let cursorWorld = Vector3(x: worldX, y: worldY, z: 0)



        // F3 / OSNAP off: skip every entity snap query below, but keep

        // grid snap (F9) working — it has its own independent toggle.

        if !snapMgr.objectSnapEnabled {

            snapMgr.currentSnapResult = nil

            snapMgr.lastPolarResult = nil

            snapMgr.lockedSnap = nil

            if engine.snap.gridSnapEnabled {

                if let gridSnap = SnapEngine.nearestGridSnap(

                    worldX: worldX, worldY: worldY,

                    originX: engine.snap.gridOriginX, originY: engine.snap.gridOriginY,

                    spacing: engine.snap.snapSpacingX, spacingY: engine.snap.snapSpacingY,

                    threshold: acquireThreshold)

                {

                    snapMgr.currentSnapResult = gridSnap

                    snapMgr.applyStickyLockIfNeeded(gridSnap)

                }

            }

            return

        }



        snapMgr.currentSnapResult = nil

        snapMgr.lastPolarResult = nil

        // Grip-drag self-snap exclusion: a vertex/midpoint grip on a plain
        // polyline keeps its entity snappable (sibling vertices, non-incident
        // segments, self-crossings) while the dragged point and its incident
        // segments — which move with the cursor — are skipped inside
        // SnapEngine. Any other grip drag keeps the legacy whole-entity
        // exclusion via `surgicalExclusion == nil`.
        let surgicalExclusion: SnapSelfExclusion? = {
            guard interaction.gripActive, let gripHandle = interaction.gripHandle else { return nil }
            if case .surgical(let ex) = CADGripSystem.snapExclusion(
                for: interaction.gripType, gripHandle: gripHandle, document: engine.document) {
                return ex
            }
            return nil
        }()



        if let locked = snapMgr.lockedSnap {

            if let surgical = surgicalExclusion, SnapEngine.isExcludedSnap(locked, by: surgical) {

                snapMgr.lockedSnap = nil

            } else if !snapMgr.shouldStickyLock(locked) {

                snapMgr.lockedSnap = nil

            } else {

                let dx = worldX - locked.worldPos.x

                let dy = worldY - locked.worldPos.y

                let dist = sqrt(dx * dx + dy * dy)

                if dist <= releaseThreshold {

                    if snapMgr.objectSnapTrackingEnabled {

                        let wiggleWorld = snapMgr.hoverWigglePixels / max(ppwu, 0.001)

                        let otrackInc = snapMgr.polarTrackingEnabled ? snapMgr.polarAngleIncrement : 90.0

                        _ = engine.snap.snapTrackingEngine.update(

                            currentSnap: locked,

                            cursorWorld: cursorWorld,

                            polarIncrementDeg: otrackInc,

                            snapThresholdWorld: acquireThreshold,

                            wiggleThresholdWorld: wiggleWorld,

                            nowTicks: now)

                    }



                    snapMgr.currentSnapResult = locked

                    return

                }

                snapMgr.lockedSnap = nil

            }

        }



        var visibleEntities: [CADEntity]

        if let gridHandles = engine.document.entityHandlesInWorldRect(

            minX: worldX - acquireThreshold,

            minY: worldY - acquireThreshold,

            maxX: worldX + acquireThreshold,

            maxY: worldY + acquireThreshold

        ) {

            visibleEntities = gridHandles.compactMap { handle in

                if interaction.gripActive, let gripHandle = interaction.gripHandle, handle == gripHandle {
                    // Surgical self-snap keeps the edited polyline as a
                    // candidate; whole-entity exclusions still drop it here.
                    guard surgicalExclusion != nil else { return nil }
                }

                if interaction.dragActive, engine.cadSelection.selectedHandles.contains(handle) { return nil }

                guard let entity = engine.document.entity(for: handle) else { return nil }

                // Projected viewport copies carry paper-space positions, so
                // they stay valid snap candidates in PSPACE (AutoCAD LT
                // snaps to model geometry shown through viewports, e.g. for
                // paper-space dimensioning). Selection/erase still skip
                // them; only snap reads them here.
                guard let layer = engine.document.layer(for: entity.layerID), LayerAccess.isSnappable(layer) else { return nil }

                guard !engine.document.isIsolatedHidden(entity.handle) else { return nil }

                return entity

            }

            // The entity spatial index is frozen during live grip drags, so a
            // vertex pulled outside its drag-start cell is invisible to the
            // rect query above. Union the edited entity explicitly — its live
            // bounding box (updated per mousemove) already contains the cursor.
            if let surgical = surgicalExclusion,
               !visibleEntities.contains(where: { $0.handle == surgical.entityHandle }),
               let gripEntity = engine.document.entity(for: surgical.entityHandle),
               let layer = engine.document.layer(for: gripEntity.layerID),
               LayerAccess.isSnappable(layer),
               !engine.document.isIsolatedHidden(gripEntity.handle) {
                visibleEntities.append(gripEntity)
            }

        } else {

            visibleEntities = engine.document.withEntities { $0.filter { entity in
                if interaction.gripActive, let gripHandle = interaction.gripHandle, entity.handle == gripHandle {
                    return surgicalExclusion != nil
                }

                if interaction.dragActive, engine.cadSelection.selectedHandles.contains(entity.handle) { return false }

                guard !engine.document.isIsolatedHidden(entity.handle) else { return false }

                guard let layer = engine.document.layer(for: entity.layerID) else { return false }

                return LayerAccess.isSnappable(layer)

            } }

        }



        // Per-mousemove memo: every snap pass in this call shares one

        // resolution per candidate entity (geometry + visibility + block

        // grid) instead of re-resolving through document locks per pass.

        // `primitiveVisibility` alone allocates a per-primitive array, so

        // this also removes one allocation per entity per fallback pass.

        var memoCache: [UUID: (geometry: [CADPrimitive]?, visibility: [Bool]?, grid: CADBlockSpatialGrid?)] = [:]

        func memoResolved(for entity: CADEntity) -> (geometry: [CADPrimitive]?, visibility: [Bool]?, grid: CADBlockSpatialGrid?) {

            if let cached = memoCache[entity.handle] { return cached }

            let resolved = (

                geometry: engine.document.resolvedGeometry(for: entity),

                visibility: engine.document.primitiveVisibility(for: entity),

                grid: engine.document.spatialGrid(for: entity))

            memoCache[entity.handle] = resolved

            return resolved

        }



        let discreteAnchorSnap = engine.snap.snapEngine.nearestSnap(

            worldX: worldX, worldY: worldY,

            entities: Array(visibleEntities),

            threshold: acquireThreshold,

            resolveGeometry: { entity in memoResolved(for: entity).geometry },

            primitiveVisibility: { entity in memoResolved(for: entity).visibility },

            spatialGrid: { entity in memoResolved(for: entity).grid },

            extensionSnapEnabled: snapMgr.extensionSnapEnabled,

            extensionThresholdPx: 12.0,

            pixelsPerWorldUnit: ppwu,

            gridSnapEnabled: false,

            nearestOnCurveOverride: false,

            selfExclusion: surgicalExclusion)



        if snapMgr.objectSnapTrackingEnabled {

            let otrackInc = snapMgr.polarTrackingEnabled ? snapMgr.polarAngleIncrement : 90.0

            let wiggleWorld = snapMgr.hoverWigglePixels / max(ppwu, 0.001)

            let otrackResult = engine.snap.snapTrackingEngine.update(

                currentSnap: discreteAnchorSnap,

                cursorWorld: cursorWorld,

                polarIncrementDeg: otrackInc,

                snapThresholdWorld: acquireThreshold,

                wiggleThresholdWorld: wiggleWorld,

                nowTicks: now)



            // Ortho constraint: hard-lock cursor to the SNAPANG-rotated axes.

            // Runs here (after OTRACK, before wide extension snap) but only when no entity

            // anchor snap is within the narrow acquisition threshold. Entity snap points

            // (endpoints, midpoints, centers, etc.) take priority over ortho constraints.

            if snapMgr.orthoEnabled,

               snapMgr.currentSnapResult == nil,

               discreteAnchorSnap == nil {

                var orthoRef: Vector3? = nil

                if let mref = engine.commandProcessor.commandRefPoint, engine.commandProcessor.activeCommand == "MOVE" {

                    orthoRef = Vector3(x: mref.0, y: mref.1, z: 0)

                } else if let refPt = getLastReferencePoint() {

                    orthoRef = refPt

                }

                if let orthoRef {

                    applyOrthoConstraint(cursor: cursorWorld, reference: orthoRef)

                }

            }



            // The discrete anchor/intersection pass already ran up top: if

            // tracking and ortho left the cursor unclaimed, carry a discrete

            // result forward so the extension-only fallback below can't drop

            // it. This is the endpoint/midpoint/center/intersection snap.

            snapMgr.currentSnapResult = SnapArbitration.seedDiscrete(

                current: snapMgr.currentSnapResult, discrete: discreteAnchorSnap)



            // Only compute wide extension snaps if ortho didn't constrain the cursor.

            if snapMgr.currentSnapResult == nil {

            snapMgr.currentSnapResult = engine.snap.snapEngine.nearestSnap(

                worldX: worldX, worldY: worldY,

                entities: Array(visibleEntities),

                threshold: acquireThreshold,

                resolveGeometry: { entity in memoResolved(for: entity).geometry },

                primitiveVisibility: { entity in memoResolved(for: entity).visibility },

                spatialGrid: { entity in memoResolved(for: entity).grid },

                extensionSnapEnabled: snapMgr.extensionSnapEnabled,

                extensionThresholdPx: snapMgr.trajectoryTrackingAperturePixels,

                pixelsPerWorldUnit: ppwu,

                gridSnapEnabled: false,

                nearestOnCurveOverride: false,

                // Discrete anchors + intersections already ran above; this

                // wide-extension fallback must not pay for them again.

                skipDiscreteTargets: true,

                selfExclusion: surgicalExclusion)



            let bestOsnapDist = snapMgr.currentSnapResult.map { snap in

                let dx = worldX - snap.worldPos.x

                let dy = worldY - snap.worldPos.y

                return sqrt(dx * dx + dy * dy)

            } ?? acquireThreshold



            if let featureCmd = engine.commandProcessor.activeFeatureCommand {

                snapMgr.currentSnapResult = SnapArbitration.competeDrawingPoints(

                    featureCmd.getDrawingSnapPoints(),

                    best: snapMgr.currentSnapResult,

                    bestDist: bestOsnapDist,

                    cursorX: worldX,

                    cursorY: worldY)

            }



            if let snap = snapMgr.currentSnapResult {

                snapMgr.lastPolarResult = nil

                snapMgr.applyStickyLockIfNeeded(snap)

                return

            }

            } // end if snapMgr.currentSnapResult == nil (wide extension snap wrapper)



            var bestTrackingSnap: SnapResult? = nil

            var bestTrackingDist = acquireThreshold



            if let ot = otrackResult {

                let dx = worldX - ot.worldPos.x

                let dy = worldY - ot.worldPos.y

                let dist = sqrt(dx * dx + dy * dy)

                if dist < bestTrackingDist {

                    bestTrackingDist = dist

                    bestTrackingSnap = ot

                }

            }



            var bestTrackingInfo: PolarTrackingResult? = nil







            if let trajectory = nearestDrawingTrajectorySnap(

                cursor: cursorWorld,

                threshold: snapMgr.trajectoryTrackingThreshold(cameraZoom: ppwu),

                angularToleranceDeg: snapMgr.trajectoryTrackingAngularToleranceDeg

            ) {

                bestTrackingDist = 0

                bestTrackingSnap = SnapResult(

                    entityHandle: PhrostEngine.drawingSnapSentinel,

                    anchor: .nearest(localPosition: trajectory.worldPos),

                    worldPos: trajectory.worldPos

                )

                bestTrackingInfo = trajectory

            }





            var bestPolarSnap: SnapResult? = nil

            var bestPolarDist = acquireThreshold

            var bestPolarInfo: PolarTrackingResult? = nil



            // Polar tracking: ortho already ran earlier and set currentSnapResult if applicable.

            if snapMgr.polarTrackingEnabled && snapMgr.currentSnapResult == nil {

                var polarRefs: [Vector3] = []

                if let refPt = getLastReferencePoint() {

                    polarRefs.append(refPt)

                }

                for tp in engine.snap.snapTrackingEngine.trackingPoints {

                    polarRefs.append(tp.worldPos)

                }

                for refPt in polarRefs {

                    if let polarResult = PolarTracking.nearestPolar(

                        reference: refPt,

                        cursor: cursorWorld,

                        incrementDeg: snapMgr.polarAngleIncrement,

                        thresholdPx: snapMgr.snapAperturePixels,

                        pixelsPerWorldUnit: ppwu)

                    {

                        let dx = worldX - polarResult.worldPos.x

                        let dy = worldY - polarResult.worldPos.y

                        let dist = sqrt(dx * dx + dy * dy)

                        if dist < bestPolarDist {

                            bestPolarDist = dist

                            bestPolarSnap = SnapResult(

                                entityHandle: PhrostEngine.drawingSnapSentinel,

                                anchor: .nearest(localPosition: polarResult.worldPos),

                                worldPos: polarResult.worldPos)

                            bestPolarInfo = polarResult

                        }

                    }

                }

            }



            if snapMgr.currentSnapResult == nil {

                if let trackSnap = bestTrackingSnap {

                    snapMgr.currentSnapResult = trackSnap

                    snapMgr.lastPolarResult = bestTrackingInfo

                } else if let polarSnap = bestPolarSnap {

                    snapMgr.currentSnapResult = polarSnap

                    snapMgr.lastPolarResult = bestPolarInfo

                }

            }

            // If neither tracking nor polar fired, leave lastPolarResult as-is

            // (it may have been set by ortho constraint above).



            if let snap = snapMgr.currentSnapResult {

                snapMgr.applyStickyLockIfNeeded(snap)

                return

            }



            if engine.snap.gridSnapEnabled {

                if let gridSnap = SnapEngine.nearestGridSnap(

                    worldX: worldX, worldY: worldY,

                    originX: engine.snap.gridOriginX, originY: engine.snap.gridOriginY,

                    spacing: engine.snap.snapSpacingX, spacingY: engine.snap.snapSpacingY,

                    threshold: acquireThreshold)

                {

                    snapMgr.currentSnapResult = gridSnap

                    snapMgr.applyStickyLockIfNeeded(gridSnap)

                    return

                }

            }



            // Same seeding as above: tracking/polar/grid can all pass while

            // the discrete pass found an anchor (the tracking engine returns

            // nil until points are acquired). Carry it forward; the

            // on-curve-only fallback below must not drop it.

            snapMgr.currentSnapResult = SnapArbitration.seedDiscrete(

                current: snapMgr.currentSnapResult, discrete: discreteAnchorSnap)



            if snapMgr.currentSnapResult == nil, engine.snap.snapEngine.nearestOnCurveEnabled {

                snapMgr.currentSnapResult = engine.snap.snapEngine.nearestSnap(

                    worldX: worldX, worldY: worldY,

                    entities: Array(visibleEntities),

                    threshold: acquireThreshold,

                    resolveGeometry: { entity in memoResolved(for: entity).geometry },

                    primitiveVisibility: { entity in memoResolved(for: entity).visibility },

                    spatialGrid: { entity in memoResolved(for: entity).grid },

                    extensionSnapEnabled: false,

                    gridSnapEnabled: false,

                    nearestOnCurveOverride: true,

                    // Discrete pass already ran; on-curve fallback skips it.

                    skipDiscreteTargets: true,

                    selfExclusion: surgicalExclusion)



                if snapMgr.currentSnapResult == nil, let featureCmd = engine.commandProcessor.activeFeatureCommand {

                    let drawingPts = featureCmd.getDrawingSnapPoints()

                    if drawingPts.count >= 2 {

                        if let np = CADGeometryMath.nearestPointOnPolyline(to: cursorWorld, points: drawingPts) {

                            let dx = worldX - np.x

                            let dy = worldY - np.y

                            let dist = sqrt(dx * dx + dy * dy)

                            if dist < acquireThreshold {

                                snapMgr.currentSnapResult = SnapResult(

                                    entityHandle: PhrostEngine.drawingSnapSentinel,

                                    anchor: .nearest(localPosition: np),

                                    worldPos: np)

                            }

                        }

                    }

                }



                if let snap = snapMgr.currentSnapResult {

                    snapMgr.applyStickyLockIfNeeded(snap)

                }

            }

        } else {

            snapMgr.lockedSnap = nil

            engine.snap.snapTrackingEngine.clear()







            snapMgr.currentSnapResult = engine.snap.snapEngine.nearestSnap(

                worldX: worldX, worldY: worldY,

                entities: Array(visibleEntities),

                threshold: acquireThreshold,

                resolveGeometry: { entity in memoResolved(for: entity).geometry },

                primitiveVisibility: { entity in memoResolved(for: entity).visibility },

                spatialGrid: { entity in memoResolved(for: entity).grid },

                extensionSnapEnabled: false,

                extensionThresholdPx: snapMgr.trajectoryTrackingAperturePixels,

                pixelsPerWorldUnit: ppwu,

                gridSnapEnabled: false,

                nearestOnCurveOverride: false,

                selfExclusion: surgicalExclusion)



            var bestDist = snapMgr.currentSnapResult.map { snap in

                let dx = worldX - snap.worldPos.x

                let dy = worldY - snap.worldPos.y

                return sqrt(dx * dx + dy * dy)

            } ?? acquireThreshold



            if let featureCmd = engine.commandProcessor.activeFeatureCommand {

                let drawingPts = featureCmd.getDrawingSnapPoints()

                for (i, pt) in drawingPts.enumerated() {

                    let dx = worldX - pt.x

                    let dy = worldY - pt.y

                    let dist = sqrt(dx * dx + dy * dy)

                    if dist < bestDist {

                        bestDist = dist

                        snapMgr.currentSnapResult = SnapResult(

                            entityHandle: PhrostEngine.drawingSnapSentinel,

                            anchor: .vertex(localPosition: pt, index: i),

                            worldPos: pt)

                    }

                }

                if drawingPts.count >= 2 {

                    for i in 0..<(drawingPts.count - 1) {

                        let a = drawingPts[i]

                        let b = drawingPts[i + 1]

                        let midX = (a.x + b.x) * 0.5

                        let midY = (a.y + b.y) * 0.5

                        let dx = worldX - midX

                        let dy = worldY - midY

                        let dist = sqrt(dx * dx + dy * dy)

                        if dist < bestDist {

                            bestDist = dist

                            snapMgr.currentSnapResult = SnapResult(

                                entityHandle: PhrostEngine.drawingSnapSentinel,

                                anchor: .midpoint(localPosition: Vector3(x: midX, y: midY, z: 0), segmentIndex: i),

                                worldPos: Vector3(x: midX, y: midY, z: 0))

                        }

                    }

                }

            }



            if snapMgr.currentSnapResult == nil,

               !snapMgr.orthoEnabled,

               let trajectory = nearestDrawingTrajectorySnap(

                    cursor: cursorWorld,

                    threshold: snapMgr.trajectoryTrackingThreshold(cameraZoom: ppwu),

                    angularToleranceDeg: snapMgr.trajectoryTrackingAngularToleranceDeg

               ) {

                snapMgr.currentSnapResult = SnapResult(

                    entityHandle: PhrostEngine.drawingSnapSentinel,

                    anchor: .nearest(localPosition: trajectory.worldPos),

                    worldPos: trajectory.worldPos

                )

                snapMgr.lastPolarResult = trajectory

            }



            // Ortho constraint: hard-lock cursor to the SNAPANG-rotated axes.

            if snapMgr.currentSnapResult == nil, snapMgr.orthoEnabled {

                var orthoRef: Vector3? = nil

                if let mref = engine.commandProcessor.commandRefPoint, engine.commandProcessor.activeCommand == "MOVE" {

                    orthoRef = Vector3(x: mref.0, y: mref.1, z: 0)

                } else if let refPt = getLastReferencePoint() {

                    orthoRef = refPt

                }

                if let orthoRef {

                    applyOrthoConstraint(cursor: cursorWorld, reference: orthoRef)

                }

            }



            // Grid snap: only fires if no ortho result was produced (ortho already integrated grid snap).

            if snapMgr.currentSnapResult == nil, engine.snap.gridSnapEnabled {

                snapMgr.currentSnapResult = SnapEngine.nearestGridSnap(

                    worldX: worldX, worldY: worldY,

                    originX: engine.snap.gridOriginX, originY: engine.snap.gridOriginY,

                    spacing: engine.snap.snapSpacingX, spacingY: engine.snap.snapSpacingY,

                    threshold: acquireThreshold)

            }



            // Polar tracking: skipped when ortho is active (ortho takes priority).

            if snapMgr.currentSnapResult == nil, snapMgr.polarTrackingEnabled, !snapMgr.orthoEnabled {

                var polarRefs: [Vector3] = []

                if let refPt = getLastReferencePoint() {

                    polarRefs.append(refPt)

                }

                for refPt in polarRefs {

                    if let polarResult = PolarTracking.nearestPolar(

                        reference: refPt,

                        cursor: cursorWorld,

                        incrementDeg: snapMgr.polarAngleIncrement,

                        thresholdPx: snapMgr.snapAperturePixels,

                        pixelsPerWorldUnit: ppwu)

                    {

                        snapMgr.currentSnapResult = SnapResult(

                            entityHandle: PhrostEngine.drawingSnapSentinel,

                            anchor: .nearest(localPosition: polarResult.worldPos),

                            worldPos: polarResult.worldPos)

                        snapMgr.lastPolarResult = polarResult

                        break

                    }

                }

            } else {

                snapMgr.lastPolarResult = nil

            }



            // No seeding needed here: this branch assigns the full discrete

            // result directly up top, so a nil current snap proves the

            // discrete pass found nothing. The skip below is safe as-is.

            if snapMgr.currentSnapResult == nil, engine.snap.snapEngine.nearestOnCurveEnabled {

                snapMgr.currentSnapResult = engine.snap.snapEngine.nearestSnap(

                    worldX: worldX, worldY: worldY,

                    entities: Array(visibleEntities),

                    threshold: acquireThreshold,

                    resolveGeometry: { entity in memoResolved(for: entity).geometry },

                    primitiveVisibility: { entity in memoResolved(for: entity).visibility },

                    spatialGrid: { entity in memoResolved(for: entity).grid },

                    extensionSnapEnabled: false,

                    gridSnapEnabled: false,

                    nearestOnCurveOverride: true,

                    // Discrete pass already ran; on-curve fallback skips it.

                    skipDiscreteTargets: true,

                    selfExclusion: surgicalExclusion)



                if snapMgr.currentSnapResult == nil, let featureCmd = engine.commandProcessor.activeFeatureCommand {

                    let drawingPts = featureCmd.getDrawingSnapPoints()

                    if drawingPts.count >= 2 {

                        if let np = CADGeometryMath.nearestPointOnPolyline(to: cursorWorld, points: drawingPts) {

                            let dx = worldX - np.x

                            let dy = worldY - np.y

                            let dist = sqrt(dx * dx + dy * dy)

                            if dist < acquireThreshold {

                                snapMgr.currentSnapResult = SnapResult(

                                    entityHandle: PhrostEngine.drawingSnapSentinel,

                                    anchor: .nearest(localPosition: np),

                                    worldPos: np)

                            }

                        }

                    }

                }

            }



            if let snap = snapMgr.currentSnapResult {

                snapMgr.applyStickyLockIfNeeded(snap)

            }

        }

    }



    private func applyOrthoConstraint(cursor: Vector3, reference: Vector3) {

        let snapMgr = engine.snap

        let angleRad = snapMgr.snapAngle * .pi / 180.0

        let cosAngle = cos(angleRad)

        let sinAngle = sin(angleRad)

        let originX = snapMgr.gridOriginX

        let originY = snapMgr.gridOriginY



        func snapCoordinates(for point: Vector3) -> (x: Double, y: Double) {

            let dx = point.x - originX

            let dy = point.y - originY

            return (

                x: dx * cosAngle + dy * sinAngle,

                y: -dx * sinAngle + dy * cosAngle

            )

        }



        let cursorSnap = snapCoordinates(for: cursor)

        let referenceSnap = snapCoordinates(for: reference)

        let deltaX = cursorSnap.x - referenceSnap.x

        let deltaY = cursorSnap.y - referenceSnap.y

        let absDeltaX = abs(deltaX)

        let absDeltaY = abs(deltaY)

        let bias: Double = 1.0 - 1e-4



        let lockHorizontal: Bool

        if snapMgr.orthoLastWasHorizontal && absDeltaX >= absDeltaY * bias {

            lockHorizontal = true

        } else if snapMgr.orthoLastWasVertical && absDeltaY >= absDeltaX * bias {

            lockHorizontal = false

        } else if absDeltaX >= absDeltaY {

            lockHorizontal = true

            snapMgr.orthoLastWasHorizontal = true

            snapMgr.orthoLastWasVertical = false

        } else {

            lockHorizontal = false

            snapMgr.orthoLastWasHorizontal = false

            snapMgr.orthoLastWasVertical = true

        }



        var constrainedSnapX = lockHorizontal ? cursorSnap.x : referenceSnap.x

        var constrainedSnapY = lockHorizontal ? referenceSnap.y : cursorSnap.y

        if snapMgr.gridSnapEnabled {

            let spacingX = snapMgr.snapSpacingX > 0 ? snapMgr.snapSpacingX : 10.0

            let spacingY = snapMgr.snapSpacingY > 0 ? snapMgr.snapSpacingY : 10.0

            if lockHorizontal {

                constrainedSnapX = round(constrainedSnapX / spacingX) * spacingX

            } else {

                constrainedSnapY = round(constrainedSnapY / spacingY) * spacingY

            }

        }



        let constrained = Vector3(

            x: originX + constrainedSnapX * cosAngle - constrainedSnapY * sinAngle,

            y: originY + constrainedSnapX * sinAngle + constrainedSnapY * cosAngle,

            z: 0

        )

        let direction = lockHorizontal ? deltaX : deltaY

        let axisOffset: Double

        if lockHorizontal {

            axisOffset = direction >= 0 ? 0.0 : 180.0

        } else {

            axisOffset = direction >= 0 ? 90.0 : 270.0

        }

        var angleDeg = (snapMgr.snapAngle + axisOffset).truncatingRemainder(dividingBy: 360.0)

        if angleDeg < 0 { angleDeg += 360.0 }

        let constrainedDistance = hypot(

            constrained.x - reference.x,

            constrained.y - reference.y

        )



        snapMgr.currentSnapResult = SnapResult(

            entityHandle: PhrostEngine.drawingSnapSentinel,

            anchor: .nearest(localPosition: constrained),

            worldPos: constrained

        )

        snapMgr.lastPolarResult = PolarTrackingResult(

            worldPos: constrained,

            angleDeg: angleDeg,

            distance: constrainedDistance,

            reference: reference

        )

    }



    private func getLastReferencePoint() -> Vector3? {

        if let featCmd = engine.commandProcessor.activeFeatureCommand {

            let pts = featCmd.getDrawingSnapPoints()

            if let last = pts.last {

                return last

            }

        }

        if engine.commandProcessor.activeCommand == "MOVE",

           let ref = engine.commandProcessor.commandRefPoint {

            return Vector3(x: ref.0, y: ref.1, z: 0)

        }

        // Grip stretch has no command reference point: polar and ortho fall
        // back to the grip's original position (set on mouse-down). Without
        // this, polar tracking silently never fires during vertex drags.
        return SnapArbitration.gripStretchReferencePoint(
            gripActive: engine.interaction.gripActive,
            gripType: engine.interaction.gripType,
            gripStart: engine.interaction.gripStartWorldPosition)

    }



    private func nearestDrawingTrajectorySnap(

        cursor: Vector3,

        threshold: Double,

        angularToleranceDeg: Double

    ) -> PolarTrackingResult? {

        guard let featureCmd = engine.commandProcessor.activeFeatureCommand else { return nil }



        let pts = featureCmd.getDrawingSnapPoints()

        guard pts.count >= 2 else { return nil }



        let a = pts[pts.count - 2]

        let b = pts[pts.count - 1]



        let dx = b.x - a.x

        let dy = b.y - a.y

        let len = sqrt(dx * dx + dy * dy)

        guard len > 1e-9 else { return nil }



        let ux = dx / len

        let uy = dy / len



        let rx = cursor.x - b.x

        let ry = cursor.y - b.y



        let t = rx * ux + ry * uy

        let perp = abs(rx * uy - ry * ux)



        let angularRad = angularToleranceDeg * .pi / 180.0

        let allowed = max(threshold, abs(t) * sin(angularRad))



        guard perp <= allowed else { return nil }



        let proj = Vector3(

            x: b.x + ux * t,

            y: b.y + uy * t,

            z: 0

        )



        return PolarTrackingResult(

            worldPos: proj,

            angleDeg: atan2(uy, ux) * 180.0 / .pi,

            distance: t,

            reference: b

        )

    }



    private func applyRevisionCloudGripDrag(

        worldX: Double,

        worldY: Double,

        deltaX: Double,

        deltaY: Double

    ) -> Bool {

        let interaction = engine.interaction

        guard let handle = interaction.gripHandle,

              var entity = engine.document.entity(for: handle),

              var localGeometry = entity.localGeometry,

              let primitiveIndex = localGeometry.firstIndex(where: { primitive in

                  if case .polyline = primitive { return true }

                  return false

              }),

              case .polyline(let path, let color) = localGeometry[primitiveIndex],

              path.isClosed,

              RevCloudGeometry.isRevisionCloud(entity: entity, geometry: localGeometry),

              var guide = RevCloudGeometry.guidePoints(of: entity, path: path)

        else { return false }



        let approximateArcLength: Double

        if case .double(let value)? = entity.xdata["zephyr.revcloud.arcLength"], value > 0 {

            approximateArcLength = value

        } else {

            approximateArcLength = max(RevCloudSettings.approximateArcLength, 1e-6)

        }

        let minimumArcLength = approximateArcLength * (2.0 / 3.0)

        let maximumArcLength = approximateArcLength * (4.0 / 3.0)

        let arcCount = RevCloudGeometry.storedArcCount(

            of: entity,

            fallback: path.vertices.count)

        let randomSeed = RevCloudGeometry.randomSeed(

            of: entity,

            guide: guide,

            arcCount: arcCount,

            minimumArcLength: minimumArcLength,

            maximumArcLength: maximumArcLength)

        let variance = RevCloudGeometry.storedVariance(of: entity)

        let style = RevCloudGeometry.style(of: entity, path: path)

        let bulgeSign = path.vertices.first(where: { abs($0.bulge) > 1e-9 })?.bulge.sign == .minus

            ? -1.0 : 1.0



        switch interaction.gripType {

        case .vertex(_, let encoded):

            guard let guideIndex = RevCloudGripIndex.vertexIndex(from: encoded),

                  guide.indices.contains(guideIndex)

            else { return false }

            guide[guideIndex] = entity.transform.inverse().transformPoint(

                Vector3(x: worldX, y: worldY, z: guide[guideIndex].z))



        case .midpoint(_, let encodedA, let encodedB):

            guard let guideA = RevCloudGripIndex.vertexIndex(from: encodedA),

                  let guideB = RevCloudGripIndex.vertexIndex(from: encodedB),

                  guide.indices.contains(guideA),

                  guide.indices.contains(guideB)

            else { return false }



            let inverse = entity.transform.inverse()

            let localOrigin = inverse.transformPoint(Vector3(x: 0, y: 0, z: 0))

            let localDeltaPoint = inverse.transformPoint(

                Vector3(x: deltaX, y: deltaY, z: 0))

            let localDelta = localDeltaPoint - localOrigin

            guide[guideA] = guide[guideA] + localDelta

            guide[guideB] = guide[guideB] + localDelta



        default:

            return false

        }



        guard let regenerated = RevCloudGeometry.makeCloud(

            guide: guide,

            closed: true,

            minimumArcLength: minimumArcLength,

            maximumArcLength: maximumArcLength,

            variance: variance,

            style: style,

            forcedBulgeSign: bulgeSign,

            randomSeed: randomSeed,

            forcedArcCount: arcCount)

        else { return true }



        localGeometry[primitiveIndex] = .polyline(path: regenerated, color: color)

        entity.localGeometry = localGeometry

        RevCloudGeometry.storeGripState(

            guide: guide,

            randomSeed: randomSeed,

            arcCount: arcCount,

            variance: variance,

            in: &entity)

        engine.document.updateEntityLive(entity)

        interaction.cachedGripGeneration = -1

        return true

    }



    private func applyRectangularArrayGripDrag(worldX: Double, worldY: Double) -> Bool {

        let interaction = engine.interaction

        guard let handle = interaction.gripHandle,

              var entity = engine.document.entity(for: handle),

              var array = entity.arrayData,

              array.kind == .rectangular else {

            return false

        }



        let axis: Int

        let changesSpacing: Bool

        switch interaction.gripType {

        case .arraySpacing(let value):

            axis = value

            changesSpacing = true

        case .arrayCount(let value):

            axis = value

            changesSpacing = false

        default:

            return false

        }



        let localCursor = entity.transform.inverse().transformPoint(

            Vector3(x: worldX, y: worldY, z: entity.transform.position.z))

        let c = cos(array.axisAngle)

        let s = sin(array.axisAngle)

        let unit = axis == 0

            ? Vector3(x: c, y: s, z: 0)

            : Vector3(x: -s, y: c, z: 0)

        let projected = localCursor.x * unit.x + localCursor.y * unit.y



        if changesSpacing {

            let minimum = 1e-6

            let spacing = abs(projected) < minimum

                ? (projected < 0 ? -minimum : minimum)

                : projected

            if axis == 0 {

                array.columnSpacing = spacing

            } else {

                array.rowSpacing = spacing

            }

        } else {

            let spacing = axis == 0 ? array.columnSpacing : array.rowSpacing

            guard abs(spacing) > 1e-9 else { return true }

            let count = max(1, Int((projected / spacing).rounded()) + 1)

            if axis == 0 {

                array.columns = count

            } else {

                array.rows = count

            }

        }



        entity.arrayData = array

        engine.document.updateEntityLive(entity)

        interaction.cachedGripGeneration = -1

        return true

    }



}









