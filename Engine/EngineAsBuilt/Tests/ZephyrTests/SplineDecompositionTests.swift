import XCTest
@testable import ZephyrCore

/// Phase 2: local-space Bezier decomposition cache. The local (block)
/// path must tessellate identically to the world-space reference path
/// (up to floating-point reassociation), cache hits must skip knot
/// insertion, and sub-pixel splines must collapse to a chord.
final class SplineDecompositionTests: XCTestCase {
    /// Degree-3 spline with 12 control points, clamped knots — the shape
    /// the DXF importer produces for SPLINE entities.
    private func sampleSpline() -> (
        degree: Int, knots: [Double], points: [Vector3], weights: [Double]
    ) {
        let degree = 3
        let points = (0..<12).map { i in
            Vector3(
                x: Double(i) * 10.0,
                y: sin(Double(i) * 0.7) * 30.0,
                z: Double(i % 3))
        }
        // Clamped uniform knots: length must equal count + degree + 1
        // = 16 (4 zeros, 8 interior ninths, 4 ones), matching the
        // NURBSEvaluatorTests convention.
        let knots: [Double] =
            [Double](repeating: 0, count: 4)
            + (1...8).map { Double($0) / 9.0 }
            + [Double](repeating: 1, count: 4)
        precondition(knots.count == points.count + degree + 1)
        return (degree, knots, points, Array(repeating: 1.0, count: points.count))
    }

    private func translatedRotatedScaled() -> Transform3D {
        var t = Transform3D.identity
        // Rotate + non-uniform scale + translate (mirrors block INSERTs).
        let c = cos(0.35), s = sin(0.35)
        t = Transform3D(raw: [
            2.0 * c, -1.0 * s, 0, 1000,
            2.0 * s, 1.0 * c, 0, -500,
            0, 0, 1.5, 25,
            0, 0, 0, 1,
        ])
        return t
    }

    private func context() -> CurveScreenTessellationContext {
        CurveScreenTessellationContext(
            pixelsPerUnit: 2.0,
            band: 1,
            designZoom: 4.0,
            viewport: nil)
    }

    private func maxDeviation(_ a: [Vector3], _ b: [Vector3]) -> Double {
        XCTAssertEqual(a.count, b.count, "tessellation point counts must match")
        return zip(a, b).map { p, q in
            max(abs(p.x - q.x), max(abs(p.y - q.y), abs(p.z - q.z)))
        }.max() ?? 0
    }

    func testTransformedMatchesWorldDirect() {
        let (degree, knots, points, weights) = sampleSpline()
        let transform = translatedRotatedScaled()
        let world = points.map(transform.transformPoint)
        let cache = SplineDecompositionCache()

        let reference = CurveScreenTessellation.tessellateSpline(
            degree: degree, knots: knots, controlPoints: world,
            weights: weights, context: context())
        let cached = CurveScreenTessellation.tessellateSplineTransformed(
            degree: degree, knots: knots, localControlPoints: points,
            transform: transform, weights: weights,
            context: context(), decompositionCache: cache)

        XCTAssertGreaterThan(reference.points.count, 2)
        let scale = max(abs(world.map(\.x).max() ?? 1), 1)
        XCTAssertLessThan(
            maxDeviation(reference.points, cached.points),
            1e-6 * scale,
            "local-space decomposition must match the world-space reference")
    }

    func testCacheHitSkipsDecomposition() {
        let (degree, knots, points, weights) = sampleSpline()
        let transform = translatedRotatedScaled()
        let cache = SplineDecompositionCache()
        let missesBefore = CurveScreenTessellation.takeDecompositionCount()
        let hitsBefore = CurveScreenTessellation.takeDecompositionCacheHits()

        for _ in 0..<3 {
            _ = CurveScreenTessellation.tessellateSplineTransformed(
                degree: degree, knots: knots, localControlPoints: points,
                transform: transform, weights: weights,
                context: context(), decompositionCache: cache)
        }
        let misses = CurveScreenTessellation.takeDecompositionCount() - missesBefore
        let hits = CurveScreenTessellation.takeDecompositionCacheHits() - hitsBefore
        XCTAssertEqual(misses, 1, "one real decomposition for three identical calls")
        XCTAssertEqual(hits, 2, "repeat definitions must hit the cache")
    }

    func testTransformedSpanMatchesDirectSubdivision() {
        // Span-level identity: transforming cached local spans must equal
        // decomposing the transformed definition.
        let (degree, knots, points, weights) = sampleSpline()
        let transform = translatedRotatedScaled()
        let world = points.map(transform.transformPoint)
        guard let local = CurveScreenTessellation.bezierSpans(
            degree: degree, knots: knots,
            controlPoints: points, weights: weights),
            let worldDirect = CurveScreenTessellation.bezierSpans(
                degree: degree, knots: knots,
                controlPoints: world, weights: weights)
        else { return XCTFail("sample spline must decompose") }
        XCTAssertEqual(local.count, worldDirect.count)
        for (l, w) in zip(local, worldDirect) {
            guard let t = CurveScreenTessellation.transformed(l, by: transform),
                  let le = CurveScreenTessellation.euclideanBezierPoints(t),
                  let we = CurveScreenTessellation.euclideanBezierPoints(w)
            else { return XCTFail("spans must convert") }
            XCTAssertLessThan(
                maxDeviation(le, we), 1e-6 * 2000,
                "transformed local spans must match world spans")
        }
    }

    func testSubpixelSplineCollapsesToChord() {
        // A 1-unit spline at 0.01 px/unit is far below the 2px budget.
        let (degree, knots, points, weights) = sampleSpline()
        let tiny = CurveScreenTessellationContext(
            pixelsPerUnit: 0.01,
            band: -14,
            designZoom: 0.02,
            viewport: nil)
        let tessellation = CurveScreenTessellation.tessellateSpline(
            degree: degree, knots: knots, controlPoints: points,
            weights: weights, context: tiny)
        XCTAssertEqual(tessellation.points.count, 2)
    }

    func testCacheEvictsPastCap() {
        let cache = SplineDecompositionCache(cap: 8)
        for i in 0..<20 {
            let key = SplineDecompositionKey(
                degree: 3, knots: [0, 0, 0, 1, 1, 1],
                points: [Vector3(x: Double(i), y: 0, z: 0)],
                weights: [1])
            cache.store([], for: key)
        }
        XCTAssertLessThanOrEqual(cache.count, 8)
    }
}
