import ZephyrCore
import Foundation
import ImGui

// MARK: - DynamicPromptMenuUI
//
// Cursor-anchored Down-arrow option list (AutoCAD Dynamic Prompts).
// Opens via Down Arrow at the crosshair; gated by DYNMODE > 0 && DYNPROMPT == 1.
// Render-only: all keyboard/mouse routing lives in EngineInputHandler;
// the window uses NoFocusOnAppearing so raw keys stay on the canvas.

@MainActor
struct DynamicPromptMenuUI {
    static func render(engine: PhrostEngine, dw: Float, dh: Float) {
        guard var menu = engine.commandProcessor.dynamicPromptMenu else { return }
        // Stale step or gate-off closes without a frame of wrong options.
        engine.commandProcessor.validateDynamicPromptMenu()
        guard let live = engine.commandProcessor.dynamicPromptMenu else { return }
        menu = live
        guard engine.commandProcessor.isDynamicPromptsEffective() else {
            engine.commandProcessor.closeDynamicPromptMenu()
            return
        }
        if engine.commandProcessor.commandLineActive {
            engine.commandProcessor.closeDynamicPromptMenu()
            return
        }
        if engine.textManager.isEditorActive || engine.interaction.tableCellEditorActive {
            return
        }
        guard !menu.options.isEmpty else {
            engine.commandProcessor.closeDynamicPromptMenu()
            return
        }

        // --- Clamp anchor to the visible canvas (split-pane aware) ---
        var minX: Float = 8
        var minY: Float = 60
        var maxX: Float = max(100, dw - 8)
        var maxY: Float = max(100, dh - AppLayout.statusBarHeight - 8)
        if engine.mainPanes.isSplit,
           let canvasF = engine.ui.mainViewportRect() {
            let canvas = PaneRect(x: canvasF.x, y: canvasF.y, w: canvasF.w, h: canvasF.h)
            let leaves = engine.mainPanes.leafRects(canvas: canvas)
            if let leaf = leaves.first(where: { $0.id == engine.mainPanes.focusedLeafID }) {
                minX = max(minX, leaf.rect.x + 4)
                minY = max(minY, leaf.rect.y + 4)
                maxX = min(maxX, leaf.rect.x + leaf.rect.w - 4)
                maxY = min(maxY, leaf.rect.y + leaf.rect.h - 4)
            }
        } else if let canvasF = engine.ui.mainViewportRect() {
            minX = max(minX, canvasF.x + 4)
            minY = max(minY, canvasF.y + 4)
            maxX = min(maxX, canvasF.x + canvasF.w - 4)
            maxY = min(maxY, canvasF.y + canvasF.h - 4)
        }

        let rowH = ImGuiGetTextLineHeightWithSpacing()
        let headerH: Float = 26
        let menuW: Float = 300
        var menuH = headerH + Float(menu.options.count) * rowH + 16
        let filter = engine.commandProcessor.dynamicPromptFilter
        if !filter.isEmpty { menuH += rowH }
        menuH = min(menuH, 340)
        var ax = menu.anchorX
        var ay = menu.anchorY
        // Flip above the cursor when it would run off the bottom.
        if ay + menuH > maxY {
            ay = max(minY, menu.anchorY - menuH - 24)
        }
        ax = max(minX, min(ax, maxX - menuW))
        ay = max(minY, min(ay, maxY - menuH))

        ImGuiSetNextWindowPos(ImVec2(x: ax, y: ay), Int32(ImGuiCond_Always.rawValue), ImVec2(x: 0, y: 0))
        ImGuiSetNextWindowSize(ImVec2(x: menuW, y: menuH), Int32(ImGuiCond_Always.rawValue))
        ImGuiPushStyleVarX(Int32(ImGuiStyleVar_WindowPadding.rawValue), 10)
        ImGuiPushStyleVarY(Int32(ImGuiStyleVar_WindowPadding.rawValue), 8)
        ImGuiPushStyleVar(Int32(ImGuiStyleVar_WindowRounding.rawValue), 8.0)
        ImGuiPushStyleVar(Int32(ImGuiStyleVar_WindowBorderSize.rawValue), 1.0)
        ImGuiPushStyleColor(Int32(ImGuiCol_WindowBg.rawValue), engine.ui.theme.panelBg)
        ImGuiPushStyleColor(Int32(ImGuiCol_Border.rawValue), engine.ui.theme.brandGold)

        let flags: Int32 = 1 | 2 | 4 | 8 | 64 | 256 | 4096 // + NoFocusOnAppearing
        let entered = igBegin("##DynPromptMenu", nil, flags)
        igBringWindowToDisplayFront(igGetCurrentWindow())
        if entered {
            ImGuiPushStyleColor(Int32(ImGuiCol_Text.rawValue), engine.ui.theme.textDim)
            ImGuiTextV("OPTIONS  (Down)")
            ImGuiPopStyleColor(1)
            if !filter.isEmpty {
                ImGuiPushStyleColor(Int32(ImGuiCol_Text.rawValue), engine.ui.theme.brandGold)
                ImGuiTextV("› \(filter)▏  (Enter confirms)")
                ImGuiPopStyleColor(1)
            }
            ImGuiDummy(ImVec2(x: 0, y: 4))

            // Hover may move selection only on real mouse motion.
            let curMouse = ImGuiGetMousePos()
            let mouseMoved = curMouse.x != menu.lastMouseX || curMouse.y != menu.lastMouseY
            if mouseMoved {
                engine.commandProcessor.dynamicPromptMenu?.hoverSuppressed = false
                engine.commandProcessor.dynamicPromptMenu?.lastMouseX = curMouse.x
                engine.commandProcessor.dynamicPromptMenu?.lastMouseY = curMouse.y
                menu.hoverSuppressed = false
                menu.lastMouseX = curMouse.x
                menu.lastMouseY = curMouse.y
            }

            let padX = ImGuiGetStyle()?.pointee.FramePadding.x ?? 4.0
            let transparent = ImVec4(x: 0, y: 0, z: 0, w: 0)
            let rowW = ImGuiGetContentRegionAvail().x
            for (index, option) in menu.options.enumerated() {
                let aliasText = option.aliases.isEmpty
                    ? option.value
                    : "\(option.value) [\(option.aliases.joined(separator: "/"))]"
                let isSelected = index == menu.selectedIndex
                let rowStart = igGetCursorScreenPos()
                ImGuiPushStyleColor(Int32(ImGuiCol_Header.rawValue), transparent)
                ImGuiPushStyleColor(Int32(ImGuiCol_HeaderHovered.rawValue), transparent)
                ImGuiPushStyleColor(Int32(ImGuiCol_HeaderActive.rawValue), transparent)
                let clicked = ImGuiSelectable(
                    "##DynOpt\(index)", isSelected,
                    Int32(ImGuiSelectableFlags_AllowOverlap.rawValue),
                    ImVec2(x: rowW, y: rowH))
                ImGuiPopStyleColor(3)
                let hovered = ImGuiIsItemHovered(0)
                if hovered, !menu.hoverSuppressed {
                    if engine.commandProcessor.dynamicPromptMenu?.selectedIndex != index {
                        engine.commandProcessor.dynamicPromptMenu?.selectedIndex = index
                        engine.commandProcessor.commandSelectionIndex = index
                        menu.selectedIndex = index
                    }
                }
                if (isSelected || hovered) {
                    ImDrawListAddRectFilled(
                        igGetWindowDrawList(),
                        ImVec2(x: rowStart.x, y: rowStart.y),
                        ImVec2(x: rowStart.x + rowW, y: rowStart.y + rowH),
                        igGetColorU32_Vec4(engine.ui.theme.commandRowHighlight), 0, 0)
                }
                igSetCursorScreenPos(ImVec2(x: rowStart.x + padX, y: rowStart.y))
                ImGuiPushStyleColor(
                    Int32(ImGuiCol_Text.rawValue),
                    (isSelected || hovered) ? engine.ui.theme.brandGold : engine.ui.theme.textPrimary)
                ImGuiTextV(aliasText)
                ImGuiPopStyleColor(1)
                if !option.description.isEmpty {
                    // Fitted to the menu's right edge: long labels (THEME's
                    // "MACCHIATO [catppuccin-macchiato]") used to push the
                    // description off the 300pt menu.
                    let remaining = (rowStart.x + rowW - padX)
                        - ImGuiGetItemRectMax().x - 6
                    if remaining >= FeatureOptionLayoutPolicy.minDescriptionWidth {
                        let fitted = FeatureOptionLayoutPolicy.fitted(
                            option.description, maxWidth: remaining) {
                            ImGuiCalcTextSize($0, nil, false, -1).x
                        }
                        if !fitted.isEmpty {
                            ImGuiSameLine(0, 6)
                            ImGuiPushStyleColor(Int32(ImGuiCol_Text.rawValue), engine.ui.theme.textDim)
                            ImGuiTextV(fitted)
                            ImGuiPopStyleColor(1)
                        }
                    }
                }
                igSetCursorScreenPos(ImVec2(x: rowStart.x, y: rowStart.y + rowH))
                if clicked {
                    engine.commandProcessor.setDynamicPromptSelection(index)
                    _ = engine.commandProcessor.submitDynamicPromptEntry(engine: engine)
                    break
                }
            }
        }
        igEnd()
        ImGuiPopStyleVar(4)
        ImGuiPopStyleColor(2)
    }
}
