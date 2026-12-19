import Foundation
import SwiftSDL
import SwiftSDL_ttf
import ImGui

// Some SDL C enum cases disappear from unqualified lookup in optimized
// Windows builds. Construct the typed values from SDL_gpu.h raw values.
private let gpuTextureFormatInvalid = SDL_GPUTextureFormat(rawValue: 0)
private let gpuTextureFormatRGBA8UNorm = SDL_GPUTextureFormat(rawValue: 4)
// SDL_gpu.h order: INVALID=0, A8_UNORM=1, R8_UNORM=2, ... (RGBA8_UNORM=4
// and R32_UINT=40 already match, anchoring this).
private let gpuTextureFormatR8UNorm = SDL_GPUTextureFormat(rawValue: 2)
private let gpuTextureFormatR32UInt = SDL_GPUTextureFormat(rawValue: 40)
private let gpuTextureType2D = SDL_GPUTextureType(rawValue: 0)
private let gpuSampleCount1 = SDL_GPUSampleCount(rawValue: 0)

// =========================================================================
// MARK: - EngineRendererGPU
//
// GPU resource creation and destruction for the EngineRenderer. Handles:
//   - Shader loading (MSL on Apple, DXIL on Windows, SPIR-V on Linux)
//   - Graphics pipeline creation (CAD lines, points, triangles, AA,
//     ID-buffer for entity picking)
//   - ImGui rendering pipeline
//   - Texture upload to GPU
//   - Resource cleanup
//
// All methods are instance methods on EngineRenderer because they depend on
// `engine.gpuDevice` and write to the renderer's pipeline/shader handles.
// This file is separated from the main render loop for readability — the
// pipeline setup is ~250 lines of dense SDL_gpu boilerplate.
// =========================================================================

extension EngineRenderer {

    // MARK: - GPU Shader Loading

    /// Platform shader convention shared by GPU device creation and the
    /// shader loader: file extension, SDL GPU format flag, and entry point.
    /// MSL on Apple, DXIL on Windows, SPIR-V on Linux.
    nonisolated static func gpuShaderConvention() -> (fileExt: String, format: UInt32, entrypoint: String) {
        #if os(macOS) || os(iOS)
        return (".msl", UInt32(SDL_GPU_SHADERFORMAT_MSL), "main0")
        #elseif os(Linux)
        return (".spv", UInt32(SDL_GPU_SHADERFORMAT_SPIRV), "main")
        #else
        return (".dxil", UInt32(SDL_GPU_SHADERFORMAT_DXIL), "main")
        #endif
    }

    /// Loads a compiled GPU shader from the app bundle. The shader file is
    /// expected at `{basePath}/{name}.msl` (macOS/iOS), `.dxil` (Windows),
    /// or `.spv` (Linux).
    ///
    /// - Parameters:
    ///   - name: Shader file name without extension.
    ///   - stage: Vertex or fragment shader stage.
    ///   - samplerCount: Number of samplers used by the shader.
    ///   - uniformBufferCount: Number of uniform buffers.
    ///   - storageBufferCount: Number of storage buffers.
    ///   - storageTextureCount: Number of storage textures.
    /// - Returns: The compiled shader handle, or nil on failure.
    internal func loadGPUShader(
        name: String,
        stage: SDL_GPUShaderStage,
        samplerCount: UInt32 = 0,
        uniformBufferCount: UInt32 = 0,
        storageBufferCount: UInt32 = 0,
        storageTextureCount: UInt32 = 0
    ) -> OpaquePointer? {
        guard let basePathPtr = SDL_GetBasePath() else {
            print("Failed to get base path for loading shader: \(name)")
            return nil
        }
        let basePath = String(cString: basePathPtr)

        let convention = Self.gpuShaderConvention()
        let fileExt = convention.fileExt
        let shaderFormat = convention.format
        let entrypoint = convention.entrypoint

        let filePath = basePath + name + fileExt

        var codeSize = 0
        guard let code = SDL_LoadFile(filePath, &codeSize) else {
            print("Failed to load shader file: \(filePath), error: \(String(cString: SDL_GetError()))")
            return nil
        }
        defer { SDL_free(code) }

        let codePtr = code.bindMemory(to: UInt8.self, capacity: codeSize)
        let codeBuf = UnsafeBufferPointer(start: codePtr, count: codeSize)
        let entrypointBytes = entrypoint.utf8CString

        var shaderInfo = SDL_GPUShaderCreateInfo(
            code_size: codeSize,
            code: codeBuf.baseAddress,
            entrypoint: entrypointBytes.withUnsafeBufferPointer(\.baseAddress),
            format: shaderFormat,
            stage: stage,
            num_samplers: samplerCount,
            num_storage_textures: storageTextureCount,
            num_storage_buffers: storageBufferCount,
            num_uniform_buffers: uniformBufferCount,
            props: 0
        )

        let shader = SDL_CreateGPUShader(engine.gpuDevice, &shaderInfo)
        return shader
    }

    // MARK: - GPU Pipeline Initialization

    /// Creates all GPU pipelines: CAD geometry pipelines (lines, points,
    /// triangles incl. analytical-AA and SDF-glyph variants, textured
    /// images), ImGui pipeline, and ID-buffer pipelines for GPU picking.
    /// Every CAD pipeline shares the 32-byte unified vertex layout.
    ///
    /// - Returns: `true` if all required pipelines were created successfully.
    internal func initGPUPipelines() -> Bool {
        // Load shaders (all CAD shaders on the unified layout)
        cadUnifiedVertShader = loadGPUShader(name: "cad_unified.vert", stage: SDL_GPU_SHADERSTAGE_VERTEX, uniformBufferCount: 1, storageBufferCount: 0)
        cadUnifiedFragShader = loadGPUShader(name: "cad_unified.frag", stage: SDL_GPU_SHADERSTAGE_FRAGMENT, samplerCount: 1, uniformBufferCount: 1)
        cadUnifiedTexturedFragShader = loadGPUShader(name: "cad_unified_textured.frag", stage: SDL_GPU_SHADERSTAGE_FRAGMENT, samplerCount: 1)
        cadUnifiedIDVertShader = loadGPUShader(name: "cad_unified_id.vert", stage: SDL_GPU_SHADERSTAGE_VERTEX, uniformBufferCount: 1, storageBufferCount: 0)
        cadUnifiedIDFragShader = loadGPUShader(name: "cad_unified_id.frag", stage: SDL_GPU_SHADERSTAGE_FRAGMENT)
        cadStrokeVertShader = loadGPUShader(name: "cad_stroke.vert", stage: SDL_GPU_SHADERSTAGE_VERTEX, uniformBufferCount: 1, storageBufferCount: 0)
        cadStrokeFragShader = loadGPUShader(name: "cad_stroke.frag", stage: SDL_GPU_SHADERSTAGE_FRAGMENT)
        cadStrokeIDVertShader = loadGPUShader(name: "cad_stroke_id.vert", stage: SDL_GPU_SHADERSTAGE_VERTEX, uniformBufferCount: 1, storageBufferCount: 0)
        imguiVertShader = loadGPUShader(name: "imgui.vert", stage: SDL_GPU_SHADERSTAGE_VERTEX, uniformBufferCount: 1)
        imguiFragShader = loadGPUShader(name: "imgui.frag", stage: SDL_GPU_SHADERSTAGE_FRAGMENT, samplerCount: 1)

        guard cadUnifiedVertShader != nil, cadUnifiedFragShader != nil,
              cadUnifiedIDVertShader != nil, cadUnifiedIDFragShader != nil,
              imguiVertShader != nil, imguiFragShader != nil else {
            print("Failed to load shaders.")
            return false
        }
        // Textured image quads are optional: without the shader, images
        // keep the sprite path (batches skip at draw time).
        if cadUnifiedTexturedFragShader == nil {
            print("No cad_unified_textured.frag shader; raster images fall back to sprites.")
        }

        let swapchainFormat = SDL_GetGPUSwapchainTextureFormat(engine.gpuDevice, engine.window)

        // --- Create Sampler ---
        var samplerInfo = SDL_GPUSamplerCreateInfo()
        samplerInfo.min_filter = SDL_GPU_FILTER_LINEAR
        samplerInfo.mag_filter = SDL_GPU_FILTER_LINEAR
        samplerInfo.mipmap_mode = SDL_GPU_SAMPLERMIPMAPMODE_LINEAR
        samplerInfo.address_mode_u = SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE
        samplerInfo.address_mode_v = SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE
        samplerInfo.address_mode_w = SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE
        samplerInfo.mip_lod_bias = 0.0
        samplerInfo.max_anisotropy = 1.0
        samplerInfo.compare_op = SDL_GPU_COMPAREOP_NEVER
        samplerInfo.min_lod = 0.0
        samplerInfo.max_lod = 1000.0
        samplerInfo.props = 0
        fontSampler = SDL_CreateGPUSampler(engine.gpuDevice, &samplerInfo)
        if fontSampler == nil {
            print("Failed to create GPU sampler, error: \(String(cString: SDL_GetError()))")
            return false
        }

        // --- Blend state (shared by CAD and ImGui) ---
        var blendState = SDL_GPUColorTargetBlendState()
        blendState.src_color_blendfactor = SDL_GPU_BLENDFACTOR_SRC_ALPHA
        blendState.dst_color_blendfactor = SDL_GPU_BLENDFACTOR_ONE_MINUS_SRC_ALPHA
        blendState.color_blend_op = SDL_GPU_BLENDOP_ADD
        blendState.src_alpha_blendfactor = SDL_GPU_BLENDFACTOR_SRC_ALPHA
        blendState.dst_alpha_blendfactor = SDL_GPU_BLENDFACTOR_ONE_MINUS_SRC_ALPHA
        blendState.alpha_blend_op = SDL_GPU_BLENDOP_ADD
        blendState.color_write_mask = 0xF
        blendState.enable_blend = true
        blendState.enable_color_write_mask = true

        // --- CAD Pipelines ---
        guard createCADPipelines(swapchainFormat: swapchainFormat, blendState: blendState) else {
            return false
        }
        cadPipelineSwapchainFormat = swapchainFormat

        // --- ID-Buffer Pipelines (GPU entity picking, unified layout) ---
        createIDBufferPipeline()

        // --- Unified atlas texture (R8 SDF coverage; the uber-shader
        // reads .r). fontSampler already matches the required
        // linear/clamp/no-mips setup, so the atlas reuses it instead of
        // a duplicate sampler.
        var atlasInfo = SDL_GPUTextureCreateInfo()
        atlasInfo.type = gpuTextureType2D
        atlasInfo.format = gpuTextureFormatR8UNorm
        atlasInfo.usage = SDL_GPU_TEXTUREUSAGE_SAMPLER
        atlasInfo.width = UInt32(UnifiedAtlas.size)
        atlasInfo.height = UInt32(UnifiedAtlas.size)
        atlasInfo.layer_count_or_depth = 1
        atlasInfo.num_levels = 1
        atlasInfo.sample_count = gpuSampleCount1
        unifiedAtlasTexture = SDL_CreateGPUTexture(engine.gpuDevice, &atlasInfo)
        if unifiedAtlasTexture == nil {
            print("Failed to create unified atlas texture: \(String(cString: SDL_GetError()))")
        } else {
            uploadAtlasWhiteBlock()
        }

        // --- ImGui Pipeline ---
        guard createImGuiPipeline(swapchainFormat: swapchainFormat, blendState: blendState) else {
            return false
        }

        return true
    }

    /// Creates the CAD geometry pipelines: line-list, point-list,
    /// triangle-list (solids, analytical-AA quads, and SDF glyphs share
    /// the uber-shader), plus the textured-image variant. All on the
    /// 32-byte unified vertex layout.
    private func createCADPipelines(
        swapchainFormat: SDL_GPUTextureFormat,
        blendState: SDL_GPUColorTargetBlendState
    ) -> Bool {
        let cadColorDesc = SDL_GPUColorTargetDescription(
            format: swapchainFormat,
            blend_state: blendState
        )
        var cadColorDescs = [cadColorDesc]

        // Unified 32-byte vertex: pos float2@0, uv float2@8,
        // color UBYTE4_NORM@16, entityIndex uint@20, mode uint@24, aux@28.
        let cadAttributes = [
            SDL_GPUVertexAttribute(location: 0, buffer_slot: 0, format: SDL_GPU_VERTEXELEMENTFORMAT_FLOAT2, offset: 0),
            SDL_GPUVertexAttribute(location: 1, buffer_slot: 0, format: SDL_GPU_VERTEXELEMENTFORMAT_FLOAT2, offset: 8),
            SDL_GPUVertexAttribute(location: 2, buffer_slot: 0, format: SDL_GPU_VERTEXELEMENTFORMAT_UBYTE4_NORM, offset: 16),
            SDL_GPUVertexAttribute(location: 3, buffer_slot: 0, format: SDL_GPU_VERTEXELEMENTFORMAT_UINT, offset: 20),
            SDL_GPUVertexAttribute(location: 4, buffer_slot: 0, format: SDL_GPU_VERTEXELEMENTFORMAT_UINT, offset: 24),
            SDL_GPUVertexAttribute(location: 5, buffer_slot: 0, format: SDL_GPU_VERTEXELEMENTFORMAT_UINT, offset: 28)
        ]
        let cadBindings = [
            SDL_GPUVertexBufferDescription(slot: 0, pitch: 32, input_rate: SDL_GPU_VERTEXINPUTRATE_VERTEX, instance_step_rate: 0)
        ]

        let success = cadAttributes.withUnsafeBufferPointer { attrBuf in
            cadBindings.withUnsafeBufferPointer { bindBuf in
                cadColorDescs.withUnsafeMutableBufferPointer { colorBuf in

                    let vertexInput = SDL_GPUVertexInputState(
                        vertex_buffer_descriptions: bindBuf.baseAddress,
                        num_vertex_buffers: 1,
                        vertex_attributes: attrBuf.baseAddress,
                        num_vertex_attributes: 6
                    )

                    let targetInfo = SDL_GPUGraphicsPipelineTargetInfo(
                        color_target_descriptions: colorBuf.baseAddress,
                        num_color_targets: 1,
                        depth_stencil_format: gpuTextureFormatInvalid,
                        has_depth_stencil_target: false,
                        padding1: 0, padding2: 0, padding3: 0
                    )

                    let rasterizer = SDL_GPURasterizerState(
                        fill_mode: SDL_GPU_FILLMODE_FILL,
                        cull_mode: SDL_GPU_CULLMODE_NONE,
                        front_face: SDL_GPU_FRONTFACE_COUNTER_CLOCKWISE,
                        depth_bias_constant_factor: 0, depth_bias_clamp: 0,
                        depth_bias_slope_factor: 0, enable_depth_bias: false,
                        enable_depth_clip: false, padding1: 0, padding2: 0
                    )
                    let multisample = SDL_GPUMultisampleState(
                        sample_count: gpuSampleCount1, sample_mask: 0,
                        enable_mask: false, enable_alpha_to_coverage: false,
                        padding2: 0, padding3: 0
                    )
                    let depthStencil = SDL_GPUDepthStencilState(
                        compare_op: SDL_GPU_COMPAREOP_NEVER,
                        back_stencil_state: SDL_GPUStencilOpState(
                            fail_op: SDL_GPU_STENCILOP_KEEP, pass_op: SDL_GPU_STENCILOP_KEEP,
                            depth_fail_op: SDL_GPU_STENCILOP_KEEP, compare_op: SDL_GPU_COMPAREOP_NEVER),
                        front_stencil_state: SDL_GPUStencilOpState(
                            fail_op: SDL_GPU_STENCILOP_KEEP, pass_op: SDL_GPU_STENCILOP_KEEP,
                            depth_fail_op: SDL_GPU_STENCILOP_KEEP, compare_op: SDL_GPU_COMPAREOP_NEVER),
                        compare_mask: 0, write_mask: 0,
                        enable_depth_test: false, enable_depth_write: false,
                        enable_stencil_test: false,
                        padding1: 0, padding2: 0, padding3: 0
                    )

                    var pipelineCreateInfo = SDL_GPUGraphicsPipelineCreateInfo(
                        vertex_shader: cadUnifiedVertShader,
                        fragment_shader: cadUnifiedFragShader,
                        vertex_input_state: vertexInput,
                        primitive_type: SDL_GPU_PRIMITIVETYPE_LINELIST,
                        rasterizer_state: rasterizer,
                        multisample_state: multisample,
                        depth_stencil_state: depthStencil,
                        target_info: targetInfo,
                        props: 0
                    )

                    cadLinePipeline = SDL_CreateGPUGraphicsPipeline(engine.gpuDevice, &pipelineCreateInfo)

                    pipelineCreateInfo.primitive_type = SDL_GPU_PRIMITIVETYPE_POINTLIST
                    cadPointPipeline = SDL_CreateGPUGraphicsPipeline(engine.gpuDevice, &pipelineCreateInfo)

                    // Fills, analytical-AA quads, and SDF glyphs share the
                    // uber-shader on one triangle-list pipeline; the vertex
                    // mode tag selects the fragment path per batch.
                    pipelineCreateInfo.primitive_type = SDL_GPU_PRIMITIVETYPE_TRIANGLELIST
                    cadTrianglePipeline = SDL_CreateGPUGraphicsPipeline(engine.gpuDevice, &pipelineCreateInfo)

                    // Textured image quads — same triangle-list layout and
                    // blend state; the fragment shader samples the bound
                    // texture (one sampler) instead of flat color or SDF.
                    // Missing shader disables images in the GPU pass;
                    // batches skip at draw time and fall back to sprites.
                    if let texturedFrag = cadUnifiedTexturedFragShader {
                        pipelineCreateInfo.fragment_shader = texturedFrag
                        pipelineCreateInfo.primitive_type = SDL_GPU_PRIMITIVETYPE_TRIANGLELIST
                        cadTexturedPipeline = SDL_CreateGPUGraphicsPipeline(engine.gpuDevice, &pipelineCreateInfo)
                    }

                    if let strokeVert = cadStrokeVertShader, let strokeFrag = cadStrokeFragShader {
                        let strokeAttributes = [
                            SDL_GPUVertexAttribute(location: 0, buffer_slot: 0, format: SDL_GPU_VERTEXELEMENTFORMAT_FLOAT2, offset: 0),
                            SDL_GPUVertexAttribute(location: 1, buffer_slot: 0, format: SDL_GPU_VERTEXELEMENTFORMAT_FLOAT2, offset: 8),
                            SDL_GPUVertexAttribute(location: 2, buffer_slot: 0, format: SDL_GPU_VERTEXELEMENTFORMAT_UBYTE4_NORM, offset: 16),
                            SDL_GPUVertexAttribute(location: 3, buffer_slot: 0, format: SDL_GPU_VERTEXELEMENTFORMAT_FLOAT, offset: 20),
                            SDL_GPUVertexAttribute(location: 4, buffer_slot: 0, format: SDL_GPU_VERTEXELEMENTFORMAT_UINT, offset: 24),
                            SDL_GPUVertexAttribute(location: 5, buffer_slot: 0, format: SDL_GPU_VERTEXELEMENTFORMAT_UINT, offset: 28)
                        ]
                        let strokeBindings = [
                            SDL_GPUVertexBufferDescription(
                                slot: 0,
                                pitch: UInt32(CADStrokeInstance.stride),
                                input_rate: SDL_GPU_VERTEXINPUTRATE_INSTANCE,
                                instance_step_rate: 0)
                        ]
                        strokeAttributes.withUnsafeBufferPointer { sAttrBuf in
                            strokeBindings.withUnsafeBufferPointer { sBindBuf in
                                let strokeVertexInput = SDL_GPUVertexInputState(
                                    vertex_buffer_descriptions: sBindBuf.baseAddress,
                                    num_vertex_buffers: 1,
                                    vertex_attributes: sAttrBuf.baseAddress,
                                    num_vertex_attributes: 6
                                )
                                var strokeInfo = pipelineCreateInfo
                                strokeInfo.vertex_shader = strokeVert
                                strokeInfo.fragment_shader = strokeFrag
                                strokeInfo.vertex_input_state = strokeVertexInput
                                strokeInfo.primitive_type = SDL_GPU_PRIMITIVETYPE_TRIANGLELIST
                                cadStrokePipeline = SDL_CreateGPUGraphicsPipeline(engine.gpuDevice, &strokeInfo)
                            }
                        }
                    }

                    return cadLinePipeline != nil && cadPointPipeline != nil
                        && cadTrianglePipeline != nil
                }
            }
        }

        guard success else {
            print("Failed to create CAD pipelines, error: \(String(cString: SDL_GetError()))")
            return false
        }
        return true
    }

    /// Creates the ID-buffer pipeline for GPU-based entity picking. Renders
    /// into a 9×9 R32_UINT texture where each pixel stores the entity index.
    /// A ring buffer of 3 transfer buffers enables async readback without
    /// CPU stalls.
    private func createIDBufferPipeline() {
        // Same unified vertex as the color pass; the ID fragment only
        // needs entityIndex, so it is layout-independent.
        guard cadUnifiedIDVertShader != nil, cadUnifiedIDFragShader != nil else { return }

        // No blending — just write entity index as uint
        var idBlendState = SDL_GPUColorTargetBlendState()
        idBlendState.enable_blend = false
        idBlendState.enable_color_write_mask = true
        idBlendState.color_write_mask = 0xF

        let idColorDesc = SDL_GPUColorTargetDescription(
            format: gpuTextureFormatR32UInt,
            blend_state: idBlendState
        )
        var idColorDescs = [idColorDesc]

        // Unified 32-byte vertex layout (same as the color pass).
        let idAttributes = [
            SDL_GPUVertexAttribute(location: 0, buffer_slot: 0, format: SDL_GPU_VERTEXELEMENTFORMAT_FLOAT2, offset: 0),
            SDL_GPUVertexAttribute(location: 1, buffer_slot: 0, format: SDL_GPU_VERTEXELEMENTFORMAT_FLOAT2, offset: 8),
            SDL_GPUVertexAttribute(location: 2, buffer_slot: 0, format: SDL_GPU_VERTEXELEMENTFORMAT_UBYTE4_NORM, offset: 16),
            SDL_GPUVertexAttribute(location: 3, buffer_slot: 0, format: SDL_GPU_VERTEXELEMENTFORMAT_UINT, offset: 20),
            SDL_GPUVertexAttribute(location: 4, buffer_slot: 0, format: SDL_GPU_VERTEXELEMENTFORMAT_UINT, offset: 24),
            SDL_GPUVertexAttribute(location: 5, buffer_slot: 0, format: SDL_GPU_VERTEXELEMENTFORMAT_UINT, offset: 28)
        ]
        let idBindings = [
            SDL_GPUVertexBufferDescription(slot: 0, pitch: 32, input_rate: SDL_GPU_VERTEXINPUTRATE_VERTEX, instance_step_rate: 0)
        ]

        let idSuccess = idAttributes.withUnsafeBufferPointer { attrBuf in
            idBindings.withUnsafeBufferPointer { bindBuf in
                idColorDescs.withUnsafeMutableBufferPointer { colorBuf in
                    let vertexInput = SDL_GPUVertexInputState(
                        vertex_buffer_descriptions: bindBuf.baseAddress,
                        num_vertex_buffers: 1,
                        vertex_attributes: attrBuf.baseAddress,
                        num_vertex_attributes: 6
                    )
                    let targetInfo = SDL_GPUGraphicsPipelineTargetInfo(
                        color_target_descriptions: colorBuf.baseAddress,
                        num_color_targets: 1,
                        depth_stencil_format: gpuTextureFormatInvalid,
                        has_depth_stencil_target: false,
                        padding1: 0, padding2: 0, padding3: 0
                    )

                    let rasterizer = SDL_GPURasterizerState(
                        fill_mode: SDL_GPU_FILLMODE_FILL, cull_mode: SDL_GPU_CULLMODE_NONE,
                        front_face: SDL_GPU_FRONTFACE_COUNTER_CLOCKWISE,
                        depth_bias_constant_factor: 0, depth_bias_clamp: 0,
                        depth_bias_slope_factor: 0, enable_depth_bias: false,
                        enable_depth_clip: false, padding1: 0, padding2: 0
                    )
                    let multisample = SDL_GPUMultisampleState(
                        sample_count: gpuSampleCount1, sample_mask: 0,
                        enable_mask: false, enable_alpha_to_coverage: false,
                        padding2: 0, padding3: 0
                    )
                    let depthStencil = SDL_GPUDepthStencilState(
                        compare_op: SDL_GPU_COMPAREOP_NEVER,
                        back_stencil_state: SDL_GPUStencilOpState(
                            fail_op: SDL_GPU_STENCILOP_KEEP, pass_op: SDL_GPU_STENCILOP_KEEP,
                            depth_fail_op: SDL_GPU_STENCILOP_KEEP, compare_op: SDL_GPU_COMPAREOP_NEVER),
                        front_stencil_state: SDL_GPUStencilOpState(
                            fail_op: SDL_GPU_STENCILOP_KEEP, pass_op: SDL_GPU_STENCILOP_KEEP,
                            depth_fail_op: SDL_GPU_STENCILOP_KEEP, compare_op: SDL_GPU_COMPAREOP_NEVER),
                        compare_mask: 0, write_mask: 0,
                        enable_depth_test: false, enable_depth_write: false,
                        enable_stencil_test: false,
                        padding1: 0, padding2: 0, padding3: 0
                    )

                    var pipelineCreateInfo = SDL_GPUGraphicsPipelineCreateInfo(
                        vertex_shader: cadUnifiedIDVertShader,
                        fragment_shader: cadUnifiedIDFragShader,
                        vertex_input_state: vertexInput,
                        primitive_type: SDL_GPU_PRIMITIVETYPE_TRIANGLELIST,
                        rasterizer_state: rasterizer,
                        multisample_state: multisample,
                        depth_stencil_state: depthStencil,
                        target_info: targetInfo,
                        props: 0
                    )
                    cadIDPipeline = SDL_CreateGPUGraphicsPipeline(engine.gpuDevice, &pipelineCreateInfo)

                    // Line-list variant for thin lines
                    var linePipelineInfo = pipelineCreateInfo
                    linePipelineInfo.primitive_type = SDL_GPU_PRIMITIVETYPE_LINELIST
                    cadIDLinePipeline = SDL_CreateGPUGraphicsPipeline(engine.gpuDevice, &linePipelineInfo)

                    // Point-list variant
                    var pointPipelineInfo = pipelineCreateInfo
                    pointPipelineInfo.primitive_type = SDL_GPU_PRIMITIVETYPE_POINTLIST
                    cadIDPointPipeline = SDL_CreateGPUGraphicsPipeline(engine.gpuDevice, &pointPipelineInfo)

                    if let strokeIDVert = cadStrokeIDVertShader {
                        let strokeAttributes = [
                            SDL_GPUVertexAttribute(location: 0, buffer_slot: 0, format: SDL_GPU_VERTEXELEMENTFORMAT_FLOAT2, offset: 0),
                            SDL_GPUVertexAttribute(location: 1, buffer_slot: 0, format: SDL_GPU_VERTEXELEMENTFORMAT_FLOAT2, offset: 8),
                            SDL_GPUVertexAttribute(location: 2, buffer_slot: 0, format: SDL_GPU_VERTEXELEMENTFORMAT_UBYTE4_NORM, offset: 16),
                            SDL_GPUVertexAttribute(location: 3, buffer_slot: 0, format: SDL_GPU_VERTEXELEMENTFORMAT_FLOAT, offset: 20),
                            SDL_GPUVertexAttribute(location: 4, buffer_slot: 0, format: SDL_GPU_VERTEXELEMENTFORMAT_UINT, offset: 24),
                            SDL_GPUVertexAttribute(location: 5, buffer_slot: 0, format: SDL_GPU_VERTEXELEMENTFORMAT_UINT, offset: 28)
                        ]
                        let strokeBindings = [
                            SDL_GPUVertexBufferDescription(
                                slot: 0,
                                pitch: UInt32(CADStrokeInstance.stride),
                                input_rate: SDL_GPU_VERTEXINPUTRATE_INSTANCE,
                                instance_step_rate: 0)
                        ]
                        strokeAttributes.withUnsafeBufferPointer { sAttrBuf in
                            strokeBindings.withUnsafeBufferPointer { sBindBuf in
                                let strokeVertexInput = SDL_GPUVertexInputState(
                                    vertex_buffer_descriptions: sBindBuf.baseAddress,
                                    num_vertex_buffers: 1,
                                    vertex_attributes: sAttrBuf.baseAddress,
                                    num_vertex_attributes: 6
                                )
                                var strokeIDInfo = pipelineCreateInfo
                                strokeIDInfo.vertex_shader = strokeIDVert
                                strokeIDInfo.fragment_shader = cadUnifiedIDFragShader
                                strokeIDInfo.vertex_input_state = strokeVertexInput
                                strokeIDInfo.primitive_type = SDL_GPU_PRIMITIVETYPE_TRIANGLELIST
                                cadIDStrokePipeline = SDL_CreateGPUGraphicsPipeline(engine.gpuDevice, &strokeIDInfo)
                            }
                        }
                    }

                    return cadIDPipeline != nil
                }
            }
        }

        if !idSuccess {
            print("Warning: Failed to create CAD ID pipeline: \(String(cString: SDL_GetError()))")
            cadIDPipeline = nil
        }

        // Allocate 9×9 pick texture (R32_UINT format)
        var pickTexInfo = SDL_GPUTextureCreateInfo()
        pickTexInfo.type = gpuTextureType2D
        pickTexInfo.format = gpuTextureFormatR32UInt
        pickTexInfo.usage = SDL_GPU_TEXTUREUSAGE_COLOR_TARGET
        pickTexInfo.width = 9
        pickTexInfo.height = 9
        pickTexInfo.layer_count_or_depth = 1
        pickTexInfo.num_levels = 1
        pickTexInfo.sample_count = gpuSampleCount1
        pickTexture = SDL_CreateGPUTexture(engine.gpuDevice, &pickTexInfo)
        if pickTexture == nil {
            print("Warning: Failed to create pick texture: \(String(cString: SDL_GetError()))")
        }

        // Allocate 3 ring-buffer transfer buffers for async readback (9×9×4 = 324 bytes each)
        let pickBytes = UInt32(9 * 9 * 4)
        for i in 0..<3 {
            var transferInfo = SDL_GPUTransferBufferCreateInfo()
            transferInfo.usage = SDL_GPUTransferBufferUsage(rawValue: 1)
            transferInfo.size = pickBytes
            pickRingBuffers[i] = SDL_CreateGPUTransferBuffer(engine.gpuDevice, &transferInfo)
        }
    }

    /// Creates the ImGui rendering pipeline with the standard ImDrawVert
    /// vertex layout (20-byte stride: float2 pos, float2 uv, ubyte4 color).
    private func createImGuiPipeline(
        swapchainFormat: SDL_GPUTextureFormat,
        blendState: SDL_GPUColorTargetBlendState
    ) -> Bool {
        let imguiColorDesc = SDL_GPUColorTargetDescription(
            format: swapchainFormat,
            blend_state: blendState
        )
        var imguiColorDescs = [imguiColorDesc]

        let imguiAttributes = [
            SDL_GPUVertexAttribute(location: 0, buffer_slot: 0, format: SDL_GPU_VERTEXELEMENTFORMAT_FLOAT2, offset: 0),
            SDL_GPUVertexAttribute(location: 1, buffer_slot: 0, format: SDL_GPU_VERTEXELEMENTFORMAT_FLOAT2, offset: 8),
            SDL_GPUVertexAttribute(location: 2, buffer_slot: 0, format: SDL_GPU_VERTEXELEMENTFORMAT_UBYTE4_NORM, offset: 16)
        ]
        let imguiBindings = [
            SDL_GPUVertexBufferDescription(slot: 0, pitch: 20, input_rate: SDL_GPU_VERTEXINPUTRATE_VERTEX, instance_step_rate: 0)
        ]

        let imguiSuccess = imguiAttributes.withUnsafeBufferPointer { attrBuf in
            imguiBindings.withUnsafeBufferPointer { bindBuf in
                imguiColorDescs.withUnsafeMutableBufferPointer { colorBuf in

                    let vertexInput = SDL_GPUVertexInputState(
                        vertex_buffer_descriptions: bindBuf.baseAddress,
                        num_vertex_buffers: 1,
                        vertex_attributes: attrBuf.baseAddress,
                        num_vertex_attributes: 3
                    )

                    let targetInfo = SDL_GPUGraphicsPipelineTargetInfo(
                        color_target_descriptions: colorBuf.baseAddress,
                        num_color_targets: 1,
                        depth_stencil_format: gpuTextureFormatInvalid,
                        has_depth_stencil_target: false,
                        padding1: 0, padding2: 0, padding3: 0
                    )

                    let rasterizer = SDL_GPURasterizerState(
                        fill_mode: SDL_GPU_FILLMODE_FILL, cull_mode: SDL_GPU_CULLMODE_NONE,
                        front_face: SDL_GPU_FRONTFACE_COUNTER_CLOCKWISE,
                        depth_bias_constant_factor: 0, depth_bias_clamp: 0,
                        depth_bias_slope_factor: 0, enable_depth_bias: false,
                        enable_depth_clip: false, padding1: 0, padding2: 0
                    )
                    let multisample = SDL_GPUMultisampleState(
                        sample_count: gpuSampleCount1, sample_mask: 0,
                        enable_mask: false, enable_alpha_to_coverage: false,
                        padding2: 0, padding3: 0
                    )
                    let depthStencil = SDL_GPUDepthStencilState(
                        compare_op: SDL_GPU_COMPAREOP_NEVER,
                        back_stencil_state: SDL_GPUStencilOpState(
                            fail_op: SDL_GPU_STENCILOP_KEEP, pass_op: SDL_GPU_STENCILOP_KEEP,
                            depth_fail_op: SDL_GPU_STENCILOP_KEEP, compare_op: SDL_GPU_COMPAREOP_NEVER),
                        front_stencil_state: SDL_GPUStencilOpState(
                            fail_op: SDL_GPU_STENCILOP_KEEP, pass_op: SDL_GPU_STENCILOP_KEEP,
                            depth_fail_op: SDL_GPU_STENCILOP_KEEP, compare_op: SDL_GPU_COMPAREOP_NEVER),
                        compare_mask: 0, write_mask: 0,
                        enable_depth_test: false, enable_depth_write: false,
                        enable_stencil_test: false,
                        padding1: 0, padding2: 0, padding3: 0
                    )

                    var pipelineCreateInfo = SDL_GPUGraphicsPipelineCreateInfo(
                        vertex_shader: imguiVertShader,
                        fragment_shader: imguiFragShader,
                        vertex_input_state: vertexInput,
                        primitive_type: SDL_GPU_PRIMITIVETYPE_TRIANGLELIST,
                        rasterizer_state: rasterizer,
                        multisample_state: multisample,
                        depth_stencil_state: depthStencil,
                        target_info: targetInfo,
                        props: 0
                    )

                    imguiPipeline = SDL_CreateGPUGraphicsPipeline(engine.gpuDevice, &pipelineCreateInfo)
                    return imguiPipeline != nil
                }
            }
        }

        guard imguiSuccess else {
            print("Failed to create ImGui pipeline, error: \(String(cString: SDL_GetError()))")
            return false
        }
        return true
    }

    // MARK: - GPU Texture Upload

    /// Uploads raw RGBA8 pixel data to a new GPU texture.
    ///
    /// - Parameters:
    ///   - width: Texture width in pixels.
    ///   - height: Texture height in pixels.
    ///   - pixelData: Pointer to RGBA8 pixel data (4 bytes per pixel).
    /// - Returns: The GPU texture handle, or nil on failure.
    internal func uploadToGPUTexture(
        width: Int32, height: Int32, pixelData: UnsafeRawPointer
    ) -> OpaquePointer? {
        var texCreateInfo = SDL_GPUTextureCreateInfo()
        texCreateInfo.type = gpuTextureType2D
        texCreateInfo.format = gpuTextureFormatRGBA8UNorm
        texCreateInfo.usage = SDL_GPU_TEXTUREUSAGE_SAMPLER
        texCreateInfo.width = UInt32(width)
        texCreateInfo.height = UInt32(height)
        texCreateInfo.layer_count_or_depth = 1
        texCreateInfo.num_levels = 1
        texCreateInfo.sample_count = gpuSampleCount1

        let texture = SDL_CreateGPUTexture(engine.gpuDevice, &texCreateInfo)
        if texture == nil {
            print("Failed to create GPU texture, error: \(String(cString: SDL_GetError()))")
            return nil
        }

        let sizeInBytes = UInt32(width * height * 4)
        var bufferCreateInfo = SDL_GPUTransferBufferCreateInfo()
        bufferCreateInfo.usage = SDL_GPUTransferBufferUsage(rawValue: 0)
        bufferCreateInfo.size = sizeInBytes

        let transferBuf = SDL_CreateGPUTransferBuffer(engine.gpuDevice, &bufferCreateInfo)
        if transferBuf == nil {
            print("Failed to create transfer buffer, error: \(String(cString: SDL_GetError()))")
            SDL_ReleaseGPUTexture(engine.gpuDevice, texture)
            return nil
        }

        guard let mapped = SDL_MapGPUTransferBuffer(engine.gpuDevice, transferBuf, false) else {
            print("Failed to map transfer buffer, error: \(String(cString: SDL_GetError()))")
            SDL_ReleaseGPUTransferBuffer(engine.gpuDevice, transferBuf)
            SDL_ReleaseGPUTexture(engine.gpuDevice, texture)
            return nil
        }
        memcpy(mapped, pixelData, Int(sizeInBytes))
        engine.profileCount(\.textureUploads)
        engine.profileCount(\.textureUploadBytes, by: UInt64(Int64(width) * Int64(height) * 4))
        SDL_UnmapGPUTransferBuffer(engine.gpuDevice, transferBuf)

        guard let cmd = SDL_AcquireGPUCommandBuffer(engine.gpuDevice) else {
            print("Failed to acquire command buffer for texture upload")
            SDL_ReleaseGPUTransferBuffer(engine.gpuDevice, transferBuf)
            SDL_ReleaseGPUTexture(engine.gpuDevice, texture)
            return nil
        }

        let copyPass = SDL_BeginGPUCopyPass(cmd)
        if copyPass == nil {
            print("Failed to begin copy pass, error: \(String(cString: SDL_GetError()))")
            SDL_CancelGPUCommandBuffer(cmd)
            SDL_ReleaseGPUTransferBuffer(engine.gpuDevice, transferBuf)
            SDL_ReleaseGPUTexture(engine.gpuDevice, texture)
            return nil
        }

        var sourceInfo = SDL_GPUTextureTransferInfo()
        sourceInfo.transfer_buffer = transferBuf
        sourceInfo.offset = 0
        sourceInfo.pixels_per_row = UInt32(width)
        sourceInfo.rows_per_layer = UInt32(height)

        var destRegion = SDL_GPUTextureRegion()
        destRegion.texture = texture
        destRegion.w = UInt32(width)
        destRegion.h = UInt32(height)
        destRegion.d = 1

        SDL_UploadToGPUTexture(copyPass, &sourceInfo, &destRegion, false)
        SDL_EndGPUCopyPass(copyPass)

        if !SDL_SubmitGPUCommandBuffer(cmd) {
            print("Failed to submit command buffer for texture upload")
            SDL_ReleaseGPUTransferBuffer(engine.gpuDevice, transferBuf)
            SDL_ReleaseGPUTexture(engine.gpuDevice, texture)
            return nil
        }

        SDL_ReleaseGPUTransferBuffer(engine.gpuDevice, transferBuf)
        return texture
    }

    /// Uploads the atlas white block (4x4 of 255 at origin) once at init.
    /// Submitted with a fence wait so the texture is valid before any
    /// render pass can sample it.
    private func uploadAtlasWhiteBlock() {
        guard let texture = unifiedAtlasTexture else { return }
        let b = UnifiedAtlas.whiteBlockPixels
        let bytes = b * b
        let white = [UInt8](repeating: 255, count: bytes)
        var bufferCreateInfo = SDL_GPUTransferBufferCreateInfo()
        bufferCreateInfo.usage = SDL_GPUTransferBufferUsage(rawValue: 0)
        bufferCreateInfo.size = UInt32(bytes)
        guard let tb = SDL_CreateGPUTransferBuffer(engine.gpuDevice, &bufferCreateInfo),
              let mapped = SDL_MapGPUTransferBuffer(engine.gpuDevice, tb, false)
        else { return }
        _ = white.withUnsafeBytes { ptr in
            memcpy(mapped, ptr.baseAddress!, bytes)
        }
        SDL_UnmapGPUTransferBuffer(engine.gpuDevice, tb)
        guard let cmd = SDL_AcquireGPUCommandBuffer(engine.gpuDevice),
              let cp = SDL_BeginGPUCopyPass(cmd)
        else {
            SDL_ReleaseGPUTransferBuffer(engine.gpuDevice, tb)
            return
        }
        var src = SDL_GPUTextureTransferInfo()
        src.transfer_buffer = tb
        src.offset = 0
        src.pixels_per_row = UInt32(b)
        src.rows_per_layer = UInt32(b)
        var dstRegion = SDL_GPUTextureRegion()
        dstRegion.texture = texture
        dstRegion.w = UInt32(b)
        dstRegion.h = UInt32(b)
        dstRegion.d = 1
        SDL_UploadToGPUTexture(cp, &src, &dstRegion, false)
        SDL_EndGPUCopyPass(cp)
        if let fence = SDL_SubmitGPUCommandBufferAndAcquireFence(cmd) {
            var fences: [OpaquePointer?] = [fence]
            _ = SDL_WaitForGPUFences(engine.gpuDevice, true, &fences, 1)
            SDL_ReleaseGPUFence(engine.gpuDevice, fence)
        }
        SDL_ReleaseGPUTransferBuffer(engine.gpuDevice, tb)
    }

    // MARK: - Cleanup

    /// Performs all GPU resource cleanup. Called from `deinit` via
    /// `MainActor.assumeIsolated`.
    internal func performCleanup() {
        print("Cleaning up Zephyr...")

        // Destroy all cached textures (deduplicate pointers)
        var releasedTextures = Set<OpaquePointer>()
        for texture in engine.textureManager.textureCache.values {
            if let texture = texture, releasedTextures.insert(texture).inserted {
                SDL_ReleaseGPUTexture(engine.gpuDevice, texture)
            }
        }

        // Clean up Font Cache (deduplicate pointers)
        var closedFonts = Set<OpaquePointer>()
        for font in engine.textManager.fontCache.values {
            if let font = font, closedFonts.insert(font).inserted {
                TTF_CloseFont(font)
            }
        }
        for font in engine.fontCache.values {
            if let font = font, closedFonts.insert(font).inserted {
                TTF_CloseFont(font)
            }
        }
        engine.textManager.fontCache.removeAll()
        engine.fontCache.removeAll()

        // Release pipelines, shaders, sampler (all CAD on the unified layout)
        if let p = cadLinePipeline { SDL_ReleaseGPUGraphicsPipeline(engine.gpuDevice, p) }
        if let p = cadPointPipeline { SDL_ReleaseGPUGraphicsPipeline(engine.gpuDevice, p) }
        if let p = cadTrianglePipeline { SDL_ReleaseGPUGraphicsPipeline(engine.gpuDevice, p) }
        if let p = cadTexturedPipeline { SDL_ReleaseGPUGraphicsPipeline(engine.gpuDevice, p) }
        if let p = cadStrokePipeline { SDL_ReleaseGPUGraphicsPipeline(engine.gpuDevice, p) }
        if let p = cadIDPipeline { SDL_ReleaseGPUGraphicsPipeline(engine.gpuDevice, p) }
        if let p = cadIDLinePipeline { SDL_ReleaseGPUGraphicsPipeline(engine.gpuDevice, p) }
        if let p = cadIDPointPipeline { SDL_ReleaseGPUGraphicsPipeline(engine.gpuDevice, p) }
        if let p = cadIDStrokePipeline { SDL_ReleaseGPUGraphicsPipeline(engine.gpuDevice, p) }
        if let tex = unifiedAtlasTexture { SDL_ReleaseGPUTexture(engine.gpuDevice, tex) }
        unifiedAtlasTexture = nil
        if let p = imguiPipeline { SDL_ReleaseGPUGraphicsPipeline(engine.gpuDevice, p) }
        if let s = cadUnifiedVertShader { SDL_ReleaseGPUShader(engine.gpuDevice, s) }
        if let s = cadUnifiedFragShader { SDL_ReleaseGPUShader(engine.gpuDevice, s) }
        if let s = cadUnifiedTexturedFragShader { SDL_ReleaseGPUShader(engine.gpuDevice, s) }
        if let s = cadUnifiedIDVertShader { SDL_ReleaseGPUShader(engine.gpuDevice, s) }
        if let s = cadUnifiedIDFragShader { SDL_ReleaseGPUShader(engine.gpuDevice, s) }
        if let s = cadStrokeVertShader { SDL_ReleaseGPUShader(engine.gpuDevice, s) }
        if let s = cadStrokeFragShader { SDL_ReleaseGPUShader(engine.gpuDevice, s) }
        if let s = cadStrokeIDVertShader { SDL_ReleaseGPUShader(engine.gpuDevice, s) }
        if let s = imguiVertShader { SDL_ReleaseGPUShader(engine.gpuDevice, s) }
        if let s = imguiFragShader { SDL_ReleaseGPUShader(engine.gpuDevice, s) }
        if let s = fontSampler { SDL_ReleaseGPUSampler(engine.gpuDevice, s) }

        // Release engine.fontTexture
        if let tex = engine.fontTexture { SDL_ReleaseGPUTexture(engine.gpuDevice, tex) }

        // Cancel async builds and release per-context CAD vertex buffers.
        // The adopted primary context also lives in secondaryCtxs — destroy
        // each object exactly once.
        primaryCtx.destroy(device: engine.gpuDevice)
        for ctx in secondaryCtxs.values where ctx !== primaryCtx {
            ctx.destroy(device: engine.gpuDevice)
        }
        for ctx in paneCtxs.values {
            ctx.destroy(device: engine.gpuDevice)
        }
        paneCtxs.removeAll()
        secondaryCtxs.removeAll()
        var releasedDataTextures = Set<OpaquePointer>()
        for texture in engine.textureManager.dataTextureCache.values {
            if let texture = texture, releasedDataTextures.insert(texture).inserted {
                // Drop the cache's reference through the ref counter so
                // shutdown cannot double-release a sprite-shared texture.
                engine.textureManager.releaseTextureRef(texture)
            }
        }
        if let buf = imguiVertexBuffer { SDL_ReleaseGPUBuffer(engine.gpuDevice, buf) }
        if let buf = imguiIndexBuffer { SDL_ReleaseGPUBuffer(engine.gpuDevice, buf) }

        // Aux contexts share the main context's font atlas — destroy them
        // first so the atlas outlives every context using it.
        for aux in engine.windowManager.auxWindows {
            if let auxCtx = aux.imguiContext {
                ImGuiDestroyContext(auxCtx)
                aux.imguiContext = nil
                aux.imguiIO = nil
            }
        }
        ImGuiDestroyContext(engine.ctx)
        for aux in engine.windowManager.auxWindows {
            SDL_ReleaseWindowFromGPUDevice(engine.gpuDevice, aux.handle)
            SDL_DestroyWindow(aux.handle)
        }
        SDL_ReleaseWindowFromGPUDevice(engine.gpuDevice, engine.window)
        SDL_DestroyGPUDevice(engine.gpuDevice)
        SDL_DestroyWindow(engine.window)
        TTF_Quit()
        SDL_Quit()
        print("Zephyr Cleaned up.")
    }
}
