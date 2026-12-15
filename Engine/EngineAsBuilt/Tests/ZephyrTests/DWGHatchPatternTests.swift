import XCTest
import Foundation
@testable import ZephyrCore

/// Native DWG hatches must render like the ODA DXF export of the same
/// file: a non-SOLID hatch pattern must resolve to a real pattern
/// definition (embedded definition lines or the bundled .pat library),
/// not the unknown-pattern parallel-line fallback.
final class DWGHatchPatternTests: XCTestCase {

    private var realDWGURL: URL? {
        let p = #"C:\Users\xingo\Downloads\houses_a_floor_dwg_plan_for_autocad_65814\Vivienda Unifamiliar 2.dwg"#
        let url = URL(fileURLWithPath: p)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private struct HatchSample {
        var pattern: String
        var scale: Double
        var angle: Double
        var outer: [Vector3]
        var holes: [[Vector3]]
    }

    private func collectHatches(_ prims: [CADPrimitive], into samples: inout [HatchSample]) {
        for prim in prims {
            if case .hatchPath(let boundary, let holes, let pattern, let scale, let angle, _, _) = prim {
                samples.append(HatchSample(
                    pattern: pattern, scale: scale, angle: angle,
                    outer: boundary.tessellatedPoints(),
                    holes: holes.map { $0.tessellatedPoints() }))
            }
        }
    }

    func testNativeDWGHatchPatternsResolveToDefinitions() throws {
        guard let url = realDWGURL else {
            throw XCTSkip("Vivienda Unifamiliar 2.dwg not present on this machine")
        }
        let (result, report) = try NativeDWGCodec.readImportWithReport(from: url)
        print("DWGHATCH report: \(report)")

        var samples: [HatchSample] = []
        for entity in result.entities { collectHatches(entity.localGeometry ?? [], into: &samples) }
        for view in result.views {
            for entity in view.entities { collectHatches(entity.localGeometry ?? [], into: &samples) }
        }
        for block in result.blocks { collectHatches(block.geometry, into: &samples) }

        print("DWGHATCH hatchPath prims: \(samples.count)")
        var byPattern: [String: [HatchSample]] = [:]
        for s in samples { byPattern[s.pattern.uppercased(), default: []].append(s) }
        for (pattern, group) in byPattern.sorted(by: { $0.key < $1.key }) {
            let def = DXFHatchGenerator.patternDefinition(for: pattern)
            let scales = Array(Set(group.map { String(format: "%.6g", $0.scale) })).sorted()
            let angles = Array(Set(group.map { String(format: "%.6g", $0.angle) })).sorted()
            print("DWGHATCH pattern=\(pattern) count=\(group.count) scales=\(scales) angles=\(angles) defLines=\(def?.lines.count ?? -1) defName=\(def?.name ?? "nil")")
            if let first = group.first(where: { $0.outer.count >= 3 }) {
                let lines = DXFHatchGenerator.generatePatternHatch(
                    outer: first.outer, holes: first.holes,
                    patternName: first.pattern, scale: first.scale,
                    angleDegrees: first.angle * 180.0 / .pi)
                let xs = first.outer.map(\.x); let ys = first.outer.map(\.y)
                let w = (xs.max() ?? 0) - (xs.min() ?? 0)
                let h = (ys.max() ?? 0) - (ys.min() ?? 0)
                print("DWGHATCH   sample outer=\(first.outer.count)pts \(w)x\(h) scale=\(first.scale) generated=\(lines.count)")
            }
        }

        XCTAssertGreaterThan(samples.count, 0, "no hatchPath prims decoded from native DWG")
        let unresolved = byPattern.keys.filter { key in
            key != "SOLID" && !(DXFHatchGenerator.patternDefinition(for: key)?.lines.isEmpty == false)
        }
        XCTAssertTrue(unresolved.isEmpty,
            "native DWG hatch patterns with no resolvable definition (render as fallback/solid/nothing): \(unresolved.sorted())")
    }

    /// AC1018 record bytes with embedded pattern definition lines:
    /// the decoder must preserve them (radians in the file, degrees
    /// on the decoded value), and registering them must give the
    /// renderer a real definition for the pattern.
    func testDWGReadHatchPreservesPatternLinesAndRegisters() throws {
        let w = DWGBitWriter(tier: .ac18, dxfVersionRaw: "AC1018")
        w.writeBitLong(0) // gradient flag
        w.writeBitLong(0) // reserved
        w.writeBitDouble(0)
        w.writeBitDouble(0)
        w.writeBitLong(0)
        w.writeBitDouble(0)
        w.writeBitLong(0) // numColors
        w.writeVariableText("")
        w.writeBitDouble(0) // elevation
        w.write3BitDouble(Vector3(x: 0, y: 0, z: 1))
        w.writeVariableText("AR-CONC")
        w.writeBit(false) // isSolid
        w.writeBit(false) // associative
        w.writeBitLong(1) // numPaths
        w.writeBitLong(2 | 1) // polyline + external
        w.writeBit(false) // hasBulge
        w.writeBit(true) // closed
        w.writeBitLong(4)
        for (x, y) in [(0.0, 0.0), (10.0, 0.0), (10.0, 10.0), (0.0, 10.0)] {
            w.write2RawDouble(DWGPoint2(x, y))
        }
        w.writeBitLong(0) // boundary handles
        w.writeBitShort(0) // style
        w.writeBitShort(1) // pattern type
        w.writeBitDouble(0.0) // angle (radians)
        w.writeBitDouble(2.0) // scale
        w.writeBit(false) // double
        w.writeBitShort(2) // numLines
        // Line 1: 45 degrees, base (0,0), offset (0, 0.25), no dashes.
        w.writeBitDouble(Double.pi / 4)
        w.write2BitDouble(DWGPoint2(0, 0))
        w.write2BitDouble(DWGPoint2(0, 0.25))
        w.writeBitShort(0)
        // Line 2: 45 degrees, base (0.1, 0), offset (0, 0.25), dashes.
        w.writeBitDouble(Double.pi / 4)
        w.write2BitDouble(DWGPoint2(0.1, 0))
        w.write2BitDouble(DWGPoint2(0, 0.25))
        w.writeBitShort(2)
        w.writeBitDouble(0.5)
        w.writeBitDouble(-0.25)
        w.writeBitLong(0) // numSeeds

        let mainReader = DWGBitReader(data: w.toBytes(), tier: .ac18, dxfVersionRaw: "AC1018")
        let merged = DWGMergedReader(main: mainReader, text: nil, handle: nil, dxfVersionRaw: "AC1018")
        let decoded = DWGEntityDecoders.readHatch(merged, r2004Plus: true, r2010Plus: false)

        XCTAssertFalse(merged.hasError)
        XCTAssertEqual(decoded.patternName, "AR-CONC")
        XCTAssertEqual(decoded.patternLines.count, 2)
        guard decoded.patternLines.count == 2 else { return }
        XCTAssertEqual(decoded.patternLines[0].angle, 45.0, accuracy: 1e-9)
        XCTAssertEqual(decoded.patternLines[0].offset.y, 0.25, accuracy: 1e-9)
        XCTAssertEqual(decoded.patternLines[1].base.x, 0.1, accuracy: 1e-9)
        XCTAssertEqual(decoded.patternLines[1].dashes.count, 2)
        XCTAssertEqual(decoded.patternLines[1].dashes[0], 0.5, accuracy: 1e-9)
        XCTAssertEqual(decoded.patternLines[1].dashes[1], -0.25, accuracy: 1e-9)

        // Builder path: register the lines, then the renderer must
        // resolve a real definition and generate pattern lines.
        let key = DXFEntityConverter.hatchPatternName(
            fallback: decoded.patternName,
            patternLines: decoded.patternLines,
            hatchScale: decoded.patternScale,
            boundaryTransform: .identity,
            hatchAngle: -decoded.patternAngle)
        let definition = DXFHatchGenerator.patternDefinition(for: key)
        XCTAssertEqual(definition?.lines.count, 2, "registered key \(key) must resolve")
        XCTAssertEqual(DXFHatchGenerator.patternExportName(for: key), "AR-CONC")

        let outer = [
            Vector3(x: 0, y: 0, z: 0), Vector3(x: 10, y: 0, z: 0),
            Vector3(x: 10, y: -10, z: 0), Vector3(x: 0, y: -10, z: 0),
        ]
        let generated = DXFHatchGenerator.generatePatternHatch(
            outer: outer, holes: [], patternName: key,
            scale: decoded.patternScale, angleDegrees: 0)
        XCTAssertGreaterThan(generated.count, 10, "pattern should fill the square densely")
    }

    /// Plain pattern names (a hatch with no embedded definition
    /// lines) must resolve through the bundled .pat library, not
    /// only through synthetic catalog keys.
    func testPlainPatternNamesResolveThroughBundledLibrary() {
        for name in ["AR-CONC", "EARTH", "DOTS", "AR-SAND", "SACNCR", "AR-CONC,_O"] {
            let definition = DXFHatchGenerator.patternDefinition(for: name)
            XCTAssertFalse(definition?.lines.isEmpty ?? true, "\(name) must resolve to library lines")
        }
    }

    /// Cross-check against the ODA DXF export of the same file:
    /// hatches matched by block + pattern + boundary size must carry
    /// the same definition-line count, spacing, and generated line
    /// angles on the native DWG path as on the DXF path.
    func testNativeDWGHatchesMatchODADXFDefinitions() throws {
        guard let dwgURL = realDWGURL else {
            throw XCTSkip("Vivienda Unifamiliar 2.dwg not present on this machine")
        }
        let dxfPath = #"C:\Users\xingo\Downloads\houses_a_floor_dwg_plan_for_autocad_65814\Vivienda Unifamiliar 2.dxf"#
        try XCTSkipUnless(FileManager.default.fileExists(atPath: dxfPath), "ODA DXF export not present")

        struct Entry {
            var patternKey: String
            var scale: Double
            var angle: Double
            var w: Double
            var h: Double
        }
        func entries(from result: DXFImportResult) -> [String: [Entry]] {
            var grouped: [String: [Entry]] = [:]
            for block in result.blocks {
                for prim in block.geometry {
                    guard case .hatchPath(let boundary, _, let pattern, let scale, let angle, _, _) = prim else { continue }
                    let pts = boundary.tessellatedPoints()
                    guard pts.count >= 3 else { continue }
                    let xs = pts.map(\.x); let ys = pts.map(\.y)
                    let name = DXFHatchGenerator.patternExportName(for: pattern)
                    grouped["\(block.name.uppercased())|\(name)", default: []].append(Entry(
                        patternKey: pattern, scale: scale, angle: angle,
                        w: (xs.max() ?? 0) - (xs.min() ?? 0),
                        h: (ys.max() ?? 0) - (ys.min() ?? 0)))
                }
            }
            return grouped
        }

        let (dwgResult, _) = try NativeDWGCodec.readImportWithReport(from: dwgURL)
        let dxfResult = try DXFImporter.importDXFViews(filePath: dxfPath)
        let dwgGroups = entries(from: dwgResult)
        let dxfGroups = entries(from: dxfResult)

        // Compare per-group multisets, not sorted pairs: same-size
        // hatches at different rotations make pair order ambiguous,
        // but the sets of spacings and generated angles must agree.
        func unmatched(_ a: [Double], _ b: [Double], match: (Double, Double) -> Bool) -> [Double] {
            var rest = b
            var missing: [Double] = []
            for value in a {
                if let idx = rest.firstIndex(where: { match(value, $0) }) {
                    rest.remove(at: idx)
                } else {
                    missing.append(value)
                }
            }
            return missing + rest
        }

        var pairs = 0
        var lineCountMismatches: [String] = []
        var spacingMismatches: [String] = []
        var angleMismatches: [String] = []
        for (key, dwgEntries) in dwgGroups {
            guard let dxfEntries = dxfGroups[key], dxfEntries.count == dwgEntries.count else { continue }
            pairs += dwgEntries.count

            func collect(_ entries: [Entry]) -> (lineCount: Int, spacings: [Double], angles: [Double]) {
                var lineCount = 0
                var spacings: [Double] = []
                var angles: [Double] = []
                for entry in entries {
                    guard let lines = DXFHatchGenerator.patternDefinition(for: entry.patternKey)?.lines else { continue }
                    lineCount += lines.count
                    spacings.append(contentsOf: lines.map { abs($0.offset.y) })
                    angles.append(contentsOf: lines.map {
                        var t = ($0.angleDegrees + entry.angle * 180.0 / .pi).truncatingRemainder(dividingBy: 180.0)
                        if t < 0 { t += 180.0 }
                        return t
                    })
                }
                return (lineCount, spacings, angles)
            }

            let dwgAll = collect(dwgEntries)
            let dxfAll = collect(dxfEntries)
            if dwgAll.lineCount != dxfAll.lineCount, lineCountMismatches.count < 5 {
                lineCountMismatches.append("\(key) dwgLines=\(dwgAll.lineCount) dxfLines=\(dxfAll.lineCount)")
            }
            let spacingDiff = unmatched(dwgAll.spacings, dxfAll.spacings) {
                abs($0 - $1) <= max(1e-6, 0.02 * max($0, $1))
            }
            if !spacingDiff.isEmpty, spacingMismatches.count < 5 {
                spacingMismatches.append("\(key) unmatchedSpacings=\(spacingDiff.prefix(3))")
            }
            let angleDiff = unmatched(dwgAll.angles, dxfAll.angles) {
                let d = abs($0 - $1)
                return min(d, 180.0 - d) <= 0.5
            }
            if !angleDiff.isEmpty, angleMismatches.count < 5 {
                angleMismatches.append("\(key) dwgAngles=\(dwgAll.angles.sorted().prefix(6)) dxfAngles=\(dxfAll.angles.sorted().prefix(6))")
            }
        }
        print("DWGDXF matched hatches: \(pairs)")
        XCTAssertGreaterThan(pairs, 100, "too few hatches matched between DWG and DXF block geometry")
        XCTAssertTrue(lineCountMismatches.isEmpty, "definition line count differs: \(lineCountMismatches)")
        XCTAssertTrue(spacingMismatches.isEmpty, "definition spacing differs: \(spacingMismatches)")
        XCTAssertTrue(angleMismatches.isEmpty, "generated line angle differs: \(angleMismatches)")
    }

    /// A library hatch written to native DWG must come back with its
    /// definition lines embedded and its real pattern name intact.
    @MainActor
    func testDWGWriteReadHatchPatternRoundtrip() throws {
        let libraryLines = DXFHatchGenerator.patternDefinition(for: "AR-CONC")?.lines.count ?? 0
        try XCTSkipIf(libraryLines == 0, "bundled pattern library not discoverable in this environment")

        let doc = CADDocument()
        let layer0 = Layer(name: "0")
        doc.importLayersBlocksEntities(layers: [layer0], blocks: [], entities: [])
        let hatch = CADEntity(
            layerID: layer0.handle,
            localGeometry: [.hatchPath(
                boundary: CADPolyline(points: [
                    Vector3(x: 0, y: 0, z: 0), Vector3(x: 4, y: 0, z: 0),
                    Vector3(x: 4, y: -4, z: 0), Vector3(x: 0, y: -4, z: 0),
                ], isClosed: true),
                holes: [], pattern: "AR-CONC", scale: 0.01, angle: 0)])
        doc.importLayersBlocksEntities(layers: [], blocks: [], entities: [hatch])

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DWGHatchPatternTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("hatchpattern.dwg")
        try NativeDWGCodec.writeViews(
            [DrawingView(name: "Model", kind: .model, document: doc)], to: url,
            dxfVersion: .r2013)

        let (result, report) = try NativeDWGCodec.readImportWithReport(from: url)
        XCTAssertEqual(report.failedRecords, 0, "\(report)")
        var readPattern: String?
        for entity in result.entities {
            for prim in entity.localGeometry ?? [] {
                if case .hatchPath(_, _, let pattern, _, _, _, _) = prim {
                    readPattern = pattern
                }
            }
        }
        let pattern = try XCTUnwrap(readPattern, "hatch must survive DWG roundtrip")
        XCTAssertEqual(DXFHatchGenerator.patternExportName(for: pattern), "AR-CONC")
        let definition = DXFHatchGenerator.patternDefinition(for: pattern)
        XCTAssertEqual(definition?.lines.count, libraryLines,
            "roundtripped hatch must carry its definition lines (pattern=\(pattern))")
    }
}
