import Foundation
import SwiftSDL
import ImGui

// =========================================================================
// MARK: - WindowRenderContext
// =========================================================================

/// Per-visible-tab render state: the document's tessellated geometry, GPU
/// buffers, background regen/vertex-build generations, and (for secondary
/// views) a scratch camera.
///
/// The primary context renders the active tab through the engine's shared
/// live stores (`geometryManager`, `spriteManager`, `cadBridge`), which the
/// editing code also uses. Each secondary context (a tab shown in an
/// unfocused window) owns private instances of all three, so background
/// rebuilds for one tab can never disturb another.
@MainActor
public final class WindowRenderContext {
    // MARK: Document stores

    /// Tessellated primitives. Primary: `engine.geometryManager`.
    public let geometry: GeometryManager
    /// Text/image sprites. Primary: `engine.spriteManager`.
    public let sprites: SpriteManager
    /// Regen bridge with its own pending slot. Primary: `engine.cadBridge`.
    public let bridge: CADRendererBridge

    // MARK: Regen generations (primary: migrated from `engine._regeneration*`)

    public var regenGeneration: Int = 0
    public var appliedGeneration: Int = -1
    public var regenInFlight: Int? = nil
    public var regenTask: Task<Void, Never>? = nil
    /// `editRevision` of the document built into `geometry` (nil = empty).
    public var builtRevision: UInt64? = nil
    /// `editRevision` the in-flight (or last launched) regen targets.
    /// Prevents relaunching every frame while a secondary build is pending.
    public var pendingRevision: UInt64? = nil
    /// The tab + drawing view this context's geometry was built for (split
    /// panes only). Revision numbers can coincide across view documents, so
    /// a view change must invalidate explicitly rather than rely on them.
    public var builtTabID: UUID? = nil
    public var builtViewIndex: Int = -1
    /// Identity of the document object built into this context. Tab/view
    /// identity is not enough: block editing swaps a temporary document in
    /// and the parent document back out under the same tab and view.
    public var builtDocumentID: ObjectIdentifier? = nil

    // MARK: CAD GPU buffer (primary: migrated from the renderer)

    /// One uploaded GPU buffer plus the draw batches that reference it
    /// (chunk-local first-vertex offsets). Large drawings upload as several
    /// modest buffers instead of one giant allocation that drivers reject.
    public struct VertexGPUChunk {
        public var buffer: OpaquePointer?
        public var strokeBuffer: OpaquePointer? = nil
        public var vertexCount: Int
        public var strokeCount: Int = 0
        public var batches: [CADDrawBatch]
        /// Per-batch GPU textures for `.textured` batches, parallel to
        /// `batches` (nil for vector batches and unresolved images). Each
        /// non-nil entry holds one `retainDataTexture` reference, released
        /// when the chunk is replaced or destroyed.
        public var batchTextures: [OpaquePointer?] = []
    }

    public var vertexChunks: [VertexGPUChunk] = []

    /// Atlas generation the live chunks were built against.
    public var builtAtlasGeneration: Int = 0

    // MARK: Async vertex-build state (primary: migrated from the renderer)

    public let vbBuilder = CADVertexBufferBuilder()
    public var vbToken: Int = 0
    public var vbInFlightToken: Int? = nil
    public var vbTask: Task<Void, Never>? = nil
    public var vbInFlightRegion: (minX: Double, minY: Double, maxX: Double, maxY: Double)? = nil
    public var vbInFlightCoversEntireDrawing: Bool = false
    public var vbInFlightZoom: Double = -1.0
    public var vbInFlightMutationGen: Int = -1
    public var vbInFlightPaletteGen: Int = -1
    /// Last `SDL_GetTicks()` at which an async vertex build was launched.
    /// Relaunches during a continuous pan/zoom are rate-limited against
    /// this so the main thread is not re-gathering tessellation inputs
    /// every frame.
    public var vbLastLaunchTicks: UInt64 = 0

    // MARK: Render-cache metadata (primary: migrated from renderer/engine)

    public var cachedViewportMinX: Double = 0
    public var cachedViewportMinY: Double = 0
    public var cachedViewportMaxX: Double = 0
    public var cachedViewportMaxY: Double = 0
    public var bufferedZoom: Double = -1.0
    public var cachedMutationGen: Int = -1
    public var cachedPaletteGen: Int = -1
    public var cachedDisplayScale: Float = -1.0
    public var cachedHasZoomDependentGeometry: Bool = true
    public var cachedCoversEntireDrawing: Bool = false
    public var fullDrawingCappedMutationGen: Int = -1
    public var cachedUsingGrid: Bool = false
    public var lastCameraZoom: Double = -1.0
    public var lastCameraMoveTicks: UInt64 = 0
    public var lastSeenCameraOffsetX: Double = 0
    public var lastSeenCameraOffsetY: Double = 0
    public var lastSeenCameraZoom: Double = -1.0
    public var pendingSwapFences: [OpaquePointer?] = []
    public var pendingSwapTransfers: [OpaquePointer] = []
    public var pendingSwapChunks: [VertexGPUChunk] = []
    public var pendingSwapResult: VertexBuildResult? = nil
    public var pendingSwapPaletteGen: Int = -1
    /// Releases one `retainDataTexture` reference held by a chunk texture.
    /// Wired at creation (weak capture; contexts die in renderer teardown).
    /// Used by `destroy`/`invalidateBuiltState`, which have no engine.
    public var textureReleaser: ((OpaquePointer) -> Void)?
    /// Memo for `gatherTessInputs`: last gathered inputs plus the key they
    /// were gathered under. Reused while the region still covers the request
    /// and nothing it consumes changed. Cleared whenever built state drops.
    public var gatherCache = TessGatherCache()
    /// Hatch-pattern verts in the last applied build (diagnostic).
    public var lastHatchVerts: Int = 0
    /// Whether the last applied build hit the hard vertex cap.
    public var lastVertexCapped: Bool = false

    // MARK: Secondary camera scratch

    /// Scratch camera synced from the tab's saved `CameraState` every
    /// secondary frame. Primary views use `engine.camera` instead.
    public let camera = EngineCameraManager()

    /// - Parameters:
    ///   - geometry/sprites/bridge: Live stores. Primary contexts pass the
    ///     engine's shared instances; secondary contexts pass fresh ones.
    public init(
        geometry: GeometryManager,
        sprites: SpriteManager,
        bridge: CADRendererBridge
    ) {
        self.geometry = geometry
        self.sprites = sprites
        self.bridge = bridge
    }

    /// Supersede built geometry when this context is retargeted to a
    /// different document object. Returns true when the caller should also
    /// invalidate GPU vertex state.
    @discardableResult
    public func supersedeIfDocumentChanged(to document: CADDocument) -> Bool {
        let documentID = ObjectIdentifier(document)
        guard builtDocumentID != documentID else { return false }
        builtDocumentID = documentID
        regenTask?.cancel()
        regenTask = nil
        regenInFlight = nil
        bridge.cancelPending()
        bridge.invalidateCurveLOD()
        // Do not let the outgoing document's primitives/sprites draw while
        // the incoming document regenerates.
        geometry.clearAll()
        for spriteIDs in bridge.entitySpriteMap.values {
            for id in spriteIDs {
                sprites.removeSprite(id: id)
            }
        }
        bridge.entityPrimitiveMap.removeAll()
        bridge.entitySpriteMap.removeAll()
        bridge.imageTessInputs.removeAll()
        bridge.imageAssetsForGPU.removeAll()
        regenGeneration &+= 1
        appliedGeneration = -1
        builtRevision = nil
        pendingRevision = nil
        cachedCoversEntireDrawing = false
        fullDrawingCappedMutationGen = -1
        gatherCache.invalidate()
        return true
    }

    /// Cancel all background work and release the GPU vertex buffer.
    /// Secondary contexts call this when dropped; the primary calls it
    /// from the renderer's teardown path.
    /// Release one retained chunk-texture reference per non-nil entry.
    public func releaseChunkTextures(_ chunks: [VertexGPUChunk]) {
        guard let releaser = textureReleaser else { return }
        for chunk in chunks {
            for tex in chunk.batchTextures {
                if let tex = tex { releaser(tex) }
            }
        }
    }

    public func destroy(device: OpaquePointer) {
        sprites.removeAllSprites()
        for f in pendingSwapFences { if let f = f { SDL_ReleaseGPUFence(device, f) } }
        for tb in pendingSwapTransfers { SDL_ReleaseGPUTransferBuffer(device, tb) }
        for chunk in pendingSwapChunks {
            if let buf = chunk.buffer { SDL_ReleaseGPUBuffer(device, buf) }
            if let sbuf = chunk.strokeBuffer { SDL_ReleaseGPUBuffer(device, sbuf) }
        }
        releaseChunkTextures(pendingSwapChunks)
        pendingSwapFences.removeAll()
        pendingSwapTransfers.removeAll()
        pendingSwapChunks.removeAll()
        pendingSwapResult = nil
        regenTask?.cancel()
        regenTask = nil
        regenInFlight = nil
        bridge.cancelPending()
        bridge.invalidateCurveLOD()
        vbTask?.cancel()
        vbTask = nil
        vbInFlightToken = nil
        vbInFlightRegion = nil
        vbInFlightCoversEntireDrawing = false
        vbBuilder.cancelPending()
        gatherCache.invalidate()
        cachedCoversEntireDrawing = false
        fullDrawingCappedMutationGen = -1
        for chunk in vertexChunks {
            if let buf = chunk.buffer {
                SDL_ReleaseGPUBuffer(device, buf)
            }
            if let sbuf = chunk.strokeBuffer {
                SDL_ReleaseGPUBuffer(device, sbuf)
            }
        }
        releaseChunkTextures(vertexChunks)
        vertexChunks.removeAll()
    }

    /// Drop built state so the next frame rebuilds from scratch.
    /// destroy() also clears any deferred swap below.
    /// Used when display settings (e.g. anti-aliasing) invalidate every view.
    public func invalidateBuiltState(device: OpaquePointer) {
        vbTask?.cancel()
        vbTask = nil
        vbInFlightToken = nil
        vbInFlightRegion = nil
        vbInFlightCoversEntireDrawing = false
        vbBuilder.cancelPending()
        for chunk in vertexChunks {
            if let buf = chunk.buffer {
                SDL_ReleaseGPUBuffer(device, buf)
            }
            if let sbuf = chunk.strokeBuffer {
                SDL_ReleaseGPUBuffer(device, sbuf)
            }
        }
        releaseChunkTextures(vertexChunks)
        vertexChunks.removeAll()
        for f in pendingSwapFences { if let f = f { SDL_ReleaseGPUFence(device, f) } }
        for tb in pendingSwapTransfers { SDL_ReleaseGPUTransferBuffer(device, tb) }
        for chunk in pendingSwapChunks {
            if let buf = chunk.buffer { SDL_ReleaseGPUBuffer(device, buf) }
            if let sbuf = chunk.strokeBuffer { SDL_ReleaseGPUBuffer(device, sbuf) }
        }
        releaseChunkTextures(pendingSwapChunks)
        pendingSwapFences.removeAll()
        pendingSwapTransfers.removeAll()
        pendingSwapChunks.removeAll()
        pendingSwapResult = nil
        lastCameraZoom = -1.0
        cachedMutationGen = -1
        cachedPaletteGen = -1
        cachedDisplayScale = -1.0
        cachedHasZoomDependentGeometry = true
        cachedCoversEntireDrawing = false
        fullDrawingCappedMutationGen = -1
        gatherCache.invalidate()
    }
}
