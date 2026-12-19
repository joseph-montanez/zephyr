import Foundation
import CSDL3
import SwiftSDL

/// Clamps GPU viewport and scissor rectangles strictly inside the active
/// render target dimensions so SDL3's `SDL_SetGPUScissor` / `SDL_SetGPUViewport`
/// validation never observes `x + w > targetWidth` or `y + h > targetHeight`
/// from DPI rounding, ImGui clip rects, or 1-frame resize lags.
public enum GPURenderBounds {
    /// Clamps a pixel-space scissor rectangle `[minX, maxX] × [minY, maxY]`
    /// to `[0, targetWidth] × [0, targetHeight]`.
    /// Returns `nil` when the render target or clamped intersection is empty
    /// or any coordinate is non-finite.
    public static func clampedScissor(
        minX: Float,
        minY: Float,
        maxX: Float,
        maxY: Float,
        targetWidth: UInt32,
        targetHeight: UInt32
    ) -> SDL_Rect? {
        guard targetWidth > 0, targetHeight > 0,
              minX.isFinite, minY.isFinite, maxX.isFinite, maxY.isFinite
        else { return nil }

        let maxWi = Int32(min(targetWidth, UInt32(Int32.max)))
        let maxHi = Int32(min(targetHeight, UInt32(Int32.max)))
        let maxW = Double(maxWi)
        let maxH = Double(maxHi)

        let cMinX = max(0.0, min(Double(minX), maxW))
        let cMinY = max(0.0, min(Double(minY), maxH))
        let cMaxX = max(0.0, min(Double(maxX), maxW))
        let cMaxY = max(0.0, min(Double(maxY), maxH))

        guard cMaxX > cMinX, cMaxY > cMinY else { return nil }

        let x1 = Int32(cMinX.rounded(.down))
        let y1 = Int32(cMinY.rounded(.down))
        let x2 = min(maxWi, Int32(cMaxX.rounded(.up)))
        let y2 = min(maxHi, Int32(cMaxY.rounded(.up)))
        let w = x2 - x1
        let h = y2 - y1

        guard w > 0, h > 0 else { return nil }
        return SDL_Rect(x: x1, y: y1, w: w, h: h)
    }

    /// Computes a pixel-space viewport and scissor rectangle for a split-pane
    /// leaf rect in window points, clamping both endpoints inside the render
    /// target so independent origin/size rounding cannot overflow `targetWidth`
    /// or `targetHeight`.
    public static func clampedLeafViewportAndScissor(
        rect: PaneRect,
        scaleX: Float,
        scaleY: Float,
        targetWidth: UInt32,
        targetHeight: UInt32
    ) -> (viewport: SDL_GPUViewport, scissor: SDL_Rect)? {
        guard targetWidth > 0, targetHeight > 0,
              scaleX.isFinite, scaleY.isFinite, scaleX > 0, scaleY > 0,
              rect.x.isFinite, rect.y.isFinite, rect.w.isFinite, rect.h.isFinite,
              rect.w > 0, rect.h > 0
        else { return nil }

        let maxWi = Int32(min(targetWidth, UInt32(Int32.max)))
        let maxHi = Int32(min(targetHeight, UInt32(Int32.max)))
        let maxW = Double(maxWi)
        let maxH = Double(maxHi)

        let minX = max(0.0, min(Double(rect.x) * Double(scaleX), maxW))
        let maxX = max(0.0, min(Double(rect.x + rect.w) * Double(scaleX), maxW))
        let minY = max(0.0, min(Double(rect.y) * Double(scaleY), maxH))
        let maxY = max(0.0, min(Double(rect.y + rect.h) * Double(scaleY), maxH))

        let x1 = max(0, min(Int32(minX.rounded()), maxWi))
        let x2 = max(0, min(Int32(maxX.rounded()), maxWi))
        let y1 = max(0, min(Int32(minY.rounded()), maxHi))
        let y2 = max(0, min(Int32(maxY.rounded()), maxHi))
        let w = x2 - x1
        let h = y2 - y1

        guard w > 0, h > 0 else { return nil }

        var viewport = SDL_GPUViewport()
        viewport.x = Float(x1)
        viewport.y = Float(y1)
        viewport.w = Float(w)
        viewport.h = Float(h)
        viewport.min_depth = 0
        viewport.max_depth = 1

        let scissor = SDL_Rect(x: x1, y: y1, w: w, h: h)
        return (viewport, scissor)
    }
}
