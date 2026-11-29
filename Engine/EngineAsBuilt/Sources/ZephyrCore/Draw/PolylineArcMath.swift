import Foundation

// =========================================================================
// MARK: - PolylineArcMath
//
// Pure arc solvers for interactive PLINE arc mode and scripted
// `(command "PLINE" ...)`. Headless-testable; no engine access.
//
// Conventions (match CADPolyline/CADEntity):
//   * Angles in radians, XY plane, CCW positive.
//   * bulge = tan(sweep/4); sweep signed (CCW positive).
//   * Tangent arcs are counterclockwise when the endpoint lies left of the
//     start tangent, clockwise otherwise (alternate-segment theorem:
//     sweep = 2 * signed angle from tangent to chord).
// =========================================================================

/// One resolved arc segment: commit `bulge` on the start vertex at `endPoint`,
/// track the tangents for the next segment's default tangency.
public struct PolylineArcSolution: Sendable {
    public var bulge: Double
    public var center: Vector3
    public var radius: Double
    public var sweep: Double
    /// Resolved end point (snapped to the circle for center/radius inputs).
    public var endPoint: Vector3
    /// Tangent angle at the arc start (for continuity tracking).
    public var startTangent: Double
    /// Tangent angle at the arc end (default tangent for the next segment).
    public var endTangent: Double
}

public enum PolylineArcMath {
    /// Signed turn from direction `a` to direction `b`, range (-pi, pi].
    public static func signedTurn(from a: Double, to b: Double) -> Double {
        var d = b - a
        while d > Double.pi { d -= 2 * Double.pi }
        while d <= -Double.pi { d += 2 * Double.pi }
        return d
    }

    /// Map an angle into [0, 2pi).
    public static func norm2Pi(_ a: Double) -> Double {
        var r = a.truncatingRemainder(dividingBy: 2 * Double.pi)
        if r < 0 { r += 2 * Double.pi }
        return r
    }

    /// Sweep from `a0` to `a1` forced counterclockwise (0, 2pi] or clockwise
    /// [-2pi, 0). A zero span maps to a full circle in the forced direction.
    public static func directedSweep(from a0: Double, to a1: Double, counterclockwise ccw: Bool) -> Double {
        var s = norm2Pi(a1 - a0)
        if ccw {
            if s < 1e-12 { s = 2 * Double.pi }
        } else {
            if s < 1e-12 { s = 0 } // coincident: no sweep either way
            s -= 2 * Double.pi
        }
        return s
    }

    /// End tangent of an arc given its start tangent and sweep.
    public static func endTangent(startTangent t: Double, sweep: Double) -> Double {
        t + sweep
    }

    /// Tangent circle through P0 with tangent angle `t` passing through `p1`.
    /// Returns nil when `p1` lies on the tangent line (degenerate: the caller
    /// draws straight). Matches the scripted PLINE precedent.
    public static func tangentCircle(
        from p0: Vector3, tangent t: Double, through p1: Vector3
    ) -> (center: Vector3, radius: Double)? {
        let dx = p1.x - p0.x, dy = p1.y - p0.y
        let chord = hypot(dx, dy)
        guard chord > 1e-12 else { return nil }
        let nx = -sin(t), ny = cos(t)
        let side = nx * dx + ny * dy
        guard abs(side) > 1e-9 * chord else { return nil }
        let d = (chord * chord) / (2.0 * side)
        return (
            center: Vector3(x: p0.x + nx * d, y: p0.y + ny * d, z: p0.z),
            radius: abs(d))
    }

    /// Default tangent arc P0 (tangent `t`) to endpoint `p1`.
    /// Nil when degenerate (endpoint on the tangent line: draw straight).
    public static func tangentArc(
        from p0: Vector3, tangent t: Double, to p1: Vector3
    ) -> PolylineArcSolution? {
        guard let circle = tangentCircle(from: p0, tangent: t, through: p1) else { return nil }
        let dx = p1.x - p0.x, dy = p1.y - p0.y
        let alpha = signedTurn(from: t, to: atan2(dy, dx))
        guard abs(alpha) > 1e-9 else { return nil }
        // Near-half-turn endpoints ask for an (almost) full circle, which a
        // single bulge cannot store (tan blows up): degenerate to straight.
        guard abs(abs(alpha) - Double.pi) > 1e-9 else { return nil }
        let sweep = 2.0 * alpha
        return solution(
            from: p0, tangent: t, sweep: sweep,
            center: circle.center, radius: circle.radius, endPoint: p1)
    }

    /// Three-point arc P0 → P1 → P2. Nil when collinear.
    public static func threePointArc(
        p0: Vector3, p1: Vector3, p2: Vector3
    ) -> PolylineArcSolution? {
        let d = 2 * (p0.x * (p1.y - p2.y) + p1.x * (p2.y - p0.y) + p2.x * (p0.y - p1.y))
        guard abs(d) > 1e-12 else { return nil }
        let q0 = p0.x * p0.x + p0.y * p0.y
        let q1 = p1.x * p1.x + p1.y * p1.y
        let q2 = p2.x * p2.x + p2.y * p2.y
        let ox = (q0 * (p1.y - p2.y) + q1 * (p2.y - p0.y) + q2 * (p0.y - p1.y)) / d
        let oy = (q0 * (p2.x - p1.x) + q1 * (p0.x - p2.x) + q2 * (p1.x - p0.x)) / d
        let center = Vector3(x: ox, y: oy, z: p0.z)
        let radius = hypot(p0.x - ox, p0.y - oy)
        guard radius > 1e-12 else { return nil }
        let a0 = atan2(p0.y - oy, p0.x - ox)
        let a1 = atan2(p1.y - oy, p1.x - ox)
        let a2 = atan2(p2.y - oy, p2.x - ox)
        let total = norm2Pi(a2 - a0)
        let toMid = norm2Pi(a1 - a0)
        // P1 on the CCW path a0 -> a2 (with epsilon against fp noise)?
        let ccw = toMid <= total + 1e-9 && total > 1e-9
        let sweep = ccw ? total : total - 2 * Double.pi
        if abs(sweep) < 1e-9 { return nil }
        if abs(abs(sweep) - 2 * Double.pi) < 1e-6 { return nil } // full circle: not storable
        let t0 = a0 + (ccw ? Double.pi / 2 : -Double.pi / 2)
        return PolylineArcSolution(
            bulge: tan(sweep / 4.0), center: center, radius: radius, sweep: sweep,
            endPoint: p2,
            startTangent: t0, endTangent: t0 + sweep)
    }

    /// Arc on a known circle: start P0, sweep, CCW/CW by sign.
    public static func centerSweepArc(
        center: Vector3, radius: Double, start p0: Vector3, sweep: Double
    ) -> PolylineArcSolution? {
        guard radius > 1e-12, abs(sweep) > 1e-12 else { return nil }
        if abs(abs(sweep) - 2 * Double.pi) < 1e-6 { return nil }
        let a0 = atan2(p0.y - center.y, p0.x - center.x)
        let ccw = sweep > 0
        let t0 = a0 + (ccw ? Double.pi / 2 : -Double.pi / 2)
        let endAngle = a0 + sweep
        return PolylineArcSolution(
            bulge: tan(sweep / 4.0), center: center, radius: radius, sweep: sweep,
            endPoint: Vector3(
                x: center.x + radius * cos(endAngle),
                y: center.y + radius * sin(endAngle), z: p0.z),
            startTangent: t0, endTangent: t0 + sweep)
    }

    /// Arc on a known circle through start P0 ending toward `endPoint`
    /// (the pick fixes the end angle by snapping to the circle).
    public static func centerEndpointArc(
        center: Vector3, radius: Double, start p0: Vector3,
        toward endPoint: Vector3, counterclockwise ccw: Bool
    ) -> PolylineArcSolution? {
        guard radius > 1e-12 else { return nil }
        let dx = endPoint.x - center.x, dy = endPoint.y - center.y
        guard hypot(dx, dy) > 1e-12 else { return nil }
        let a0 = atan2(p0.y - center.y, p0.x - center.x)
        let a1 = atan2(dy, dx)
        let sweep = directedSweep(from: a0, to: a1, counterclockwise: ccw)
        guard abs(sweep) > 1e-12 else { return nil }
        if abs(abs(sweep) - 2 * Double.pi) < 1e-6 { return nil }
        let t0 = a0 + (sweep > 0 ? Double.pi / 2 : -Double.pi / 2)
        let endAngle = a0 + sweep
        return PolylineArcSolution(
            bulge: tan(sweep / 4.0), center: center, radius: radius, sweep: sweep,
            endPoint: Vector3(
                x: center.x + radius * cos(endAngle),
                y: center.y + radius * sin(endAngle), z: p0.z),
            startTangent: t0, endTangent: t0 + sweep)
    }

    /// Chord-length arc on a known circle: positive length = minor arc,
    /// negative = major arc (AutoCAD CEnter+Length convention).
    public static func centerChordArc(
        center: Vector3, radius: Double, start p0: Vector3, chordLength: Double
    ) -> PolylineArcSolution? {
        guard radius > 1e-12 else { return nil }
        let minor = chordLength >= 0
        let half = min(1.0, abs(chordLength) / (2.0 * radius))
        guard abs(chordLength) > 1e-12, abs(chordLength) <= 2.0 * radius + 1e-9 else { return nil }
        let sweep = (minor ? 1.0 : -1.0) * 2.0 * asin(max(-1.0, min(1.0, half)))
        guard abs(sweep) > 1e-12 else { return nil }
        return centerSweepArc(center: center, radius: radius, start: p0, sweep: sweep)
    }

    // MARK: - Private

    private static func solution(
        from p0: Vector3, tangent t: Double, sweep: Double,
        center: Vector3, radius: Double, endPoint: Vector3
    ) -> PolylineArcSolution {
        PolylineArcSolution(
            bulge: tan(sweep / 4.0), center: center, radius: radius, sweep: sweep,
            endPoint: endPoint,
            startTangent: t, endTangent: t + sweep)
    }
}

// =========================================================================
// MARK: - PolylineMath (vector-based compatibility surface)
// =========================================================================

/// Vector-argument solver API used by `ArcCommand` and its tests. Thin,
/// exact-semantics layer over the angle-based core above: same geometry,
/// no duplicated sweep/center math.
public enum PolylineMath {
    /// Bulge of the arc from `start` to `end` whose start tangent is
    /// `tangent`. Degenerate tangents (parallel, zero-length, or endpoints
    /// on the tangent line) yield a straight segment (0).
    public static func bulge(tangent: Vector3, start: Vector3, end: Vector3) -> Double {
        guard hypot(tangent.x, tangent.y) > 1e-9 else { return 0 }
        return PolylineArcMath.tangentArc(
            from: start, tangent: atan2(tangent.y, tangent.x), to: end)?.bulge ?? 0
    }

    /// End tangent direction of a segment. `bulge == 0` is a straight
    /// segment; otherwise the tangent at `endAngle` of the arc.
    public static func endTangent(start: Vector3, end: Vector3, bulge: Double) -> Vector3 {
        let dx = end.x - start.x, dy = end.y - start.y
        let chordLen = hypot(dx, dy)
        guard chordLen > 1e-9 else { return Vector3(x: 1, y: 0, z: 0) }
        if abs(bulge) < 1e-12 {
            return Vector3(x: dx / chordLen, y: dy / chordLen, z: 0)
        }
        let sweep = 4.0 * atan(bulge)
        let t = atan2(dy, dx) + sweep / 2.0
        return Vector3(x: cos(t), y: sin(t), z: 0)
    }

    /// Bulge + center for the arc through `start`, `second`, `end`.
    /// Nil when the points are collinear (or coincide).
    public static func bulgeThroughPoint(
        start: Vector3, second: Vector3, end: Vector3
    ) -> (center: Vector3, radius: Double, bulge: Double)? {
        guard let sol = PolylineArcMath.threePointArc(p0: start, p1: second, p2: end) else {
            return nil
        }
        return (sol.center, sol.radius, sol.bulge)
    }

    /// Center of the arc from `start` to `end` with included angle
    /// `sweepRad` (signed: positive = counterclockwise sweep). A half-turn
    /// is undefined (returns nil).
    public static func centerFromStartEndAngle(
        start: Vector3, end: Vector3, sweepRad: Double
    ) -> (center: Vector3, radius: Double, bulge: Double)? {
        let dx = end.x - start.x, dy = end.y - start.y
        let chord = hypot(dx, dy)
        guard chord > 1e-9 else { return nil }
        let half = sweepRad / 2.0
        guard abs(sin(half)) > 1e-9 else { return nil }
        let radius = chord / (2.0 * abs(sin(half)))
        let h = (chord / 2.0) / tan(half)
        let mx = (start.x + end.x) * 0.5, my = (start.y + end.y) * 0.5
        let center = Vector3(x: mx + (-dy / chord) * h, y: my + (dx / chord) * h, z: start.z)
        return (center, radius, tan(sweepRad / 4.0))
    }

    /// Center of the arc from `start` to `end` with the given `radius`
    /// (signed: positive = minor counterclockwise, negative = major
    /// counterclockwise). Nil when the chord exceeds the diameter.
    public static func centerFromStartEndRadius(
        start: Vector3, end: Vector3, radius: Double
    ) -> (center: Vector3, radius: Double, bulge: Double)? {
        let dx = end.x - start.x, dy = end.y - start.y
        let chord = hypot(dx, dy)
        let r = abs(radius)
        guard chord > 1e-9, r > 1e-9, chord <= 2.0 * r + 1e-9 else { return nil }
        let clamped = min(1.0, chord / (2.0 * r))
        let minorSweep = 2.0 * asin(clamped)
        let sweep = radius >= 0 ? minorSweep : 2.0 * Double.pi - minorSweep
        let h = sqrt(max(0, r * r - (chord / 2.0) * (chord / 2.0)))
        let mx = (start.x + end.x) * 0.5, my = (start.y + end.y) * 0.5
        let side = radius >= 0 ? 1.0 : -1.0
        let center = Vector3(
            x: mx + (-dy / chord) * h * side, y: my + (dx / chord) * h * side, z: start.z)
        return (center, r, tan(sweep / 4.0))
    }

    /// Signed sweep (-pi, pi] from the start radius to the through radius.
    public static func signedSweep(center: Vector3, start: Vector3, through: Vector3) -> Double {
        let r1x = start.x - center.x, r1y = start.y - center.y
        let r2x = through.x - center.x, r2y = through.y - center.y
        let l1 = hypot(r1x, r1y), l2 = hypot(r2x, r2y)
        guard l1 > 1e-9, l2 > 1e-9 else { return 0 }
        return PolylineArcMath.signedTurn(
            from: atan2(r1y, r1x), to: atan2(r2y, r2x))
    }

    /// Sweep from `start` to the ray center->`through` (CCW, 0..<2pi).
    public static func ccwSweep(center: Vector3, start: Vector3, through: Vector3) -> Double {
        let startAngle = atan2(start.y - center.y, start.x - center.x)
        let throughAngle = atan2(through.y - center.y, through.x - center.x)
        return PolylineArcMath.norm2Pi(throughAngle - startAngle)
    }
}
