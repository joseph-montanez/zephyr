import ZephyrCore
import Foundation
import ImGui

@MainActor
struct DrawingViewTabBarUI {
    private static var lastViewIndexByTabID: [UUID: Int] = [:]

    static func render(
        engine: PhrostEngine,
        dw: Float,
        dh: Float,
        tab: DocumentTab,
        selectedViewIndex: Int,
        canSwitch: Bool
    ) {
        guard tab.editingBlockID == nil,
              tab.drawingViews.count > 1 else { return }

        let selectedIndex = DrawingViewTabBarPolicy.clampedViewIndex(
            selectedViewIndex, viewCount: tab.drawingViews.count)
        var effectiveSelectedIndex = selectedIndex

        let barH = AppLayout.drawingViewTabBarHeight
        let barY = dh - AppLayout.statusBarHeight - barH
        let flags: Int32 =
            Int32(ImGuiWindowFlags_NoTitleBar.rawValue) |
            Int32(ImGuiWindowFlags_NoCollapse.rawValue) |
            Int32(ImGuiWindowFlags_NoResize.rawValue) |
            Int32(ImGuiWindowFlags_NoMove.rawValue) |
            Int32(ImGuiWindowFlags_NoSavedSettings.rawValue)

        ImGuiSetNextWindowPos(
            ImVec2(x: 0, y: barY),
            Int32(ImGuiCond_Always.rawValue),
            ImVec2(x: 0, y: 0))
        ImGuiSetNextWindowSize(
            ImVec2(x: dw, y: barH),
            Int32(ImGuiCond_Always.rawValue))

        ImGuiPushStyleVarX(Int32(ImGuiStyleVar_WindowPadding.rawValue), 8)
        ImGuiPushStyleVarY(Int32(ImGuiStyleVar_WindowPadding.rawValue), 3)
        ImGuiPushStyleVarX(Int32(ImGuiStyleVar_ItemSpacing.rawValue), 2)
        ImGuiPushStyleColor(Int32(ImGuiCol_WindowBg.rawValue), engine.ui.theme.tabBarBg)

        var opened = true
        if igBegin("##DrawingViewTabBar", &opened, flags) {
            // Each OS window has its own ImGui tab-bar state, while this
            // Swift static is shared. Key forced selection by document tab
            // so alternating main/float frames do not reset one another.
            let forceSelection = !canSwitch
                || lastViewIndexByTabID[tab.id] != selectedIndex

            // Never shrink labels: full text first (AutoCAD parity);
            // overflow scrolls instead of ellipsizing.
            ImGuiPushStyleVar(Int32(ImGuiStyleVar_TabMinWidthShrink.rawValue), 1e9)
            let tabBarFlags = Int32(ImGuiTabBarFlags_NoTooltip.rawValue)
                | Int32(ImGuiTabBarFlags_FittingPolicyScroll.rawValue)

            if ImGuiBeginTabBar("DrawingViews", tabBarFlags) {
                for index in tab.drawingViews.indices {
                    let view = tab.drawingViews[index]
                    let isSelected = index == selectedIndex
                    var itemFlags: Int32 = 0
                    if isSelected && forceSelection {
                        itemFlags |= Int32(ImGuiTabItemFlags_SetSelected.rawValue)
                    }

                    if isSelected, let boldFont = engine.ui.boldFont {
                        ImGuiPushFont(boldFont, ImGuiGetFontSize())
                    }

                    // ImGui sizes a tab from the label it registered on the
                    // previous frame, and it measures it in whichever font is
                    // current when the layout runs — the font of the bar's
                    // first tab, not necessarily this one. A tab that just
                    // appeared is still "N/A" during its first layout, and a
                    // selected tab is measured regular but drawn bold. Either
                    // way the label is then clipped and drawn as "MyLayo…"
                    // even when the bar has room. Pushing the natural width of
                    // the text we are about to draw (after the bold push
                    // above) makes `RequestedWidth` authoritative, so the tab
                    // fits its label from the first painted frame on.
                    if let requestedWidth = Self.requestedTabWidth(for: view.name) {
                        ImGuiSetNextItemWidth(requestedWidth)
                    }

                    let visible = ImGuiBeginTabItem(
                        "\(view.name)###DrawingView_\(tab.id.uuidString)_\(index)",
                        nil,
                        itemFlags)

                    if isSelected, engine.ui.boldFont != nil {
                        ImGuiPopFont()
                    }

                    if visible {
                        if DrawingViewTabBarPolicy.shouldSwitch(
                            showsActiveTab: canSwitch,
                            selectedViewIndex: selectedIndex,
                            clickedViewIndex: index) {
                            let incomingCamera = view.cameraState
                            let needsInitialFit =
                                abs(incomingCamera.offsetX) < 1e-12 &&
                                abs(incomingCamera.offsetY) < 1e-12 &&
                                abs(incomingCamera.zoom - 1.0) < 1e-12 &&
                                abs(incomingCamera.rotation) < 1e-12

                            if engine.tabManager.switchToView(at: index) {
                                effectiveSelectedIndex = index
                                if needsInitialFit {
                                    engine.zoomExtents(animated: true)
                                }
                            }
                        }

                        if igBeginPopupContextItem("##DrawingView_\(tab.id.uuidString)_\(index)_ctx", Int32(ImGuiPopupFlags_MouseButtonRight.rawValue)) {
                            if igMenuItem_Bool("New Layout", nil, false, true) {
                                if engine.tabManager.createLayout() {
                                    effectiveSelectedIndex = engine.tabManager.activeTab?.activeViewIndex ?? effectiveSelectedIndex
                                }
                            }
                            if view.kind == .sheet {
                                if igMenuItem_Bool("New Viewport...", nil, false, true)
                                    && engine.tabManager.switchToView(at: index) {
                                    engine.commandProcessor.activateFeatureCommand(MViewCreateCommand())
                                }
                                if igMenuItem_Bool("Duplicate", nil, false, true) {
                                    let dst = engine.tabManager.nextCopyLayoutName(from: view.name)
                                    if engine.tabManager.copyLayout(from: view.name, to: dst) {
                                        effectiveSelectedIndex = engine.tabManager.activeTab?.activeViewIndex ?? effectiveSelectedIndex
                                    }
                                }
                                if igMenuItem_Bool("Rename...", nil, false, true) {
                                    engine.commandProcessor.executeCommand("LAYOUT R")
                                }
                                if igMenuItem_Bool("Page Setup…", nil, false, true) {
                                    engine.commandProcessor.executeCommand("PAGESETUP")
                                }
                                if igMenuItem_Bool("Delete", nil, false, true) {
                                    engine.tabManager.deleteLayout(named: view.name)
                                    effectiveSelectedIndex = engine.tabManager.activeTab?.activeViewIndex ?? effectiveSelectedIndex
                                }
                            }
                            ImGuiEndPopup()
                        }

                        if index == effectiveSelectedIndex {
                            let min = ImGuiGetItemRectMin()
                            let max = ImGuiGetItemRectMax()
                            ImDrawListAddRectFilled(
                                igGetWindowDrawList(),
                                ImVec2(x: min.x, y: max.y - 3),
                                ImVec2(x: max.x, y: max.y),
                                igGetColorU32_Vec4(engine.ui.theme.brandGold),
                                0,
                                0)
                        }

                        ImGuiEndTabItem()
                    }
                }
                // Trailing "+" creates a layout (in-bar, AutoCAD-style).
                // TabItemButton is click-only and never becomes selected,
                // so it cannot fight the layout selection mid-frame.
                let addLayoutFlags = Int32(ImGuiTabItemFlags_Trailing.rawValue | ImGuiTabItemFlags_NoTooltip.rawValue)
                if canSwitch && ImGuiTabItemButton("+", addLayoutFlags) {
                    if engine.tabManager.createLayout() {
                        effectiveSelectedIndex = engine.tabManager.activeTab?.activeViewIndex ?? effectiveSelectedIndex
                    }
                    lastViewIndexByTabID[tab.id] = -1
                }
                ImGuiEndTabBar()
            }
            ImGuiPopStyleVar(1)

            lastViewIndexByTabID[tab.id] = effectiveSelectedIndex
        }
        igEnd()

        ImGuiPopStyleColor(1)
        ImGuiPopStyleVar(3)
    }

    /// Natural width of a layout tab in the *current* font and style, or nil
    /// when font metrics are not available yet (then ImGui's own sizing runs
    /// instead of an unusable width).
    private static func requestedTabWidth(for name: String) -> Float? {
        let labelWidth = ImGuiCalcTextSize(name, nil, true, -1).x
        let framePaddingX = ImGuiGetStyle()?.pointee.FramePadding.x ?? 0
        let width = DrawingViewTabWidthPolicy.requestedWidth(
            labelWidth: labelWidth,
            framePaddingX: framePaddingX,
            fontSize: ImGuiGetFontSize())
        return width > 0 ? width : nil
    }
}
