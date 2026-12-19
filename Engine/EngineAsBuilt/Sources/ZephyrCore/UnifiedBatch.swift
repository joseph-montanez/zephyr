import Foundation
import SwiftSDL

// =========================================================================
// MARK: - Unified Batch (Step 1 scaffolding, behind ZEPHYR_UNIFIED_BATCH)
//
// 32-byte scalar-field vertex shared by solids, AA lines, and (Step 3)
// SDF glyph quads. Field order is the contract: x@0 y@4 u@8 v@12
// color@16 entityIndex@20 mode@24 aux@28, stride 32. Scalar Floats keep
// 4-byte alignment everywhere (Swift, C, HLSL, MSL) so no implicit
// padding can drift an offset between languages.
// =========================================================================

/// Draw mode carried per vertex. Step 1 uses 0 only; 1 (SDF) and 2 (AA
/// line) land in Steps 3 and 2.
public enum UnifiedBatchMode: UInt32, Sendable {
    case solid = 0
    case sdfText = 1
    case aaLine = 2
}

public struct UnifiedCADVertex: Sendable {
    public var x: Float
    public var y: Float
    public var u: Float
    public var v: Float
    /// Packed little-endian RGBA8 (matches UBYTE4_NORM fetch).
    public var color: UInt32
    public var entityIndex: UInt32
    public var mode: UInt32
    /// Explicit tail pad. Reserved for atlasLayer / sdfSpread (Step 3).
    public var aux: UInt32

    public static let stride = 32
    public static let offX = 0
    public static let offY = 4
    public static let offU = 8
    public static let offV = 12
    public static let offColor = 16
    public static let offEntityIndex = 20
    public static let offMode = 24
    public static let offAux = 28

    public init(
        x: Float, y: Float, u: Float = 0, v: Float = 0,
        r: Float, g: Float, b: Float, a: Float,
        entityIndex: UInt32 = 0, mode: UnifiedBatchMode = .solid, aux: UInt32 = 0
    ) {
        self.x = x
        self.y = y
        self.u = u
        self.v = v
        self.color = Self.packColor(r: r, g: g, b: b, a: a)
        self.entityIndex = entityIndex
        self.mode = mode.rawValue
        self.aux = aux
    }

    public init(
        x: Float, y: Float, u: Float = 0, v: Float = 0,
        packedColor: UInt32,
        entityIndex: UInt32 = 0, mode: UnifiedBatchMode = .solid, aux: UInt32 = 0
    ) {
        self.x = x
        self.y = y
        self.u = u
        self.v = v
        self.color = packedColor
        self.entityIndex = entityIndex
        self.mode = mode.rawValue
        self.aux = aux
    }

    /// Convert one legacy vertex to the unified layout. Color packs
    /// through the clamping packer; the caller sets the mode (solid for
    /// fills, aaLine for analytical-AA quads whose uv already encodes
    /// (coreHalfPixels, signedDistancePixels)).
    public init(converting legacy: CADVertex, mode: UnifiedBatchMode = .solid) {
        self.x = legacy.x
        self.y = legacy.y
        self.u = legacy.u
        self.v = legacy.v
        self.color = Self.packColor(r: legacy.r, g: legacy.g, b: legacy.b, a: legacy.a)
        self.entityIndex = legacy.entityIndex
        self.mode = mode.rawValue
        self.aux = 0
    }

    /// Clamp-then-round packing. The old float4 path clamped implicitly
    /// at the rasterizer; UInt32 conversion traps on out-of-range and
    /// NaN, so the clamp lives here. NaN maps to 0.
    public static func packColor(r: Float, g: Float, b: Float, a: Float) -> UInt32 {
        func byte(_ v: Float) -> UInt32 {
            guard v.isFinite else { return 0 }
            let clamped = min(max(v, 0.0), 1.0)
            return UInt32((clamped * 255.0).rounded())
        }
        return byte(r) | (byte(g) << 8) | (byte(b) << 16) | (byte(a) << 24)
    }
}

/// 32-byte instance record for GPU-expanded screen-space strokes and dots.
/// Field order is the cross-language contract (ax@0 ay@4 bx@8 by@12
/// color@16 widthPx@20 entityIndex@24 flags@28, stride 32).
public struct CADStrokeInstance: Sendable {
    public var ax: Float
    public var ay: Float
    public var bx: Float
    public var by: Float
    /// Packed little-endian RGBA8 (matches UBYTE4_NORM fetch).
    public var color: UInt32
    /// Physical screen-space width in pixels (>= 1.0).
    public var widthPx: Float
    public var entityIndex: UInt32
    /// Bit 0 = antiAliasEligible, Bit 1 = isDot.
    public var flags: UInt32

    public static let stride = 32
    public static let offAx = 0
    public static let offAy = 4
    public static let offBx = 8
    public static let offBy = 12
    public static let offColor = 16
    public static let offWidthPx = 20
    public static let offEntityIndex = 24
    public static let offFlags = 28

    public static let flagAntiAlias: UInt32 = 1 << 0
    public static let flagDot: UInt32 = 1 << 1

    public init(
        ax: Float,
        ay: Float,
        bx: Float,
        by: Float,
        packedColor: UInt32,
        widthPx: Float,
        entityIndex: UInt32 = 0,
        flags: UInt32 = 0
    ) {
        self.ax = ax
        self.ay = ay
        self.bx = bx
        self.by = by
        self.color = packedColor
        self.widthPx = widthPx
        self.entityIndex = entityIndex
        self.flags = flags
    }

    public init(
        ax: Float,
        ay: Float,
        bx: Float,
        by: Float,
        r: Float,
        g: Float,
        b: Float,
        a: Float,
        widthPx: Float,
        entityIndex: UInt32 = 0,
        flags: UInt32 = 0
    ) {
        self.init(
            ax: ax,
            ay: ay,
            bx: bx,
            by: by,
            packedColor: UnifiedCADVertex.packColor(r: r, g: g, b: b, a: a),
            widthPx: widthPx,
            entityIndex: entityIndex,
            flags: flags
        )
    }
}

/// The unified batcher is the only CAD draw path. It shipped behind the
/// `ZEPHYR_UNIFIED_BATCH` gate through Checkpoint 3; the gate and the
/// legacy 36-byte CAD pipelines were removed with it.
public enum UnifiedBatchPath {
    public static let vertexStride = UnifiedCADVertex.stride
}

/// Key for one packed glyph: resolved font file (style already baked into
/// the path) + Unicode codepoint. Canonical 64px SDF raster for every
/// entry, so size is never part of the key.
public struct GlyphCacheKey: Hashable, Sendable {
    public let fontPath: String
    public let codepoint: UInt32
    public init(fontPath: String, codepoint: UInt32) {
        self.fontPath = fontPath
        self.codepoint = codepoint
    }
}

/// One packed glyph cell. Bearings use the SDF font's own metrics
/// (`minx`/`maxy` equal the plain ink bearings — verified for H/A/i in
/// `SDFSpikeTests`); `padL`/`padT` are the measured ink offsets inside
/// the cell, so placement needs no magic spread constant.
public struct GlyphEntry: Sendable {
    public var uvX: Float
    public var uvY: Float
    public var uvW: Float
    public var uvH: Float
    public var cellW: Int
    public var cellH: Int
    public var padL: Int
    public var padT: Int
    public var padR: Int
    public var padB: Int
    public var bearingX: Int
    public var bearingY: Int
    public var advance: Int
    public init(uvX: Float, uvY: Float, uvW: Float, uvH: Float, cellW: Int, cellH: Int, padL: Int, padT: Int, padR: Int, padB: Int, bearingX: Int, bearingY: Int, advance: Int) {
        self.uvX = uvX
        self.uvY = uvY
        self.uvW = uvW
        self.uvH = uvH
        self.cellW = cellW
        self.cellH = cellH
        self.padL = padL
        self.padT = padT
        self.padR = padR
        self.padB = padB
        self.bearingX = bearingX
        self.bearingY = bearingY
        self.advance = advance
    }
}

/// Fragment uniform for the uber-shader (16 bytes, space3/[[buffer(0)]]).
/// `sdfSpreadPx` is the measured SDF spread in atlas texels (8 for the
/// bundled FreeType rasterizer — re-measured per font at pack time, see
/// `UnifiedAtlas.sdfSpreadPx`).
public struct UnifiedFragUniform: Sendable {
    public var atlasSize: Float
    public var sdfSpreadPx: Float
    public var glyphFadeMinScale: Float
    public var glyphFadeMaxScale: Float
    public init(
        atlasSize: Float,
        sdfSpreadPx: Float,
        glyphFadeMinScale: Float = 0,
        glyphFadeMaxScale: Float = 0
    ) {
        self.atlasSize = atlasSize
        self.sdfSpreadPx = sdfSpreadPx
        self.glyphFadeMinScale = glyphFadeMinScale
        self.glyphFadeMaxScale = glyphFadeMaxScale
    }
}

// =========================================================================
// MARK: - Unified Atlas (Steps 1-3: white block, generation, glyph packer)
//
// Main-actor owned. `generation` stamps every chunk built against the
// current page; a reset bumps it and callers invalidate all cached
// chunks (see antiAliasLines.didSet precedent). Dirty rects live on the
// atlas, never on a single VertexBuildResult, so a superseded build can
// never orphan a packed-but-never-uploaded glyph.
//
// Step 3 adds the CPU side: staging bytes, a shelf packer with a 2px
// margin around every glyph, the glyph entry table, and the measured
// SDF spread. GPU upload happens in `drainUploads`, called from
// `applyVertexBuild` — never tied to one build result's survival.
// =========================================================================

@MainActor
public final class UnifiedAtlas {
    public static let size = 2048
    public static let whiteBlockPixels = 4
    /// Empty margin kept around every packed glyph (and the white block).
    public static let glyphMargin = 2
    /// Shelf rows start past the reserved white-block strip.
    private static let packerStartX = 8

    public private(set) var generation: Int = 0
    public private(set) var dirtyRects: [(x: Int, y: Int, w: Int, h: Int)] = []

    /// Measured SDF spread in atlas texels. Refined by the first packed
    /// glyph (spike: uniformly 8); later packs assert the match.
    public private(set) var sdfSpreadPx: Float = 8

    /// CPU staging bytes (R8), allocated lazily on first pack. Plain
    /// array (never optional) so subscript writes always land in place.
    private var staging = [UInt8]()
    /// Packed glyph table.
    private var entries: [GlyphCacheKey: GlyphEntry] = [:]
    /// Shelf packer cursor.
    private var cursorX = packerStartX
    private var cursorY = 0
    private var rowH = 0

    /// Center UV of the 4x4 white block at (0,0).
    public var whiteUV: (u: Float, v: Float) {
        let s = Float(Self.size)
        return (u: 2.0 / s, v: 2.0 / s)
    }

    public init() {}

    public func entry(for key: GlyphCacheKey) -> GlyphEntry? {
        entries[key]
    }

    public var packedGlyphCount: Int { entries.count }

    public func queueDirty(x: Int, y: Int, w: Int, h: Int) {
        dirtyRects.append((x: x, y: y, w: w, h: h))
    }

    public func takeDirty() -> [(x: Int, y: Int, w: Int, h: Int)] {
        let pending = dirtyRects
        dirtyRects.removeAll(keepingCapacity: true)
        return pending
    }

    public var hasPendingUploads: Bool { !dirtyRects.isEmpty }

    /// Bump the generation after an overflow reset. Callers must
    /// invalidate every cached chunk across all panes/windows; any
    /// in-flight detached build stamped with the old generation is
    /// discarded at the top of applyVertexBuild.
    public func bumpGeneration() {
        generation &+= 1
        dirtyRects.removeAll(keepingCapacity: true)
    }

    private func ensureStaging() {
        if staging.isEmpty {
            staging = [UInt8](repeating: 0, count: Self.size * Self.size)
            writeWhiteBlock()
        }
    }

    private func writeWhiteBlock() {
        guard !staging.isEmpty else { return }
        let b = Self.whiteBlockPixels
        for y in 0..<b {
            for x in 0..<b {
                staging[y * Self.size + x] = 255
            }
        }
        queueDirty(x: 0, y: 0, w: b, h: b)
    }

    /// Pack one rasterized SDF cell (R8 bytes, row-major, `w`×`h`) at the
    /// shelf cursor. `padL`/`padT`/`padR`/`padB` are the measured ink
    /// offsets inside the cell; `bearingX`/`bearingY` are the SDF
    /// `minx`/`maxy`. Returns nil when the cell does not fit (caller
    /// applies the single-reset rule).
    public func pack(
        key: GlyphCacheKey,
        bytes: [UInt8],
        w: Int, h: Int,
        padL: Int, padT: Int,
        padR: Int, padB: Int,
        bearingX: Int, bearingY: Int,
        advance: Int,
        measuredSpread: Float
    ) -> GlyphEntry? {
        if let existing = entries[key] { return existing }
        ensureStaging()
        guard w > 0, h > 0, bytes.count >= w * h else { return nil }
        let m = Self.glyphMargin
        let cellW = w + m * 2, cellH = h + m * 2
        guard cellW <= Self.size, cellH <= Self.size else { return nil }
        if cursorX + cellW > Self.size {
            cursorX = 0
            cursorY += rowH
            rowH = 0
        }
        // Never let a shelf overlap the reserved white-block strip.
        if cursorY < Self.whiteBlockPixels + m, cursorX < Self.whiteBlockPixels + m {
            cursorX = Self.whiteBlockPixels + m
            if cursorX + cellW > Self.size { return nil }
        }
        guard cursorY + cellH <= Self.size else { return nil }
        let ax = cursorX + m, ay = cursorY + m
        guard !staging.isEmpty else { return nil }
        for row in 0..<h {
            let srcBase = row * w
            let dstBase = (ay + row) * Self.size + ax
            staging.replaceSubrange(dstBase..<(dstBase + w), with: bytes[srcBase..<(srcBase + w)])
        }
        let entry = GlyphEntry(
            uvX: Float(ax) / Float(Self.size),
            uvY: Float(ay) / Float(Self.size),
            uvW: Float(w) / Float(Self.size),
            uvH: Float(h) / Float(Self.size),
            cellW: w, cellH: h,
            padL: padL, padT: padT,
            padR: padR, padB: padB,
            bearingX: bearingX, bearingY: bearingY,
            advance: advance)
        entries[key] = entry
        queueDirty(x: ax, y: ay, w: w, h: h)
        cursorX += cellW
        rowH = max(rowH, cellH)
        if entries.count == 1 {
            sdfSpreadPx = measuredSpread
        }
        return entry
    }

    /// Clear every packed glyph and restart the packer, keeping the white
    /// block. Part of the overflow single-reset rule; the caller bumps the
    /// generation and invalidates all cached chunks.
    public func resetForCurrentBuild() {
        entries.removeAll()
        cursorX = Self.packerStartX
        cursorY = 0
        rowH = 0
        dirtyRects.removeAll(keepingCapacity: true)
        if !staging.isEmpty {
            staging = [UInt8](repeating: 0, count: Self.size * Self.size)
            writeWhiteBlock()
        }
    }

    /// Upload every pending dirty rect into `texture`. Staging persists on
    /// the atlas, so the transfer buffer may be released right after
    /// submit; submission order guarantees the copy lands before the next
    /// render pass reads it.
    @discardableResult
    public func drainUploads(device: OpaquePointer, texture: OpaquePointer?) -> Bool {
        guard let texture, hasPendingUploads, !staging.isEmpty else { return false }
        let rects = takeDirty()
        guard let cmd = SDL_AcquireGPUCommandBuffer(device) else { return false }
        guard let cp = SDL_BeginGPUCopyPass(cmd) else {
            SDL_CancelGPUCommandBuffer(cmd)
            return false
        }
        var ok = true
        // Transfer buffers must stay alive until the copy completes, so
        // they are released only after the fence below (same rule as the
        // vertex uploads in applyVertexBuild).
        var liveTransfers: [OpaquePointer] = []
        for rect in rects {
            let bytes = rect.w * rect.h
            var info = SDL_GPUTransferBufferCreateInfo()
            info.usage = SDL_GPUTransferBufferUsage(rawValue: 0)
            info.size = UInt32(bytes)
            guard let tb = SDL_CreateGPUTransferBuffer(device, &info) else { ok = false; break }
            guard let mapped = SDL_MapGPUTransferBuffer(device, tb, false) else {
                SDL_ReleaseGPUTransferBuffer(device, tb)
                ok = false
                break
            }
            // Rows are contiguous in the full-width staging image only when
            // rect.w == size; otherwise copy row by row.
            if rect.w == Self.size && rect.x == 0 {
                _ = staging.withUnsafeBytes { ptr in
                    memcpy(mapped, ptr.baseAddress!.advanced(by: rect.y * Self.size), bytes)
                }
            } else {
                let dst = mapped.bindMemory(to: UInt8.self, capacity: bytes)
                var off = 0
                for row in 0..<rect.h {
                    let srcBase = (rect.y + row) * Self.size + rect.x
                    for col in 0..<rect.w {
                        dst[off] = staging[srcBase + col]
                        off += 1
                    }
                }
            }
            SDL_UnmapGPUTransferBuffer(device, tb)
            var src = SDL_GPUTextureTransferInfo()
            src.transfer_buffer = tb
            src.offset = 0
            src.pixels_per_row = UInt32(rect.w)
            src.rows_per_layer = UInt32(rect.h)
            var dstRegion = SDL_GPUTextureRegion()
            dstRegion.texture = texture
            dstRegion.x = UInt32(rect.x)
            dstRegion.y = UInt32(rect.y)
            dstRegion.w = UInt32(rect.w)
            dstRegion.h = UInt32(rect.h)
            dstRegion.d = 1
            SDL_UploadToGPUTexture(cp, &src, &dstRegion, false)
            liveTransfers.append(tb)
        }
        SDL_EndGPUCopyPass(cp)
        guard ok else {
            SDL_CancelGPUCommandBuffer(cmd)
            for tb in liveTransfers { SDL_ReleaseGPUTransferBuffer(device, tb) }
            return false
        }
        guard let fence = SDL_SubmitGPUCommandBufferAndAcquireFence(cmd) else {
            for tb in liveTransfers { SDL_ReleaseGPUTransferBuffer(device, tb) }
            return false
        }
        var fences: [OpaquePointer?] = [fence]
        _ = SDL_WaitForGPUFences(device, true, &fences, 1)
        SDL_ReleaseGPUFence(device, fence)
        for tb in liveTransfers { SDL_ReleaseGPUTransferBuffer(device, tb) }
        return true
    }
}

// =========================================================================
// MARK: - Whole-array conversion (tessellator output -> GPU upload)
//
// The tessellator still emits 36-byte `CADVertex` values (CPU-side
// tessellation is unchanged and heavily tested); `applyVertexBuild`
// converts the full array once, in batch order, and uploads a single
// 32-byte unified buffer. Converted quads keep their tessellator-baked
// uv encoding with the matching mode tag (solid / AA line / SDF text);
// line, point, and textured batches convert as solid (mode 0).
// =========================================================================

public enum UnifiedVertexConverter {
    /// Convert a tessellated vertex array to the unified GPU layout,
    /// preserving order. `modeRuns` locate each input's vertex run for mode
    /// tagging; out-of-range or empty runs are skipped defensively.
    /// Batches are not consulted: merged triangle batches span runs of
    /// several modes, and only the runs know the per-vertex mode.
    public static func convert(
        _ vertices: [CADVertex],
        modeRuns: [ModeRun]
    ) -> [UnifiedCADVertex] {
        var out: [UnifiedCADVertex] = []
        out.reserveCapacity(vertices.count)
        for run in modeRuns {
            let count = Int(run.vertexCount)
            guard count > 0 else { continue }
            let start = Int(run.firstVertex)
            guard start >= 0, start + count <= vertices.count else { continue }
            for i in 0..<count {
                out.append(UnifiedCADVertex(converting: vertices[start + i], mode: run.mode))
            }
        }
        return out
    }
}
