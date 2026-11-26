import Foundation
import SwiftSDL

// =========================================================================
// MARK: - TextTextureStore
//
// Shared raster cache for text-run textures (Phase 4 instrumentation found
// full regens re-rasterizing and re-uploading every text sprite, ~80 MB
// per regen window).
//
// Everything baked into the pixels is in the key: the string, the opened
// font file + pixel size, and the baked alpha (RGB is always white;
// rotation, width factor, and position apply at the quad, never in the
// raster). A missing styled font falls back deterministically, so equal
// keys still imply equal pixels.
//
// Lifetime composes with GPUTextureRefCounter: the store holds no
// references itself — eviction reports the evicted texture so the caller
// (EngineTextManager) can drop the cache's reference. Live sprites keep
// their own references, so eviction can never strand a drawn quad and an
// evicted address can never be re-served stale (the entry is gone).
// =========================================================================

/// Identity of one rasterized text run. All raster inputs, nothing else.
struct TextTextureKey: Hashable, Sendable {
    var text: String
    var fontPath: String
    var fontSizeBits: UInt32
    var alpha: UInt8
}

/// Bounded store of shared text-run textures. Tested without a GPU by
/// using arbitrary non-nil texture handles.
// Pointers are opaque handles here: the store never dereferences
// them (lifetime is refcounted by GPUTextureRefCounter), so sharing
// the value across isolation domains is sound.
struct TextTextureStore: @unchecked Sendable {
    struct Entry: @unchecked Sendable {
        var texture: OpaquePointer
        var w: Double
        var h: Double
    }

    private var entries: [TextTextureKey: Entry] = [:]
    private var lru: [TextTextureKey] = []
    let cap: Int

    init(cap: Int = 256) {
        self.cap = max(1, cap)
    }

    var count: Int { entries.count }

    mutating func lookup(_ key: TextTextureKey) -> Entry? {
        guard let entry = entries[key] else { return nil }
        if let index = lru.firstIndex(of: key) {
            lru.remove(at: index)
            lru.append(key)
        }
        return entry
    }

    /// Stores an entry. Returns an evicted texture, if any, so the caller
    /// can drop the cache's reference to it.
    @discardableResult
    mutating func store(_ entry: Entry, for key: TextTextureKey) -> OpaquePointer? {
        var evicted: OpaquePointer?
        if entries[key] == nil, entries.count >= cap, let oldest = lru.first {
            lru.removeFirst()
            evicted = entries.removeValue(forKey: oldest)?.texture
        } else if let index = lru.firstIndex(of: key) {
            lru.remove(at: index)
        }
        entries[key] = entry
        lru.append(key)
        return evicted
    }
}
