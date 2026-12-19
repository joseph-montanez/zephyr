import XCTest
@testable import ZephyrCore

@MainActor
final class CurveLODTests: XCTestCase {

    private func lodContext(
        pixelsPerUnit: Double = 1000,
        viewport: ScreenTessellationViewport? = nil,
        maximumSegments: Int = 4096
    ) -> CurveScreenTessellationContext {
        let band = CurveScreenTessellation.zoomBand(for: pixelsPerUnit)
        return CurveScreenTessellationContext(
            pixelsPerUnit: pixelsPerUnit,
            band: band,
            designZoom: CurveScreenTessellation.designZoom(for: band),
            viewport: viewport,
            maximumSegments: maximumSegments)
    }

    private func finiteSegmentDeviation(
        _ point: Vector3, _ start: Vector3, _ end: Vector3
    ) -> Double {
        let chord = Vector3(
            x: end.x - start.x, y: end.y - start.y, z: (end.z - start.z))
        let lengthSquared = chord.x * chord.x + chord.y * chord.y
        guard lengthSquared > 1e-24 else {
            let dx = point.x - start.x
            let dy = point.y - start.y
            return (dx * dx + dy * dy).squareRoot()
        }
        var projection = ((point.x - start.x) * chord.x + (point.y - start.y) * chord.y)
            / lengthSquared
        projection = min(1.0, max(0.0, projection))
        let dx = point.x - (start.x + chord.x * projection)
        let dy = point.y - (start.y + chord.y * projection)
        return (dx * dx + dy * dy).squareRoot()
    }

    func testLODContextWorldToleranceUsesBandPromotionZoom() {
        let context = lodContext(pixelsPerUnit: 1000)
        XCTAssertEqual(context.band, 9)
        XCTAssertEqual(context.designZoom, 1024, accuracy: 1e-9)
        XCTAssertEqual(
            context.worldTolerance(), 0.25 / 1024, accuracy: 1e-12)
    }

    func testLODContextHysteresisPreventsBandThrashing() {
        let staying = CurveScreenTessellationContext.forPixelsPerUnit(
            1023.0, currentBand: 9)
        XCTAssertEqual(staying?.band, 9)
        let promoting = CurveScreenTessellationContext.forPixelsPerUnit(
            2000.0, currentBand: 9)
        XCTAssertEqual(promoting?.band, 10)
        XCTAssertEqual(promoting?.designZoom ?? -1, 2048, accuracy: 1e-9)
    }

    func testLODContextBudgetSharesTotalAcrossCurves() {
        let context = lodContext()
        XCTAssertEqual(context.budgetedMaximumSegments(curveCount: 1), 4096)
        XCTAssertEqual(
            context.budgetedMaximumSegments(curveCount: 1_000_000), 64)
        let defaultContext = CurveScreenTessellationContext(
            pixelsPerUnit: 1000, band: 10, designZoom: 1024)
        XCTAssertEqual(
            defaultContext.budgetedMaximumSegments(curveCount: 4),
            CurveScreenTessellation.defaultTotalMaximumSegments / 4)
    }

    func testDiagnosticsMerge() {
        var combined = CurveTessellationDiagnostics()
        var first = CurveTessellationDiagnostics()
        first.recordCurve(
            requestedSegments: 100, emittedSegments: 90,
            didHitMaximumSegments: false)
        var second = CurveTessellationDiagnostics()
        second.recordCurve(
            requestedSegments: 200, emittedSegments: 50,
            didHitMaximumSegments: true)
        combined.merge(first)
        combined.merge(second)
        XCTAssertEqual(combined.curves, 2)
        XCTAssertEqual(combined.requestedSegments, 300)
        XCTAssertEqual(combined.emittedSegments, 140)
        XCTAssertEqual(combined.clampedCurves, 1)
    }

    func testMaximumPlanarScaleMatchesSingularValues() {
        XCTAssertEqual(
            CurveScreenTessellation.maximumPlanarScale(.identity),
            1.0, accuracy: 1e-12)
        XCTAssertEqual(
            CurveScreenTessellation.maximumPlanarScale(
                .scaled(by: Vector3(x: 2, y: 3, z: 1))),
            3.0, accuracy: 1e-9)
        XCTAssertEqual(
            CurveScreenTessellation.maximumPlanarScale(
                .rotated(by: .pi / 5).multiplying(by: .scaled(
                    by: Vector3(x: 2, y: 2, z: 1)))),
            2.0, accuracy: 1e-9)
    }

    func testArcSectorBoundsIncludeSweptQuadrantExtremum() {
        let bounds = CurveScreenTessellation.arcSectorBounds(
            center: Vector3(x: 0, y: 0, z: 0),
            radius: 10,
            startAngle: 80.0 * .pi / 180.0,
            sweep: 20.0 * .pi / 180.0)
        guard let value = try? XCTUnwrap(bounds) else {
            XCTFail("Expected arc sector bounds")
            return
        }
        XCTAssertEqual(value.maxY, 10.0, accuracy: 1e-9)
        XCTAssertLessThan(value.minY, 9.9)
    }

    func testCircleScreenTessellationMeetsPixelTolerance() {
        let center = Vector3(x: 5, y: -3, z: 0)
        let tessellation = CurveScreenTessellation.tessellateCircularArc(
            center: center,
            radius: 10,
            startAngle: 0,
            sweep: 2.0 * .pi,
            context: lodContext())
        XCTAssertFalse(tessellation.didHitMaximumSegments)
        XCTAssertFalse(tessellation.usedCoarseTolerance)
        XCTAssertGreaterThan(tessellation.points.count, 65)
        let tolerance = 0.25 / 1024.0
        XCTAssertEqual(
            tessellation.points.first?.x ?? -1, center.x + 10,
            accuracy: 1e-9)
        XCTAssertEqual(
            tessellation.points.last?.x ?? -1, center.x + 10,
            accuracy: 1e-9)
        for index in 0..<(tessellation.points.count - 1) {
            let start = tessellation.points[index]
            let end = tessellation.points[index + 1]
            let midAngle = atan2(
                (start.y - center.y) + (end.y - center.y),
                (start.x - center.x) + (end.x - center.x))
            let mid = Vector3(
                x: center.x + cos(midAngle) * 10,
                y: center.y + sin(midAngle) * 10,
                z: 0)
            XCTAssertLessThanOrEqual(
                finiteSegmentDeviation(mid, start, end),
                tolerance * 1.001)
        }
    }

    func testOffScreenArcUsesCoarseTolerance() {
        let far = ScreenTessellationViewport(
            minX: 10_000, minY: 10_000, maxX: 10_010, maxY: 10_010)
        let near = ScreenTessellationViewport(
            minX: -20, minY: -20, maxX: 20, maxY: 20)
        let offScreen = CurveScreenTessellation.tessellateCircularArc(
            center: Vector3(x: 0, y: 0, z: 0),
            radius: 10,
            startAngle: 0,
            sweep: .pi / 2,
            context: lodContext(viewport: far))
        let onScreen = CurveScreenTessellation.tessellateCircularArc(
            center: Vector3(x: 0, y: 0, z: 0),
            radius: 10,
            startAngle: 0,
            sweep: .pi / 2,
            context: lodContext(viewport: near))
        XCTAssertTrue(offScreen.usedCoarseTolerance)
        XCTAssertFalse(offScreen.didHitMaximumSegments)
        XCTAssertFalse(onScreen.usedCoarseTolerance)
        XCTAssertGreaterThan(
            onScreen.points.count, offScreen.points.count)
        XCTAssertEqual(
            offScreen.points.first?.x ?? -1, 10.0, accuracy: 1e-9)
        XCTAssertEqual(
            offScreen.points.last?.y ?? -1, 10.0, accuracy: 1e-9)
    }

    func testEllipseScreenTessellationMeetsPixelTolerance() {
        let center = Vector3(x: 0, y: 0, z: 0)
        let major = Vector3(x: 10, y: 0, z: 0)
        let tessellation = CurveScreenTessellation.tessellateEllipse(
            center: center,
            majorAxis: major,
            minorRatio: 0.5,
            context: lodContext())
        XCTAssertFalse(tessellation.didHitMaximumSegments)
        XCTAssertGreaterThanOrEqual(tessellation.points.count, 9)
        let tolerance = 0.25 / 1024.0
        for index in 0..<(tessellation.points.count - 1) {
            let start = tessellation.points[index]
            let end = tessellation.points[index + 1]
            let startAngle = atan2(start.y / 0.5, start.x)
            let endAngle = atan2(end.y / 0.5, end.x)
            var midAngle = 0.5 * (startAngle + endAngle)
            if endAngle - startAngle > .pi { midAngle += .pi }
            if startAngle - endAngle > .pi { midAngle -= .pi }
            let mid = Vector3(
                x: 10 * cos(midAngle), y: 5 * sin(midAngle), z: 0)
            XCTAssertLessThanOrEqual(
                finiteSegmentDeviation(mid, start, end),
                tolerance * 1.002)
        }
    }

    func testBulgedPolylineScreenTessellation() throws {
        let path = CADPolyline(
            vertices: [
                CADPolylineVertex(position: Vector3(x: 0, y: 0, z: 0)),
                CADPolylineVertex(
                    position: Vector3(x: 10, y: 0, z: 0), bulge: 1.0),
                CADPolylineVertex(position: Vector3(x: 10, y: 10, z: 0)),
            ],
            isClosed: false)
        let tessellation = CurveScreenTessellation.tessellatePolyline(
            path: path, context: lodContext())
        XCTAssertFalse(tessellation.curve.didHitMaximumSegments)
        XCTAssertGreaterThan(tessellation.samples.count, 8)
        XCTAssertEqual(tessellation.segments.count, 2)
        let tolerance = 0.25 / 1024.0
        for segmentSamples in tessellation.segments {
            for index in 0..<(segmentSamples.count - 1) {
                let lower = segmentSamples[index]
                let upper = segmentSamples[index + 1]
                let midLocalT = 0.5 * (lower.localT + upper.localT)
                let mid = path.point(
                    onSegment: lower.segment, t: midLocalT)
                XCTAssertLessThanOrEqual(
                    finiteSegmentDeviation(mid, lower.point, upper.point),
                    tolerance * 1.002)
            }
        }
        XCTAssertEqual(
            tessellation.samples.first?.point.x ?? -1, 0.0,
            accuracy: 1e-9)
        XCTAssertEqual(
            tessellation.samples.last?.point.y ?? -1, 10.0,
            accuracy: 1e-9)
    }

    func testIsCurveBearingSeparatesStaticGeometry() {
        XCTAssertTrue(CADPrimitiveGenerator.isCurveBearing(
            .circle(center: Vector3(x: 0, y: 0, z: 0), radius: 1, color: nil)))
        XCTAssertTrue(CADPrimitiveGenerator.isCurveBearing(
            .ellipse(
                center: Vector3(x: 0, y: 0, z: 0),
                majorAxis: Vector3(x: 1, y: 0, z: 0),
                minorRatio: 0.5, color: nil)))
        XCTAssertFalse(CADPrimitiveGenerator.isCurveBearing(
            .line(
                start: Vector3(x: 0, y: 0, z: 0),
                end: Vector3(x: 1, y: 0, z: 0), color: nil)))
        XCTAssertFalse(CADPrimitiveGenerator.isCurveBearing(
            .polyline(
                path: CADPolyline(
                    vertices: [
                        CADPolylineVertex(
                            position: Vector3(x: 0, y: 0, z: 0)),
                        CADPolylineVertex(
                            position: Vector3(x: 1, y: 0, z: 0)),
                    ],
                    isClosed: false),
                color: nil)))
        XCTAssertTrue(CADPrimitiveGenerator.isCurveBearing(
            .polyline(
                path: CADPolyline(
                    vertices: [
                        CADPolylineVertex(
                            position: Vector3(x: 0, y: 0, z: 0)),
                        CADPolylineVertex(
                            position: Vector3(x: 1, y: 0, z: 0),
                            bulge: 0.5),
                        CADPolylineVertex(
                            position: Vector3(x: 1, y: 1, z: 0)),
                    ],
                    isClosed: false),
                color: nil)))
    }

    func testCircleGeneratorUsesScreenToleranceAndReportsBudget() {
        let primitive = CADPrimitive.circle(
            center: Vector3(x: 5, y: -3, z: 0), radius: 10, color: nil)
        let color: (UInt8, UInt8, UInt8, UInt8) = (255, 255, 255, 255)
        var diagnostics = CurveTessellationDiagnostics()
        let specs = CADPrimitiveGenerator.computePrimitiveSpecs(
            from: primitive,
            transform: .identity,
            color: color,
            z: 1_000_100.0,
            curveTessellation: lodContext(),
            diagnostics: &diagnostics,
            isTrueColor: false)
        XCTAssertEqual(diagnostics.curves, 1)
        XCTAssertFalse(specs.isEmpty)
        let pointCount = specs.reduce(0) { $0 + $1.points.count }
        XCTAssertGreaterThan(pointCount, 65)
        for spec in specs {
            XCTAssertEqual(spec.z, 1_000_100.0, accuracy: 1e-9)
        }
    }

    func testCurveLODReplacementPreservesZAndEntityIndex() async {
        let handle = UUID()
        let color: (UInt8, UInt8, UInt8, UInt8) = (255, 255, 255, 255)
        let primitive = CADPrimitive.circle(
            center: Vector3(x: 5, y: -3, z: 0), radius: 10, color: nil)
        let plan = CADRendererBridge.CurveLODEntityPlan(
            handle: handle,
            orderIndex: 7,
            transform: .identity,
            renderOrigin: .zero,
            textStyleFonts: [:],
            linetypePatterns: [:],
            unitScaleFromMM: 1.0,
            baseZ: 700.0,
            color: ColorRGBA(r: 255, g: 255, b: 255, a: 255),
            clipPolygonWorld: nil,
            clipInverted: false,
            showClipFrame: false,
            primitives: [CADRendererBridge.CurveLODPrimitive(
                primitive: primitive,
                color: color,
                lineType: "CONTINUOUS",
                lineWeight: 0.25,
                lineTypeScale: 1.0,
                geomWidth: 0.0,
                textWidthFactor: 1.0,
                textObliqueAngle: 0.0,
                opacityMultiplier: 1.0,
                isTrueColor: false,
                brush: nil,
                stabilization: nil,
                z: 1_000_700.0)])

        let geometry = GeometryManager()
        let legacy = CADPrimitiveGenerator.computePrimitiveSpecs(
            from: primitive,
            transform: .identity,
            color: color,
            z: 1_000_700.0)
        var legacyIDs: [SpriteID] = []
        for spec in legacy {
            let id = spec.addTo(
                geometry, viewportBackground: (0, 0, 0, 255))
            if let prim = geometry.getPrimitive(id: id) {
                prim.entityIndex = 7
            }
            legacyIDs.append(id)
        }
        XCTAssertFalse(legacyIDs.isEmpty)

        let updates = await CADRendererBridge.computeCurveLODUpdates(
            plans: [plan], context: lodContext())
        XCTAssertEqual(updates.count, 1)
        XCTAssertFalse(updates[0].specs.isEmpty)
        XCTAssertGreaterThan(
            updates[0].specs.reduce(0) { $0 + $1.points.count },
            legacy.reduce(0) { $0 + $1.points.count })

        var slots = [CADRendererBridge.CurveLODSlot(
            plan: plan, ids: legacyIDs, entityIndex: 7)]
        var map = [handle: legacyIDs]
        let outcome = CADRendererBridge.applyCurveLODUpdates(
            updates,
            slots: &slots,
            into: geometry,
            entityPrimitiveMap: &map,
            viewportBackground: (0, 0, 0, 255))
        XCTAssertEqual(outcome.applied, 1)
        // Same count, type, z, and style: payloads swap in place so the
        // full-build sprite IDs (and grid filing) survive the refresh.
        XCTAssertEqual(outcome.inPlace, 1)
        XCTAssertFalse(outcome.gridNeedsRebuild)
        XCTAssertEqual(map[handle], slots[0].ids)
        XCTAssertEqual(slots[0].ids, legacyIDs)
        XCTAssertEqual(slots[0].entityIndex, 7)
        var refinedPoints = 0
        for id in slots[0].ids {
            guard let value = try? XCTUnwrap(geometry.getPrimitive(id: id)) else {
                XCTFail("Expected replaced primitive")
                return
            }
            XCTAssertEqual(value.z, 1_000_700.0, accuracy: 1e-9)
            XCTAssertEqual(value.entityIndex, 7)
            refinedPoints += value.points.count
        }
        XCTAssertGreaterThan(
            refinedPoints,
            legacy.reduce(0) { $0 + $1.points.count },
            "in-place payloads must carry the refined tessellation")
    }

    func testMixedTextAndCurveBlockRefreshesCurvesWithoutTouchingSiblings() async {
        let layerID = UUID()
        let layer = Layer(name: "0")
        let block = CADBlock(
            name: "MIXED_BLOCK",
            geometry: [
                .line(start: Vector3(x: 0, y: 0, z: 0), end: Vector3(x: 10, y: 0, z: 0), color: nil),
                .circle(center: Vector3(x: 5, y: 5, z: 0), radius: 2.0, color: nil),
                .spline(
                    controlPoints: [
                        Vector3(x: 0, y: 0, z: 0),
                        Vector3(x: 2, y: 4, z: 0),
                        Vector3(x: 4, y: -4, z: 0),
                        Vector3(x: 6, y: 0, z: 0)
                    ],
                    knots: [0, 0, 0, 0, 1, 1, 1, 1],
                    degree: 3,
                    weights: nil,
                    color: nil),
                .text(
                    position: Vector3(x: 5, y: 5, z: 0),
                    text: "A",
                    height: 1.0,
                    rotation: 0.0,
                    style: "Standard",
                    alignH: 1,
                    alignV: 2,
                    mtextWidth: nil,
                    color: nil)
            ])
        let entity = CADEntity(
            layerID: layerID,
            blockID: block.handle,
            localGeometry: nil,
            transform: .identity,
            drawOrder: 1)
        let snapshot = CADDocumentSnapshot(
            layers: [layerID: layer],
            blocks: [block.handle: block],
            entities: [entity.handle: entity],
            constraints: [:],
            solvedTransforms: [:],
            activeLayerID: layerID,
            unit: .millimeter,
            textStyleFonts: [:])

        let coarseContext = lodContext(pixelsPerUnit: 1.0)
        let full = await CADRendererBridge.computeSpecsWithCurvePlan(
            fromSnapshot: snapshot,
            simplifyComplexBlocks: false,
            curveTessellation: coarseContext)
        XCTAssertEqual(full.unsupportedCurveEntities, 0)
        XCTAssertEqual(full.curvePlans.count, 1)
        let plan = full.curvePlans[0]
        XCTAssertEqual(plan.primitives.count, 2, "only circle and spline should be tracked in curve plan")

        let geometry = GeometryManager()
        var entityPrimitiveMap: [UUID: [SpriteID]] = [:]
        for result in full.results {
            var ids: [SpriteID] = []
            ids.reserveCapacity(result.specs.count)
            for spec in result.specs {
                ids.append(spec.addTo(geometry, viewportBackground: (0, 0, 0, 255)))
            }
            entityPrimitiveMap[result.handle] = ids
        }
        let allIDs = entityPrimitiveMap[entity.handle] ?? []
        let curveIDs = CADRendererBridge.curveSlotIDs(for: plan, entityIDs: allIDs)
        let curveIDSet = Set(curveIDs)
        let siblingIDs = allIDs.filter { !curveIDSet.contains($0) }
        XCTAssertEqual(curveIDs.count, 2)
        XCTAssertFalse(siblingIDs.isEmpty)

        let siblingPointsBefore = siblingIDs.map { geometry.getPrimitive(id: $0)?.points ?? [] }
        let curvePointCountBefore = curveIDs.reduce(0) { $0 + (geometry.getPrimitive(id: $1)?.points.count ?? 0) }

        var slots = [CADRendererBridge.CurveLODSlot(
            plan: plan, ids: curveIDs, entityIndex: 1, drawOrder: 1)]
        let fineContext = lodContext(pixelsPerUnit: 256.0)
        let updates = await CADRendererBridge.computeCurveLODUpdates(
            plans: [plan], context: fineContext)
        XCTAssertEqual(updates.count, 1)
        let outcome = CADRendererBridge.applyCurveLODUpdates(
            updates,
            slots: &slots,
            into: geometry,
            entityPrimitiveMap: &entityPrimitiveMap,
            viewportBackground: (0, 0, 0, 255))
        XCTAssertEqual(outcome.applied, 1)
        XCTAssertEqual(outcome.inPlace, 1)
        XCTAssertFalse(outcome.gridNeedsRebuild)

        let curvePointCountAfter = curveIDs.reduce(0) { $0 + (geometry.getPrimitive(id: $1)?.points.count ?? 0) }
        XCTAssertGreaterThan(curvePointCountAfter, curvePointCountBefore)

        let siblingPointsAfter = siblingIDs.map { geometry.getPrimitive(id: $0)?.points ?? [] }
        XCTAssertEqual(siblingPointsAfter.count, siblingPointsBefore.count)
        for (before, after) in zip(siblingPointsBefore, siblingPointsAfter) {
            XCTAssertEqual(before.count, after.count)
            for (p1, p2) in zip(before, after) {
                XCTAssertEqual(p1.x, p2.x)
                XCTAssertEqual(p1.y, p2.y)
            }
        }
        XCTAssertEqual(entityPrimitiveMap[entity.handle], allIDs)
    }

    func testMixedEntityRemoveAddFallbackPreservesNonCurvePrimitiveIDs() async {
        let layerID = UUID()
        let layer = Layer(name: "0")
        let block = CADBlock(
            name: "MIXED_DASHED",
            geometry: [
                .line(start: Vector3(x: 0, y: 0, z: 0), end: Vector3(x: 20, y: 0, z: 0), color: nil),
                .circle(center: Vector3(x: 10, y: 10, z: 0), radius: 10.0, color: nil)
            ])
        var entity = CADEntity(
            layerID: layerID,
            blockID: block.handle,
            localGeometry: nil,
            transform: .identity,
            drawOrder: 1)
        entity.xdata["dxf.lineType"] = .string("DASHED")
        let snapshot = CADDocumentSnapshot(
            layers: [layerID: layer],
            blocks: [block.handle: block],
            entities: [entity.handle: entity],
            constraints: [:],
            solvedTransforms: [:],
            activeLayerID: layerID,
            unit: .millimeter,
            textStyles: [:],
            linetypePatterns: ["DASHED": [1.0, -1.0]])

        let coarseContext = lodContext(pixelsPerUnit: 0.2)
        let full = await CADRendererBridge.computeSpecsWithCurvePlan(
            fromSnapshot: snapshot,
            simplifyComplexBlocks: false,
            curveTessellation: coarseContext)
        XCTAssertEqual(full.unsupportedCurveEntities, 0)
        XCTAssertEqual(full.curvePlans.count, 1)
        let plan = full.curvePlans[0]
        XCTAssertEqual(plan.primitives.count, 1)

        let geometry = GeometryManager()
        var entityPrimitiveMap: [UUID: [SpriteID]] = [:]
        for result in full.results {
            var ids: [SpriteID] = []
            for spec in result.specs {
                ids.append(spec.addTo(geometry, viewportBackground: (0, 0, 0, 255)))
            }
            entityPrimitiveMap[result.handle] = ids
        }
        let allIDs = entityPrimitiveMap[entity.handle] ?? []
        let oldCurveIDs = CADRendererBridge.curveSlotIDs(for: plan, entityIDs: allIDs)
        let oldCurveSet = Set(oldCurveIDs)
        let nonCurveIDs = allIDs.filter { !oldCurveSet.contains($0) }
        XCTAssertFalse(nonCurveIDs.isEmpty)
        XCTAssertFalse(oldCurveIDs.isEmpty)

        var slots = [CADRendererBridge.CurveLODSlot(
            plan: plan, ids: oldCurveIDs, entityIndex: 1, drawOrder: 1)]
        let fineContext = lodContext(pixelsPerUnit: 256.0)
        let updates = await CADRendererBridge.computeCurveLODUpdates(
            plans: [plan], context: fineContext)
        XCTAssertEqual(updates.count, 1)
        XCTAssertNotEqual(
            updates[0].specs.count, oldCurveIDs.count,
            "dashed circle spec count should change between coarse and fine zoom to exercise remove/add fallback")

        let outcome = CADRendererBridge.applyCurveLODUpdates(
            updates,
            slots: &slots,
            into: geometry,
            entityPrimitiveMap: &entityPrimitiveMap,
            viewportBackground: (0, 0, 0, 255))
        XCTAssertEqual(outcome.applied, 1)
        XCTAssertEqual(outcome.inPlace, 0)
        XCTAssertTrue(outcome.gridNeedsRebuild)

        let finalIDs = Set(entityPrimitiveMap[entity.handle] ?? [])
        for id in nonCurveIDs {
            XCTAssertTrue(finalIDs.contains(id), "sibling non-curve primitive ID must be preserved")
            XCTAssertNotNil(geometry.getPrimitive(id: id))
        }
        for id in oldCurveIDs {
            XCTAssertFalse(finalIDs.contains(id), "old curve primitive ID must be removed")
            XCTAssertNil(geometry.getPrimitive(id: id))
        }
        for id in slots[0].ids {
            XCTAssertTrue(finalIDs.contains(id), "new curve primitive ID must be tracked in entityPrimitiveMap")
            XCTAssertNotNil(geometry.getPrimitive(id: id))
        }
    }

    func testClippedMixedEntityRefreshesWithoutDuplicatingClipFrame() async {
        let prevFrame = CADClipFrameSettings.value("FRAME")
        let prevXclipFrame = CADClipFrameSettings.value("XCLIPFRAME")
        CADClipFrameSettings.set("FRAME", value: 2)
        CADClipFrameSettings.set("XCLIPFRAME", value: 2)
        defer {
            CADClipFrameSettings.set("FRAME", value: prevFrame)
            CADClipFrameSettings.set("XCLIPFRAME", value: prevXclipFrame)
        }

        let layerID = UUID()
        let layer = Layer(name: "0")
        let block = CADBlock(
            name: "CLIPPED_MIXED",
            geometry: [
                .line(start: Vector3(x: 0, y: 0, z: 0), end: Vector3(x: 10, y: 0, z: 0), color: nil),
                .circle(center: Vector3(x: 5, y: 5, z: 0), radius: 2.0, color: nil),
                .text(
                    position: Vector3(x: 5, y: 5, z: 0),
                    text: "B",
                    height: 1.0,
                    rotation: 0.0,
                    style: "Standard",
                    alignH: 1,
                    alignV: 2,
                    mtextWidth: nil,
                    color: nil)
            ])
        var entity = CADEntity(
            layerID: layerID,
            blockID: block.handle,
            localGeometry: nil,
            transform: .identity,
            drawOrder: 1)
        CADClipMetadata.set(
            CADClipData(
                boundary: [
                    Vector3(x: -5, y: -5, z: 0),
                    Vector3(x: 15, y: -5, z: 0),
                    Vector3(x: 15, y: 15, z: 0),
                    Vector3(x: -5, y: 15, z: 0)
                ],
                isEnabled: true,
                isInverted: false),
            on: &entity)
        let snapshot = CADDocumentSnapshot(
            layers: [layerID: layer],
            blocks: [block.handle: block],
            entities: [entity.handle: entity],
            constraints: [:],
            solvedTransforms: [:],
            activeLayerID: layerID,
            unit: .millimeter,
            textStyleFonts: [:])

        let full = await CADRendererBridge.computeSpecsWithCurvePlan(
            fromSnapshot: snapshot,
            simplifyComplexBlocks: false,
            curveTessellation: lodContext(pixelsPerUnit: 1.0))
        XCTAssertEqual(full.unsupportedCurveEntities, 0)
        XCTAssertEqual(full.curvePlans.count, 1)
        let plan = full.curvePlans[0]
        XCTAssertTrue(plan.showClipFrame)
        XCTAssertEqual(plan.primitives.count, 1)

        let geometry = GeometryManager()
        var entityPrimitiveMap: [UUID: [SpriteID]] = [:]
        for result in full.results {
            var ids: [SpriteID] = []
            for spec in result.specs {
                ids.append(spec.addTo(geometry, viewportBackground: (0, 0, 0, 255)))
            }
            entityPrimitiveMap[result.handle] = ids
        }
        let allIDs = entityPrimitiveMap[entity.handle] ?? []
        let curveIDs = CADRendererBridge.curveSlotIDs(for: plan, entityIDs: allIDs)
        let curveIDSet = Set(curveIDs)
        let siblingIDs = allIDs.filter { !curveIDSet.contains($0) }
        let clipFrameZ = plan.baseZ + 1_500_000.0
        let initialClipFrames = siblingIDs.filter { geometry.getPrimitive(id: $0)?.z == clipFrameZ }
        XCTAssertEqual(initialClipFrames.count, 1, "expected exactly one clip frame before refresh")
        let beforePoints = curveIDs.reduce(0) { $0 + (geometry.getPrimitive(id: $1)?.points.count ?? 0) }

        var slots = [CADRendererBridge.CurveLODSlot(
            plan: plan, ids: curveIDs, entityIndex: 1, drawOrder: 1)]
        let updates = await CADRendererBridge.computeCurveLODUpdates(
            plans: [plan], context: lodContext(pixelsPerUnit: 256.0))
        XCTAssertEqual(updates.count, 1)
        let outcome = CADRendererBridge.applyCurveLODUpdates(
            updates,
            slots: &slots,
            into: geometry,
            entityPrimitiveMap: &entityPrimitiveMap,
            viewportBackground: (0, 0, 0, 255))
        XCTAssertEqual(outcome.applied, 1)
        // CADRenderClipper splits `.lines` into per-segment `.line` specs, so total
        // primitive count grows with refined curve segments, while sibling primitives
        // and the single clip frame stay untouched and unduplicated.
        let finalIDs = entityPrimitiveMap[entity.handle] ?? []
        XCTAssertEqual(geometry.primitiveCount, siblingIDs.count + slots[0].ids.count)
        XCTAssertEqual(finalIDs.count, siblingIDs.count + slots[0].ids.count)
        let finalIDSet = Set(finalIDs)
        for id in siblingIDs {
            XCTAssertTrue(finalIDSet.contains(id), "sibling and clip frame IDs must survive refresh")
        }
        let finalClipFrames = finalIDs.filter { geometry.getPrimitive(id: $0)?.z == clipFrameZ }
        XCTAssertEqual(finalClipFrames.count, 1, "clip frame must not be duplicated on curve refresh")
        let afterPoints = slots[0].ids.reduce(0) { $0 + (geometry.getPrimitive(id: $1)?.points.count ?? 0) }
        XCTAssertGreaterThan(afterPoints, beforePoints)
    }

    func testViviendaUnifamiliar2PoxoBlockCurveLODRefinement() async throws {
        let path = #"C:\Users\xingo\Downloads\houses_a_floor_dwg_plan_for_autocad_65814\Vivienda Unifamiliar 2.dwg"#
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("Repro drawing Vivienda Unifamiliar 2.dwg not present.")
        }

        let imported = try NativeDWGCodec.readImport(from: url)
        let view = try XCTUnwrap(imported.views.first, "Expected model view in Vivienda Unifamiliar 2.dwg")
        let doc = CADDocument()
        doc.importLayersBlocksEntities(layers: imported.layers, blocks: imported.blocks, entities: view.entities)
        doc.textStyles = imported.textStyles
        doc.linetypePatterns = imported.linetypePatterns
        let snapshot = doc.snapshot()

        let coarseContext = try XCTUnwrap(CurveScreenTessellationContext.forPixelsPerUnit(2.0, viewport: nil))
        let full = await CADRendererBridge.computeSpecsWithCurvePlan(
            fromSnapshot: snapshot,
            simplifyComplexBlocks: false,
            curveTessellation: coarseContext)
        print("[ViviendaDiag] entities=\(snapshot.entities.count) curvePlans=\(full.curvePlans.count) unsupported=\(full.unsupportedCurveEntities)")
        XCTAssertEqual(full.unsupportedCurveEntities, 0, "Mixed text+curve blocks must be included in curvePlans")

        let poxoBlocks = snapshot.blocks.values.filter { $0.name.lowercased().contains("poxo") }
        let poxoBlockIDs = Set(poxoBlocks.map(\.handle))
        let poxoEntities = snapshot.entities.values.filter { ent in
            guard let bid = ent.blockID else { return false }
            return poxoBlockIDs.contains(bid)
        }
        XCTAssertFalse(poxoEntities.isEmpty, "Expected poxo block insert in Vivienda Unifamiliar 2.dwg")
        let poxoHandleSet = Set(poxoEntities.map(\.handle))
        let poxoPlans = full.curvePlans.filter { poxoHandleSet.contains($0.handle) }
        XCTAssertFalse(poxoPlans.isEmpty, "poxo insert must be present in curvePlans")

        let fineContext = try XCTUnwrap(CurveScreenTessellationContext.forPixelsPerUnit(400.0, viewport: nil))
        let coarseUpdates = await CADRendererBridge.computeCurveLODUpdates(
            plans: full.curvePlans, context: coarseContext)
        let fineUpdates = await CADRendererBridge.computeCurveLODUpdates(
            plans: full.curvePlans, context: fineContext)

        let coarseByHandle = Dictionary(uniqueKeysWithValues: coarseUpdates.map { ($0.handle, $0) })
        let fineByHandle = Dictionary(uniqueKeysWithValues: fineUpdates.map { ($0.handle, $0) })

        for plan in poxoPlans {
            let coarsePts = coarseByHandle[plan.handle]?.specs.reduce(0) { $0 + $1.points.count } ?? 0
            let finePts = fineByHandle[plan.handle]?.specs.reduce(0) { $0 + $1.points.count } ?? 0
            let fineClamped = fineByHandle[plan.handle]?.diagnostics.clampedCurves ?? 0
            let fineReq = fineByHandle[plan.handle]?.diagnostics.requestedSegments ?? 0
            let fineEmit = fineByHandle[plan.handle]?.diagnostics.emittedSegments ?? 0
            let curveTotal = full.curvePlans.reduce(0) { partial, p in
                partial + p.primitives.reduce(0) { inner, item in
                    inner + (CADPrimitiveGenerator.isCurveBearing(item.primitive) ? 1 : 0)
                }
            }
            let perPrimBudget = fineContext.budgetedMaximumSegments(curveCount: max(1, curveTotal))
            print("[ViviendaDiag] poxo handle=\(plan.handle) prims=\(plan.primitives.count) curveTotal=\(curveTotal) perPrimBudget=\(perPrimBudget) coarsePts=\(coarsePts) finePts=\(finePts) clamped=\(fineClamped) req=\(fineReq) emit=\(fineEmit)")
            XCTAssertGreaterThan(finePts, coarsePts, "poxo curves must refine at zoomed-in ppu=400 vs ppu=2")
        }
    }
}
