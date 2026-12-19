import Foundation
import Dispatch
import ZephyrCore

#if canImport(WinSDK)
import WinSDK
#elseif canImport(Darwin)
import Darwin
#endif

// =========================================================================
// MARK: - Zephyr perf harness
// =========================================================================
//
// Cold-start timings for the paths the Swift 6.4 work touches. Not a test: it is a plain executable
// so it can be run by hand (and by CI) without touching the test target.
//
// Usage:  swift run -c release ZephyrBench [dxf <file>] [shx <file>] [nurbs] [all <dxf> <shx>]
//
// Reports wall time and **peak RSS** per case. The DXF parser currently holds whole-file `String` +
// `[String]` lines + every pair at once, so peak RSS matters as much as the clock.
//
// Reference numbers: plans/swift-6.4-baseline.md.

// MARK: - Process metrics

enum ProcessMetrics {
    /// Peak resident set size in bytes for the current process, or nil when unavailable.
    static func peakResidentBytes() -> UInt64? {
        #if canImport(WinSDK)
        var counters = PROCESS_MEMORY_COUNTERS()
        counters.cb = DWORD(MemoryLayout<PROCESS_MEMORY_COUNTERS>.size)
        // `GetProcessMemoryInfo` is exported as `K32GetProcessMemoryInfo` on modern Windows.
        guard K32GetProcessMemoryInfo(GetCurrentProcess(), &counters, counters.cb) else { return nil }
        return UInt64(counters.PeakWorkingSetSize)
        #elseif canImport(Darwin)
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), rebound, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return UInt64(info.resident_size_max)
        #else
        return nil
        #endif
    }

    static func formatBytes(_ bytes: UInt64) -> String {
        String(format: "%.1f MB", Double(bytes) / (1024 * 1024))
    }
}

// MARK: - Timing

struct Measurement {
    let label: String
    let milliseconds: Double
    let peakResidentBytes: UInt64?

    func report() {
        let rss = peakResidentBytes.map { "  peak RSS \(ProcessMetrics.formatBytes($0))" } ?? ""
        print(String(format: "%-46@ %10.1f ms%@", label as NSString, milliseconds, rss))
    }
}

/// Runs `body` `repeats` times and keeps the best wall time, mirroring the ad-hoc benchmarks the
/// plan was built on (best-of-N is far more stable than a mean on a noisy desktop).
@discardableResult
func measure(_ label: String, repeats: Int = 3, _ body: () throws -> Void) rethrows -> Measurement {
    var best = Double.infinity
    for _ in 0..<repeats {
        let start = DispatchTime.now().uptimeNanoseconds
        try body()
        let end = DispatchTime.now().uptimeNanoseconds
        best = min(best, Double(end - start) / 1_000_000)
    }
    let measurement = Measurement(label: label, milliseconds: best, peakResidentBytes: ProcessMetrics.peakResidentBytes())
    measurement.report()
    return measurement
}

// MARK: - Cases

enum Cases {

    /// Canonical, order-independent digest of everything an importer produces from a DXF file.
    ///
    /// Used as the Phase 1 safety net: capture it before the tokenizer rewrite, diff it after. It is a
    /// deliberately blunt instrument (structural description of every primitive), because the point is
    /// to notice *any* change in the parsed result — not to be pretty.
    ///
    /// The existing `DXFImportTests` suite cannot run under `swift test` on Windows: SwiftPM's
    /// XCTest discovery shim cannot cast `@MainActor` test methods, and several test classes are
    /// `@MainActor` (that predates this branch). Hence this gate lives in a plain executable.
    static func dxfDigestBody(path: String, mode: DXFPairParsingMode = .automatic) throws -> String {
        guard FileManager.default.fileExists(atPath: path) else {
            print("skipped: no such file \(path)")
            return ""
        }

        let reader = try DXFReader().readFile(at: path, mode: mode)
        // Uses the non-isolated importer entry point (not `CADDocument.importDXF`, which is
        // `@MainActor`) so the harness stays callable from anywhere.
        let imported = try DXFImporter.importDXFViews(filePath: path)

        var lines: [String] = []
        func add(_ text: String) { lines.append(text) }

        add("file: \((path as NSString).lastPathComponent)")
        add("pairCount: \(reader.pairCount)")

        // Layers / blocks / entities — shared with the EAB gate so both describe a document the same way.
        lines.append(contentsOf: canonicalDocumentLines(
            layers: imported.layers,
            blocks: imported.blocks,
            entities: imported.entities))

        return lines.joined(separator: "\n")
    }

    /// Hash of the digest body — what the golden files compare and what `dxf-compare` prints.
    static func dxfDigest(path: String, mode: DXFPairParsingMode = .automatic, printDigest: Bool = true) throws -> String {
        let body = try dxfDigestBody(path: path, mode: mode)
        let hash = Self.fnv(body)
        if printDigest {
            print(body)
            print("DIGEST: \(hash)")
        }
        return hash
    }

    /// Canonical digest of a DWG file read through the configured DWGBackend.
    /// Differential-test hook: run the same file under each backend and diff.
    /// Styles/views/xrefs are not yet in the digest (same blind spot as the
    /// DXF gate); extend `canonicalDocumentLines` coverage before treating a
    /// MATCH as full parity.
    static func dwgDigestBody(path: String) throws -> String {
        guard FileManager.default.fileExists(atPath: path) else {
            print("skipped: no such file \(path)")
            return ""
        }
        let url = URL(fileURLWithPath: path)
        let imported: DXFImportResult
        var reportLines: [String] = []
        if DWGBackend.useNative {
            let (result, report) = try NativeDWGCodec.readImportWithReport(from: url)
            imported = result
            reportLines.append(
                "buildReport: decoded=\(report.decodedEntities) layers=\(report.decodedLayers)"
                + " blocks=\(report.decodedBlocks) failed=\(report.failedRecords)"
                + " handleMismatches=\(report.handleMismatches) invisible=\(report.invisibleEntities)")
            let skipped = report.skippedByType
                .sorted { $0.key < $1.key }
                .map { "\($0.key):\($0.value)" }
                .joined(separator: ",")
            reportLines.append("skippedByType: \(skipped)")
        } else {
            imported = try DWGFileIO.syncReadImport(url: url)
        }
        var lines: [String] = []
        lines.append("file: \((path as NSString).lastPathComponent)")
        lines.append("backend: \(DWGBackend.current.rawValue)")
        lines.append(contentsOf: reportLines)
        lines.append(contentsOf: canonicalDocumentLines(
            layers: imported.layers,
            blocks: imported.blocks,
            entities: imported.entities))
        lines.append(contentsOf: renderedBoundsLines(imported: imported))
        return lines.joined(separator: "\n")
    }

    /// Rendered model bounds (the box `zoomExtents` fits, block
    /// instances expanded) plus the entities that set each edge.
    /// Bench-only diagnostic: not part of the shared canonical lines,
    /// so DXF goldens are unaffected.
    static func renderedBoundsLines(imported: DXFImportResult) -> [String] {
        func fmt(_ v: Double) -> String { String(format: "%.3f", v) }
        var lines: [String] = []
        if let saved = imported.modelSavedView {
            lines.append(
                "modelSavedView: center=(\(fmt(saved.centerX)),\(fmt(saved.centerY)))"
                + " height=\(fmt(saved.height))")
        } else {
            lines.append("modelSavedView: none")
        }
        let document = CADDocument()
        document.textStyles = imported.textStyles
        document.importLayersBlocksEntities(
            layers: imported.layers,
            blocks: imported.blocks,
            entities: imported.entities)
        if let bounds = document.renderableWorldBoundingBox() {
            lines.append(
                "renderedBounds: min=(\(fmt(bounds.min.x)),\(fmt(bounds.min.y)),\(fmt(bounds.min.z)))"
                + " max=(\(fmt(bounds.max.x)),\(fmt(bounds.max.y)),\(fmt(bounds.max.z)))")
        } else {
            lines.append("renderedBounds: none")
        }
        let layerNamesByID = Dictionary(
            uniqueKeysWithValues: imported.layers.map { ($0.handle, $0.name) })
        let blockNamesByID = Dictionary(
            uniqueKeysWithValues: imported.blocks.map { ($0.handle, $0.name) })
        func describe(_ entity: CADEntity) -> String {
            let kind = entity.localGeometry?.first
                .map { Self.primitiveCaseName($0) } ?? "block-instance"
            var handle = "-"
            if case .string(let dxfHandle)? = entity.xdata["dxf.handle"] {
                handle = dxfHandle
            }
            let bb = entity.worldBoundingBox
            let box = bb.map {
                "(\(fmt($0.min.x)),\(fmt($0.min.y)))-(\(fmt($0.max.x)),\(fmt($0.max.y)))"
            } ?? "-"
            return "kind=\(kind) handle=\(handle)"
                + " layer=\(layerNamesByID[entity.layerID] ?? "?")"
                + " block=\(entity.blockID.flatMap { blockNamesByID[$0] } ?? "-")"
                + " bbox=\(box)"
        }
        var edges: [(label: String, entity: CADEntity?, value: Double)] = [
            ("edgeMinX", nil, .infinity),
            ("edgeMaxX", nil, -.infinity),
            ("edgeMinY", nil, .infinity),
            ("edgeMaxY", nil, -.infinity),
        ]
        for entity in document.entitiesView {
            guard let bb = entity.worldBoundingBox else { continue }
            if bb.min.x < edges[0].value { edges[0] = ("edgeMinX", entity, bb.min.x) }
            if bb.max.x > edges[1].value { edges[1] = ("edgeMaxX", entity, bb.max.x) }
            if bb.min.y < edges[2].value { edges[2] = ("edgeMinY", entity, bb.min.y) }
            if bb.max.y > edges[3].value { edges[3] = ("edgeMaxY", entity, bb.max.y) }
        }
        for edge in edges {
            guard let entity = edge.entity else { continue }
            lines.append("\(edge.label): \(describe(entity))")
        }
        return lines
    }

    /// Dump one imported entity by DXF/DWG hex handle (both backends)
    /// for differential debugging: transform, geometry, bounds, xdata.
    static func dwgEntity(path: String, handle: String) throws {
        let target = handle.uppercased()
        let imported = try DWGFileIO.syncReadImport(url: URL(fileURLWithPath: path))
        let layerNamesByID = Dictionary(
            uniqueKeysWithValues: imported.layers.map { ($0.handle, $0.name) })
        let blockNamesByID = Dictionary(
            uniqueKeysWithValues: imported.blocks.map { ($0.handle, $0.name) })
        func fmt(_ v: Double) -> String { String(format: "%.6f", v) }
        var found = 0
        func dump(_ entity: CADEntity, view: String) {
            guard case .string(let dxfHandle)? = entity.xdata["dxf.handle"],
                  dxfHandle.uppercased() == target else { return }
            found += 1
            print("backend: \(DWGBackend.current.rawValue)")
            print("view: \(view)")
            print("handle: \(dxfHandle)")
            print("layer: \(layerNamesByID[entity.layerID] ?? "?")")
            print("block: \(entity.blockID.flatMap { blockNamesByID[$0] } ?? "-")")
            let t = entity.transform
            print("transform.position: (\(fmt(t.position.x)),\(fmt(t.position.y)),\(fmt(t.position.z)))")
            print("transform: \(String(describing: t))")
            if let bb = entity.worldBoundingBox {
                print("worldBoundingBox: min=(\(fmt(bb.min.x)),\(fmt(bb.min.y)),\(fmt(bb.min.z))) max=(\(fmt(bb.max.x)),\(fmt(bb.max.y)),\(fmt(bb.max.z)))")
            } else {
                print("worldBoundingBox: none")
            }
            if let lb = entity.localBoundingBox {
                print("localBoundingBox: min=(\(fmt(lb.min.x)),\(fmt(lb.min.y)),\(fmt(lb.min.z))) max=(\(fmt(lb.max.x)),\(fmt(lb.max.y)),\(fmt(lb.max.z)))")
            }
            for (i, prim) in (entity.localGeometry ?? []).enumerated() {
                print("prim[\(i)]: \(String(describing: prim))")
            }
            for key in entity.xdata.keys.sorted() {
                print("xdata \(key): \(String(describing: entity.xdata[key]!))")
            }
        }
        for entity in imported.entities { dump(entity, view: "entities") }
        for view in imported.views {
            for entity in view.entities { dump(entity, view: view.name) }
        }
        print("matches: \(found)")
    }

    /// DWG block-header owned-entity membership probe: which block
    /// headers' owned-entity handle lists contain each requested
    /// handle (AutoCAD iterates these lists, not owner back-refs).
    static func dwgOwned(path: String, handles: String) throws {
        let bytes = [UInt8](try Data(contentsOf: URL(fileURLWithPath: path)))
        let info = try DWGFileHeader.parseHeaderInfo(bytes: bytes)
        let objectsData = try DWGSectionReader.extract(
            bytes: bytes, info: info, name: "AcDb:AcDbObjects").data
        let handlesData = try DWGSectionReader.extract(
            bytes: bytes, info: info, name: "AcDb:Handles").data
        let handleMap = try DWGHandleReader.readHandles(data: handlesData)
        let baseOffset: Int64 = info.sectionLocators.isEmpty ? 0 : info.objectsBaseOffset
        let reader = DWGObjectReader(
            data: objectsData, tier: info.tier,
            dxfVersionRaw: info.versionString,
            handleMap: handleMap, objectsBaseOffset: baseOffset)
        let targets = handles.split(separator: ",")
            .compactMap { UInt64($0.trimmingCharacters(in: .whitespaces), radix: 16) }
        var blockControl: (entries: [UInt64], modelSpace: UInt64, paperSpace: UInt64)?
        var headers: [(handle: UInt64, data: DWGBlockHeaderData)] = []
        for (handle, offset) in reader.handlesByOffset() {
            guard let record = try? reader.readRecordAt(offset: offset) else { continue }
            let merged = record.reader
            if record.typeCode == DWGObjectType.blockControl {
                _ = reader.readCommonNonEntityData(reader: merged, typeCode: record.typeCode)
                blockControl = DWGTableDecoders.readBlockControl(merged)
            } else if record.typeCode == DWGObjectType.blockHeader {
                _ = reader.readCommonNonEntityData(reader: merged, typeCode: record.typeCode)
                let data = DWGTableDecoders.readBlockHeader(
                    merged, r2000Plus: reader.r2000Plus,
                    r2004Plus: reader.r2004Plus, r2007Plus: reader.r2007Plus,
                    r13_15Only: info.tier == .ac12 || info.tier == .ac15)
                if !merged.hasError { headers.append((handle, data)) }
            }
        }
        func hex(_ v: UInt64) -> String { String(v, radix: 16).uppercased() }
        print("file: \((path as NSString).lastPathComponent)")
        if let control = blockControl {
            print("blockControl: model=\(hex(control.modelSpace)) paper=\(hex(control.paperSpace)) regular=\(control.entries.count)")
        }
        print("blockHeaders decoded: \(headers.count)")
        for header in headers
        where header.handle == blockControl?.modelSpace
            || header.handle == blockControl?.paperSpace {
            print("space \(header.data.name) [\(hex(header.handle))]: owned=\(header.data.entityHandles.count) anonymous=\(header.data.anonymous) xref=\(header.data.isXref)")
        }
        let totalOwned = headers.reduce(0) { $0 + $1.data.entityHandles.count }
        print("total owned references across headers: \(totalOwned)")
        for target in targets {
            let owners = headers
                .filter { $0.data.entityHandles.contains(target) }
                .map { "\($0.data.name)[\(hex($0.handle))]" }
            print("target \(hex(target)): inHandleMap=\(handleMap[target] != nil) owners=\(owners.isEmpty ? "NONE" : owners.joined(separator: ","))")
        }
    }

    static func dwgDigest(path: String, printDigest: Bool = true) throws -> String {
        let body = try dwgDigestBody(path: path)
        let hash = Self.fnv(body)
        if printDigest {
            print(body)
            print("DIGEST: \(hash)")
        }
        return hash
    }

    /// Case name of a `CADPrimitive` ("line", "polyline", …) without its payload.
    static func primitiveCaseName(_ primitive: CADPrimitive) -> String {
        let description = String(describing: primitive)
        return String(description.prefix { $0 != "(" })
    }



    /// Non-DXF gates: a fixed golden name and the digest the current build computes for it.
    /// `shx-render` uses the shape font checked into `Tools/bench/golden/`, so it is self-contained.
    static func builtinGateBodies(directory: String) throws -> [(name: String, body: String)] {
        let font = URL(fileURLWithPath: directory).appendingPathComponent("simplex8.SHX").path
        return [
            ("eab-scalars", eabScalarsDigest()),
            ("eab-roundtrip", try eabRoundtripDigest()),
            ("shx-render", try shxRenderDigest(path: font)),
            ("vertex-build", vertexBuildDigest()),
            ("nurbs", nurbsDigest()),
            ("dxf-roundtrip", try dxfRoundtripDigest(directory: directory)),
        ]
    }

    /// Compares every `*.dxf` in a directory against the `*.digest.txt` captured next to it, plus the
    /// built-in EAB/SHX gates. Returns true when all match. This is the Phase 1/2 regression gate; it
    /// runs anywhere the bench binary runs, which matters because the XCTest suite cannot execute on
    /// Windows (see `dxfDigest`).
    static func checkGoldens(directory: String, write: Bool = false) throws -> Bool {
        let url = URL(fileURLWithPath: directory)
        let contents = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
        let fixtures = contents.filter { $0.pathExtension.lowercased() == "dxf" }.sorted { $0.path < $1.path }
        guard !fixtures.isEmpty else {
            // This failed in CI once because `*.dxf` is in .gitignore: the fixtures existed locally, the
            // commit silently skipped them, and the gate reported only "no .dxf fixtures found".
            let present = contents.map(\.lastPathComponent).sorted()
            print("no .dxf fixtures found in \(directory)")
            if present.isEmpty {
                print("  the directory is empty or does not exist")
            } else {
                print("  found instead: \(present.joined(separator: ", "))")
                if present.contains(where: { $0.hasSuffix(".digest.txt") }) {
                    print("  digest files without fixtures means they are missing from this checkout:")
                    print("  *.dxf is in .gitignore, so the fixtures need the exemption added there,")
                    print("  and must be committed with -text (see .gitattributes — EOL conversion would")
                    print("  rewrite the LF/CRLF fixtures and quietly drop that coverage).")
                }
            }
            return false
        }

        var failures = 0
        var checked = 0

        func compare(name: String, goldenURL: URL, body: () throws -> String) throws {
            checked += 1
            let bodyText = try body()
            let digest = Self.fnv(bodyText)
            if write {
                try (bodyText + "\nDIGEST: " + digest + "\n").write(to: goldenURL, atomically: true, encoding: .utf8)
                print("WROTE  \(name)  \(digest)")
                return
            }
            guard let expectedText = checkGoldensReadText(goldenURL),
                  let expectedDigest = checkGoldensDigestLine(expectedText) else {
                print("MISSING GOLDEN  \(name)  (expected \(goldenURL.path))")
                failures += 1
                return
            }
            if digest == expectedDigest {
                print("PASS  \(name)  \(digest)")
            } else {
                print("FAIL  \(name)  got \(digest), expected \(expectedDigest)")
                failures += 1
            }
        }

        for fixture in fixtures {
            try compare(
                name: fixture.lastPathComponent,
                goldenURL: fixture.deletingPathExtension().appendingPathExtension("digest.txt")
            ) { try dxfDigestBody(path: fixture.path) }
        }
        for gate in try builtinGateBodies(directory: directory) {
            let goldenURL = url.appendingPathComponent("\(gate.name).digest.txt")
            try compare(name: gate.name, goldenURL: goldenURL) { gate.body }
        }

        if !write {
            print(failures == 0 ? "goldens: all \(checked) matched" : "goldens: \(failures) of \(checked) FAILED")
        }
        return failures == 0
    }

    /// Extracts the hex digest from a golden file without depending on the file's line endings.
    static func checkGoldensDigestLine(_ text: String) -> String? {
        guard let range = text.range(of: "DIGEST: ") else { return nil }
        let rest = text[range.upperBound...]
        let digest = rest.prefix { !$0.isNewline && !$0.isWhitespace }
        return digest.isEmpty ? nil : String(digest)
    }

    /// Reads a golden file, reporting why it failed instead of collapsing to `nil`.
    static func checkGoldensReadText(_ url: URL) -> String? {
        do {
            return try String(contentsOf: url, encoding: .utf8)
        } catch {
            print("   cannot read \(url.path): \(error)")
            return nil
        }
    }

    /// Runs both pair parsers over the same file and reports whether they agree.
    /// This is the equivalence proof for the Phase 1 tokenizer swap; it works on any drawing.
    static func dxfCompareTokenizers(path: String) throws {
        guard FileManager.default.fileExists(atPath: path) else {
            print("skipped: no such file \(path)")
            return
        }
        let name = (path as NSString).lastPathComponent

        // Warm both paths first: the second run in a process otherwise looks faster purely because the
        // file is in the OS cache, which made 1–3 MB drawings look like a 1.0× speedup.
        _ = try DXFReader().readFile(at: path, mode: .byteScanner)
        _ = try DXFReader().readFile(at: path, mode: .legacyStrings)

        let startBytes = DispatchTime.now().uptimeNanoseconds
        let bytesReader = try DXFReader().readFile(at: path, mode: .byteScanner)
        let bytesTime = Double(DispatchTime.now().uptimeNanoseconds - startBytes) / 1e6

        let startLegacy = DispatchTime.now().uptimeNanoseconds
        let legacyReader = try DXFReader().readFile(at: path, mode: .legacyStrings)
        let legacyTime = Double(DispatchTime.now().uptimeNanoseconds - startLegacy) / 1e6

        let bytesFingerprint = bytesReader.pairsFingerprint()
        let legacyFingerprint = legacyReader.pairsFingerprint()
        let verdict = bytesFingerprint == legacyFingerprint ? "MATCH" : "MISMATCH"

        print(String(format: "%-36@ %@  pairs %d  byte-scanner %8.1f ms  legacy %8.1f ms  %5.1fx",
                     name as NSString, verdict as NSString, bytesReader.pairCount,
                     bytesTime, legacyTime, legacyTime / max(bytesTime, 0.0001)))
        if bytesFingerprint != legacyFingerprint {
            print("   byte-scanner fingerprint: \(bytesFingerprint)")
            print("   legacy fingerprint:       \(legacyFingerprint)")
        }
    }

    /// FNV-1a, 64-bit. Small, stable, and independent of Swift's `hashValue` (which is seeded per run).
    static func fnv(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x1000_0000_01b3
        }
        return String(hash, radix: 16)
    }

    /// Compile + runtime check of the Swift 6.4 features this branch depends on. Lives here (not only
    /// in the test target) because the test target needs the libdxfrw C module, and because CI can run
    /// this binary on macOS to prove the features work at our macOS 12 deployment floor.
    static func canary() -> Bool {
        let failures = Swift64FeatureCanary.run()
        if failures.isEmpty {
            print("Swift 6.4 feature canary: OK")
            return true
        }
        print("Swift 6.4 feature canary FAILED: \(failures.joined(separator: ", "))")
        return false
    }

    static func dxf(path: String) throws {
        guard FileManager.default.fileExists(atPath: path) else {
            print("skipped: no such file \(path)")
            return
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? nil
        print("DXF: \((path as NSString).lastPathComponent)  (\((size ?? 0) / 1024 / 1024) MB)")
        try measure("DXF tokenize+parse (DXFReader)") {
            _ = try DXFReader().readFile(at: path)
        }
        try measure("DXF full import (DXFImporter)") {
            _ = try DXFImporter.importDXF(filePath: path)
        }
    }

    static func shx(path: String) throws {
        guard FileManager.default.fileExists(atPath: path) else {
            print("skipped: no such file \(path)")
            return
        }
        print("SHX: \((path as NSString).lastPathComponent)")
        var font: SHXShapeFont?
        try measure("SHX parse") {
            font = try SHXShapeFont(url: URL(fileURLWithPath: path))
        }
        guard let font else { return }
        let sample = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
        measure("SHX render 62 glyphs x50") {
            var total = 0
            for _ in 0..<50 {
                total += font.renderText(sample, origin: Vector3(), height: 12.0).count
            }
            if total == 0 { fatalError("no primitives produced") }
        }
    }

    static func nurbs() {
        // Degree-3 spline, 12 control points — the shape the DXF importer produces for SPLINE entities.
        // Clamped uniform knot vector: a degree-p NURBS over n+1 control points needs n+p+2 knots
        // (here 11 + 3 + 2 = 16 -> four 0s, eight interior values, four 1s).
        let degree = 3
        let controlPoints = (0..<12).map { index in
            Vector3(x: Double(index), y: sin(Double(index) * 0.7) * 3.0, z: 0)
        }
        let interiorCount = controlPoints.count - degree - 1
        let knots: [Double] =
            [Double](repeating: 0, count: degree + 1)
            + (1...interiorCount).map { Double($0) / Double(interiorCount + 1) }
            + [Double](repeating: 1, count: degree + 1)
        let weights = [Double](repeating: 1.0, count: controlPoints.count)
        precondition(
            knots.count == controlPoints.count + degree + 1,
            "knot vector length \(knots.count) does not match the evaluator's requirement"
        )

        print("NURBS: degree 3, 12 control points")
        measure("NURBS evaluate 64 segments x2000", repeats: 3) {
            var points = 0
            for _ in 0..<2000 {
                points += NURBSEvaluator.evaluate(
                    degree: 3, knots: knots, controlPoints: controlPoints,
                    weights: weights, segments: 64
                ).count
            }
            if points == 0 { fatalError("no points produced") }
        }
        measure("NURBS evaluateAt 10k samples", repeats: 3) {
            var hits = 0
            for step in 0..<10_000 {
                let t = Double(step % 1000) / 1000.0
                if NURBSEvaluator.evaluateAt(
                    degree: 3, knots: knots, controlPoints: controlPoints,
                    weights: weights, at: t
                ) != nil { hits += 1 }
            }
            if hits == 0 { fatalError("no samples produced") }
        }
    }

    /// Tessellation-gather benchmark for the `gatherTessInputs` hotspot.
    ///
    /// Builds `count` line primitives spread over a 6000-wide world, builds
    /// the spatial grid exactly like regen does, then times the engine-free
    /// gather core. Two shapes: a culled viewport (the pan/zoom relaunch case
    /// that dominates Instruments) and the full extent (cold-start shape).
    /// Run with `-c release`: `ZephyrBench gather [count]`.
    static func gather(count: Int = 30_000) {
        print("Gather: \(count) line primitives")
        let geometry = GeometryManager()
        let cols = 200
        for i in 0..<count {
            let gx = Double(i % cols) * 30.0
            let gy = Double(i / cols) * 30.0
            _ = geometry.addLine(
                x1: Float(gx), y1: Float(gy),
                x2: Float(gx + 20.0), y2: Float(gy + 12.0),
                z: Double(i % 7),
                color: (UInt8(i % 251), UInt8((i * 3) % 251), 200, 255))
        }
        _ = geometry.getPrimitivesForRendering()
        geometry.buildSpatialGridIfNeeded()
        let rows = Double(count / cols + 1) * 30.0
        let full = (minX: -100.0, minY: -100.0,
                    maxX: Double(cols) * 30.0 + 100.0, maxY: rows + 100.0)
        // Viewport-sized slice (~10% of the drawing): the relaunch shape.
        let view = (minX: 1500.0, minY: 300.0, maxX: 2100.0, maxY: 750.0)

        var culled = 0
        measure("gather culled viewport", repeats: 5) {
            let result = geometry.gatherTessInputs(
                region: view, useLightDisplayPalette: false,
                viewportBackground: (0, 0, 0, 255))
            culled = result.inputs.count
            if culled == 0 { fatalError("nothing gathered") }
        }
        var all = 0
        measure("gather full extent", repeats: 3) {
            let result = geometry.gatherTessInputs(
                region: full, useLightDisplayPalette: false,
                viewportBackground: (0, 0, 0, 255))
            all = result.inputs.count
            if all == 0 { fatalError("nothing gathered") }
        }
        print("gathered: culled \(culled) / full \(all) of \(count)")
    }

    /// Spline tessellation benchmark for the decomposition cache.
    /// 200 distinct degree-3 splines (~37 control points each, the
    /// block-spline shape from the reference census) through three
    /// arms: uncached world tessellation, cold local-space (fills the
    /// cache), and hot local-space (all hits). The hot arm measures
    /// the per-regen steady state; cold vs hot is the cache dividend.
    /// Run with `-c release`: `ZephyrBench spline-tess`.
    static func splineTess() {
        print("Spline tessellation: 200 degree-3 splines, 37 control points each")
        let degree = 3
        let count = 37
        var splines: [(knots: [Double], points: [Vector3], weights: [Double])] = []
        splines.reserveCapacity(200)
        for s in 0..<200 {
            var seed = UInt64(s + 1)
            func next() -> Double {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                return Double(seed >> 33) / Double(1 << 31)
            }
            let pts = (0..<count).map { i in
                Vector3(x: Double(i) * 2.0 + next() * 4.0,
                        y: sin(Double(i) * 0.7 + Double(s)) * 10.0,
                        z: next() - 0.5)
            }
            let interior = (1...(count - degree - 1)).map { Double($0) / Double(count - degree) }
            let knots = [Double](repeating: 0, count: degree + 1)
                + interior + [Double](repeating: 1, count: degree + 1)
            splines.append((knots, pts, Array(repeating: 1.0, count: count)))
        }
        let c = cos(0.35), sn = sin(0.35)
        let t = Transform3D(raw: [2.0 * c, -1.0 * sn, 0, 1000,
                                 2.0 * sn, 1.0 * c, 0, -500,
                                 0, 0, 1.5, 25,
                                 0, 0, 0, 1])
        let context = CurveScreenTessellationContext(
            pixelsPerUnit: 2.0, band: 1, designZoom: 4.0, viewport: nil)
        var worldCounts: [Int] = []
        _ = CurveScreenTessellation.takeDecompositionCount()
        _ = CurveScreenTessellation.takeDecompositionCacheHits()
        measure("tessellate world, uncached", repeats: 3) {
            worldCounts = splines.map { sp in
                CurveScreenTessellation.tessellateSpline(
                    degree: degree, knots: sp.knots,
                    controlPoints: sp.points.map(t.transformPoint),
                    weights: sp.weights, context: context).points.count
            }
            if worldCounts.contains(0) { fatalError("empty tessellation") }
        }
        print("world arm: misses=\(CurveScreenTessellation.takeDecompositionCount()) hits=\(CurveScreenTessellation.takeDecompositionCacheHits())")
        let cache = SplineDecompositionCache()
        var coldCounts: [Int] = []
        _ = CurveScreenTessellation.takeDecompositionCount()
        _ = CurveScreenTessellation.takeDecompositionCacheHits()
        measure("tessellate local, cold cache", repeats: 1) {
            coldCounts = splines.map { sp in
                CurveScreenTessellation.tessellateSplineTransformed(
                    degree: degree, knots: sp.knots,
                    localControlPoints: sp.points, transform: t,
                    weights: sp.weights, context: context,
                    decompositionCache: cache).points.count
            }
            if coldCounts.contains(0) { fatalError("empty tessellation") }
        }
        print("cold arm: misses=\(CurveScreenTessellation.takeDecompositionCount()) hits=\(CurveScreenTessellation.takeDecompositionCacheHits())")
        var hotCounts: [Int] = []
        _ = CurveScreenTessellation.takeDecompositionCount()
        _ = CurveScreenTessellation.takeDecompositionCacheHits()
        measure("tessellate local, hot cache", repeats: 5) {
            hotCounts = splines.map { sp in
                CurveScreenTessellation.tessellateSplineTransformed(
                    degree: degree, knots: sp.knots,
                    localControlPoints: sp.points, transform: t,
                    weights: sp.weights, context: context,
                    decompositionCache: cache).points.count
            }
            if hotCounts.contains(0) { fatalError("empty tessellation") }
        }
        print("hot arm: misses=\(CurveScreenTessellation.takeDecompositionCount()) hits=\(CurveScreenTessellation.takeDecompositionCacheHits())")
        guard worldCounts == coldCounts, coldCounts == hotCounts else {
            fatalError("cached/local paths disagree with the world reference")
        }
        print("tessellated \(splines.count) splines, \(worldCounts.reduce(0, +)) points total (all arms agree)")
    }
}

// MARK: - Entry point

@main
struct ZephyrBench {
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        let toolchain = "\(ProcessInfo.processInfo.environment["SWIFT_VERSION"] ?? "swift")"
        _ = toolchain

        print("=== Zephyr perf harness ===")
        print("host: \(ProcessInfo.processInfo.operatingSystemVersionString)")
        print("build: \(isOptimized ? "optimized" : "DEBUG (-Onone) — run with -c release for meaningful numbers")")
        print("")

        guard !arguments.isEmpty else {
            print("usage: ZephyrBench [canary] [kernel] [dxf <file>] [shx <file>] [nurbs] [gather [count]] [spline-tess] [dxf-digest <file>] [dxf-compare <file>] [dxf-goldens <dir>] [dxf-goldens-write <dir>] [dwg-digest <file>] [dwg-backend [oda|native]] [eab-scalars] [eab-roundtrip] [lisp [--eval EXPR]... [file.lsp]...] [all <dxf> <shx>]")
            return
        }

        func run(_ name: String, _ body: () throws -> Void) {
            do { try body() } catch { print("\(name) failed: \(error)") }
            print("")
        }

        var index = 0
        var canaryFailed = false
        var goldensFailed = false
        while index < arguments.count {
            switch arguments[index] {
            case "canary":
                run("canary") { if !Cases.canary() { canaryFailed = true } }
            case "dxf":
                index += 1
                let path = index < arguments.count ? arguments[index] : ""
                run("dxf") { try Cases.dxf(path: path) }
            case "shx":
                index += 1
                let path = index < arguments.count ? arguments[index] : ""
                run("shx") { try Cases.shx(path: path) }
            case "nurbs":
                run("nurbs") { Cases.nurbs() }
            case "spline-tess":
                run("spline-tess") { Cases.splineTess() }
            case "gather":
                var count = 30_000
                if index + 1 < arguments.count, let parsed = Int(arguments[index + 1]) {
                    count = parsed
                    index += 1
                }
                run("gather") { Cases.gather(count: count) }
            case "kernel":
                run("kernel") { Cases.kernel() }
            case "trim-debug":
                index += 1
                let path = index < arguments.count ? arguments[index] : ""
                run("trim-debug") { try Cases.trimDxfDebug(path: path) }
            case "trim-eab":
                index += 1
                let path = index < arguments.count ? arguments[index] : ""
                var click: Vector3? = nil
                if index + 3 < arguments.count, arguments[index + 1] == "click",
                   let cx = Double(arguments[index + 2]), let cy = Double(arguments[index + 3]) {
                    click = Vector3(x: cx, y: cy, z: 0)
                    index += 3
                }
                run("trim-eab") { try Cases.trimEabDebug(path: path, click: click) }
            case "dxf-digest":
                index += 1
                let path = index < arguments.count ? arguments[index] : ""
                run("dxf-digest") { _ = try Cases.dxfDigest(path: path) }
            case "value-parse":
                index += 1
                let path = index < arguments.count ? arguments[index] : ""
                run("value-parse") { Cases.valueParseBenchmark(path: path) }
            case "dxf-profile":
                index += 1
                let path = index < arguments.count ? arguments[index] : ""
                run("dxf-profile") {
                    let result = try DXFImporter.importDXFViews(filePath: path)
                    print("entities: \(result.entities.count)")
                }
            case "dxf-compare":
                index += 1
                let path = index < arguments.count ? arguments[index] : ""
                run("dxf-compare") { try Cases.dxfCompareTokenizers(path: path) }
            case "dwg-digest":
                index += 1
                let path = index < arguments.count ? arguments[index] : ""
                run("dwg-digest") { _ = try Cases.dwgDigest(path: path) }
            case "dwg-entity":
                index += 1
                let path = index < arguments.count ? arguments[index] : ""
                index += 1
                let handle = index < arguments.count ? arguments[index] : ""
                run("dwg-entity") { try Cases.dwgEntity(path: path, handle: handle) }
            case "dwg-owned":
                index += 1
                let path = index < arguments.count ? arguments[index] : ""
                index += 1
                let handles = index < arguments.count ? arguments[index] : ""
                run("dwg-owned") { try Cases.dwgOwned(path: path, handles: handles) }
            case "dwg-backend":
                if index + 1 < arguments.count,
                   let backend = DWGBackend(rawValue: arguments[index + 1]) {
                    index += 1
                    DWGBackend.current = backend
                }
                run("dwg-backend") { print("dwg-backend: \(DWGBackend.current.rawValue)") }
            case "dxf-goldens":
                index += 1
                let directory = index < arguments.count ? arguments[index] : "Tools/bench/golden"
                run("dxf-goldens") { if try !Cases.checkGoldens(directory: directory) { goldensFailed = true } }
            case "dxf-goldens-write":
                index += 1
                let directory = index < arguments.count ? arguments[index] : "Tools/bench/golden"
                run("dxf-goldens-write") { _ = try Cases.checkGoldens(directory: directory, write: true) }
            case "eab-scalars":
                run("eab-scalars") { print(Cases.eabScalarsDigest()) }
            case "eab-roundtrip":
                run("eab-roundtrip") { try print(Cases.eabRoundtripDigest()) }
            case "shx-render":
                index += 1
                let path = index < arguments.count ? arguments[index] : ""
                run("shx-render") { try print(Cases.shxRenderDigest(path: path)) }
            case "all":
                let dxf = index + 1 < arguments.count ? arguments[index + 1] : ""
                let shx = index + 2 < arguments.count ? arguments[index + 2] : ""
                index += 2
                run("dxf") { try Cases.dxf(path: dxf) }
                run("shx") { try Cases.shx(path: shx) }
                run("nurbs") { Cases.nurbs() }
            case "lisp":
                // Consumes the rest of argv: [--eval EXPR]... [file.lsp]...
                let rest = Array(arguments.suffix(from: min(index + 1, arguments.count)))
                index = arguments.count - 1
                run("lisp") {
                    // Unchecked box: the semaphore wait/signal pair orders the
                    // write before the read, so the handoff is sound.
                    final class ErrorBox: @unchecked Sendable {
                        var error: Error?
                    }
                    let semaphore = DispatchSemaphore(value: 0)
                    let box = ErrorBox()
                    // Detached on purpose: main() is MainActor-isolated, so a
                    // plain Task would inherit MainActor and deadlock against
                    // the wait below. Detached tasks run on the global pool.
                    Task.detached {
                        do { try await LispRepl.run(arguments: rest) } catch {
                            box.error = error
                        }
                        semaphore.signal()
                    }
                    semaphore.wait()
                    if let thrown = box.error { throw thrown }
                }
            default:
                print("unknown case '\(arguments[index])'")
            }
            index += 1
        }

        if canaryFailed || goldensFailed { exit(1) }
    }

    /// `swift build -c release` defines NDEBUG via `-O`; Swift exposes no direct test for `-O`.
    static var isOptimized: Bool {
        #if DEBUG
        return false
        #else
        return true
        #endif
    }
}
