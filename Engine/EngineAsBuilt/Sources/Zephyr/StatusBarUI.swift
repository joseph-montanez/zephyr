import ZephyrCore
import Foundation
import ImGui

// MARK: - StatusBarUI
//
// Renders the status bar anchored to the bottom of the window.
// Displays two sets of information:
//   Left side: Tab name, dirty marker, active layer, entity count,
//              undo/redo depth, pan mode indicator
//   Right side: FPS counter, primitive count, sprite count, camera zoom
//
// Left-side text is computed from the tab/view shown in the window
// being rendered (see `StatusBarUIPolicy`), never from the global
// active tab: each OS window reports its own drawing.

@MainActor
struct StatusBarUI {
    /// Renders the status bar at the bottom edge.
    /// - Parameters:
    ///   - engine: The engine instance.
    ///   - io: ImGui IO pointer for FPS and display metrics.
    ///   - dw: Display width.
    ///   - dh: Display height.
    static func render(
        engine: PhrostEngine, io: UnsafeMutablePointer<ImGuiIO>,
        dw: Float, dh: Float,
        shownTab: DocumentTab?, shownViewIndex: Int
    ) {
        // Per-window status: filename/view/layer/entities describe the
        // drawing this window (or focused pane) shows. The old code read
        // the one active tab into a single shared cache, so every OS
        // window reported the active drawing.
        let info = StatusBarUIPolicy.shownInfo(tab: shownTab, viewIndex: shownViewIndex)
        let saveState = shownTab.flatMap { engine.tabManager.saveStateByTabID[$0.id] }
        let loadState = shownTab.flatMap { engine.tabManager.loadStateByTabID[$0.id] }

        let statusLeft: String
        if let ss = saveState {
            let pct = Int(ss.progress * 100)
            if case .failed(let msg) = ss.status {
                statusLeft = "Save failed: \(msg)"
                // Auto-clear after 3 seconds (clearing is active-tab scoped).
                if let failedAt = ss.failedAt, Date().timeIntervalSince(failedAt) > 3,
                   shownTab?.id == engine.tabManager.activeTab?.id {
                    engine.tabManager.clearSaveError()
                }
            } else {
                statusLeft = "\(ss.statusText) \(pct)%"
            }
        } else if let ls = loadState {
            // A loading tab can never have save state (saves are gated), so
            // no priority conflict: show the load phase and coarse progress.
            switch ls.status {
            case .loading:
                let pct = Int(ls.progress * 100)
                let phase = ls.statusText.isEmpty ? "Loading…" : ls.statusText
                statusLeft = "\(phase) \(pct)%"
            case .failed(let msg):
                statusLeft = "Load failed: \(msg)"
            }
        } else {
            // Build snap tracking indicators (app-global snap settings).
            var trackingParts: [String] = []
            if engine.snap.gridVisible {
                trackingParts.append("GRID")
            }
            if engine.snap.gridSnapEnabled {
                let sx = String(format: "%g", engine.snap.snapSpacingX)
                let sy = String(format: "%g", engine.snap.snapSpacingY)
                trackingParts.append(sx == sy ? "SNAP(\(sx))" : "SNAP(\(sx)x\(sy))")
            }
            if engine.snap.polarTrackingEnabled {
                trackingParts.append("POLAR(\(Int(engine.snap.polarAngleIncrement))°)")
            }
            if engine.snap.objectSnapTrackingEnabled {
                let tpCount = engine.snap.snapTrackingEngine.trackingPoints.count
                trackingParts.append(tpCount > 0 ? "OTRACK(\(tpCount))" : "OTRACK")
            }
            if engine.snap.extensionSnapEnabled {
                trackingParts.append("EXT")
            }
            if engine.snap.orthoEnabled {
                trackingParts.append("ORTHO")
            }
            if engine.commandProcessor.isDynamicPromptsEffective() {
                trackingParts.append("DYN")
            }
            let trackingStr = trackingParts.isEmpty ? "" : "  ·  " + trackingParts.joined(separator: "  ·  ")
            var layerSuffix = ""
            if let tab = shownTab, !tab.drawingViews.isEmpty {
                let clamped = max(0, min(shownViewIndex, tab.drawingViews.count - 1))
                layerSuffix = LayerManagerModel.statusBarSuffix(
                    in: tab.drawingViews[clamped].document)
            }
            statusLeft = StatusBarUIPolicy.leftText(
                info: info, trackingSuffix: trackingStr + layerSuffix)
        }

        let barH = AppLayout.statusBarHeight
        let barY = dh - barH

        ImGuiSetNextWindowPos(
            ImVec2(x: 0, y: barY),
            Int32(ImGuiCond_Always.rawValue),
            ImVec2(x: 0, y: 0))
        ImGuiSetNextWindowSize(
            ImVec2(x: dw, y: barH),
            Int32(ImGuiCond_Always.rawValue))

        ImGuiPushStyleVarX(Int32(ImGuiStyleVar_WindowPadding.rawValue), 16)
        ImGuiPushStyleVarY(Int32(ImGuiStyleVar_WindowPadding.rawValue), 6)
        ImGuiPushStyleColor(Int32(ImGuiCol_WindowBg.rawValue), engine.ui.theme.panelBg) // Navy background
        ImGuiPushStyleColor(Int32(ImGuiCol_Text.rawValue), engine.ui.theme.textDim) // Dim text

        var opened = true
        let flags: Int32 = 1 | 2 | 4 | 8 | 256
        if igBegin("##StatusBar", &opened, flags) {

            ImGuiSetCursorPosX(16)
            ImGuiTextV(statusLeft)

            // Paper/model space badge (AutoCAD status-bar parity).
            if let shownTab, !shownTab.drawingViews.isEmpty {
                let clamped = max(0, min(shownViewIndex, shownTab.drawingViews.count - 1))
                let badge = shownTab.drawingViews[clamped].kind == .sheet ? "PAPER" : "MODEL"
                ImGuiSameLine(0, 8)
                ImGuiTextV(badge)
            }

            // Xref attention indicator (broken/stale external references).
            if let shownTab,
               XrefPalettePolicy.hasWarning(store: shownTab.xrefStore)
                || XrefPalettePolicy.hasMediaWarning(store: shownTab.mediaStore) {
                ImGuiSameLine(0, 8)
                if igSmallButton("XREF ⚠") {
                    engine.ui.xrefPanelVisible = true
                }
            }

            // Selection Cycling toggle (AutoCAD status-bar parity).
            // Ctrl+W stays bound to tab close, so this button and the
            // SELECTIONCYCLING sysvar are the toggle paths.
            ImGuiSameLine(0, 8)
            do {
                let scMode = SelectionCyclingSettings.value
                let scLabel: String
                switch scMode {
                case 2: scLabel = "SC:2"
                case 1: scLabel = "SC:1"
                case 0: scLabel = "SC:0"
                default: scLabel = "SC:off"
                }
                if igSmallButton(scLabel) {
                    SelectionCyclingSettings.toggle()
                }
            }

            // Viewport scale + lock (active sheet only).
            if shownTab?.id == engine.tabManager.activeTab?.id,
               engine.tabManager.isPaperSpace,
               let vp = engine.tabManager.activeViewport() {
                let currentLabel = CADPlotSettings.viewportScaleLabel(factor: vp.scale)
                ImGuiSameLine(0, 8)
                if ImGuiBeginCombo("##VPScale", currentLabel, 0) {
                    for type in 1...32 {
                        guard let label = CADPlotSettings.viewportScaleLabel(for: type),
                              let factor = CADPlotSettings.standardScaleFactor(for: type) else { continue }
                        let selected = label == currentLabel
                        if ImGuiSelectable(label, selected, 0, ImVec2(x: 0, y: 0)) {
                            engine.tabManager.updateActiveSheetViewport(id: vp.id, scale: factor)
                        }
                        if selected { ImGuiSetItemDefaultFocus() }
                    }
                    for custom in engine.tabManager.activeTab?.customScaleFactors ?? [] {
                        let label = CADPlotSettings.viewportScaleLabel(factor: custom)
                        let selected = label == currentLabel
                        if ImGuiSelectable(label, selected, 0, ImVec2(x: 0, y: 0)) {
                            engine.tabManager.updateActiveSheetViewport(id: vp.id, scale: custom)
                        }
                        if selected { ImGuiSetItemDefaultFocus() }
                    }
                    ImGuiEndCombo()
                }
                ImGuiSameLine(0, 8)
                if igSmallButton(vp.isLocked ? "Unlock VP" : "Lock VP") {
                    engine.tabManager.setViewportLocked(id: vp.id, locked: !vp.isLocked)
                }
            }

            // Save failure indicator
            if let ss = saveState, case .failed = ss.status {
                ImGuiSameLine(0, 8)
                let redColor = ImVec4(x: 1, y: 0.3, z: 0.3, w: 1)
                ImGuiPushStyleColor(Int32(ImGuiCol_Text.rawValue), redColor)
                ImGuiTextV("✕")
                ImGuiPopStyleColor(1)
            }

            // Right side: Coordinates (focused pane's transform while split).
            let coordCam: CameraTransform = {
                guard engine.mainPanes.isSplit,
                      let canvasF = engine.ui.mainViewportRect() else {
                    return engine.camera.currentTransform(windowWidth: Int32(dw), windowHeight: Int32(dh))
                }
                let canvas = PaneRect(x: canvasF.x, y: canvasF.y, w: canvasF.w, h: canvasF.h)
                let leaves = engine.mainPanes.leafRects(canvas: canvas)
                guard let focused = leaves.first(where: { $0.id == engine.mainPanes.focusedLeafID }) else {
                    return engine.camera.currentTransform(windowWidth: Int32(dw), windowHeight: Int32(dh))
                }
                return engine.camera.transformForSubRect(
                    originX: Double(focused.rect.x), originY: Double(focused.rect.y),
                    width: Int32(focused.rect.w), height: Int32(focused.rect.h))
            }()
            let mousePos = EngineCameraManager.screenToWorld(screenX: io.pointee.MousePos.x, screenY: io.pointee.MousePos.y, cam: coordCam)
            let coordText = String(format: "%.3f, %.3f", mousePos.0, mousePos.1)
            let textSize = ImGuiCalcTextSize(coordText, nil, false, -1)
            
            let rx = dw - textSize.x - 16
            if rx > 0 { ImGuiSetCursorPosX(rx) }
            ImGuiTextV(coordText)
        }
        igEnd()

        ImGuiPopStyleColor(2)
        ImGuiPopStyleVar(2)
    }
}
