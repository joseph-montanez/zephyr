import XCTest
@testable import ZephyrCore

/// Phase 4: shared text-run texture cache. Key identity and LRU eviction
/// are pure logic (tested with arbitrary non-nil handles, no GPU); the
/// retain/release balance rides the existing GPUTextureRefCounter, whose
/// contract is pinned below. Live measurement (uploads counter) proves
/// the regen path reuses instead of re-rasterizing.
final class TextTextureStoreTests: XCTestCase {
    private func key(_ text: String = "hello", size: Float = 64) -> TextTextureKey {
        TextTextureKey(
            text: text, fontPath: "arial.ttf",
            fontSizeBits: size.bitPattern, alpha: 255)
    }

    private func handle(_ i: Int) -> OpaquePointer {
        OpaquePointer(bitPattern: 0x1000 + UInt(i))!
    }

    func testKeyDistinguishesRasterInputs() {
        let base = key()
        XCTAssertEqual(base, key())
        XCTAssertNotEqual(base, key("other"))
        XCTAssertNotEqual(base, key(size: 32))
        var alpha = base
        alpha.alpha = 128
        XCTAssertNotEqual(base, alpha)
        var path = base
        path.fontPath = "times.ttf"
        XCTAssertNotEqual(base, path)
    }

    func testLookupHitsAndMisses() {
        var store = TextTextureStore()
        XCTAssertNil(store.lookup(key()))
        XCTAssertNil(store.store(.init(texture: handle(1), w: 10, h: 5), for: key()))
        let hit = store.lookup(key())
        XCTAssertNotNil(hit)
        XCTAssertEqual(hit?.w, 10)
        XCTAssertEqual(hit?.h, 5)
        XCTAssertEqual(store.count, 1)
    }

    func testEvictionReportsOldestForReferenceDrop() {
        var store = TextTextureStore(cap: 3)
        for i in 0..<3 {
            XCTAssertNil(store.store(.init(texture: handle(i), w: 1, h: 1), for: key("t\(i)")))
        }
        // Fourth insert evicts the least-recently-used ("t0").
        let evicted = store.store(.init(texture: handle(9), w: 1, h: 1), for: key("t3"))
        XCTAssertEqual(evicted, handle(0))
        XCTAssertNil(store.lookup(key("t0")))
        XCTAssertNotNil(store.lookup(key("t3")))
        // A lookup refreshes recency: "t1" was used after "t2" was stored...
        _ = store.lookup(key("t2"))
        let evicted2 = store.store(.init(texture: handle(8), w: 1, h: 1), for: key("t4"))
        XCTAssertEqual(evicted2, handle(1))
    }

    func testReStoreReplacesWithoutEvicting() {
        var store = TextTextureStore(cap: 2)
        XCTAssertNil(store.store(.init(texture: handle(1), w: 1, h: 1), for: key("a")))
        XCTAssertNil(store.store(.init(texture: handle(2), w: 2, h: 2), for: key("b")))
        // Same key replaces in place: no eviction.
        XCTAssertNil(store.store(.init(texture: handle(3), w: 3, h: 3), for: key("a")))
        XCTAssertEqual(store.count, 2)
        XCTAssertEqual(store.lookup(key("a"))?.texture, handle(3))
    }

    func testRefCounterBalance() {
        var released: [OpaquePointer] = []
        let refs = GPUTextureRefCounter { released.append($0) }
        let tex = handle(42)
        refs.register(tex)          // cache reference
        refs.retain(tex)            // sprite 1
        refs.retain(tex)            // sprite 2
        XCTAssertEqual(refs.refCount(for: tex), 3)
        refs.release(tex)           // sprite 1 removed
        XCTAssertEqual(refs.refCount(for: tex), 2)
        XCTAssertTrue(released.isEmpty)
        refs.release(tex)           // eviction drops the cache reference
        XCTAssertEqual(refs.refCount(for: tex), 1)
        XCTAssertTrue(released.isEmpty)
        refs.release(tex)           // sprite 2 removed: last reference frees
        XCTAssertNil(refs.refCount(for: tex))
        XCTAssertEqual(released, [tex])
    }

    func testRefCounterReleasesUnregisteredImmediately() {
        var released: [OpaquePointer] = []
        let refs = GPUTextureRefCounter { released.append($0) }
        let tex = handle(7)
        refs.release(tex)
        XCTAssertEqual(released, [tex])
    }
}
