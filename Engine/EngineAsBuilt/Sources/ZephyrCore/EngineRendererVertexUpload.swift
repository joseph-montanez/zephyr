import Foundation
import SwiftSDL
import ImGui

// =========================================================================
// MARK: - EngineRenderer + Vertex Upload
//
// CAD vertex buffer construction and GPU upload pipeline. Handles:
//   - Gathering tessellation inputs from the geometry manager
//   - Sync vertex buffer rebuild (cold start, drag)
//   - Async vertex buffer rebuild (pan, zoom, edit)
//   - GPU buffer creation, upload, and swap
//   - Render cache metadata (viewport region, zoom, mutation gen)
//
// Separated from the main render loop for clarity — the upload pipeline
// is ~200 lines of state management and async coordination.
// =========================================================================

extension EngineRenderer {

    // MARK: - Gather (main actor)

    /// Copies the grid-query result into value-type `TessInput` structs so the
    /// tessellator can run off the main actor without touching live primitives.
    /// The source geometry manager and display palette are explicit so
    /// secondary (unfocused-window) contexts can gather without touching the
    /// primary pipeline's stores.
    /// Copies the grid-query result into value-type `TessInput` structs
    /// (vectors only, using `TessGatherCache`).
    internal func gatherVectorInputs(
        region: (minX: Double, minY: Double, maxX: Double, maxY: Double)?,
        from geometryManager: GeometryManager,
        into ctx: WindowRenderContext,
        useLightDisplayPalette: Bool,
        viewportBackground: (UInt8, UInt8, UInt8, UInt8)
    ) -> [TessInput] {
        let gatherStart = DispatchTime.now().uptimeNanoseconds
        // Pan/zoom relaunches builds against new regions while the document is
        // unchanged; inputs are zoom-independent, so a cached gather whose
        // region covers the request is reused verbatim (no per-primitive work).
        // The cache holds vectors only; raster images and glyph quads merge
        // in via `mergeImageInputs` (their changes always bump
        // mutationGeneration via regen, so the vector cache can never outlive
        // them).
        var gatherSource = "grid"
        let vectors: [TessInput]
        if let hit = ctx.gatherCache.lookup(
            region: region,
            mutationGen: geometryManager.mutationGeneration,
            primitiveCount: geometryManager.primitiveCount,
            useLightDisplayPalette: useLightDisplayPalette,
            autoContrastTrueColor: geometryManager.autoContrastTrueColor,
            pointStyle: geometryManager.pointDisplayMode,
            pointSize: geometryManager.pointDisplaySize,
            viewportBackground: viewportBackground)
        {
            gatherSource = "cache"
            ctx.cachedUsingGrid = hit.usedGrid
            vectors = hit.inputs
        } else {
            let gathered = geometryManager.gatherTessInputs(
                region: region,
                useLightDisplayPalette: useLightDisplayPalette,
                viewportBackground: viewportBackground)
            ctx.cachedUsingGrid = gathered.usedGrid
            ctx.gatherCache.store(
                inputs: gathered.inputs,
                region: region,
                mutationGen: geometryManager.mutationGeneration,
                primitiveCount: geometryManager.primitiveCount,
                useLightDisplayPalette: useLightDisplayPalette,
                autoContrastTrueColor: geometryManager.autoContrastTrueColor,
                pointStyle: geometryManager.pointDisplayMode,
                pointSize: geometryManager.pointDisplaySize,
                viewportBackground: viewportBackground,
                usedGrid: gathered.usedGrid)
            vectors = gathered.inputs
            if region == nil { gatherSource = "full" }
            else if !gathered.usedGrid { gatherSource = "fullScan" }
        }
        let gatherMs = Double(DispatchTime.now().uptimeNanoseconds &- gatherStart) / 1_000_000.0
        print("[ZoomPerf] gather ms=\(String(format: "%.2f", gatherMs)) source=\(gatherSource) gridUsed=\(ctx.cachedUsingGrid ? 1 : 0) vectors=\(vectors.count) primitives=\(geometryManager.primitiveCount)")
        return vectors
    }

    internal func gatherTessInputs(
        region: (minX: Double, minY: Double, maxX: Double, maxY: Double)?,
        from geometryManager: GeometryManager,
        into ctx: WindowRenderContext,
        useLightDisplayPalette: Bool,
        viewportBackground: (UInt8, UInt8, UInt8, UInt8)
    ) -> [TessInput] {
        let vectors = gatherVectorInputs(
            region: region, from: geometryManager, into: ctx,
            useLightDisplayPalette: useLightDisplayPalette,
            viewportBackground: viewportBackground)
        return Self.mergeImageInputs(
            vectors,
            region: region,
            bridge: ctx.bridge,
            origin: geometryManager.renderOrigin,
            useLightDisplayPalette: useLightDisplayPalette)
    }

    /// Merge raster-image tessellation inputs into the vector stream in draw
    /// order. Images are region-culled by quad bounds (input corners are
    /// renderOrigin-local, so the world region converts once); the combined
    /// linear merge by `sortZ` interleaves textured quads and glyph quads with
    /// vectors in O(N) time when `vectors` is already sorted (falling back to
    /// a stable sort only if an input stream is unsorted).
    /// Static and engine-free for headless merge-order tests.
    static func mergeImageInputs(
        _ vectors: [TessInput],
        region: (minX: Double, minY: Double, maxX: Double, maxY: Double)?,
        bridge: CADRendererBridge,
        origin: CADRenderOrigin,
        useLightDisplayPalette: Bool = false
    ) -> [TessInput] {
        mergeImageInputs(
            vectors,
            images: bridge.imageTessInputs,
            glyphs: bridge.glyphTessInputs,
            region: region,
            origin: origin,
            useLightDisplayPalette: useLightDisplayPalette)
    }

    nonisolated static func mergeImageInputs(
        _ vectors: [TessInput],
        images: [TessInput],
        glyphs glyphInputs: [TessInput],
        region: (minX: Double, minY: Double, maxX: Double, maxY: Double)?,
        origin: CADRenderOrigin,
        useLightDisplayPalette: Bool = false
    ) -> [TessInput] {
        guard !images.isEmpty || !glyphInputs.isEmpty else { return vectors }
        let localBounds: (minX: Float, minY: Float, maxX: Float, maxY: Float)? = region.map { r in
            (origin.localX(r.minX), origin.localY(r.minY),
             origin.localX(r.maxX), origin.localY(r.maxY))
        }
        var culled: [TessInput] = []
        culled.reserveCapacity(images.count)
        for img in images {
            guard img.corners.count >= 4 else { continue }
            if let b = localBounds {
                var iMinX = Float.greatestFiniteMagnitude
                var iMinY = Float.greatestFiniteMagnitude
                var iMaxX = -Float.greatestFiniteMagnitude
                var iMaxY = -Float.greatestFiniteMagnitude
                for c in img.corners {
                    if c.x < iMinX { iMinX = c.x }
                    if c.y < iMinY { iMinY = c.y }
                    if c.x > iMaxX { iMaxX = c.x }
                    if c.y > iMaxY { iMaxY = c.y }
                }
                guard iMaxX >= b.minX, iMinX <= b.maxX,
                      iMaxY >= b.minY, iMinY <= b.maxY
                else { continue }
            }
            culled.append(img)
        }
        // Step 3 glyphs: per-quad region cull (quads are already
        // renderOrigin-local) plus display-color adjustment. The color rule
        // mirrors the sprite path exactly: raw entity color mapped through
        // displayAdjusted for the current background, so a theme toggle
        // (which rebuilds but does not regen) re-tints without repacking.
        var culledGlyphs: [TessInput] = []
        culledGlyphs.reserveCapacity(glyphInputs.count)
        for g in glyphInputs {
            guard !g.glyphs.isEmpty else { continue }
            var kept: [GlyphQuad] = []
            kept.reserveCapacity(g.glyphs.count)
            for q in g.glyphs {
                guard q.corners.count >= 4 else { continue }
                var qMinX = Float.greatestFiniteMagnitude
                var qMinY = Float.greatestFiniteMagnitude
                var qMaxX = -Float.greatestFiniteMagnitude
                var qMaxY = -Float.greatestFiniteMagnitude
                var finite = true
                for c in q.corners {
                    guard c.x.isFinite, c.y.isFinite else { finite = false; break }
                    if c.x < qMinX { qMinX = c.x }
                    if c.y < qMinY { qMinY = c.y }
                    if c.x > qMaxX { qMaxX = c.x }
                    if c.y > qMaxY { qMaxY = c.y }
                }
                guard finite else { continue }
                if let b = localBounds {
                    guard qMaxX >= b.minX, qMinX <= b.maxX,
                          qMaxY >= b.minY, qMinY <= b.maxY
                    else { continue }
                }
                let adjusted = ColorRGBA(r: q.color.0, g: q.color.1, b: q.color.2, a: q.color.3)
                    .displayAdjusted(forLightBackground: useLightDisplayPalette)
                kept.append(GlyphQuad(
                    corners: q.corners,
                    uv: q.uv,
                    color: (adjusted.r, adjusted.g, adjusted.b, adjusted.a),
                    entityIndex: q.entityIndex))
            }
            guard !kept.isEmpty else { continue }
            culledGlyphs.append(TessInput(
                type: .fillRect,
                points: [], rects: [], corners: [],
                color: g.color,
                lineWeight: 0,
                geomWidth: 0,
                entityIndex: g.entityIndex,
                sortZ: g.sortZ,
                glyphs: kept,
                isBackgroundMask: g.isBackgroundMask,
                drawOrder: g.drawOrder))
        }
        guard !culled.isEmpty || !culledGlyphs.isEmpty else { return vectors }
        var overlays: [TessInput] = []
        overlays.reserveCapacity(culled.count + culledGlyphs.count)
        overlays.append(contentsOf: culled)
        overlays.append(contentsOf: culledGlyphs)
        var overlaysSorted = true
        if overlays.count > 1 {
            for i in 1..<overlays.count where overlays[i].sortZ < overlays[i - 1].sortZ {
                overlaysSorted = false
                break
            }
            if !overlaysSorted {
                overlays.sort { $0.sortZ < $1.sortZ }
            }
        }
        var vectorsSorted = true
        if vectors.count > 1 {
            for i in 1..<vectors.count where vectors[i].sortZ < vectors[i - 1].sortZ {
                vectorsSorted = false
                break
            }
        }
        var combined: [TessInput] = []
        combined.reserveCapacity(vectors.count + overlays.count)
        if vectorsSorted {
            var vi = 0
            var oi = 0
            let vn = vectors.count
            let on = overlays.count
            while vi < vn && oi < on {
                if overlays[oi].sortZ < vectors[vi].sortZ {
                    combined.append(overlays[oi])
                    oi += 1
                } else {
                    combined.append(vectors[vi])
                    vi += 1
                }
            }
            if vi < vn {
                combined.append(contentsOf: vectors[vi..<vn])
            }
            if oi < on {
                combined.append(contentsOf: overlays[oi..<on])
            }
        } else {
            combined.append(contentsOf: vectors)
            combined.append(contentsOf: overlays)
            combined.sort { $0.sortZ < $1.sortZ }
        }
        return combined
    }



    // MARK: - GPU Upload / Swap (main actor, double-buffered)

    /// Creates new GPU buffers from a `VertexBuildResult`, uploads them, then
    /// releases the old buffers and swaps in the new. Cache metadata is written
    /// at swap time so the cache always describes the live buffer.
    ///
    /// Acquires a command buffer for a render pass, with device-loss backoff:
    /// after a streak of failures the GPU is assumed removed and further
    /// submission stops (one clear message instead of an endless error wall
    /// every frame). Callers treat nil as "skip this frame".
    internal func acquireRenderCommandBuffer(tag: String) -> OpaquePointer? {
        if engine.gpuDeviceLost { return nil }
        guard let cmd = SDL_AcquireGPUCommandBuffer(engine.gpuDevice) else {
            engine._gpuAcquireFailStreak += 1
            if engine._gpuAcquireFailStreak >= 5 {
                if !engine.gpuDeviceLost {
                    engine.gpuDeviceLost = true
                    print("[GPU] Device lost: the GPU stopped responding (likely an oversized or invalid command). Rendering is paused; save your work and restart. (\(tag))")
                }
            } else {
                print("Failed to acquire GPU command buffer (\(tag))")
            }
            return nil
        }
        engine._gpuAcquireFailStreak = 0
        return cmd
    }

    /// Called from both the sync `rebuildCadVertexBuffer()` and the async
    /// `applyPendingVertexBuildIfReady()` paths.
    /// Creates GPU buffers from a `VertexBuildResult`, uploads them chunk by
    /// chunk, then releases the old buffers and swaps in the new set. Cache
    /// metadata is written at swap time so the cache always describes the
    /// live buffers. Returns false when nothing was applied (upload refused
    /// or a chunk failed); the previous buffer stays live then.
    @discardableResult
    internal func applyVertexBuild(_ result: VertexBuildResult, paletteGen: Int, ctx: WindowRenderContext, deferSwap: Bool = false) -> Bool {
        // Trap 1 (async generation check): a build that started before an
        // atlas overflow reset can never land — its UVs belong to the
        // previous generation. Step 1 never bumps the generation, so this
        // only fires once Step 3 packs glyphs.
        if result.atlasGeneration != unifiedAtlas.generation {
            return false
        }
        // Drain atlas glyph uploads first. Dirty rects live on the
        // atlas (never on one build), so a superseded build can never
        // strand a packed-but-never-uploaded glyph.
        _ = unifiedAtlas.drainUploads(device: engine.gpuDevice, texture: unifiedAtlasTexture)
        // Consume off-main-thread pre-converted vertices when available,
        // falling back to inline conversion for direct test callers.
        let uverts = result.unifiedVertices ?? UnifiedVertexConverter.convert(result.vertices, modeRuns: result.modeRuns)

        // --- Build NEW GPU buffers into locals, one chunk at a time ---
        // Copies are submitted WITH fences and transfer buffers stay alive
        // until their fence completes: releasing (and potentially reusing)
        // transfer memory while an earlier copy is still in flight tears
        // vertex data across chunks — triangles whose corners came from
        // different chunks drew as map-spanning streaks on huge drawings.
        var newChunks: [WindowRenderContext.VertexGPUChunk] = []
        // Diagnostic override (ZEPHYR_CHUNK_VERTS): force a chunk size to
        // A/B multi-buffer draw behavior against the default 4M-vert chunks.
        let chunkCap: Int = {
            if let raw = ProcessInfo.processInfo.environment["ZEPHYR_CHUNK_VERTS"],
               let parsed = Int(raw), parsed > 0 {
                return parsed
            }
            return CADVertexBufferBuilder.maxVertsPerChunk
        }()
        var pendingFences: [OpaquePointer?] = []
        var pendingTransfers: [OpaquePointer] = []
        var failed = false
        func drainPendingCopies() { if deferSwap && !failed && !newChunks.isEmpty { return }
            if !pendingFences.isEmpty {
                var fences = pendingFences
                _ = SDL_WaitForGPUFences(engine.gpuDevice, true, &fences, UInt32(fences.count))
                for fence in fences { SDL_ReleaseGPUFence(engine.gpuDevice, fence) }
                pendingFences.removeAll()
            }
            for tb in pendingTransfers {
                SDL_ReleaseGPUTransferBuffer(engine.gpuDevice, tb)
            }
            pendingTransfers.removeAll()
        }
        let hasGeometry = !uverts.isEmpty || !result.strokes.isEmpty
        if hasGeometry {
            let groups = CADVertexBufferBuilder.chunkBatches(
                result.batches,
                maxVertsPerChunk: chunkCap,
                maxStrokesPerChunk: chunkCap)
            var globalVertOffset = 0
            var globalStrokeOffset = 0
            func uploadBufferSlice(
                sizeInBytes: UInt32,
                copyInto: (UnsafeMutableRawPointer) -> Void
            ) -> OpaquePointer? {
                var bufferCreateInfo = SDL_GPUBufferCreateInfo(
                    usage: SDL_GPU_BUFFERUSAGE_VERTEX, size: sizeInBytes, props: 0)
                guard let gpuBuf = SDL_CreateGPUBuffer(engine.gpuDevice, &bufferCreateInfo) else {
                    print("Failed to create CAD GPU buffer: \(String(cString: SDL_GetError()))")
                    return nil
                }

                var transferInfo = SDL_GPUTransferBufferCreateInfo()
                transferInfo.usage = SDL_GPUTransferBufferUsage(rawValue: 0)
                transferInfo.size = sizeInBytes
                guard let transferBuf = SDL_CreateGPUTransferBuffer(engine.gpuDevice, &transferInfo) else {
                    print("Failed to create CAD GPU transfer buffer: \(String(cString: SDL_GetError()))")
                    SDL_ReleaseGPUBuffer(engine.gpuDevice, gpuBuf)
                    return nil
                }

                guard let mapped = SDL_MapGPUTransferBuffer(engine.gpuDevice, transferBuf, false) else {
                    print("Failed to map CAD GPU transfer buffer: \(String(cString: SDL_GetError()))")
                    SDL_ReleaseGPUTransferBuffer(engine.gpuDevice, transferBuf)
                    SDL_ReleaseGPUBuffer(engine.gpuDevice, gpuBuf)
                    return nil
                }
                copyInto(mapped)
                SDL_UnmapGPUTransferBuffer(engine.gpuDevice, transferBuf)

                guard let cmd = acquireRenderCommandBuffer(tag: "CAD upload") else {
                    SDL_ReleaseGPUTransferBuffer(engine.gpuDevice, transferBuf)
                    SDL_ReleaseGPUBuffer(engine.gpuDevice, gpuBuf)
                    return nil
                }

                let copyPass = SDL_BeginGPUCopyPass(cmd)
                guard let cp = copyPass else {
                    print("Failed to begin copy pass for CAD buffer upload")
                    SDL_CancelGPUCommandBuffer(cmd)
                    SDL_ReleaseGPUTransferBuffer(engine.gpuDevice, transferBuf)
                    SDL_ReleaseGPUBuffer(engine.gpuDevice, gpuBuf)
                    return nil
                }

                var sourceLocation = SDL_GPUTransferBufferLocation(transfer_buffer: transferBuf, offset: 0)
                var destLocation = SDL_GPUBufferRegion(buffer: gpuBuf, offset: 0, size: sizeInBytes)
                SDL_UploadToGPUBuffer(cp, &sourceLocation, &destLocation, false)

                SDL_EndGPUCopyPass(cp)

                guard let fence = SDL_SubmitGPUCommandBufferAndAcquireFence(cmd) else {
                    print("Failed to submit command buffer for CAD buffer upload")
                    SDL_ReleaseGPUTransferBuffer(engine.gpuDevice, transferBuf)
                    SDL_ReleaseGPUBuffer(engine.gpuDevice, gpuBuf)
                    return nil
                }
                pendingFences.append(fence)
                pendingTransfers.append(transferBuf)
                return gpuBuf
            }

            // failed is hoisted to function scope for deferred-swap drain
            for group in groups {
                let vertCount = group.reduce(0) { $0 + ($1.pipelineType == .gpuStroke ? 0 : Int($1.vertexCount)) }
                let strokeCount = group.reduce(0) { $0 + ($1.pipelineType == .gpuStroke ? Int($1.vertexCount) : 0) }
                guard vertCount > 0 || strokeCount > 0 else { continue }

                var vb: OpaquePointer? = nil
                if vertCount > 0 {
                    guard let uploadBytes = CADVertexBufferBuilder.vertexUploadByteSize(vertexCount: vertCount) else {
                        let approxMB = Double(vertCount * MemoryLayout<UnifiedCADVertex>.stride) / 1_048_576.0
                        print("[CADVertex] Upload refused: chunk of \(vertCount) verts (~\(String(format: "%.0f", approxMB)) MB) exceeds the single-buffer budget; keeping the previous buffer.")
                        failed = true
                        break
                    }
                    let sizeInBytes = UInt32(uploadBytes)
                    vb = uploadBufferSlice(sizeInBytes: sizeInBytes) { mapped in
                        uverts.withUnsafeBytes { ptr in
                            let src = ptr.baseAddress!.advanced(by: globalVertOffset * MemoryLayout<UnifiedCADVertex>.stride)
                            memcpy(mapped, src, Int(sizeInBytes))
                        }
                    }
                    if vb == nil {
                        failed = true
                        break
                    }
                }

                var sb: OpaquePointer? = nil
                if strokeCount > 0 {
                    guard let uploadBytes = CADVertexBufferBuilder.strokeUploadByteSize(strokeCount: strokeCount) else {
                        if let vb { SDL_ReleaseGPUBuffer(engine.gpuDevice, vb) }
                        let approxMB = Double(strokeCount * MemoryLayout<CADStrokeInstance>.stride) / 1_048_576.0
                        print("[CADVertex] Upload refused: chunk of \(strokeCount) strokes (~\(String(format: "%.0f", approxMB)) MB) exceeds the single-buffer budget; keeping the previous buffer.")
                        failed = true
                        break
                    }
                    let sizeInBytes = UInt32(uploadBytes)
                    sb = uploadBufferSlice(sizeInBytes: sizeInBytes) { mapped in
                        result.strokes.withUnsafeBytes { ptr in
                            let src = ptr.baseAddress!.advanced(by: globalStrokeOffset * MemoryLayout<CADStrokeInstance>.stride)
                            memcpy(mapped, src, Int(sizeInBytes))
                        }
                    }
                    if sb == nil {
                        if let vb { SDL_ReleaseGPUBuffer(engine.gpuDevice, vb) }
                        failed = true
                        break
                    }
                }

                newChunks.append(WindowRenderContext.VertexGPUChunk(
                    buffer: vb,
                    strokeBuffer: sb,
                    vertexCount: vertCount,
                    strokeCount: strokeCount,
                    batches: group))
                globalVertOffset += vertCount
                globalStrokeOffset += strokeCount
            }
            if failed {
                drainPendingCopies()
                for chunk in newChunks {
                    if let buf = chunk.buffer {
                        SDL_ReleaseGPUBuffer(engine.gpuDevice, buf)
                    }
                    if let sbuf = chunk.strokeBuffer {
                        SDL_ReleaseGPUBuffer(engine.gpuDevice, sbuf)
                    }
                }
                engine._gpuUploadFailStreak += 1
                if engine._gpuUploadFailStreak >= 5 {
                    if !engine.gpuDeviceLost {
                        engine.gpuDeviceLost = true
                        print("[GPU] Device lost: vertex uploads keep failing (likely an oversized or invalid command). Rendering is paused; save your work and restart. (CAD upload)")
                    }
                }
                return false
            }
            resolveChunkTextures(&newChunks, imageStore: ctx.bridge.imageAssetsForGPU)
            drainPendingCopies()
            if deferSwap && hasGeometry {
                if !ctx.pendingSwapFences.isEmpty { var of = ctx.pendingSwapFences; _ = SDL_WaitForGPUFences(engine.gpuDevice, true, &of, UInt32(of.count)) }
                for chunk in ctx.pendingSwapChunks {
                    if let buf = chunk.buffer { SDL_ReleaseGPUBuffer(engine.gpuDevice, buf) }
                    if let sbuf = chunk.strokeBuffer { SDL_ReleaseGPUBuffer(engine.gpuDevice, sbuf) }
                }
                ctx.releaseChunkTextures(ctx.pendingSwapChunks)
                for f in ctx.pendingSwapFences { if let f = f { SDL_ReleaseGPUFence(engine.gpuDevice, f) } }
                for tb in ctx.pendingSwapTransfers { SDL_ReleaseGPUTransferBuffer(engine.gpuDevice, tb) }
                ctx.pendingSwapChunks = newChunks
                ctx.pendingSwapFences = pendingFences
                ctx.pendingSwapTransfers = pendingTransfers
                ctx.pendingSwapResult = result
                ctx.pendingSwapPaletteGen = paletteGen
                engine._gpuUploadFailStreak = 0
                return true
            }
            if ProcessInfo.processInfo.environment["ZEPHYR_VERIFY_UPLOAD"] == "1" {
                verifyUploadedChunks(newChunks, source: uverts)
            }
        }

        // --- Swap: release old, assign new (atomic with metadata write) ---
        for chunk in ctx.vertexChunks {
            if let buf = chunk.buffer {
                SDL_ReleaseGPUBuffer(engine.gpuDevice, buf)
            }
            if let sbuf = chunk.strokeBuffer {
                SDL_ReleaseGPUBuffer(engine.gpuDevice, sbuf)
            }
        }
        ctx.releaseChunkTextures(ctx.vertexChunks)

        ctx.vertexChunks = newChunks

        // --- Write cache metadata at swap time (atomic with buffer replacement) ---
        ctx.cachedViewportMinX = result.regionMinX
        ctx.cachedViewportMaxX = result.regionMaxX
        ctx.cachedViewportMinY = result.regionMinY
        ctx.cachedViewportMaxY = result.regionMaxY
        ctx.bufferedZoom = result.builtZoom
        ctx.lastCameraZoom = result.builtZoom
        ctx.cachedMutationGen = result.mutationGen
        ctx.cachedPaletteGen = paletteGen
        ctx.cachedDisplayScale = result.displayScale
        ctx.cachedHasZoomDependentGeometry = result.hasZoomDependentGeometry
        if result.coversEntireDrawing && result.capped {
            ctx.cachedCoversEntireDrawing = false
            ctx.fullDrawingCappedMutationGen = result.mutationGen
        } else {
            ctx.cachedCoversEntireDrawing = result.coversEntireDrawing
        }
        ctx.lastHatchVerts = result.hatchVerts
        ctx.lastVertexCapped = result.capped
        ctx.builtAtlasGeneration = result.atlasGeneration
        engine._gpuUploadFailStreak = 0
        needsFollowUpRender = true
        return true
    }

    /// Resolve `.textured` batch textures from the bridge asset snapshot and
    /// retain one reference per resolved texture. Runs on the main actor at
    /// upload time (pointers cannot cross the detached tessellation task, so
    /// batches carry the asset name and attach here). Batches whose asset is
    /// missing or fails to load keep a nil entry and are skipped at draw
    /// time — the same nothing-drawn outcome as the legacy path.
    private func resolveChunkTextures(
        _ chunks: inout [WindowRenderContext.VertexGPUChunk],
        imageStore: [String: CADImageAsset]
    ) {
        var texturedBatches = 0
        var resolvedTextures = 0
        for ci in chunks.indices {
            let batches = chunks[ci].batches
            guard batches.contains(where: { $0.imageName != nil }) else { continue }
            var textures: [OpaquePointer?] = Array(repeating: nil, count: batches.count)
            for (bi, batch) in batches.enumerated() {
                guard let name = batch.imageName, !name.isEmpty else { continue }
                texturedBatches += 1
                guard let asset = imageStore[name] else { continue }
                let (tex, _, _) = engine.textureManager.loadTexture(
                    from: asset.data, name: name, mimeType: asset.mimeType)
                guard let texture = tex else { continue }
                engine.textureManager.retainDataTexture(texture)
                textures[bi] = texture
                resolvedTextures += 1
            }
            chunks[ci].batchTextures = textures
        }
        // One line per upload while images are live: proves which path the
        // next frames composite (GPU quads vs. skipped batches).
        if texturedBatches > 0 {
            print("[CADVertex] textured batches: \(resolvedTextures)/\(texturedBatches) with GPU textures (\(texturedBatches - resolvedTextures) skipped at draw time)")
        }
    }

    /// Diagnostic (ZEPHYR_VERIFY_UPLOAD=1): downloads each just-uploaded
    /// chunk buffer and byte-compares it against the CPU source slice.
    /// Splits upload corruption from draw-side corruption conclusively.
    private func verifyUploadedChunks(
        _ chunks: [WindowRenderContext.VertexGPUChunk],
        source: [UnifiedCADVertex]
    ) {
        let stride = MemoryLayout<UnifiedCADVertex>.stride
        var globalStart = 0
        for (ci, chunk) in chunks.enumerated() {
            defer { globalStart += chunk.vertexCount }
            guard let buf = chunk.buffer, chunk.vertexCount > 0 else { continue }
            let bytes = chunk.vertexCount * stride
            var info = SDL_GPUTransferBufferCreateInfo()
            info.usage = SDL_GPUTransferBufferUsage(rawValue: 1)
            info.size = UInt32(bytes)
            guard let tb = SDL_CreateGPUTransferBuffer(engine.gpuDevice, &info) else {
                print("[VerifyUpload] chunk \(ci): transfer buffer creation failed")
                continue
            }
            defer { SDL_ReleaseGPUTransferBuffer(engine.gpuDevice, tb) }
            guard let cmd = acquireRenderCommandBuffer(tag: "verify download"),
                  let cp = SDL_BeginGPUCopyPass(cmd)
            else {
                print("[VerifyUpload] chunk \(ci): no command buffer")
                continue
            }
            var src = SDL_GPUBufferRegion(buffer: buf, offset: 0, size: UInt32(bytes))
            var dst = SDL_GPUTransferBufferLocation(transfer_buffer: tb, offset: 0)
            SDL_DownloadFromGPUBuffer(cp, &src, &dst)
            SDL_EndGPUCopyPass(cp)
            guard let fence = SDL_SubmitGPUCommandBufferAndAcquireFence(cmd) else {
                print("[VerifyUpload] chunk \(ci): submit failed")
                continue
            }
            var fences: [OpaquePointer?] = [fence]
            _ = SDL_WaitForGPUFences(engine.gpuDevice, true, &fences, 1)
            SDL_ReleaseGPUFence(engine.gpuDevice, fence)
            guard let mapped = SDL_MapGPUTransferBuffer(engine.gpuDevice, tb, false) else {
                print("[VerifyUpload] chunk \(ci): map failed")
                continue
            }
            var firstBadVertex = -1
            source.withUnsafeBytes { raw in
                let srcBase = raw.baseAddress!.advanced(by: globalStart * stride)
                if memcmp(mapped, srcBase, bytes) != 0 {
                    let got = UnsafeRawBufferPointer(start: mapped, count: bytes)
                    let want = UnsafeRawBufferPointer(start: srcBase, count: bytes)
                    var byte = 0
                    while byte < bytes, got[byte] == want[byte] { byte += 1 }
                    firstBadVertex = byte / stride
                }
            }
            if firstBadVertex < 0 {
                print("[VerifyUpload] chunk \(ci): OK (\(chunk.vertexCount) verts, globalStart \(globalStart))")
            } else {
                let gi = globalStart + firstBadVertex
                var gotV = UnifiedCADVertex(x: 0, y: 0, r: 0, g: 0, b: 0, a: 0)
                _ = withUnsafeMutableBytes(of: &gotV) { dst in
                    memcpy(dst.baseAddress!, mapped.advanced(by: firstBadVertex * stride), stride)
                }
                let wantV = source[gi]
                print("[VerifyUpload] chunk \(ci): MISMATCH at global vertex \(gi): got (\(gotV.x), \(gotV.y)) want (\(wantV.x), \(wantV.y))")
            }
            SDL_UnmapGPUTransferBuffer(engine.gpuDevice, tb)
        }
    }

    // MARK: - Async Launch / Apply (main actor)

    /// Launches an async vertex-buffer build if the current cache is stale and
    /// no in-flight build already satisfies the current viewport + zoom +
    /// mutation. Dedup prevents 60 Hz thrashing: if the in-flight build targets
    /// the same region, zoom band, and mutationGen, we just wait for it rather
    /// than relaunching.
    internal func launchAsyncVertexBuildIfNeeded(
        ctx: WindowRenderContext,
        camera: EngineCameraManager,
        viewportWidth: Int32,
        viewportHeight: Int32,
        pixelScale: Float,
        displayScale: Float = 1.0,
        geometry: GeometryManager,
        paletteGen: Int,
        useLightDisplayPalette: Bool,
        viewportBackground: (UInt8, UInt8, UInt8, UInt8)
    ) {
        let vp = camera.worldViewportRect(windowWidth: viewportWidth, windowHeight: viewportHeight)
        let marginX = (vp.maxX - vp.minX) * cadCullMargin
        let marginY = (vp.maxY - vp.minY) * cadCullMargin
        let region = (
            minX: vp.minX - marginX,
            minY: vp.minY - marginY,
            maxX: vp.maxX + marginX,
            maxY: vp.maxY + marginY
        )
        let zoom = camera.zoom
        let lineZoom = zoom * Double(pixelScale)
        let mutationGen = geometry.mutationGeneration
        let retainFull = shouldRetainFullDrawing(ctx: ctx, geometry: geometry)
        let viewportHeightWorld = max(1e-6, vp.maxY - vp.minY)

        // Coalesce: while a build for the current mutation/palette is in
        // flight and its region still covers the viewport, let it land
        // instead of cancelling every frame — a cancel storm means no build
        // ever completes during a continuous pan/zoom. Zoom drift is settled
        // at apply time, which relaunches when the landed widths are stale.
        if ctx.vbInFlightToken != nil,
           ctx.vbInFlightMutationGen == mutationGen,
           ctx.vbInFlightPaletteGen == paletteGen
        {
            if ctx.vbInFlightCoversEntireDrawing {
                return
            }
            if let inFlightRegion = ctx.vbInFlightRegion {
                let vpInsideInFlight =
                    vp.minX >= inFlightRegion.minX && vp.maxX <= inFlightRegion.maxX &&
                    vp.minY >= inFlightRegion.minY && vp.maxY <= inFlightRegion.maxY
                if vpInsideInFlight {
                    return  // Already computing what we need; wait for it to land
                }
            }
        }

        // Also coalesce against an upload already awaiting its GPU copy fence.
        if let pending = ctx.pendingSwapResult,
           pending.mutationGen == mutationGen,
           ctx.pendingSwapPaletteGen == paletteGen,
           Self.isZoomStable(
               lineZoom,
               pending.builtZoom,
               hasZoomDependentGeometry: pending.hasZoomDependentGeometry,
               gpuStrokes: usesGPUStrokes)
        {
            let pendingCovers = (pending.coversEntireDrawing && !pending.capped) || (
                vp.minX >= pending.regionMinX && vp.maxX <= pending.regionMaxX &&
                vp.minY >= pending.regionMinY && vp.maxY <= pending.regionMaxY)
            if pendingCovers {
                return
            }
        }

        // Cancel a stale in-flight build and launch fresh, rate-limited:
        // relaunches during a continuous pan/zoom are capped at one per
        // 100 ms so the main thread is not re-gathering every frame. The
        // current buffer keeps displaying in between.
        if ctx.vbTask != nil {
            let now = SDL_GetTicks()
            guard now &- ctx.vbLastLaunchTicks >= 100 else { return }
        }
        ctx.vbLastLaunchTicks = SDL_GetTicks()
        engine._statAsyncLaunches += 1
        ctx.vbTask?.cancel()

        ctx.vbToken += 1
        let token = ctx.vbToken

        let vectorInputs = gatherVectorInputs(
            region: retainFull ? nil : region, from: geometry, into: ctx,
            useLightDisplayPalette: useLightDisplayPalette,
            viewportBackground: viewportBackground)
        let imageSnapshot = ctx.bridge.imageTessInputs
        let glyphSnapshot = ctx.bridge.glyphTessInputs
        let originSnapshot = geometry.renderOrigin
        let mergeRegion: (minX: Double, minY: Double, maxX: Double, maxY: Double)? = retainFull ? nil : region

        ctx.vbInFlightToken = token
        ctx.vbInFlightRegion = mergeRegion
        ctx.vbInFlightCoversEntireDrawing = retainFull
        ctx.vbInFlightZoom = lineZoom
        ctx.vbInFlightMutationGen = mutationGen
        ctx.vbInFlightPaletteGen = paletteGen

        let capturedZoom = zoom
        let capturedPixelScale = pixelScale
        let capturedDisplayScale = displayScale
        let capturedAA = antiAliasLines
        let capturedHairlineQuads = usesTriangleHairlines
        let capturedGPUStrokes = usesGPUStrokes
        let capturedCoalesce = usesBatchCoalescing
        let capturedZoomFreeGPU = retainFull && usesZoomFreeFullDetail
        let capturedMutationGen = mutationGen
        let capturedAtlasGeneration = unifiedAtlas.generation

        ctx.vbTask = Task.detached { [builder = ctx.vbBuilder] in
            let inputs = EngineRenderer.mergeImageInputs(
                vectorInputs,
                images: imageSnapshot,
                glyphs: glyphSnapshot,
                region: mergeRegion,
                origin: originSnapshot,
                useLightDisplayPalette: useLightDisplayPalette)
            await builder.build(
                inputs: inputs,
                token: token,
                cameraZoom: capturedZoom,
                pixelScale: capturedPixelScale,
                displayScale: capturedDisplayScale,
                antiAliasLines: capturedAA,
                hairlineQuads: capturedHairlineQuads,
                region: region,
                mutationGen: capturedMutationGen,
                atlasGeneration: capturedAtlasGeneration,
                gpuStrokes: capturedGPUStrokes,
                coversEntireDrawing: retainFull,
                pointReferenceHeight: viewportHeightWorld,
                preconvertUnified: true,
                coalesceBatches: capturedCoalesce,
                zoomFreeGPU: capturedZoomFreeGPU
            )
        }
    }

    /// Called every frame. If a pending build matches the current in-flight
    /// token, applies it (GPU upload + swap). Also clears the in-flight marker
    /// so a new build can be launched.
    internal func pollPendingVertexSwap(ctx: WindowRenderContext) {
        guard let result = ctx.pendingSwapResult else { return }
        guard !ctx.pendingSwapFences.isEmpty else { return }
        for f in ctx.pendingSwapFences {
            guard let f = f, SDL_QueryGPUFence(engine.gpuDevice, f) else { return }
        }
        for f in ctx.pendingSwapFences { if let f = f { SDL_ReleaseGPUFence(engine.gpuDevice, f) } }
        for tb in ctx.pendingSwapTransfers { SDL_ReleaseGPUTransferBuffer(engine.gpuDevice, tb) }
        for chunk in ctx.vertexChunks {
            if let buf = chunk.buffer { SDL_ReleaseGPUBuffer(engine.gpuDevice, buf) }
            if let sbuf = chunk.strokeBuffer { SDL_ReleaseGPUBuffer(engine.gpuDevice, sbuf) }
        }
        ctx.releaseChunkTextures(ctx.vertexChunks)
        ctx.vertexChunks = ctx.pendingSwapChunks
        ctx.cachedViewportMinX = result.regionMinX
        ctx.cachedViewportMaxX = result.regionMaxX
        ctx.cachedViewportMinY = result.regionMinY
        ctx.cachedViewportMaxY = result.regionMaxY
        ctx.bufferedZoom = result.builtZoom
        ctx.lastCameraZoom = result.builtZoom
        ctx.cachedMutationGen = result.mutationGen
        ctx.cachedPaletteGen = ctx.pendingSwapPaletteGen
        ctx.cachedDisplayScale = result.displayScale
        ctx.cachedHasZoomDependentGeometry = result.hasZoomDependentGeometry
        if result.coversEntireDrawing && result.capped {
            ctx.cachedCoversEntireDrawing = false
            ctx.fullDrawingCappedMutationGen = result.mutationGen
        } else {
            ctx.cachedCoversEntireDrawing = result.coversEntireDrawing
        }
        ctx.lastHatchVerts = result.hatchVerts
        ctx.lastVertexCapped = result.capped
        ctx.builtAtlasGeneration = result.atlasGeneration
        ctx.pendingSwapFences.removeAll()
        ctx.pendingSwapTransfers.removeAll()
        ctx.pendingSwapChunks.removeAll()
        ctx.pendingSwapResult = nil
        needsFollowUpRender = true
    }

    internal func applyPendingVertexBuildIfReady(ctx: WindowRenderContext, currentLineZoom: Double) {
        guard let wantToken = ctx.vbInFlightToken else { return }
        guard let result = ctx.vbBuilder.takePending(forToken: wantToken) else { return }

        if !Self.isZoomStable(
            currentLineZoom,
            result.builtZoom,
            hasZoomDependentGeometry: result.hasZoomDependentGeometry,
            gpuStrokes: usesGPUStrokes)
        {
            // Zoom moved on while the build was in flight: keep displaying
            // the current buffer (geometry is still current; only line
            // widths are stale) and let the next frame launch a fresh async
            // build. Must NOT poison cachedMutationGen here — that forces a
            // full synchronous rebuild on the main thread.
            ctx.vbInFlightToken = nil
            ctx.vbTask = nil
            ctx.vbInFlightRegion = nil
            ctx.vbInFlightCoversEntireDrawing = false
            return
        }

        let paletteGen = ctx.vbInFlightPaletteGen
        let applyStart = DispatchTime.now().uptimeNanoseconds
        let didApply = applyVertexBuild(result, paletteGen: paletteGen, ctx: ctx, deferSwap: true)
        let applyMs = Double(DispatchTime.now().uptimeNanoseconds &- applyStart) / 1_000_000.0
        print("[ZoomPerf] vertex applyMs=\(String(format: "%.2f", applyMs)) token=\(wantToken) verts=\(result.vertexCount) strokes=\(result.strokeCount) deferredSwap=1 applied=\(didApply ? 1 : 0) full=\(result.coversEntireDrawing ? 1 : 0)")
        if didApply {
            engine._statAsyncApplied += 1
        }

        ctx.vbInFlightToken = nil
        ctx.vbTask = nil
        ctx.vbInFlightRegion = nil
        ctx.vbInFlightCoversEntireDrawing = false
    }

    /// One-line GPU-load snapshot for the frame-timing window: active-tab
    /// vertex/batch counts, sprite count, and rebuild activity since the
    /// last window. Printed beside `[FrameTiming]`; counters reset here.
    internal func perfStatsLine() -> String {
        let actx = engine.tabManager.activeTab.map { tabCtx(for: $0.id) } ?? primaryCtx
        let totalVerts = actx.vertexChunks.reduce(0) { $0 + $1.vertexCount }
        let totalStrokes = actx.vertexChunks.reduce(0) { $0 + $1.strokeCount }
        let totalBatches = actx.vertexChunks.reduce(0) { $0 + $1.batches.count }
        var lineVerts = 0
        var otherVerts = 0
        for chunk in actx.vertexChunks {
            for batch in chunk.batches {
                if batch.pipelineType == .line { lineVerts += Int(batch.vertexCount) }
                else if batch.pipelineType != .gpuStroke { otherVerts += Int(batch.vertexCount) }
            }
        }
        let census = actx.bridge.lastContentCensus
        let line =
            "[PerfStats] verts:\(totalVerts) strokes:\(totalStrokes) batches:\(totalBatches) chunks:\(actx.vertexChunks.count)" +
            " sprites:\(actx.sprites.spriteCount)" +
            " lineVerts:\(lineVerts) triVerts:\(otherVerts) hatchVerts:\(actx.lastHatchVerts)" +
            " capped:\(actx.lastVertexCapped ? 1 : 0)" +
            " census:b\(census.blockInserts)t\(census.textEntities)h\(census.hatchEntities)d\(census.dashedEntities)" +
            " syncRebuild:\(engine._statSyncRebuilds)" +
            " asyncLaunch:\(engine._statAsyncLaunches)" +
            " asyncApplied:\(engine._statAsyncApplied)" +
            " regen:\(engine._statRegensLaunched)" +
            " gridUsed:\(actx.cachedUsingGrid ? 1 : 0)" +
            " fullDraw:\(actx.cachedCoversEntireDrawing ? 1 : 0)" +
            " unsupported:\(actx.bridge.curveUnsupportedCount)"
        engine._statSyncRebuilds = 0
        engine._statAsyncLaunches = 0
        engine._statAsyncApplied = 0
        engine._statRegensLaunched = 0
        return line
    }

    /// CAD batch draw calls in the last 60-frame window: `unified` draws
    /// go through the uber-shader pipelines (fills, AA lines, SDF glyphs,
    /// points, plain lines); `textured` draws use the dedicated textured
    /// frag on the same vertex layout. Leaf background quads and
    /// offscreen pick passes are not counted. Consumes the counters.
    internal func drawCallsLine() -> String {
        let line = "[DrawCalls] unified:\(_statUnifiedDraws) textured:\(_statLegacyDraws)"
        _statUnifiedDraws = 0
        _statLegacyDraws = 0
        return line
    }

    /// Short header line: verts/batches/text only. The full breakdown
    /// stays in `perfStatsLine()` for the terminal.
    internal func perfStatsShortLine() -> String {
        let actx = engine.tabManager.activeTab.map { tabCtx(for: $0.id) } ?? primaryCtx
        let totalVerts = actx.vertexChunks.reduce(0) { $0 + $1.vertexCount + $1.strokeCount }
        let totalBatches = actx.vertexChunks.reduce(0) { $0 + $1.batches.count }
        return PerfStatsHeaderPolicy.shortStats(
            verts: totalVerts,
            batches: totalBatches,
            textEntities: actx.bridge.lastContentCensus.textEntities)
    }

    // MARK: - Dashed Line Rendering

    /// Draws a dashed line using ImGui's draw list.
    ///
    /// - Parameters:
    ///   - p1: Start point (screen coordinates).
    ///   - p2: End point (screen coordinates).
    ///   - color: 32-bit packed color (e.g., from `igGetColorU32_Vec4`).
    ///   - dashLength: Length of the visible dash in pixels.
    ///   - gapLength: Length of the invisible gap in pixels.
    ///   - thickness: Line thickness.
    ///   - drawList: The ImGui draw list target.
    internal func renderDashedLine(
        p1: ImVec2, p2: ImVec2,
        color: UInt32,
        dashLength: Float = 6.0,
        gapLength: Float = 4.0,
        thickness: Float = 1.0,
        drawList: UnsafeMutablePointer<ImDrawList>?
    ) {
        guard let drawList = drawList else { return }

        let dx = p2.x - p1.x
        let dy = p2.y - p1.y
        let distance = Float(sqrt(Double(dx * dx + dy * dy)))

        guard distance > 0 else { return }

        let dirX = dx / distance
        let dirY = dy / distance

        var currentDist: Float = 0
        var isDrawing = true

        while currentDist < distance {
            let step = isDrawing ? dashLength : gapLength
            let nextDist = min(currentDist + step, distance)

            if isDrawing {
                let startPoint = ImVec2(x: p1.x + dirX * currentDist, y: p1.y + dirY * currentDist)
                let endPoint = ImVec2(x: p1.x + dirX * nextDist, y: p1.y + dirY * nextDist)
                ImDrawList_AddLine(drawList, startPoint, endPoint, color, thickness)
            }

            currentDist = nextDist
            isDrawing.toggle()
        }
    }

    /// Renders the dynamic dashed tracking lines for Polar and OTRACK features.
    /// These are subtle, background-adaptive dashed lines that connect the
    /// reference point / tracking origin to the current cursor position.
    internal func renderTrackingOverlays(
        drawList: UnsafeMutablePointer<ImDrawList>?, cam: CameraTransform
    ) {
        guard let drawList = drawList else { return }

        // 1. Calculate Perceived Luminance (ITU-R BT.601) from background color
        let bg = engine.ui.backgroundColor
        let luminance = (0.299 * bg.r) + (0.587 * bg.g) + (0.114 * bg.b)

        // 2. Choose a subtle contrasting overlay (25% opacity)
        let trackingAlpha: Float = 0.25
        let trackingColorVec = luminance < 0.5
            ? ImVec4(x: 1.0, y: 1.0, z: 1.0, w: trackingAlpha)
            : ImVec4(x: 0.0, y: 0.0, z: 0.0, w: trackingAlpha)

        let trackingColorU32 = igGetColorU32_Vec4(trackingColorVec)

        // 3. Render Polar Tracking Line (if active)
        if let polar = engine.snap.lastPolarResult {
            let screenRef = engine.camera.transformWorldToScreen(
                worldX: polar.reference.x, worldY: polar.reference.y, cam: cam)
            let screenCursor = engine.camera.transformWorldToScreen(
                worldX: polar.worldPos.x, worldY: polar.worldPos.y, cam: cam)

            let dx = screenCursor.x - screenRef.x
            let dy = screenCursor.y - screenRef.y
            let dist = Float(sqrt(Double(dx * dx + dy * dy)))
            if dist > 0 {
                let p2X = screenRef.x + (dx / dist) * 10000.0
                let p2Y = screenRef.y + (dy / dist) * 10000.0

                renderDashedLine(
                    p1: ImVec2(x: screenRef.x, y: screenRef.y),
                    p2: ImVec2(x: p2X, y: p2Y),
                    color: trackingColorU32,
                    dashLength: 8.0, gapLength: 6.0, thickness: 1.0,
                    drawList: drawList
                )
            }
        }

        // 4. Render OTRACK Alignment Lines
        if let snap = engine.snap.currentSnapResult,
           engine.snap.snapTrackingEngine.trackingPoints.contains(where: { $0.entityHandle == snap.entityHandle }) {

            if let originPoint = engine.snap.snapTrackingEngine.trackingPoints.first(where: { $0.entityHandle == snap.entityHandle }) {
                let screenOrigin = engine.camera.transformWorldToScreen(
                    worldX: originPoint.worldPos.x, worldY: originPoint.worldPos.y, cam: cam)
                let screenSnap = engine.camera.transformWorldToScreen(
                    worldX: snap.worldPos.x, worldY: snap.worldPos.y, cam: cam)

                let dx = screenSnap.x - screenOrigin.x
                let dy = screenSnap.y - screenOrigin.y
                let dist = Float(sqrt(Double(dx * dx + dy * dy)))
                if dist > 0 {
                    let p2X = screenOrigin.x + (dx / dist) * 10000.0
                    let p2Y = screenOrigin.y + (dy / dist) * 10000.0

                    renderDashedLine(
                        p1: ImVec2(x: screenOrigin.x, y: screenOrigin.y),
                        p2: ImVec2(x: p2X, y: p2Y),
                        color: trackingColorU32,
                        dashLength: 8.0, gapLength: 6.0, thickness: 1.0,
                        drawList: drawList
                    )
                }
            }
        }

        // 5. Render the green `+` markers for acquired OTRACK points
        let markerColor = igGetColorU32_Vec4(ImVec4(x: 0.0, y: 1.0, z: 0.0, w: 0.8))
        for tp in engine.snap.snapTrackingEngine.trackingPoints {
            let screenPos = engine.camera.transformWorldToScreen(
                worldX: tp.worldPos.x, worldY: tp.worldPos.y, cam: cam)
            let size: Float = 4.0

            ImDrawList_AddLine(drawList,
                ImVec2(x: screenPos.x - size, y: screenPos.y),
                ImVec2(x: screenPos.x + size, y: screenPos.y), markerColor, 1.5)
            ImDrawList_AddLine(drawList,
                ImVec2(x: screenPos.x, y: screenPos.y - size),
                ImVec2(x: screenPos.x, y: screenPos.y + size), markerColor, 1.5)
        }

        // 6. Render pending distance entry tooltip (direct distance during MOVE)
        if !engine.commandProcessor.pendingDistanceBuffer.isEmpty,
           engine.commandProcessor.commandRefPoint != nil,
           engine.commandProcessor.activeCommand == "MOVE" {
            let ghostX = engine.commandProcessor._moveGhostWorldX
            let ghostY = engine.commandProcessor._moveGhostWorldY
            let screenPos = engine.camera.transformWorldToScreen(worldX: ghostX, worldY: ghostY, cam: cam)
            let distText = engine.commandProcessor.pendingDistanceBuffer
            let tipCol = igGetColorU32_Vec4(ImVec4(x: 1.0, y: 0.84, z: 0.0, w: 1.0))
            let tipX = screenPos.x + 14
            let tipY = screenPos.y - 28
            ImDrawListAddText(drawList, ImVec2(x: tipX, y: tipY), tipCol, distText, nil)
        }
    }
}
