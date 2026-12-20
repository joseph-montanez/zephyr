import Foundation
import SwiftSDL

// =========================================================================
// MARK: - EngineCameraManager
//
// Manages camera state (offset, zoom, rotation) and coordinates transforms
// between screen and world space. Replaces functionality previously found
// in Engine+Camera.swift and state variables in Engine.swift.
// =========================================================================

/// A read-only snapshot of the camera's state used for coordinate transformations.
/// Passed by value (Sendable) to decouple mathematical operations from the MainActor state.
public struct CameraTransform: Sendable {
    /// World X coordinate at the exact center of the screen
    public let camX: Double
    /// World Y coordinate at the exact center of the screen
    public let camY: Double
    public let camZoom: Double
    public let camSin: Double
    public let camCos: Double
    public let screenCenterX: Double
    public let screenCenterY: Double
}

@MainActor
public final class EngineCameraManager {
    
    // MARK: - State Properties
    
    /// Camera world position (what point is at the center of the screen)
    public var offset: (x: Double, y: Double) = (0.0, 0.0) {
        didSet {
            if !isSteppingAnimation { activeAnimation = nil }
            renderGeneration &+= 1
        }
    }
    
    /// Camera zoom (1.0 = no zoom, >1 = zoom in, <1 = zoom out)
    public var zoom: Double = 1.0 {
        didSet {
            if !isSteppingAnimation { activeAnimation = nil }
            renderGeneration &+= 1
        }
    }
    
    /// Camera rotation in radians
    public var rotation: Double = 0.0 {
        didSet {
            if !isSteppingAnimation { activeAnimation = nil }
            renderGeneration &+= 1
        }
    }
    
    /// Optional sprite to follow; camera will center on this sprite each frame
    public var followTarget: SpriteID? = nil
    
    /// Incremented when camera or window size changes. Primitives cache screen-space
    /// vertices keyed to this generation to avoid per-frame world→screen transform.
    public internal(set) var renderGeneration: Int = 0

    // MARK: - Smooth Zoom Animation

    /// Environment default for smooth zoom animations (`ZEPHYR_SMOOTH_ZOOM=0` disables).
    public static let envSmoothZoomEnabled: Bool =
        (ProcessInfo.processInfo.environment["ZEPHYR_SMOOTH_ZOOM"] != "0")

    /// Whether mouse-wheel zoom and discrete `ZOOM` transitions animate smoothly.
    public var smoothZoomEnabled: Bool = EngineCameraManager.envSmoothZoomEnabled

    /// Exponential smoothing time constant (seconds) for cursor-anchored wheel zoom.
    public var wheelZoomTimeConstant: Double = 0.075

    /// Cubic ease-out duration (seconds) for discrete camera transitions (`ZOOM Window`, etc.).
    public var zoomTransitionDuration: Double = 0.25

    private var isSteppingAnimation: Bool = false

    private enum ActiveAnimation {
        case wheel(
            targetZoom: Double,
            anchorScreenX: Float,
            anchorScreenY: Float,
            anchorWorldX: Double,
            anchorWorldY: Double,
            windowWidth: Int32,
            windowHeight: Int32,
            justStarted: Bool)
        case transition(
            startOffsetX: Double,
            startOffsetY: Double,
            startZoom: Double,
            targetOffsetX: Double,
            targetOffsetY: Double,
            targetZoom: Double,
            elapsed: Double,
            duration: Double,
            justStarted: Bool)
        case centered(
            targetZoom: Double,
            justStarted: Bool)
    }

    private var activeAnimation: ActiveAnimation? = nil

    /// `true` while a smooth zoom or view transition animation is in progress.
    public var isAnimating: Bool { activeAnimation != nil }

    /// Immediately stops any in-progress zoom or transition animation at the current camera state.
    public func cancelAnimation() {
        activeAnimation = nil
    }

    // MARK: - View History (for ZOOM Previous)

    /// Stack of prior camera states, newest last. Capped at 20 entries.
    /// Pushed just before a zoom command permanently changes the camera.
    private var viewHistory: [CameraState] = []

    /// Snapshots the current camera into `CameraState` and pushes onto the history stack.
    /// Call this *before* executing a ZOOM operation so "ZOOM Previous" can roll back.
    /// Does NOT push during continuous interactive modes (pan, scroll, dynamic drag).
    public func pushViewState() {
        let state = CameraState(
            offsetX: offset.x, offsetY: offset.y,
            zoom: zoom, rotation: rotation)
        viewHistory.append(state)
        if viewHistory.count > 20 {
            viewHistory.removeFirst()
        }
    }

    /// Pops the most recent `CameraState` from the view history and restores it.
    /// - Parameter animated: When `true` and rotation is unchanged, animates smoothly if `smoothZoomEnabled`.
    /// - Returns: `true` if a state was restored, `false` if history is empty.
    @discardableResult
    public func popViewState(animated: Bool = false) -> Bool {
        guard let state = viewHistory.popLast() else { return false }
        if animated && smoothZoomEnabled && abs(state.rotation - rotation) < 1e-9 {
            animateTo(offsetX: state.offsetX, offsetY: state.offsetY, zoom: state.zoom)
        } else {
            offset = (state.offsetX, state.offsetY)
            zoom = state.zoom
            rotation = state.rotation
        }
        return true
    }

    /// Current camera state snapshot (for tab saving, etc.).
    public func currentState() -> CameraState {
        CameraState(offsetX: offset.x, offsetY: offset.y, zoom: zoom, rotation: rotation)
    }

    /// Restore camera from a `CameraState`.
    public func applyState(_ state: CameraState) {
        offset = (state.offsetX, state.offsetY)
        zoom = state.zoom
        rotation = state.rotation
    }

    // MARK: - Initialization

    public init() {}

    // MARK: - Screen → World Transform

    /// Convert screen-space coordinates to world-space using the given camera transform.
    /// Pure math — no mutable state, safe to call from any concurrent actor context.
    /// 
    /// - Parameters:
    ///   - screenX: The physical screen pixel X coordinate (0 at left).
    ///   - screenY: The physical screen pixel Y coordinate (0 at top).
    ///   - cam: A snapshot of the camera parameters.
    /// - Returns: A tuple of `(worldX, worldY)` corresponding to the screen location.
    public nonisolated static func screenToWorld(screenX: Float, screenY: Float, cam: CameraTransform) -> (Double, Double) {
        let zx = Double(screenX) - cam.screenCenterX
        let zy = Double(screenY) - cam.screenCenterY
        let rx = zx / cam.camZoom
        let ry = zy / cam.camZoom

        let rxCos = rx * cam.camCos
        let rySin = ry * cam.camSin
        let outX = rxCos + rySin + cam.camX

        let rxSinNeg = -rx * cam.camSin
        let ryCos = ry * cam.camCos
        let outY = rxSinNeg + ryCos + cam.camY

        return (outX, outY)
    }

    // MARK: - Public Camera API

    public func setPosition(x: Double, y: Double) {
        offset = (x, y)
    }

    public func move(dx: Double, dy: Double) {
        offset.x += dx
        offset.y += dy
    }

    /// Pan the camera by a drag expressed in screen pixels.
    ///
    /// Camera `offset` is stored in world coordinates, so a screen-space drag must
    /// be transformed through the current view rotation before it is applied.
    /// Keeping this conversion here ensures PAN, middle-mouse/touch panning, and
    /// the radial NAV control all follow the currently rotated view axes.
    public func panByScreenDelta(dx: Double, dy: Double) {
        let cr = -rotation
        let cosR = cos(cr)
        let sinR = sin(cr)
        let dCamX = (-cosR * dx - sinR * dy) / zoom
        let dCamY = (sinR * dx - cosR * dy) / zoom
        offset.x += dCamX
        offset.y += dCamY
    }

    public func setZoom(_ newZoom: Double) {
        zoom = max(0.000001, min(newZoom, 1e15))
    }

    public func setRotation(_ radians: Double) {
        rotation = radians
    }

    public func followSprite(_ id1: Int64, _ id2: Int64) {
        followTarget = SpriteID(id1: id1, id2: id2)
    }

    public func stopFollowing() {
        followTarget = nil
    }

    /// Called each frame to update camera if following a target.
    internal func updateFollow(spriteManager: SpriteManager) {
        guard let target = followTarget,
            let sprite = spriteManager.getSprite(for: target)
        else { return }
        
        let newX = sprite.position.0
        let newY = sprite.position.1
        if newX != offset.x || newY != offset.y {
            offset.x = newX
            offset.y = newY
            renderGeneration &+= 1
        }
    }

    // MARK: - Camera Transform Helpers

    /// Build a `CameraTransform` from the current camera state.
    public func currentTransform(windowWidth: Int32, windowHeight: Int32) -> CameraTransform {
        return CameraTransform(
            camX: offset.x, camY: offset.y,
            camZoom: zoom,
            camSin: sin(-rotation), camCos: cos(-rotation),
            screenCenterX: Double(windowWidth) / 2.0,
            screenCenterY: Double(windowHeight) / 2.0
        )
    }

    /// Transform mapping world coords to ABSOLUTE screen coords within a split
    /// pane: a leaf-sized viewport shifted by the leaf origin.
    public func transformForSubRect(originX: Double, originY: Double, width: Int32, height: Int32) -> CameraTransform {
        let base = currentTransform(windowWidth: width, windowHeight: height)
        return CameraTransform(
            camX: base.camX, camY: base.camY, camZoom: base.camZoom,
            camSin: base.camSin, camCos: base.camCos,
            screenCenterX: base.screenCenterX + originX,
            screenCenterY: base.screenCenterY + originY)
    }

    /// Convert screen-space coordinates to world-space.
    internal func screenToWorld(screenX: Float, screenY: Float, windowWidth: Int32, windowHeight: Int32) -> (Double, Double) {
        let cam = currentTransform(windowWidth: windowWidth, windowHeight: windowHeight)
        return Self.screenToWorld(screenX: screenX, screenY: screenY, cam: cam)
    }

    /// Compute the world-space axis-aligned bounding box of the current viewport.
    internal func worldViewportRect(windowWidth: Int32, windowHeight: Int32) -> (minX: Double, minY: Double, maxX: Double, maxY: Double) {
        let cam = currentTransform(windowWidth: windowWidth, windowHeight: windowHeight)
        let w = Float(windowWidth)
        let h = Float(windowHeight)
        let corners: [(Float, Float)] = [(0, 0), (w, 0), (0, h), (w, h)]
        
        var minX = Double.infinity, minY = Double.infinity
        var maxX = -Double.infinity, maxY = -Double.infinity
        
        for (sx, sy) in corners {
            let (wx, wy) = Self.screenToWorld(screenX: sx, screenY: sy, cam: cam)
            minX = Swift.min(minX, wx)
            minY = Swift.min(minY, wy)
            maxX = Swift.max(maxX, wx)
            maxY = Swift.max(maxY, wy)
        }
        return (minX, minY, maxX, maxY)
    }

    /// Convert world-space coordinates to screen-space (static method).
    public nonisolated static func worldToScreen(worldX: Double, worldY: Double, cam: CameraTransform) -> SDL_FPoint {
        let rx = worldX - cam.camX
        let ry = worldY - cam.camY
        let rotX = (rx * cam.camCos) - (ry * cam.camSin)
        let rotY = (rx * cam.camSin) + (ry * cam.camCos)
        return SDL_FPoint(
            x: Float(rotX * cam.camZoom + cam.screenCenterX),
            y: Float(rotY * cam.camZoom + cam.screenCenterY))
    }
    
    internal func transformWorldToScreen(worldX: Double, worldY: Double, cam: CameraTransform) -> SDL_FPoint {
        return Self.worldToScreen(worldX: worldX, worldY: worldY, cam: cam)
    }

    /// Compute the 4×4 camera projection matrix for GPU uniform upload.
    /// This matrix maps 2D world coordinates into NDC (Normalized Device Coordinates)
    /// expected by the SDL GPU API.
    ///
    /// - Parameters:
    ///   - windowW: The width of the viewport.
    ///   - windowH: The height of the viewport.
    /// - Returns: A column-major array of 16 floats representing the 4x4 projection matrix.
    internal func computeMatrix(
        windowW: Double,
        windowH: Double,
        renderOrigin: CADRenderOrigin = .zero
    ) -> [Float] {
        let camX = offset.x - renderOrigin.x
        let camY = offset.y - renderOrigin.y
        let camZoom = zoom
        let cosR = cos(-rotation)
        let sinR = sin(-rotation)

        let a = Float(2.0 * camZoom * cosR / windowW)
        let b = Float(-2.0 * camZoom * sinR / windowW)
        let c = Float(-2.0 * camZoom * (camX * cosR - camY * sinR) / windowW)
        
        let d = Float(-2.0 * camZoom * sinR / windowH)
        let e = Float(-2.0 * camZoom * cosR / windowH)
        let f = Float(2.0 * camZoom * (camX * sinR + camY * cosR) / windowH)

        return [
            a, d, 0.0, 0.0,
            b, e, 0.0, 0.0,
            0.0, 0.0, 1.0, 0.0,
            c, f, 0.0, 1.0
        ]
    }

    /// Compute a 4×4 camera matrix specifically scaled and offset for the GPU ID-buffer pick pass.
    /// This creates a tiny logical viewport (e.g. 9x9 pixels) centered around the mouse cursor,
    /// so the GPU only rasterizes and tests geometry immediately under the mouse.
    /// This is a massive performance optimization over reading back the entire screen buffer.
    internal func computePickMatrix(
        cursorScreenX: Float,
        cursorScreenY: Float,
        windowWidth: Int32,
        windowHeight: Int32,
        renderOrigin: CADRenderOrigin = .zero
    ) -> [Float] {
        let (worldCX, worldCY) = screenToWorld(screenX: cursorScreenX, screenY: cursorScreenY, windowWidth: windowWidth, windowHeight: windowHeight)
        let localCX = worldCX - renderOrigin.x
        let localCY = worldCY - renderOrigin.y
        let cosR = cos(-rotation)
        let sinR = sin(-rotation)

        let ww: Double = 9.0
        let wh: Double = 9.0

        let a = Float(2.0 * zoom * cosR / ww)
        let b = Float(-2.0 * zoom * sinR / ww)
        let c = Float(-2.0 * zoom * (localCX * cosR - localCY * sinR) / ww)

        let d = Float(-2.0 * zoom * sinR / wh)
        let e = Float(-2.0 * zoom * cosR / wh)
        let f = Float(2.0 * zoom * (localCX * sinR + localCY * cosR) / wh)

        return [
            a, d, 0.0, 0.0,
            b, e, 0.0, 0.0,
            0.0, 0.0, 1.0, 0.0,
            c, f, 0.0, 1.0
        ]
    }

    // MARK: - View Zoom

    public func zoomView(factor: Double, screenX: Float, screenY: Float, windowWidth: Int32, windowHeight: Int32) {
        let oldZoom = zoom
        zoom = max(0.000001, min(zoom * factor, 1e15))
        guard abs(zoom - oldZoom) > 1e-9 else { return }

        let zx = Double(screenX) - Double(windowWidth) / 2.0
        let zy = Double(screenY) - Double(windowHeight) / 2.0
        let cr = -rotation
        let cosR = cos(cr)
        let sinR = sin(cr)
        let rx_zl = zx * cosR + zy * sinR
        let ry_zl = -zx * sinR + zy * cosR

        let dz = 1.0 / oldZoom - 1.0 / zoom
        offset.x += dz * rx_zl
        offset.y += dz * ry_zl
    }

    public func zoomViewCentered(factor: Double) {
        guard factor.isFinite, factor > 0 else { return }
        let oldZoom = zoom
        zoom = max(0.000001, min(zoom * factor, 1e15))
        guard abs(zoom - oldZoom) > 1e-9 else { return }
    }

    /// Accumulates a center-anchored zoom step (radial nav +/-) and smoothly eases
    /// toward the target in log-zoom space. The world point at the view center
    /// stays fixed (`offset` is unchanged), matching `zoomViewCentered`.
    public func smoothZoomViewCentered(factor: Double) {
        guard factor.isFinite, factor > 0 else { return }
        if !smoothZoomEnabled {
            zoomViewCentered(factor: factor)
            return
        }

        let baseZoom: Double
        if case .centered(let prevTarget, _) = activeAnimation {
            let reversed = (factor > 1.0 && prevTarget < zoom) || (factor < 1.0 && prevTarget > zoom)
            baseZoom = reversed ? zoom : prevTarget
        } else {
            baseZoom = zoom
        }

        let targetZoom = max(0.000001, min(baseZoom * factor, 1e15))
        if abs(log(targetZoom / max(zoom, 1e-9))) < 0.0005 {
            activeAnimation = nil
            return
        }

        activeAnimation = .centered(targetZoom: targetZoom, justStarted: true)
    }

    /// Accumulates a cursor-anchored mouse-wheel / keyboard zoom step and smoothly eases toward it in log-zoom space.
    public func smoothZoomView(factor: Double, screenX: Float, screenY: Float, windowWidth: Int32, windowHeight: Int32) {
        guard factor.isFinite, factor > 0 else { return }
        if !smoothZoomEnabled {
            zoomView(factor: factor, screenX: screenX, screenY: screenY, windowWidth: windowWidth, windowHeight: windowHeight)
            return
        }

        let baseZoom: Double
        let anchorWX: Double
        let anchorWY: Double

        if case .wheel(let prevTarget, let prevSX, let prevSY, let prevWX, let prevWY, let prevW, let prevH, _) = activeAnimation {
            let reversed = (factor > 1.0 && prevTarget < zoom) || (factor < 1.0 && prevTarget > zoom)
            baseZoom = reversed ? zoom : prevTarget
            let cursorMoved = hypot(Double(screenX - prevSX), Double(screenY - prevSY)) > 1.0
            if !cursorMoved && prevW == windowWidth && prevH == windowHeight {
                anchorWX = prevWX
                anchorWY = prevWY
            } else {
                (anchorWX, anchorWY) = screenToWorld(screenX: screenX, screenY: screenY, windowWidth: windowWidth, windowHeight: windowHeight)
            }
        } else {
            baseZoom = zoom
            (anchorWX, anchorWY) = screenToWorld(screenX: screenX, screenY: screenY, windowWidth: windowWidth, windowHeight: windowHeight)
        }

        let targetZoom = max(0.000001, min(baseZoom * factor, 1e15))
        if abs(log(targetZoom / max(zoom, 1e-9))) < 0.0005 {
            activeAnimation = nil
            return
        }

        activeAnimation = .wheel(
            targetZoom: targetZoom,
            anchorScreenX: screenX,
            anchorScreenY: screenY,
            anchorWorldX: anchorWX,
            anchorWorldY: anchorWY,
            windowWidth: windowWidth,
            windowHeight: windowHeight,
            justStarted: true)
    }

    /// Smoothly transitions the camera to `(offsetX, offsetY, targetZoom)` using log-zoom cubic ease-out
    /// and perspective-linear pan coupling so points move in straight lines on screen.
    public func animateTo(offsetX: Double, offsetY: Double, zoom targetZoomRaw: Double, duration: Double? = nil) {
        let targetZoom = max(0.000001, min(targetZoomRaw, 1e15))
        guard offsetX.isFinite, offsetY.isFinite, targetZoom.isFinite else { return }
        let dur = duration ?? zoomTransitionDuration
        if !smoothZoomEnabled || dur <= 0 {
            activeAnimation = nil
            zoom = targetZoom
            offset = (offsetX, offsetY)
            return
        }
        // A duplicate request for the transition already in flight (e.g. the
        // radial nav firing Extents on press and release) must not restart it.
        if case .transition(_, _, _, let curTargetOX, let curTargetOY, let curTargetZ, _, _, _) = activeAnimation,
           abs(curTargetOX - offsetX) < 1e-9,
           abs(curTargetOY - offsetY) < 1e-9,
           abs(curTargetZ - targetZoom) < 1e-9 {
            return
        }
        if abs(log(targetZoom / max(zoom, 1e-9))) < 1e-6
            && abs(offsetX - offset.x) < 1e-9
            && abs(offsetY - offset.y) < 1e-9 {
            activeAnimation = nil
            zoom = targetZoom
            offset = (offsetX, offsetY)
            return
        }
        activeAnimation = .transition(
            startOffsetX: offset.x,
            startOffsetY: offset.y,
            startZoom: zoom,
            targetOffsetX: offsetX,
            targetOffsetY: offsetY,
            targetZoom: targetZoom,
            elapsed: 0.0,
            duration: dur,
            justStarted: true)
    }

    /// Advances the active zoom or view transition animation by `deltaSec`.
    /// - Returns: `true` if the camera was updated on this frame (including the final snap frame).
    @discardableResult
    public func stepAnimation(deltaSec: Double) -> Bool {
        guard let anim = activeAnimation else { return false }

        isSteppingAnimation = true
        defer { isSteppingAnimation = false }

        switch anim {
        case .wheel(let targetZoom, let anchorSX, let anchorSY, let anchorWX, let anchorWY, let winW, let winH, let justStarted):
            let dt = justStarted
                ? min(max(deltaSec, 0.0), 1.0 / 60.0)
                : min(max(deltaSec, 0.0), 0.05)

            let logCurr = log(max(zoom, 1e-9))
            let logTarget = log(max(targetZoom, 1e-9))
            let diff = logTarget - logCurr
            let newZoom: Double
            if abs(diff) < 0.0005 || wheelZoomTimeConstant <= 0 {
                newZoom = targetZoom
                activeAnimation = nil
            } else {
                let alpha = 1.0 - exp(-dt / wheelZoomTimeConstant)
                newZoom = max(0.000001, min(exp(logCurr + diff * alpha), 1e15))
                if abs(log(targetZoom / max(newZoom, 1e-9))) < 0.0005 {
                    activeAnimation = nil
                } else {
                    activeAnimation = .wheel(
                        targetZoom: targetZoom,
                        anchorScreenX: anchorSX,
                        anchorScreenY: anchorSY,
                        anchorWorldX: anchorWX,
                        anchorWorldY: anchorWY,
                        windowWidth: winW,
                        windowHeight: winH,
                        justStarted: false)
                }
            }

            let zx = Double(anchorSX) - Double(winW) / 2.0
            let zy = Double(anchorSY) - Double(winH) / 2.0
            let cr = -rotation
            let cosR = cos(cr)
            let sinR = sin(cr)
            let rx = (zx * cosR + zy * sinR) / newZoom
            let ry = (-zx * sinR + zy * cosR) / newZoom
            zoom = newZoom
            offset = (anchorWX - rx, anchorWY - ry)
            return true

        case .centered(let targetZoom, let justStarted):
            let dt = justStarted
                ? min(max(deltaSec, 0.0), 1.0 / 60.0)
                : min(max(deltaSec, 0.0), 0.05)

            let logCurr = log(max(zoom, 1e-9))
            let logTarget = log(max(targetZoom, 1e-9))
            let diff = logTarget - logCurr
            let newZoom: Double
            if abs(diff) < 0.0005 || wheelZoomTimeConstant <= 0 {
                newZoom = targetZoom
                activeAnimation = nil
            } else {
                let alpha = 1.0 - exp(-dt / wheelZoomTimeConstant)
                newZoom = max(0.000001, min(exp(logCurr + diff * alpha), 1e15))
                if abs(log(targetZoom / max(newZoom, 1e-9))) < 0.0005 {
                    activeAnimation = nil
                } else {
                    activeAnimation = .centered(targetZoom: targetZoom, justStarted: false)
                }
            }

            zoom = newZoom
            return true

        case .transition(let startOX, let startOY, let startZ, let targetOX, let targetOY, let targetZ, let elapsed, let duration, let justStarted):
            let dt = justStarted
                ? min(max(deltaSec, 0.0), 1.0 / 60.0)
                : min(max(deltaSec, 0.0), 0.05)

            let newElapsed = elapsed + dt
            if newElapsed >= duration {
                zoom = targetZ
                offset = (targetOX, targetOY)
                activeAnimation = nil
                return true
            }

            let rawT = max(0.0, min(newElapsed / duration, 1.0))
            let easedT = 1.0 - pow(1.0 - rawT, 3.0)
            let logZ0 = log(max(startZ, 1e-9))
            let logZ1 = log(max(targetZ, 1e-9))
            let curZoom = max(0.000001, min(exp(logZ0 + (logZ1 - logZ0) * easedT), 1e15))

            let invZ0 = 1.0 / startZ
            let invZ1 = 1.0 / targetZ
            let invZ = 1.0 / curZoom
            let denom = invZ0 - invZ1
            let u = abs(denom) > 1e-12 * max(invZ0, invZ1) ? (invZ0 - invZ) / denom : easedT

            let curOX = startOX + (targetOX - startOX) * u
            let curOY = startOY + (targetOY - startOY) * u

            zoom = curZoom
            offset = (curOX, curOY)
            activeAnimation = .transition(
                startOffsetX: startOX,
                startOffsetY: startOY,
                startZoom: startZ,
                targetOffsetX: targetOX,
                targetOffsetY: targetOY,
                targetZoom: targetZ,
                elapsed: newElapsed,
                duration: duration,
                justStarted: false)
            return true
        }
    }
}
