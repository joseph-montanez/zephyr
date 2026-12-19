import Foundation
import SwiftSDL
import ImGui

// =========================================================================
// MARK: - EngineRenderer + CAD Pass Draw Helper
//
// Batch-draw loop shared by the leaf, primary, and secondary CAD passes.
// One 32-byte unified buffer per chunk serves every pipeline type:
// triangle fills, AA lines, and SDF glyphs draw through the uber-shader
// pipeline; points, lines, and textured images use same-layout pipelines
// with matching topology. Batch order is the submission order, so layering
// never changes, and consecutive same-pipeline runs collapse into single
// binds (triangle-only scenes render in one draw call per chunk).
// =========================================================================

extension EngineRenderer {
    /// Debug-check that a secondary/aux window's swapchain format matches
    /// the format the CAD pipelines were built for. A mismatch means the
    /// pipelines (keyed by swapchain format) need per-format handles
    /// instead of one global set.
    internal func assertSwapchainFormatMatchesCADPipelines(window handle: OpaquePointer, label: String) {
        guard let expected = cadPipelineSwapchainFormat else { return }
        let actual = SDL_GetGPUSwapchainTextureFormat(engine.gpuDevice, handle)
        assert(actual == expected, "Swapchain format mismatch in \(label): pipelines built for \(expected), window uses \(actual)")
    }

    private enum BoundChunkBuffer {
        case none
        case vertex
        case stroke
    }

    /// Draw one chunk list into an open CAD color render pass.
    internal func drawCADChunks(
        _ chunks: [WindowRenderContext.VertexGPUChunk],
        into renderPass: OpaquePointer,
        cmd: OpaquePointer,
        hiddenTextured: Set<UInt32>
    ) {
        // Fragment uniform + atlas sampler for the uber-shader draws.
        // Pushed/bound once per pass; the binding is re-established after
        // any textured batch rebinds slot 0 (tracked via atlasBound).
        let gpuGlyphFade = usesGPUStrokes && usesFullDrawingRetention && usesZoomFreeFullDetail
        var uniform = UnifiedFragUniform(
            atlasSize: Float(UnifiedAtlas.size),
            sdfSpreadPx: unifiedAtlas.sdfSpreadPx,
            glyphFadeMinScale: gpuGlyphFade ? (3.0 / 64.0) : 0.0,
            glyphFadeMaxScale: gpuGlyphFade ? (5.0 / 64.0) : 0.0)
        SDL_PushGPUFragmentUniformData(
            cmd, 0, &uniform, UInt32(MemoryLayout<UnifiedFragUniform>.size))
        var atlasBound = false
        var lastBoundPipeline: CADPipelineType? = nil
        for chunk in chunks {
            var boundBuffer: BoundChunkBuffer = .none
            for (bi, batch) in chunk.batches.enumerated() {
                if batch.pipelineType == .gpuStroke {
                    guard let strokeBuf = chunk.strokeBuffer,
                          let strokePipe = cadStrokePipeline else { continue }
                    if boundBuffer != .stroke {
                        var strokeBinding = SDL_GPUBufferBinding(buffer: strokeBuf, offset: 0)
                        SDL_BindGPUVertexBuffers(renderPass, 0, &strokeBinding, 1)
                        boundBuffer = .stroke
                    }
                    if lastBoundPipeline != .gpuStroke {
                        SDL_BindGPUGraphicsPipeline(renderPass, strokePipe)
                        lastBoundPipeline = .gpuStroke
                    }
                    SDL_DrawGPUPrimitives(renderPass, 6, batch.vertexCount, 0, batch.firstVertex)
                    _statUnifiedDraws += 1
                    continue
                }

                guard let vertexBuf = chunk.buffer else { continue }
                var batchTexture: OpaquePointer? = nil
                if batch.pipelineType == .textured {
                    guard batch.entityIndex != 0,
                          !hiddenTextured.contains(batch.entityIndex),
                          bi < chunk.batchTextures.count,
                          let tex = chunk.batchTextures[bi] else { continue }
                    batchTexture = tex
                }
                if boundBuffer != .vertex {
                    var vertexBinding = SDL_GPUBufferBinding(buffer: vertexBuf, offset: 0)
                    SDL_BindGPUVertexBuffers(renderPass, 0, &vertexBinding, 1)
                    boundBuffer = .vertex
                }
                let pipeline: OpaquePointer?
                switch batch.pipelineType {
                case .point: pipeline = cadPointPipeline
                case .triangle, .aaLine, .glyphs: pipeline = cadTrianglePipeline
                case .line: pipeline = cadLinePipeline
                case .textured: pipeline = cadTexturedPipeline
                case .gpuStroke: pipeline = cadStrokePipeline
                }
                if lastBoundPipeline != batch.pipelineType {
                    SDL_BindGPUGraphicsPipeline(renderPass, pipeline)
                    lastBoundPipeline = batch.pipelineType
                }
                if let tex = batchTexture, let sampler = fontSampler {
                    var textureBinding = SDL_GPUTextureSamplerBinding(texture: tex, sampler: sampler)
                    SDL_BindGPUFragmentSamplers(renderPass, 0, &textureBinding, 1)
                    // Slot 0 now holds the image texture, not the atlas.
                    atlasBound = false
                } else if !atlasBound,
                          let atlasTex = unifiedAtlasTexture, let sampler = fontSampler {
                    var binding = SDL_GPUTextureSamplerBinding(texture: atlasTex, sampler: sampler)
                    SDL_BindGPUFragmentSamplers(renderPass, 0, &binding, 1)
                    atlasBound = true
                }
                SDL_DrawGPUPrimitives(renderPass, batch.vertexCount, 1, batch.firstVertex, 0)
                if batch.pipelineType == .textured {
                    _statLegacyDraws += 1
                } else {
                    _statUnifiedDraws += 1
                }
            }
        }
    }

    /// Draw one chunk list into the ID-buffer pick pass. Triangle, AA,
    /// textured, and glyph batches pick as solid quads; lines and points
    /// use matching topologies. The atlas is never bound in the pick pass.
    internal func drawCADPickChunks(
        _ chunks: [WindowRenderContext.VertexGPUChunk],
        into pickPass: OpaquePointer
    ) {
        var lastBoundType: CADPipelineType? = nil
        for chunk in chunks {
            var boundBuffer: BoundChunkBuffer = .none
            for batch in chunk.batches {
                if batch.pipelineType == .gpuStroke {
                    guard let strokeBuf = chunk.strokeBuffer,
                          let strokePipe = cadIDStrokePipeline else { continue }
                    if boundBuffer != .stroke {
                        var strokeBinding = SDL_GPUBufferBinding(buffer: strokeBuf, offset: 0)
                        SDL_BindGPUVertexBuffers(pickPass, 0, &strokeBinding, 1)
                        boundBuffer = .stroke
                    }
                    if lastBoundType != .gpuStroke {
                        SDL_BindGPUGraphicsPipeline(pickPass, strokePipe)
                        lastBoundType = .gpuStroke
                    }
                    SDL_DrawGPUPrimitives(pickPass, 6, batch.vertexCount, 0, batch.firstVertex)
                    continue
                }

                guard let chunkBuf = chunk.buffer else { continue }
                if boundBuffer != .vertex {
                    var vertexBinding = SDL_GPUBufferBinding(buffer: chunkBuf, offset: 0)
                    SDL_BindGPUVertexBuffers(pickPass, 0, &vertexBinding, 1)
                    boundBuffer = .vertex
                }
                let pipe: OpaquePointer?
                switch batch.pipelineType {
                case .line: pipe = cadIDLinePipeline
                case .point: pipe = cadIDPointPipeline
                case .triangle, .aaLine, .textured, .glyphs: pipe = cadIDPipeline
                case .gpuStroke: pipe = cadIDStrokePipeline
                }
                if lastBoundType != batch.pipelineType {
                    SDL_BindGPUGraphicsPipeline(pickPass, pipe)
                    lastBoundType = batch.pipelineType
                }
                if pipe != nil {
                    SDL_DrawGPUPrimitives(pickPass, batch.vertexCount, 1, batch.firstVertex, 0)
                }
            }
        }
    }
}
