import Foundation
import SwiftSDL

// =========================================================================
// MARK: - FrameProfile
//
// Per-window main-thread cost breakdown for one 60-frame measurement
// window. Buckets accumulate milliseconds; counters accumulate events.
// Printed beside [FrameTiming] (see EngineRenderer render paths) and reset
// with it, so the two lines always describe the same frames.
//
// Why a two-parameter sampler: the wrapped regions include `uiBuilder`,
// itself a non-escaping closure parameter. A curried sampler would return
// an escaping closure and could not capture it; taking the body as the
// final (non-escaping) parameter keeps every call site a single trailing-
// closure expression: `engine.profileSample(\.panelsMs) { uiBuilder() }`.
//
// Bucket guide:
//   overlayMs     vector overlays + feature overlay (foreground draw lists)
//   panelsMs      whole uiBuilder() (AppUI.render); the named panel buckets
//                 below are subsets measured inside it — panelsMs minus
//                 their sum is un-attributed chrome/dialog cost
//   layersMs / blocksMs / propertiesMs / ribbonMs / commandLineMs
//                 per-panel render cost (AppUI)
//   spritesMs     post-UI sprite submission (renderPrimarySprites / leaves)
//   pickMs        GPU ID-buffer pick pass (expected ~0; armed only on click)
//   imguiUploadMs ImGui draw-data CPU upload
//   swapWaitMs    SDL_WaitAndAcquireGPUSwapchainTexture (present/queue stall;
//                 large here with small everything else = GPU-bound)
//   cadPassMs     drawCADChunks CPU submit loop
//
// Counters guide:
//   textureUploads/Bytes  uploadToGPUTexture calls (font atlas init is
//                 one-off; nonzero during steady pan = text re-raster path)
//   blockPreviewBuilds    BlockPreview.build calls (row cache misses + clicks)
//   layerOrderRecomputes  orderedVisibleLayers evaluations
//   splineDecompositions  Bezier decompositions (drained from the
//                 thread-safe CurveScreenTessellation counter at print time)
// =========================================================================

public struct FrameProfile: Sendable {
    public var overlayMs: Double = 0
    public var panelsMs: Double = 0
    public var layersMs: Double = 0
    public var layersStripsMs: Double = 0
    public var layersRowsMs: Double = 0
    public var blocksMs: Double = 0
    public var propertiesMs: Double = 0
    public var ribbonMs: Double = 0
    public var commandLineMs: Double = 0
    public var spritesMs: Double = 0
    public var pickMs: Double = 0
    public var imguiUploadMs: Double = 0
    public var swapWaitMs: Double = 0
    public var cadPassMs: Double = 0
    public var syncRebuildMs: Double = 0
    public var asyncLaunchMs: Double = 0
    public var applyMs: Double = 0
    public var swapPollMs: Double = 0
    public var textureUploads: UInt64 = 0
    public var textureUploadBytes: UInt64 = 0
    public var blockPreviewBuilds: UInt64 = 0
    public var layerRowsRendered: UInt64 = 0
    public var layerWarmups: UInt64 = 0
    public var blockRowsRendered: UInt64 = 0
    public var blockWarmups: UInt64 = 0
    public var layerOrderRecomputes: UInt64 = 0
    public var splineDecompositions: UInt64 = 0
    public var splineCacheHits: UInt64 = 0
    public var textTextureHits: UInt64 = 0

    public init() {}

    public mutating func reset() {
        self = FrameProfile()
    }

    /// Per-frame means over the window. Guards against a zero frame count
    /// (empty window) rather than producing NaN in the log.
    public func mean(over frames: Double) -> FrameProfile {
        guard frames > 0 else { return FrameProfile() }
        let divisor = UInt64(max(1, Int(frames)))
        var out = FrameProfile()
        out.overlayMs = overlayMs / frames
        out.panelsMs = panelsMs / frames
        out.layersMs = layersMs / frames
    out.layersStripsMs = layersStripsMs / frames
    out.layersRowsMs = layersRowsMs / frames
        out.blocksMs = blocksMs / frames
        out.propertiesMs = propertiesMs / frames
        out.ribbonMs = ribbonMs / frames
        out.commandLineMs = commandLineMs / frames
        out.spritesMs = spritesMs / frames
        out.pickMs = pickMs / frames
        out.imguiUploadMs = imguiUploadMs / frames
        out.swapWaitMs = swapWaitMs / frames
        out.cadPassMs = cadPassMs / frames
        out.syncRebuildMs = syncRebuildMs / frames
        out.asyncLaunchMs = asyncLaunchMs / frames
        out.applyMs = applyMs / frames
        out.swapPollMs = swapPollMs / frames
        out.textureUploads = textureUploads / divisor
        out.textureUploadBytes = textureUploadBytes / divisor
        out.blockPreviewBuilds = blockPreviewBuilds
        out.layerRowsRendered = layerRowsRendered
        out.layerWarmups = layerWarmups
        out.blockRowsRendered = blockRowsRendered
        out.blockWarmups = blockWarmups
        out.layerOrderRecomputes = layerOrderRecomputes
        out.splineDecompositions = splineDecompositions
        out.splineCacheHits = splineCacheHits
        out.textTextureHits = textTextureHits
        return out
    }

    /// One parseable log line. Millisecond buckets print as window means;
    /// counters print as window totals.
    public func reportLine(frames: Double) -> String {
        // NOTE: built with interpolation, not one multi-arg
        // String(format:...). A single 23-argument mixed Double/UInt64
        // format misaligns varargs on Windows ARM64 (values shift;
        // caught by FrameProfileTests). Per-value %.2f calls are fine.
        let m = mean(over: frames)
        func f(_ v: Double) -> String { String(format: "%.2f", v) }
        let mb = String(format: "%.2f", Double(textureUploadBytes) / 1_048_576.0)
        return "[FrameProfile] overlay:\(f(m.overlayMs)) panels:\(f(m.panelsMs))"
            + "(layers:\(f(m.layersMs)) blocks:\(f(m.blocksMs)) props:\(f(m.propertiesMs))"
            + " ribbon:\(f(m.ribbonMs)) cmd:\(f(m.commandLineMs))"
            + " sprites:\(f(m.spritesMs)) pick:\(f(m.pickMs))"
            + " swapWait:\(f(m.swapWaitMs)) imguiUp:\(f(m.imguiUploadMs))"
            + " cadPass:\(f(m.cadPassMs))"
            + " cadD:\(f(m.syncRebuildMs))/\(f(m.asyncLaunchMs))/\(f(m.applyMs))/\(f(m.swapPollMs))"
            + " strips:\(f(m.layersStripsMs)) rows:\(f(m.layersRowsMs))"
            + " uploads:\(m.textureUploads)/\(mb)MB"
            + " previews:\(blockPreviewBuilds) layerOrders:\(layerOrderRecomputes)"
            + " splines:\(splineDecompositions)/\(splineCacheHits)"
            + " rows:L\(layerRowsRendered)/B\(blockRowsRendered)"
            + " warm:L\(layerWarmups)/B\(blockWarmups)"
            + " txtHits:\(textTextureHits)"
    }
}

extension PhrostEngine {
    /// Time `body` with a nanosecond clock and accumulate milliseconds into
    /// a profile bucket. Zero-cost contract: two SDL_GetTicksNS calls plus
    /// one Double add per wrapped region (~100 ns total).
    @discardableResult
    @inline(__always)
    public func profileSample<T>(
        _ keyPath: WritableKeyPath<FrameProfile, Double>,
        _ body: () -> T
    ) -> T {
        let start = SDL_GetTicksNS()
        let result = body()
        _frameProfile[keyPath: keyPath] += Double(SDL_GetTicksNS() &- start) / 1_000_000.0
        return result
    }

    /// Nanosecond clock for manual regions. Panels live in the
    /// Zephyr target, which cannot import SwiftSDL, so they
    /// cannot call SDL_GetTicksNS directly.
    public func nowNs() -> UInt64 { SDL_GetTicksNS() }

    /// Manual-bucket add for regions a trailing closure cannot wrap
    /// (early returns between start and end). Prefers profileSample
    /// where the region is straight-line.
    public func profileAdd(
        _ keyPath: WritableKeyPath<FrameProfile, Double>,
        milliseconds: Double
    ) {
        _frameProfile[keyPath: keyPath] += milliseconds
    }

    public func profileCount(
        _ keyPath: WritableKeyPath<FrameProfile, UInt64>,
        by amount: UInt64 = 1
    ) {
        _frameProfile[keyPath: keyPath] &+= amount
    }
}
