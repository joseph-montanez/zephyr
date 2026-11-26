import Foundation

// =========================================================================
// MARK: - SplineDecompositionCache
//
// Shared Bézier-decomposition cache for screen-space spline tessellation.
//
// Knot insertion (NURBSEvaluator.insertKnot, via bezierSpans) copies whole
// control-point/knot/weight arrays per interior knot — the ETW profile's
// top app leaf during regen. The decomposition depends only on the spline
// definition, while the subdivision that follows it depends on zoom, so
// caching spans (not points) is both correct and sufficient.
//
// Two key spaces share one box:
//   - local-space definitions from CADPrimitiveGenerator (the same block
//     spline inserted N times decomposes once; spans transform
//     exactly under the affine entity transform), and
//   - world-space definitions from direct tessellateSpline callers
//     (repeat regens of the same geometry hit).
//
// Content-keyed: edits naturally miss (new content, new key) while stale
// entries age out under the FIFO cap. Thread-safe: regen fans decomposition
// out over task-group workers and the LOD path runs on background threads.
// =========================================================================

/// Content identity for one spline decomposition. Points are in whatever
/// space the caller decomposed (local for block instances, world for
/// direct tessellation); equal content in the same space shares spans.
struct SplineDecompositionKey: Hashable, Sendable {
    var degree: Int
    var knots: [Double]
    var points: [Vector3]
    var weights: [Double]
}

/// Bounded, thread-safe span store. Arbitrary (FIFO-ish) eviction past the
/// cap: a perf cache, not a correctness one — a miss just recomputes.
// Manual locking (see lock below); the compiler cannot verify it.
public final class SplineDecompositionCache: @unchecked Sendable {
    private let lock = NSLock()
    private var store: [SplineDecompositionKey: [CurveScreenTessellation.RationalBezierSpan]] = [:]
    private let cap: Int

    public init(cap: Int = 2048) {
        self.cap = max(1, cap)
    }

    /// Cached spans for an already-decomposed definition, if present.
    func spans(for key: SplineDecompositionKey) -> [CurveScreenTessellation.RationalBezierSpan]? {
        lock.withLock { store[key] }
    }

    /// Publish a fresh decomposition. Evicts an arbitrary entry past the
    /// cap to stay bounded under drawing churn.
    func store(_ spans: [CurveScreenTessellation.RationalBezierSpan], for key: SplineDecompositionKey) {
        lock.withLock {
            if store[key] == nil, store.count >= cap, let victim = store.keys.first {
                store.removeValue(forKey: victim)
            }
            store[key] = spans
        }
    }

    /// Entry count (diagnostics/tests only).
    var count: Int {
        lock.withLock { store.count }
    }
}
