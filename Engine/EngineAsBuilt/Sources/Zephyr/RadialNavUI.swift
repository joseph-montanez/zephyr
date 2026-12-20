import ZephyrCore
import Foundation
import ImGui
import SwiftSDL

// MARK: - RadialNavUI
//
// A floating, borderless radial navigation tool (Artrage style).
// Provides easy laptop/trackpad access to pan, zoom, and rotate functions.
//
// Zones:
//   1. Center: Close button (X)
//   2. Inner Quadrants:
//      - Right: Zoom In (Click or Drag right/up)
//      - Left: Zoom Out (Click or Drag left/down)
//      - Bottom: Pan (Drag)
//      - Top: Extents (Click)
//   3. Outer Ring: Rotate (Drag)

@MainActor
struct RadialNavUI {
    static var lastRotationMouseAngle: Double? = nil
    static var activeZoneBySlot: [WindowSlotID: Int] = [:]
    static var wasDraggedBySlot: [WindowSlotID: Bool] = [:]
    static var wasActiveBySlot: [WindowSlotID: Bool] = [:]
    static var openRotationPopup: Bool = false
    static var targetRotationDeg: Float = 0
    static var isDoubleClicked: Bool = false
    static var popupRotationDegBySlot: [WindowSlotID: Float] = [:]
    static var dragOffsetBySlot: [WindowSlotID: ImVec2] = [:]
    static var dragStartMousePosBySlot: [WindowSlotID: ImVec2] = [:]
    static var wasVisibleBySlot: [WindowSlotID: Bool] = [:]
    /// Last rendered nav origin, fed back in so a resize clamps the
    /// remembered (or dragged) spot into the current window.
    static var pinnedPosBySlot: [WindowSlotID: ImVec2] = [:]
    /// SDL window that owns the in-progress relative-mouse capture. The
    /// release-side relative-mode-off + warp must go to this same window,
    /// never implicitly to the main window.
    static var activeWindowHandle: OpaquePointer? = nil

    /// The OS window this frame is rendered into (main or float).
    static func targetWindowHandle(engine: PhrostEngine) -> OpaquePointer {
        RadialNavWindowPolicy.targetWindow(
            frameRole: engine.ui.frameRole,
            windowManager: engine.windowManager,
            floatWindowIDs: engine.floatWindowIDs)?.handle ?? engine.window
    }

    /// Where the nav appears: bottom-right of the focused split pane when
    /// split (the remembered full-window spot may sit in another pane or
    /// outside what's visible), else bottom-right of the window.
    static func defaultPosition(engine: PhrostEngine, dw: Float, dh: Float, size: Float, padding: Float) -> ImVec2 {
        if engine.mainPanes.isSplit, let canvasF = engine.ui.mainViewportRect() {
            let canvas = PaneRect(x: canvasF.x, y: canvasF.y, w: canvasF.w, h: canvasF.h)
            if let leaf = engine.mainPanes.leafRects(canvas: canvas)
                .first(where: { $0.id == engine.mainPanes.focusedLeafID }) {
                return ImVec2(
                    x: max(leaf.rect.x, leaf.rect.x + leaf.rect.w - size - padding),
                    y: max(leaf.rect.y, leaf.rect.y + leaf.rect.h - size - padding))
            }
        }
        return ImVec2(x: dw - size - padding, y: dh - size - padding - AppLayout.statusBarHeight)
    }

    static func render(engine: PhrostEngine, dw: Float, dh: Float) {
        // This frame renders into one OS window: all nav state below is
        // keyed by that window's slot so a drag in one window never moves
        // the nav in another.
        let slot = engine.ui.frameSlot
        // Per-frame stray-capture reconcile (runs whether or not the nav is
        // visible): relative mode centers and hides the cursor, so a mode
        // with no live claimant — no radial zone drag, no middle-button pan —
        // is a stranded miss (lost mouse-up, focus change, float-window
        // mismatch) and is forced off before it can park the cursor.
        // Claimants are read, never set, here: an active drag keeps its mode.
        if RadialNavCapture.shouldForceClear(
            sdlReportsRelative: engine.windowManager.windows.contains(
                where: { SDL_GetWindowRelativeMouseMode($0.handle) }),
            radialCapturing: activeWindowHandle != nil,
            panActive: engine.interaction.panActive)
        {
            RadialNavCapture.releaseAllRelativeMouseModes(
                windows: engine.windowManager.windows)
        }
        guard engine.ui.radialNavVisible else {
            // Hidden mid-drag (e.g. active window changed): never leave
            // relative mouse mode dangling on the capture window.
            if wasActiveBySlot[slot] ?? false, let handle = activeWindowHandle {
                _ = SDL_SetWindowRelativeMouseMode(handle, false)
            }
            if wasActiveBySlot[slot] ?? false {
                engine.interaction.forceHideOSCursor = false
                engine.interaction.radialPanActive = false
            }
            wasActiveBySlot[slot] = false
            activeWindowHandle = nil
            dragStartMousePosBySlot[slot] = nil
            dragOffsetBySlot[slot] = nil
            activeZoneBySlot[slot] = nil
            wasVisibleBySlot[slot] = false
            return
        }
        let justShown = !(wasVisibleBySlot[slot] ?? false)
        wasVisibleBySlot[slot] = true
        let navWindow = targetWindowHandle(engine: engine)

        let size: Float = 320
        let padding: Float = 20

        // Own the position every frame so the nav can never end up off
        // screen: a remembered spot from a larger window (or a drag) is
        // clamped into the current window, keeping the nav visible across
        // resizes. `pinnedPosBySlot` feeds the last rendered position back in; a
        // fresh show with no pinned spot uses the pane-aware default.
        let frameIO = ImGuiGetIO()!
        let rawPos = RadialNavCapture.resolveRawPosition(
            dragOffset: dragOffsetBySlot[slot],
            pinned: pinnedPosBySlot[slot],
            justShown: justShown,
            mousePos: frameIO.pointee.MousePos,
            defaultPosition: defaultPosition(
                engine: engine, dw: dw, dh: dh, size: size, padding: padding))
        ImGuiSetNextWindowPos(
            RadialNavCapture.clampedPosition(
                x: rawPos.x, y: rawPos.y, dw: dw, dh: dh, size: size),
            Int32(ImGuiCond_Always.rawValue),
            ImVec2(x: 0, y: 0))
        ImGuiSetNextWindowSize(ImVec2(x: size, y: size), Int32(ImGuiCond_FirstUseEver.rawValue))
        
        ImGuiPushStyleVar(Int32(ImGuiStyleVar_WindowPadding.rawValue), ImVec2(x: 0, y: 0))
        ImGuiPushStyleVar(Int32(ImGuiStyleVar_WindowRounding.rawValue), Float(0))
        ImGuiPushStyleVar(Int32(ImGuiStyleVar_WindowBorderSize.rawValue), Float(0))

        let flags: Int32 =
            Int32(ImGuiWindowFlags_NoBackground.rawValue) |
            Int32(ImGuiWindowFlags_NoTitleBar.rawValue) |
            Int32(ImGuiWindowFlags_NoResize.rawValue) |
            Int32(ImGuiWindowFlags_NoMove.rawValue) |
            Int32(ImGuiWindowFlags_NoScrollbar.rawValue)

        var open = true
        if igBegin("RadialNavUI", &open, flags) {
            let drawList = ImGuiGetWindowDrawList()!
            let winPos = ImGuiGetWindowPos()
            pinnedPosBySlot[slot] = winPos
            let center = ImVec2(x: winPos.x + size / 2, y: winPos.y + size / 2)
            
            let io = ImGuiGetIO()!
            let mousePos = io.pointee.MousePos

            igInvisibleButton("RadialNavArea", ImVec2(x: size, y: size), 0)
            
            let dx = Double(mousePos.x - center.x)
            let dy = Double(mousePos.y - center.y)
            let dist = sqrt(dx*dx + dy*dy)
            let angle = atan2(dy, dx)
            
            let isHovered = ImGuiIsItemHovered(0)
            let isActive = ImGuiIsItemActive()
            isDoubleClicked = isHovered && ImGuiIsMouseDoubleClicked(0)
            
            // Check interaction
            var hoveredZone = 0 // 0: None, 1: Center, 2: Right, 3: Bottom, 4: Left, 5: Top, 6: Outer Ring
            
            let rCenter: Float = 34
            let rInner: Float = 102
            let rOuter: Float = 150
            let rText: Float = 126
            let rIcon: Float = 68

            if isHovered || isActive {
                if dist < Double(rCenter) {
                    hoveredZone = 1 // Center (Close)
                } else if dist < Double(rInner) {
                    // Quadrants (-pi/4 to pi/4 is Right)
                    let deg = angle * 180 / .pi
                    if deg >= -45 && deg < 45 {
                        hoveredZone = 2 // Right (Zoom In)
                    } else if deg >= 45 && deg < 135 {
                        hoveredZone = 3 // Bottom (Pan)
                    } else if deg >= -135 && deg < -45 {
                        hoveredZone = 5 // Top (Extents)
                    } else {
                        hoveredZone = 4 // Left (Zoom Out)
                    }
                } else if dist < Double(rOuter) {
                    hoveredZone = 6 // Outer Ring (Rotate)
                }
            }
            
            if isActive && activeZoneBySlot[slot] == nil {
                activeZoneBySlot[slot] = hoveredZone
            }
            
            let currentZone = activeZoneBySlot[slot] ?? hoveredZone

            // Colors (using explicit engine theme)
            let bgVec = engine.ui.theme.panelBg
            let bgCol = igGetColorU32_Vec4(ImVec4(x: bgVec.x, y: bgVec.y, z: bgVec.z, w: 0.95))
            let lineCol = igGetColorU32_Vec4(engine.ui.theme.borderDim)
            var hoverVec = engine.ui.theme.hoverBg
            hoverVec.w = 0.5 // Ensure some opacity
            let hoverCol = igGetColorU32_Vec4(hoverVec)
            let activeCol = igGetColorU32_Vec4(engine.ui.theme.activeBg)
            let textCol = igGetColorU32_Vec4(engine.ui.theme.textPrimary)
            let markerCol = igGetColorU32_Vec4(engine.ui.theme.brandGold)

            // Draw base shapes (using 64 segments for smooth circles and avoiding artifacts)
            ImDrawListAddCircleFilled(drawList, center, rOuter, bgCol, 64)
            
            ImDrawListAddCircle(drawList, center, rOuter - 0.5, markerCol, 64, 2)
            ImDrawListAddCircle(drawList, center, rInner - 0.5, lineCol, 64, 2)
            ImDrawListAddCircle(drawList, center, rCenter - 0.5, lineCol, 64, 2)
            
            // Draw lines for quadrants between inner and center radius
            for i in 0..<4 {
                let a = Double(i) * .pi / 2.0 + .pi / 4.0
                let p1 = ImVec2(x: center.x + Float(cos(a) * Double(rCenter)), y: center.y + Float(sin(a) * Double(rCenter)))
                let p2 = ImVec2(x: center.x + Float(cos(a) * Double(rInner)), y: center.y + Float(sin(a) * Double(rInner)))
                ImDrawListAddLine(drawList, p1, p2, lineCol, 2)
            }
            
            // Highlight hovered zone
            func highlightArc(rMin: Float, rMax: Float, aMin: Float, aMax: Float) {
                let rMid = (rMin + rMax) / 2
                let thick = rMax - rMin
                ImDrawListPathArcTo(drawList, center, rMid, aMin, aMax, 32)
                ImDrawListPathStroke(drawList, isActive ? activeCol : hoverCol, thick, 0)
            }
            
            if currentZone == 1 {
                ImDrawListAddCircleFilled(drawList, center, rCenter, isActive ? activeCol : hoverCol, 64)
            } else if currentZone == 2 { highlightArc(rMin: rCenter, rMax: rInner, aMin: -.pi/4, aMax: .pi/4) }
            else if currentZone == 3 { highlightArc(rMin: rCenter, rMax: rInner, aMin: .pi/4, aMax: 3 * .pi/4) }
            else if currentZone == 4 { highlightArc(rMin: rCenter, rMax: rInner, aMin: 3 * .pi/4, aMax: 5 * .pi/4) }
            else if currentZone == 5 { highlightArc(rMin: rCenter, rMax: rInner, aMin: -3 * .pi/4, aMax: -.pi/4) }
            else if currentZone == 6 {
                // Highlight entire outer ring
                let rMid = (rInner + rOuter) / 2
                let thick = rOuter - rInner
                ImDrawListAddCircle(drawList, center, rMid, isActive ? activeCol : hoverCol, 64, thick)
            }

            // Draw Icons (Text)
            func drawTextCentered(_ text: String, _ r: Float, _ angle: Double) {
                let p = ImVec2(x: center.x + Float(cos(angle) * Double(r)), y: center.y + Float(sin(angle) * Double(r)))
                let tSize = ImGuiCalcTextSize(text, nil, false, 0)
                ImDrawListAddText(drawList, ImVec2(x: p.x - tSize.x / 2, y: p.y - tSize.y / 2), textCol, text, nil)
            }

            drawTextCentered("X", 0, 0)
            drawTextCentered("Fit", rIcon, -.pi/2)
            drawTextCentered("Z+", rIcon, 0)
            drawTextCentered("Pan", rIcon, .pi/2)
            drawTextCentered("Z-", rIcon, .pi)
            
            // Outer ring marks (fixed rotation dial texts)
            drawTextCentered("0", rText, -.pi/2)       // Top
            drawTextCentered("90", rText, 0)          // Right
            drawTextCentered("180", rText, .pi/2)     // Bottom
            drawTextCentered("270", rText, .pi)       // Left

            // Tick marks on the outer ring
            // Dial degrees: 0° at top, clockwise. mathAngle = -π/2 + deg * π/180
            for deg in stride(from: 0, to: 360, by: 5) {
                let isLarge = deg % 15 == 0
                let mathAngle = -.pi / 2 + Double(deg) * .pi / 180.0
                let cosA = Float(cos(mathAngle))
                let sinA = Float(sin(mathAngle))
                let innerR: Float = isLarge ? rOuter - 18 : rOuter - 7
                let thick: Float = isLarge ? 2.5 : 1.0
                let p1 = ImVec2(x: center.x + cosA * innerR, y: center.y + sinA * innerR)
                let p2 = ImVec2(x: center.x + cosA * rOuter, y: center.y + sinA * rOuter)
                ImDrawListAddLine(drawList, p1, p2, lineCol, thick)
            }

            // Current Rotation Indicator (thin triangle pointing outward)
            let tickAngle = -.pi/2 - engine.camera.rotation
            let cosA = Float(cos(tickAngle))
            let sinA = Float(sin(tickAngle))
            // Tip at outer ring, base at inner ring
            let tip = ImVec2(x: center.x + cosA * rOuter, y: center.y + sinA * rOuter)
            let halfBase: Float = 4
            let perpX = -sinA * halfBase
            let perpY = cosA * halfBase
            let baseCenter = ImVec2(x: center.x + cosA * (rInner + 4), y: center.y + sinA * (rInner + 4))
            let base1 = ImVec2(x: baseCenter.x + perpX, y: baseCenter.y + perpY)
            let base2 = ImVec2(x: baseCenter.x - perpX, y: baseCenter.y - perpY)
            ImDrawListAddTriangleFilled(drawList, tip, base1, base2, markerCol)

            // Interaction logic
            // A lost mouse-up (seen when the app window sits on a secondary
            // monitor) leaves ImGui reporting the nav button held forever,
            // stranding relative capture on with the cursor parked mid-window.
            // The physical button is the backstop: hardware already up while
            // the item still reads active means the up event never arrived.
            var itemActive = isActive
            if (wasActiveBySlot[slot] ?? false) && isActive {
                var physicalX: Float = 0
                var physicalY: Float = 0
                let buttons = SDL_GetMouseState(&physicalX, &physicalY)
                // Bit 0 is the left-button mask (SDL_BUTTON_MASK(LEFT)).
                if RadialNavCapture.shouldForceRelease(
                    wasActive: wasActiveBySlot[slot] ?? false, isActive: isActive,
                    physicalLeftDown: (buttons & 0x01) != 0
                ) {
                    itemActive = false
                }
            }
            engine.interaction.radialPanActive = itemActive && currentZone == 3
            if itemActive {
                if !(wasActiveBySlot[slot] ?? false) {
                    wasDraggedBySlot[slot] = false
                    dragStartMousePosBySlot[slot] = mousePos
                    // Only pan/zoom/rotate need relative deltas. Moving the
                    // nav itself (zone 1) is an absolute drag: capturing for
                    // it parks the cursor mid-window and, with no warp-back
                    // owed, strands it there on release.
                    if RadialNavCapture.wantsRelativeCapture(zone: currentZone) {
                        activeWindowHandle = navWindow
                        _ = SDL_SetWindowRelativeMouseMode(navWindow, true)
                    }
                }
                
                var relX: Float = 0
                var relY: Float = 0
                _ = SDL_GetRelativeMouseState(&relX, &relY)
                let dx = Double(relX)
                let dy = Double(relY)

                if dx != 0 || dy != 0 { wasDraggedBySlot[slot] = true }
                wasActiveBySlot[slot] = true
                
                // Absolute drags (nav move, clicks) never captured, so the
                // OS cursor stays visible for them.
                let capturing = activeWindowHandle != nil
                engine.interaction.forceHideOSCursor = capturing
                if capturing {
                    igSetMouseCursor(Int32(ImGuiMouseCursor_None.rawValue))
                }

                let isHugeDelta = abs(dx) > 100 || abs(dy) > 100

                if currentZone == 6 {
                    // Rotate
                    if !isHugeDelta && (wasDraggedBySlot[slot] ?? false) {
                        let rotSensitivity: Double = 0.005
                        engine.camera.rotation -= dx * rotSensitivity
                    }
                } else if currentZone == 3 {
                    // Pan
                    if !isHugeDelta && (wasDraggedBySlot[slot] ?? false) {
                        // Pan in the currently displayed (rotated) view axes.
                        // The camera manager owns the screen→world delta transform so
                        // NAV behaves identically to middle-mouse, touch, and PAN.
                        engine.camera.panByScreenDelta(dx: dx, dy: dy)
                    }
                } else if currentZone == 2 {
                    // Right - Zoom In
                    if !isHugeDelta && (wasDraggedBySlot[slot] ?? false) {
                        let zoomFactor = 1.0 - dy * 0.01 + dx * 0.01
                        engine.camera.smoothZoomViewCentered(factor: zoomFactor)
                    }
                } else if currentZone == 4 {
                    // Left - Zoom Out
                    if !isHugeDelta && (wasDraggedBySlot[slot] ?? false) {
                        let zoomFactor = 1.0 + dy * 0.01 - dx * 0.01
                        engine.camera.smoothZoomViewCentered(factor: zoomFactor)
                    }
                } else if currentZone == 1 {
                    if !isHugeDelta && (wasDraggedBySlot[slot] ?? false) {
                        if dragOffsetBySlot[slot] == nil {
                            let io = ImGuiGetIO()!
                            dragOffsetBySlot[slot] = ImVec2(
                                x: io.pointee.MousePos.x - winPos.x,
                                y: io.pointee.MousePos.y - winPos.y)
                        }
                    }
                }
            } else {
                if wasActiveBySlot[slot] ?? false {
                    engine.interaction.forceHideOSCursor = false
                    // Only a relative-capture drag parked the cursor: plain
                    // absolute drags (nav move, clicks) never captured, so
                    // there is nothing to release or warp back.
                    if let captureWindow = activeWindowHandle {
                        _ = SDL_SetWindowRelativeMouseMode(captureWindow, false)
                        if let startPos = dragStartMousePosBySlot[slot],
                           RadialNavCapture.wantsWarpBack(
                               activeZone: activeZoneBySlot[slot], wasDragged: wasDraggedBySlot[slot] ?? false
                           ) {
                            SDL_WarpMouseInWindow(captureWindow, startPos.x, startPos.y)
                        }
                    }
                    dragOffsetBySlot[slot] = nil
                    dragStartMousePosBySlot[slot] = nil
                    activeWindowHandle = nil
                    if !(wasDraggedBySlot[slot] ?? false) {
                        if currentZone == 1 {
                            engine.ui.radialNavVisible = false
                        } else if currentZone == 5 {
                            engine.zoomExtents(animated: true)
                        }
                    }
                }
                wasActiveBySlot[slot] = false
                activeZoneBySlot[slot] = nil
                lastRotationMouseAngle = nil
            }

            // Click actions (for other zones)
            if igIsItemClicked(0) {
                if hoveredZone == 5 {
                    engine.zoomExtents(animated: true)
                } else if hoveredZone == 2 {
                    engine.camera.smoothZoomViewCentered(factor: 1.2)
                } else if hoveredZone == 4 {
                    engine.camera.smoothZoomViewCentered(factor: 1.0 / 1.2)
                } else if hoveredZone == 6 {
                    // Snapping to 0, 90, 180, 270 if clicked near the text
                    // Our text locations: Top(-pi/2)->0, Right(0)->90, Bottom(pi/2)->180, Left(pi)->270
                    // We check which axis the click angle is closest to (within 15 degrees)
                    let deg = angle * 180 / .pi
                    func normAngleDeg(_ d: Double) -> Double {
                        var d = d.truncatingRemainder(dividingBy: 360)
                        if d < 0 { d += 360 }
                        return d
                    }
                    let degNorm = normAngleDeg(deg)
                    let tolerance: Double = 15.0
                    
                    if abs(degNorm - 270) < tolerance || abs(degNorm - (-90)) < tolerance { // Top -> 0 rot
                        engine.camera.rotation = 0
                    } else if abs(degNorm - 0) < tolerance || abs(degNorm - 360) < tolerance { // Right -> -pi/2 rot (90)
                        engine.camera.rotation = -.pi / 2
                    } else if abs(degNorm - 90) < tolerance { // Bottom -> -pi rot (180)
                        engine.camera.rotation = -.pi
                    } else if abs(degNorm - 180) < tolerance { // Left -> -3pi/2 rot (270)
                        engine.camera.rotation = -3 * .pi / 2
                    }
                }
            }

            // Double click for precise rotation
            if isHovered && hoveredZone == 6 && ImGuiIsMouseDoubleClicked(ImGuiMouseButton(ImGuiMouseButton_Left.rawValue)) {
                popupRotationDegBySlot[slot] = Float(-engine.camera.rotation * 180 / .pi)
                igOpenPopup_Str("SetRotationPopup", 0)
            }

            if igBeginPopup("SetRotationPopup", 0) {
                igTextUnformatted("Set Precise Rotation", nil)
                var popupDeg = popupRotationDegBySlot[slot] ?? 0.0
                if igInputFloat("Degrees", &popupDeg, 0, 0, "%.2f", Int32(ImGuiInputTextFlags_EnterReturnsTrue.rawValue)) {
                    engine.camera.rotation = Double(-popupDeg) * .pi / 180.0
                    igCloseCurrentPopup()
                }
                popupRotationDegBySlot[slot] = popupDeg
                igEndPopup()
            }
        }
        igEnd()

        ImGuiPopStyleVar(3)
    }
}
