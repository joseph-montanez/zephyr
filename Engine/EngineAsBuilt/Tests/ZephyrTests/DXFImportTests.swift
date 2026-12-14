import XCTest
@testable import ZephyrCore

// Large-file design note:
// This suite is intentionally queued for separation into independent
// XCTestCase types (not extensions), grouped by import behavior. Shared DXF
// construction should move to a focused fixture factory. See
// Documentation/LargeFileRefactoring.md.

@MainActor
final class DXFImportTests: XCTestCase {

    @MainActor
    func testImportTableAsNativeTableAndExport() throws {
        let tableDXF = """
        0
        SECTION
          2
        HEADER
          9
        $ACADVER
          1
        AC1024
          0
        ENDSEC
          0
        SECTION
          2
        TABLES
          0
        TABLE
          2
        LAYER
         70
             1
          0
        LAYER
          2
        0
         70
             0
         62
             7
          6
        CONTINUOUS
          0
        ENDTAB
          0
        ENDSEC
          0
        SECTION
          2
        BLOCKS
          0
        BLOCK
          8
        0
          2
        *T1
         70
             1
         10
        0.0
         20
        0.0
         30
        0.0
          3
        *T1
          1

          0
        LINE
          8
        0
         10
        0.0
         20
        0.0
         11
        40.0
         21
        0.0
          0
        LINE
          8
        0
         10
        40.0
         20
        0.0
         11
        40.0
         21
        20.0
          0
        LINE
          8
        0
         10
        40.0
         20
        20.0
         11
        0.0
         21
        20.0
          0
        LINE
          8
        0
         10
        0.0
         20
        20.0
         11
        0.0
         21
        0.0
          0
        LINE
          8
        0
         10
        20.0
         20
        0.0
         11
        20.0
         21
        20.0
          0
        TEXT
          8
        0
         10
        5.0
         20
        7.0
         40
        2.5
          1
        ROOM
          7
        STANDARD
          0
        TEXT
          8
        0
         10
        25.0
         20
        7.0
         40
        2.5
          1
        AREA
          7
        STANDARD
          0
        ENDBLK
          0
        ENDSEC
          0
        SECTION
          2
        ENTITIES
          0
        ACAD_TABLE
          5
        10
        100
        AcDbEntity
          8
        0
        100
        AcDbBlockReference
          2
        *T1
         10
        100.0
         20
        200.0
         30
        0.0
        100
        AcDbTable
        280
             0
         11
        1.0
         21
        0.0
         31
        0.0
         91
             2
         92
             2
          0
        ENDSEC
          0
        EOF
        """

        let dxfURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("table_\(UUID().uuidString).dxf")
        let eabURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("table_\(UUID().uuidString).eab")
        let pdfURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("table_\(UUID().uuidString).pdf")
        defer {
            try? FileManager.default.removeItem(at: dxfURL)
            try? FileManager.default.removeItem(at: eabURL)
            try? FileManager.default.removeItem(at: pdfURL)
        }
        try tableDXF.write(to: dxfURL, atomically: true, encoding: .utf8)

        let imported = try DXFImporter.importDXF(filePath: dxfURL.path)
        // The anonymous *T1 block (the table's drawn geometry in the DXF)
        // still imports as a block definition...
        let tableBlock = try XCTUnwrap(imported.blocks.first { $0.name == "*T1" })
        XCTAssertGreaterThanOrEqual(tableBlock.geometry.count, 7)
        // ...but ACAD_TABLE itself now imports as a native .table entity
        // (91/92 give a 2x2 grid), not as an instance of that block.
        XCTAssertEqual(imported.entities.count, 1)
        let tableEntity = try XCTUnwrap(imported.entities.first)
        XCTAssertNil(tableEntity.blockID)
        let tablePrims = try XCTUnwrap(tableEntity.localGeometry)
        XCTAssertEqual(tablePrims.count, 1)
        guard case .table(let data, let origin, _) = try XCTUnwrap(tablePrims.first) else {
            return XCTFail("ACAD_TABLE should import as a native table, got \(tablePrims)")
        }
        XCTAssertEqual(data.rows.count, 2)
        XCTAssertEqual(data.columns.count, 2)
        XCTAssertEqual(origin.x, 100, accuracy: 1e-9)
        XCTAssertEqual(origin.y, -200, accuracy: 1e-9)

        let doc = CADDocument()
        doc.importLayersBlocksEntities(
            layers: imported.layers,
            blocks: imported.blocks,
            entities: imported.entities)
        XCTAssertEqual(doc.resolvedGeometry(for: tableEntity)?.count, 1)

        try EABWriter.write(document: doc, to: eabURL)
        // write(document:) stores a V7 view archive, so read it back as
        // views (readDocument only parses legacy V6 single documents).
        let savedViews = try EABReader.readViews(from: eabURL)
        let savedDoc = try XCTUnwrap(savedViews.first).document
        let savedBlocks = savedDoc.allBlocks
        let savedEntities = savedDoc.allEntities
        let savedTable = try XCTUnwrap(savedBlocks.first { $0.name == "*T1" })
        XCTAssertEqual(savedTable.geometry.count, tableBlock.geometry.count)
        XCTAssertTrue(savedEntities.contains { entity in
            (entity.localGeometry ?? []).contains {
                if case .table = $0 { return true }; return false
            }
        }, "EAB roundtrip should preserve the native table entity")

        try PDFExporter.export(document: doc, to: pdfURL)
        let pdfData = try Data(contentsOf: pdfURL)
        XCTAssertGreaterThan(pdfData.count, 500)
        XCTAssertEqual(
            String(decoding: pdfData.prefix(8), as: UTF8.self),
            "%PDF-1.7")
    }

    func testImportMinimalDXF() throws {
        // No test_minimal.dxf fixture was ever committed; keep the minimal
        // file (LINE, CIRCLE, ARC, closed LWPOLYLINE) inline like the rest
        // of this suite.
        let dxf = """
        0
        SECTION
          2
        ENTITIES
          0
        LINE
          8
        0
         10
        0.0
         20
        0.0
         11
        10.0
         21
        10.0
          0
        CIRCLE
          8
        0
         10
        5.0
         20
        5.0
         40
        2.5
          0
        ARC
          8
        0
         10
        5.0
         20
        5.0
         40
        3.0
         50
        0.0
         51
        90.0
          0
        LWPOLYLINE
          8
        0
         90
        4
         70
        1
         10
        0.0
         20
        0.0
         10
        10.0
         20
        0.0
         10
        10.0
         20
        10.0
         10
        0.0
         20
        10.0
          0
        ENDSEC
          0
        EOF
        """
        let doc = try importDXFString(dxf)

        // Should have at least the "0" layer
        XCTAssertGreaterThanOrEqual(doc.allLayers.count, 1)
        XCTAssertTrue(doc.allLayers.contains(where: { $0.name == "0" }))

        // Should have entities
        let entities = doc.allEntities
        XCTAssertEqual(entities.count, 4, "Expected 4 entities: LINE, CIRCLE, ARC, LWPOLYLINE")

        // Verify entity types by checking primitives
        var lineCount = 0
        var circleCount = 0
        var arcCount = 0
        var polyCount = 0

        for entity in entities {
            guard let geom = doc.resolvedGeometry(for: entity) else { continue }
            for prim in geom {
                switch prim {
                case .line:    lineCount += 1
                case .circle:  circleCount += 1
                case .arc:     arcCount += 1
                case .polyline(let path, _): if path.isClosed { polyCount += 1 }
                default: break
                }
            }
        }

        XCTAssertEqual(lineCount, 1, "Expected 1 LINE")
        XCTAssertEqual(circleCount, 1, "Expected 1 CIRCLE")
        XCTAssertEqual(arcCount, 1, "Expected 1 ARC")
        XCTAssertEqual(polyCount, 1, "Expected 1 closed LWPOLYLINE")
    }

    func testImportEmptyDXF() throws {
        // Create a minimal valid DXF with no entities
        let emptyDXF = """
        0
        SECTION
          2
        ENTITIES
          0
        ENDSEC
          0
        EOF
        """

        let tmpFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("empty_\(UUID().uuidString).dxf")
        try emptyDXF.write(to: tmpFile, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: tmpFile) }

        let doc = CADDocument()
        try doc.importDXF(url: tmpFile)

        // Should still have "0" layer
        XCTAssertTrue(doc.allLayers.contains(where: { $0.name == "0" }))
        // No entities
        XCTAssertEqual(doc.allEntities.count, 0)
    }

    func testImportDXFWithBlocks() throws {
        // DXF with a block definition and an insert
        let blockDXF = """
        0
        SECTION
          2
        BLOCKS
          0
        BLOCK
          8
        0
          2
        TestBlock
         70
        0
         10
        0.0
         20
        0.0
         30
        0.0
          0
        LINE
          8
        0
         10
        0.0
         20
        0.0
         30
        0.0
         11
        10.0
         21
        10.0
         31
        0.0
          0
        ENDBLK
          0
        ENDSEC
          0
        SECTION
          2
        ENTITIES
          0
        INSERT
          8
        0
          2
        TestBlock
         10
        50.0
         20
        50.0
         30
        0.0
         41
        1.0
         42
        1.0
         43
        1.0
         50
        0.0
          0
        ENDSEC
          0
        EOF
        """

        let tmpFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("block_\(UUID().uuidString).dxf")
        try blockDXF.write(to: tmpFile, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: tmpFile) }

        let doc = CADDocument()
        try doc.importDXF(url: tmpFile)

        // Should have one block definition
        let blocks = doc.allBlocks
        XCTAssertEqual(blocks.count, 1, "Expected 1 block definition")
        XCTAssertTrue(blocks.contains(where: { $0.name == "TestBlock" }))

        // The TestBlock should have line geometry
        if let block = blocks.first(where: { $0.name == "TestBlock" }) {
            XCTAssertFalse(block.geometry.isEmpty, "Block should have geometry")
        }

        // Should have one INSERT entity
        let entities = doc.allEntities
        XCTAssertEqual(entities.count, 1, "Expected 1 INSERT entity")

        // The INSERT entity should reference the block
        if let entity = entities.first {
            XCTAssertNotNil(entity.blockID, "INSERT entity should reference a block")
        }
    }

    // MARK: - Helpers

    private func findTestFile(_ name: String) -> String {
        // Search from current directory upward
        var dir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
        while dir.path != "/" {
            let candidate = dir.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: candidate.path) {
                return candidate.path
            }
            // Also check the Engine/Zephyr directory
            let altCandidate = dir.appendingPathComponent("Engine/Zephyr/\(name)")
            if FileManager.default.fileExists(atPath: altCandidate.path) {
                return altCandidate.path
            }
            dir = dir.deletingLastPathComponent()
        }
        // Fallback: look in the build working directory
        return name
    }

    private func importDXFString(_ dxf: String) throws -> CADDocument {
        let tmpFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("test_\(UUID().uuidString).dxf")
        try dxf.write(to: tmpFile, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: tmpFile) }
        let doc = CADDocument()
        try doc.importDXF(url: tmpFile)
        return doc
    }

    // MARK: - Layers & Colors

    func testImportDXFWithLayers() throws {
        let dxf = """
        0
        SECTION
          2
        TABLES
          0
        TABLE
          2
        LAYER
          0
        LAYER
          2
        Walls
         70
        0
         62
        7
          0
        LAYER
          2
        Electrical
         70
        0
         62
        1
          0
        LAYER
          2
        Hidden
         70
        0
         62
        8
          0
        ENDTAB
          0
        ENDSEC
          0
        SECTION
          2
        ENTITIES
          0
        LINE
          8
        Walls
         10
        0.0
         20
        0.0
         30
        0.0
         11
        100.0
         21
        0.0
         31
        0.0
          0
        CIRCLE
          8
        Electrical
         10
        50.0
         20
        50.0
         30
        0.0
         40
        10.0
          0
        ENDSEC
          0
        EOF
        """

        let doc = try importDXFString(dxf)

        let layers = doc.allLayers
        XCTAssertGreaterThanOrEqual(layers.count, 3, "Expected at least 3 layers (Walls, Electrical, Hidden + default 0)")
        XCTAssertTrue(layers.contains(where: { $0.name == "Walls" }))
        XCTAssertTrue(layers.contains(where: { $0.name == "Electrical" }))
        XCTAssertTrue(layers.contains(where: { $0.name == "Hidden" }))
        XCTAssertTrue(layers.contains(where: { $0.name == "0" }))

        let entities = doc.allEntities
        XCTAssertEqual(entities.count, 2)
    }

    func testImportDXFWithLayerTransparency() throws {
        let dxf = """
        0
        SECTION
          2
        TABLES
          0
        TABLE
          2
        LAYER
          0
        LAYER
          2
        TransLayer
         70
        0
         62
        7
        1001
        Acad
        1070
        0
        1001
        AcCmTransparency
        1071
        33554470
          0
        ENDTAB
          0
        ENDSEC
          0
        EOF
        """

        let doc = try importDXFString(dxf)
        let layers = doc.allLayers
        guard let layer = layers.first(where: { $0.name == "TransLayer" }) else {
            XCTFail("Expected layer TransLayer to exist")
            return
        }
        XCTAssertEqual(layer.opacity, 0.15, accuracy: 0.01, "Expected 0.15 opacity for 85% transparent layer")
    }

    // MARK: - Spline

    func testImportDXFWithSpline() throws {
        let dxf = """
        0
        SECTION
          2
        ENTITIES
          0
        SPLINE
          8
        0
         70
        4
         71
        3
         72
        5
         73
        4
         40
        0.0
         40
        0.0
         40
        0.0
         40
        100.0
         40
        100.0
         10
        0.0
         20
        0.0
         30
        0.0
         10
        33.0
         20
        50.0
         30
        0.0
         10
        66.0
         20
        0.0
         30
        0.0
         10
        100.0
         20
        50.0
         30
        0.0
          0
        ENDSEC
          0
        EOF
        """

        let doc = try importDXFString(dxf)
        let entities = doc.allEntities
        XCTAssertEqual(entities.count, 1, "Expected 1 SPLINE entity")

        if let entity = entities.first, let geom = doc.resolvedGeometry(for: entity) {
            // Spline fit points should produce line segments
            XCTAssertGreaterThan(geom.count, 0, "Spline should produce geometry")
        }
    }

    // MARK: - Text / MText

    func testImportDXFWithText() throws {
        let dxf = """
        0
        SECTION
          2
        ENTITIES
          0
        TEXT
          8
        0
         10
        10.0
         20
        20.0
         30
        0.0
         40
        5.0
          1
        Hello World
          0
        MTEXT
          8
        0
         10
        10.0
         20
        40.0
         30
        0.0
         40
        5.0
          1
        Multi Line\\PText
          0
        ENDSEC
          0
        EOF
        """

        let doc = try importDXFString(dxf)
        let entities = doc.allEntities
        XCTAssertEqual(entities.count, 2, "Expected 2 text entities")

        // Verify xdata was set
        var textCount = 0
        for entity in entities {
            if let txt = entity.xdata["dxf.text"], case .string(let s) = txt {
                XCTAssertFalse(s.isEmpty)
                textCount += 1
            }
        }
        XCTAssertEqual(textCount, 2, "Both TEXT and MTEXT should have dxf.text xdata")
    }

    /// DXF TEXT group 41 (relative X scale) defaults to 1.0 and group 51
    /// (oblique) to 0 when absent - they do NOT inherit the text style's
    /// width factor/oblique. The DWG behind this test ("Vivienda
    /// Unifamiliar 2.dwg", handles 37BF9/37C78) has style R80-50 with
    /// width factor 1.3, but its TEXT entities carry no group 41 and were
    /// authored to fit their box/table cell at factor 1.0; inheriting 1.3
    /// rendered them ~30% too wide.
    func testTextWithoutWidthFactorGroupUsesDXFDefaultNotStyle() throws {
        let dxf = """
        0
        SECTION
          2
        TABLES
          0
        TABLE
          2
        STYLE
          0
        STYLE
          2
        R80-50
         70
        0
         40
        0.08
         41
        1.3
         50
        0.0
         71
        0
         42
        0.08
          3
        romans.shx
          0
        ENDTAB
          0
        ENDSEC
          0
        SECTION
          2
        ENTITIES
          0
        TEXT
          8
        punto2
          7
        R80-50
         10
        62.40228635911268
         20
        36.67475412099996
         30
        0.0
         40
        0.0926476727069243
          1
        -  TODOS LOS MATERIALES, TUBERIAS Y ACCESORIOS A UTILIZARSE EN LAS REDES DE
          0
        TEXT
          8
        TEXTO 0.3
          7
        R80-50
         10
        62.56493502429745
         20
        32.54821891416277
         30
        0.0
         40
        0.1111772072483092
         41
        1.25
         51
        10.0
          1
        SIMBOLO
         72
        4
         11
        63.00832031510916
         21
        32.60380751778692
         31
        0.0
          0
        ENDSEC
          0
        EOF
        """

        let doc = try importDXFString(dxf)
        func entity(forText needle: String) -> CADEntity? {
            doc.allEntities.first { entity in
                if case .string(let s) = entity.xdata["dxf.text"] { return s.contains(needle) }
                return false
            }
        }

        let plain = try XCTUnwrap(entity(forText: "TODOS LOS MATERIALES"))
        XCTAssertEqual(plain.xdata["dxf.textWidthScale"], .double(1.0))
        XCTAssertEqual(plain.xdata["dxf.textWidthScaleOverride"], .int(1),
                       "Absent group 41 must be authoritative 1.0, not style factor 1.3")
        XCTAssertEqual(plain.xdata["dxf.textOblique"], .double(0.0))
        XCTAssertEqual(plain.xdata["dxf.textObliqueOverride"], .int(1))

        let explicit = try XCTUnwrap(entity(forText: "SIMBOLO"))
        XCTAssertEqual(explicit.xdata["dxf.textWidthScale"], .double(1.25))
        XCTAssertEqual(explicit.xdata["dxf.textWidthScaleOverride"], .int(1))
        XCTAssertEqual(explicit.xdata["dxf.textOblique"], .double(10.0))
        XCTAssertEqual(explicit.xdata["dxf.textObliqueOverride"], .int(1))
        // Middle justification anchors on the group-11 alignment point.
        XCTAssertEqual(explicit.transform.position.x, 63.00832031510916, accuracy: 1e-9)
        XCTAssertEqual(explicit.transform.position.y, -32.60380751778692, accuracy: 1e-9)
        XCTAssertNil(explicit.xdata["dxf.textFitWidth"])
    }

    /// Group-1 leading/trailing spaces are significant text content, not
    /// padding: the reader must preserve them. Handle 37BFD of "Vivienda
    /// Unifamiliar 2.dwg" (" -  SE UTILIZARA ...") aligns its dash with the
    /// sibling lines via a leading space; trimming it shifted the dash a
    /// full space advance left of the column versus AutoCAD / Open CAD
    /// Studio. (One extra indent space below: Swift strips the literal
    /// indentation, leaving a real leading space on the group-1 line.)
    func testTextLeadingAndTrailingSpacesPreservedFromGroupOne() throws {
        let dxf = """
        0
        SECTION
          2
        TABLES
          0
        TABLE
          2
        STYLE
          0
        STYLE
          2
        R80-50
         40
        0.08
         41
        1.3
          3
        romans.shx
          0
        ENDTAB
          0
        ENDSEC
          0
        SECTION
          2
        ENTITIES
          0
        TEXT
          8
        punto2
          7
        R80-50
         10
        62.30792953282248
         20
        35.16466240493877
         30
        0.0
         40
        0.0926476727069243
          1
         -  SE UTILIZARA 
          0
        ENDSEC
          0
        EOF
        """

        let doc = try importDXFString(dxf)
        let entity = try XCTUnwrap(doc.allEntities.first { entity in
            if case .string(let s) = entity.xdata["dxf.text"] { return s.contains("SE UTILIZARA") }
            return false
        })
        guard case .string(let stored) = entity.xdata["dxf.text"] else {
            XCTFail("imported TEXT must carry dxf.text xdata")
            return
        }
        XCTAssertTrue(stored.hasPrefix(" "), "leading space is content, not padding")
        XCTAssertTrue(stored.hasSuffix(" "), "trailing space is content, not padding")
        guard case .text(_, let text, let height, _, let style, let alignH, let alignV, _, _) =
            try XCTUnwrap(entity.localGeometry?.first) else {
            XCTFail("imported TEXT must produce a text primitive")
            return
        }
        let ctx = doc.textBoundsContext(for: entity)
        let box = try XCTUnwrap(CADTextMeasurement.measuredBounds(
            text: text, style: style, height: height,
            alignH: alignH, alignV: alignV, mtextWidth: nil, context: ctx))
        // romans space = 21/21 * height * 1.3 = 0.1204: the dash ink must
        // start a full space advance right of the insertion point (a
        // trimmed space would read ~0.023, the dash bearing alone).
        XCTAssertGreaterThan(box.minX, 0.10)
        XCTAssertLessThan(box.minX, 0.16)
    }

    /// Block TEXT from "Vivienda Unifamiliar 2.dwg" (handles 37BFD/37C78,
    /// style R80-50 = romans.shx): the block bounding box must match the
    /// rendered SHX ink, not the 0.6-height-per-character estimate. 37BFD
    /// (left, no group 41) advances 1550 SHX units = 6.8383 world units from
    /// its insertion point; the estimate reports 4.56, which clips
    /// selection, hit-testing, and the properties panel.
    func testBlockTextBoundsMatchRenderedSHXInk() throws {
        let h = 0.0926476727069243
        let dxf = """
        0
        SECTION
          2
        TABLES
          0
        TABLE
          2
        STYLE
          0
        STYLE
          2
        R80-50
         70
        0
         40
        0.08
         41
        1.3
         50
        0.0
         71
        0
         42
        0.08
          3
        romans.shx
          0
        ENDTAB
          0
        ENDSEC
          0
        SECTION
          2
        BLOCKS
          0
        BLOCK
          8
        0
          2
        SPECBOX
         70
        0
         10
        0.0
         20
        0.0
         30
        0.0
          0
        TEXT
          8
        punto2
         10
        62.30792953282248
         20
        35.16466240493877
         30
        0.0
         40
        0.0926476727069243
          1
        -  SE UTILIZARA  PEGAMENTO ESPECIAL PARA C PVC. CON AISLAMIENTO TERMICO APROPIADO.
          7
        R80-50
          0
        TEXT
          8
        TEXTO 0.3
         10
        63.80861987457691
         20
        31.7859757666741
         30
        0.0
         40
        0.0926476727069243
          1
        TUBERIA DE AGUA CALIENTE
          7
        R80-50
         72
        4
         11
        64.79244992284568
         21
        31.83229960302756
         31
        0.0
          0
        ENDBLK
          0
        ENDSEC
          0
        SECTION
          2
        ENTITIES
          0
        INSERT
          8
        0
          2
        SPECBOX
         10
        0.0
         20
        0.0
         30
        0.0
          0
        ENDSEC
          0
        EOF
        """

        let doc = try importDXFString(dxf)
        let block = try XCTUnwrap(doc.allBlocks.first { $0.name == "SPECBOX" })
        let box = block.localBoundingBox

        // 37BFD: romans advance sum is 1550 SHX units at cap height 21.
        let expectedAdvance = 1550.0 / 21.0 * h
        XCTAssertEqual(expectedAdvance, 6.8383, accuracy: 0.001)
        let width = box.max.x - box.min.x
        XCTAssertEqual(width, expectedAdvance, accuracy: 0.1,
                       "Block box must span the SHX pen advance, not the 0.6 estimate (4.56)")
        // Left-aligned ink starts at the insertion point (plus a small
        // left side bearing), and must stay inside the spec box (right
        // edge x=69.2814 in the real file).
        XCTAssertGreaterThanOrEqual(box.min.x, 62.30792953282248 - 0.01)
        XCTAssertLessThanOrEqual(box.min.x, 62.30792953282248 + 0.1)
        XCTAssertGreaterThan(box.max.x, 69.0)
        XCTAssertLessThanOrEqual(box.max.x, 69.2814)
    }

    /// Fit (72=5) and Aligned (72=3) TEXT spans the two definition points:
    /// the importer must keep the span (group 10 -> group 11 distance) and
    /// place the entity at the FIRST point so renderers can scale the
    /// string to land exactly on the second point.
    func testFitAndAlignedTextImportStoresSpanFromFirstPoint() throws {
        let dxf = """
        0
        SECTION
          2
        ENTITIES
          0
        TEXT
          8
        0
         10
        0.0
         20
        10.0
         30
        0.0
         40
        2.5
          1
        FITME
         72
        5
         11
        10.0
         21
        10.0
         31
        0.0
          0
        TEXT
          8
        0
         10
        0.0
         20
        20.0
         30
        0.0
         40
        2.5
          1
        ALIGNME
         72
        3
         11
        6.0
         21
        20.0
         31
        0.0
          0
        ENDSEC
          0
        EOF
        """

        let doc = try importDXFString(dxf)
        func entity(forText needle: String) -> CADEntity? {
            doc.allEntities.first { entity in
                if case .string(let s) = entity.xdata["dxf.text"] { return s == needle }
                return false
            }
        }

        let fit = try XCTUnwrap(entity(forText: "FITME"))
        XCTAssertEqual(fit.xdata["dxf.alignH"], .int(5))
        XCTAssertEqual(fit.xdata["dxf.textFitWidth"], .double(10.0))
        XCTAssertEqual(fit.transform.position.x, 0.0, accuracy: 1e-9)
        XCTAssertEqual(fit.transform.position.y, -10.0, accuracy: 1e-9)

        let aligned = try XCTUnwrap(entity(forText: "ALIGNME"))
        XCTAssertEqual(aligned.xdata["dxf.alignH"], .int(3))
        XCTAssertEqual(aligned.xdata["dxf.textFitWidth"], .double(6.0))
        XCTAssertEqual(aligned.transform.position.x, 0.0, accuracy: 1e-9)
        XCTAssertEqual(aligned.transform.position.y, -20.0, accuracy: 1e-9)
    }

    /// Fit text must survive a DXF round-trip: export writes group 72 = 5
    /// with distinct first/second points, and reimport recovers the span.
    func testFitTextRoundTripsThroughDXFExport() throws {
        let dxf = """
        0
        SECTION
          2
        ENTITIES
          0
        TEXT
          8
        0
         10
        1.0
         20
        10.0
         30
        0.0
         40
        2.5
          1
        FITME
         72
        5
         11
        11.0
         21
        10.0
         31
        0.0
          0
        ENDSEC
          0
        EOF
        """

        let doc = try importDXFString(dxf)
        let outURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("fit_roundtrip_\(UUID().uuidString).dxf")
        defer { try? FileManager.default.removeItem(at: outURL) }
        try DXFExporter.export(document: doc, to: outURL)

        let reimported = CADDocument()
        try reimported.importDXF(url: outURL)
        let fit = try XCTUnwrap(reimported.allEntities.first { entity in
            if case .string(let s) = entity.xdata["dxf.text"] { return s == "FITME" }
            return false
        })
        XCTAssertEqual(fit.xdata["dxf.alignH"], .int(5))
        guard case .double(let span) = fit.xdata["dxf.textFitWidth"] else {
            return XCTFail("dxf.textFitWidth missing after round-trip")
        }
        XCTAssertEqual(span, 10.0, accuracy: 1e-6)
        XCTAssertEqual(fit.transform.position.x, 1.0, accuracy: 1e-9)
        XCTAssertEqual(fit.transform.position.y, -10.0, accuracy: 1e-9)
    }

    func testImportDXFWithTextStyles() throws {
        let dxf = """
        0
        SECTION
          2
        TABLES
          0
        TABLE
          2
        STYLE
          0
        STYLE
          2
        Standard
         70
        0
         40
        0.0
         41
        1.0
         50
        0.0
         71
        0
         42
        2.5
          3
        simplex.shx
          0
        STYLE
          2
        MyCustomStyle
         70
        0
         40
        0.0
         41
        1.0
         50
        0.0
         71
        0
         42
        3.5
          3
        romans.shx
          0
        ENDTAB
          0
        ENDSEC
          0
        SECTION
          2
        ENTITIES
          0
        TEXT
          8
        0
          7
        MyCustomStyle
         10
        10.0
         20
        20.0
         30
        0.0
         40
        5.0
          1
        Hello Style
          0
        ENDSEC
          0
        EOF
        """

        let doc = try importDXFString(dxf)
        XCTAssertEqual(doc.textStyleFonts["Standard"], "simplex.shx")
        XCTAssertEqual(doc.textStyleFonts["MyCustomStyle"], "romans.shx")
        
        let entities = doc.allEntities
        XCTAssertEqual(entities.count, 1)
        if let entity = entities.first {
            XCTAssertEqual(entity.xdata["dxf.textStyle"], .string("MyCustomStyle"))
        }
    }

    // MARK: - Ellipse

    func testImportDXFWithEllipse() throws {
        let dxf = """
        0
        SECTION
          2
        ENTITIES
          0
        ELLIPSE
          8
        0
         10
        50.0
         20
        50.0
         30
        0.0
         11
        80.0
         21
        50.0
         31
        0.0
         40
        0.5
         41
        0.0
         42
        6.283185307
          0
        ENDSEC
          0
        EOF
        """

        let doc = try importDXFString(dxf)
        let entities = doc.allEntities
        XCTAssertEqual(entities.count, 1, "Expected 1 ELLIPSE")

        let entity = try XCTUnwrap(entities.first)
        let geom = try XCTUnwrap(doc.resolvedGeometry(for: entity))
        // Native representation: a full ellipse imports as one .ellipse
        // primitive, not a tessellated polygon. Group 11/21 is the
        // major-axis vector relative to the center, and Y is negated on
        // import, so center (50, 50) -> (50, -50) and axis (80, 50) ->
        // (80, -50).
        XCTAssertEqual(geom.count, 1)
        guard case .ellipse(let center, let majorAxis, let minorRatio, _) = try XCTUnwrap(geom.first) else {
            return XCTFail("Full ellipse should produce ellipse geometry, got \(geom)")
        }
        XCTAssertEqual(center.x, 50.0, accuracy: 0.001)
        XCTAssertEqual(center.y, -50.0, accuracy: 0.001)
        XCTAssertEqual(majorAxis.x, 80.0, accuracy: 0.001)
        XCTAssertEqual(majorAxis.y, -50.0, accuracy: 0.001)
        XCTAssertEqual(minorRatio, 0.5, accuracy: 0.001)
    }

    /// Regression (186-749 KOMPAN Draco.dxf): 3D->2D projection exports
    /// emit elliptical arcs with ~1e-6 rad spans. Those must stay sliver
    /// arcs, not be promoted to full ellipses (rendered as huge stray
    /// circles). Only an exact 0...2pi span is a full ellipse.
    func testImportDXFTinySpanEllipseIsNotFullEllipse() throws {
        let dxf = """
        0
        SECTION
          2
        ENTITIES
          0
        ELLIPSE
          8
        0
         10
        87.64
         20
        144.14
         30
        0.0
         11
        4.727
         21
        -8.187
         31
        0.0
         40
        0.8199
         41
        1.780812251388864
         42
        1.780813394126411
          0
        ENDSEC
          0
        EOF
        """

        let doc = try importDXFString(dxf)
        let entities = doc.allEntities
        XCTAssertEqual(entities.count, 1, "Expected 1 ELLIPSE")

        guard let entity = entities.first, let geom = doc.resolvedGeometry(for: entity) else {
            XCTFail("Expected resolved geometry")
            return
        }
        let hasFullEllipse = geom.contains(where: {
            if case .ellipse = $0 { return true }; return false
        })
        XCTAssertFalse(hasFullEllipse, "Tiny-span ellipse arc must not become a full ellipse")

        // Whatever primitive it became, its extent must stay a sliver:
        // span 1.14e-6 rad on a 9.45 major is ~1e-5 world units, while a
        // full ellipse would span ~19 x 15.5.
        var pts: [Vector3] = []
        for prim in geom {
            switch prim {
            case .spline(let cps, _, _, _, _): pts += cps
            case .point(let p, _): pts.append(p)
            case .line(let a, let b, _): pts += [a, b]
            default: break
            }
        }
        XCTAssertFalse(pts.isEmpty, "Expected spline/point geometry for the sliver arc")
        let xs = pts.map(\.x)
        let ys = pts.map(\.y)
        let diag = hypot((xs.max() ?? 0) - (xs.min() ?? 0), (ys.max() ?? 0) - (ys.min() ?? 0))
        XCTAssertLessThan(diag, 0.01, "Sliver arc extent must stay tiny, got \(diag)")
    }

    // MARK: - Dimensions

    func testImportDXFWithDimension() throws {
        let dxf = """
        0
        SECTION
          2
        ENTITIES
          0
        DIMENSION
          8
        0
          2
        *D0
         10
        0.0
         20
        50.0
         30
        0.0
         11
        50.0
         21
        60.0
         31
        0.0
         70
        1
          3
        STANDARD
          1

          0
        ENDSEC
          0
        EOF
        """

        let doc = try importDXFString(dxf)
        let entities = doc.allEntities
        XCTAssertEqual(entities.count, 1, "Expected 1 DIMENSION entity")
    }

    // MARK: - Solid / 3Dface

    func testImportDXFWithSolid() throws {
        let dxf = """
        0
        SECTION
          2
        ENTITIES
          0
        SOLID
          8
        0
         10
        0.0
         20
        0.0
         30
        0.0
         11
        10.0
         21
        0.0
         31
        0.0
         12
        10.0
         22
        10.0
         32
        0.0
         13
        0.0
         23
        10.0
         33
        0.0
          0
        3DFACE
          8
        0
         10
        20.0
         20
        0.0
         30
        0.0
         11
        30.0
         21
        0.0
         31
        0.0
         12
        30.0
         22
        10.0
         32
        0.0
         13
        20.0
         23
        10.0
         33
        0.0
          0
        ENDSEC
          0
        EOF
        """

        let doc = try importDXFString(dxf)
        let entities = doc.allEntities
        XCTAssertEqual(entities.count, 2, "Expected 2 entities (SOLID + 3DFACE)")

        for entity in entities {
            guard let geom = doc.resolvedGeometry(for: entity) else { continue }
            let hasPolygon = geom.contains(where: {
                switch $0 {
                case .polygon, .fillPolygon: return true
                default: return false
                }
            })
            XCTAssertTrue(hasPolygon, "SOLID/3DFACE should produce polygon or fillPolygon geometry")
        }
    }

    // MARK: - Complex Blocks

    func testImportDXFWithComplexBlocks() throws {
        let dxf = """
        0
        SECTION
          2
        BLOCKS
          0
        BLOCK
          8
        0
          2
        Chair
         70
        0
         10
        0.0
         20
        0.0
         30
        0.0
          0
        CIRCLE
          8
        0
         10
        5.0
         20
        5.0
         30
        0.0
         40
        5.0
          0
        LINE
          8
        0
         10
        0.0
         20
        0.0
         30
        0.0
         11
        10.0
         21
        0.0
         31
        0.0
          0
        ENDBLK
          0
        BLOCK
          8
        0
          2
        Table
         70
        0
         10
        0.0
         20
        0.0
         30
        0.0
          0
        LINE
          8
        0
         10
        0.0
         20
        0.0
         30
        0.0
         11
        50.0
         21
        0.0
         31
        0.0
          0
        LINE
          8
        0
         10
        50.0
         20
        0.0
         30
        0.0
         11
        50.0
         21
        30.0
         31
        0.0
          0
        LINE
          8
        0
         10
        50.0
         20
        30.0
         30
        0.0
         11
        0.0
         21
        30.0
         31
        0.0
          0
        LINE
          8
        0
         10
        0.0
         20
        30.0
         30
        0.0
         11
        0.0
         21
        0.0
         31
        0.0
          0
        ENDBLK
          0
        ENDSEC
          0
        SECTION
          2
        ENTITIES
          0
        INSERT
          8
        0
          2
        Table
         10
        100.0
         20
        100.0
         30
        0.0
         41
        1.0
         42
        1.0
         43
        1.0
         50
        0.0
          0
        INSERT
          8
        0
          2
        Chair
         10
        110.0
         20
        115.0
         30
        0.0
         41
        1.0
         42
        1.0
         43
        1.0
         50
        0.0
          0
        ENDSEC
          0
        EOF
        """

        let doc = try importDXFString(dxf)

        let blocks = doc.allBlocks
        XCTAssertEqual(blocks.count, 2, "Expected 2 block definitions")

        let chairBlock = blocks.first(where: { $0.name == "Chair" })
        let tableBlock = blocks.first(where: { $0.name == "Table" })
        XCTAssertNotNil(chairBlock)
        XCTAssertNotNil(tableBlock)

        // Chair: 1 circle + 1 line = 2 primitives
        if let cb = chairBlock {
            XCTAssertEqual(cb.geometry.count, 2, "Chair block should have 2 primitives")
        }
        // Table: 4 lines = 4 primitives
        if let tb = tableBlock {
            XCTAssertEqual(tb.geometry.count, 4, "Table block should have 4 primitives")
        }

        let entities = doc.allEntities
        XCTAssertEqual(entities.count, 2, "Expected 2 INSERT entities")

        for entity in entities {
            XCTAssertNotNil(entity.blockID)
        }
    }

    // MARK: - Scaled & Rotated Insert

    func testImportDXFWithScaledRotatedInsert() throws {
        // Note: DXF group code 50 (rotation angle) is in DEGREES
        let dxf = """
        0
        SECTION
          2
        BLOCKS
          0
        BLOCK
          8
        0
          2
        Arrow
         70
        0
         10
        0.0
         20
        0.0
         30
        0.0
          0
        LINE
          8
        0
         10
        0.0
         20
        0.0
         30
        0.0
         11
        10.0
         21
        0.0
         31
        0.0
          0
        ENDBLK
          0
        ENDSEC
          0
        SECTION
          2
        ENTITIES
          0
        INSERT
          8
        0
          2
        Arrow
         10
        50.0
         20
        50.0
         30
        0.0
         41
        2.0
         42
        2.0
         43
        1.0
         50
        45.0
          0
        ENDSEC
          0
        EOF
        """

        let doc = try importDXFString(dxf)
        let entities = doc.allEntities
        XCTAssertEqual(entities.count, 1, "Expected 1 INSERT")

        if let entity = entities.first {
            XCTAssertNotNil(entity.blockID, "INSERT should reference a block")
            // Verify position
            XCTAssertEqual(entity.transform.position.x, 50.0, accuracy: 0.01)
            XCTAssertEqual(entity.transform.position.y, -50.0, accuracy: 0.01)
            // Verify scale (note: combined scale+rotation transform makes raw scale extraction approximate)
            XCTAssertGreaterThan(entity.transform.scale.x, 1.9)
            XCTAssertGreaterThan(entity.transform.scale.y, 1.9)
            // Verify entity has a bounding box
            XCTAssertNotNil(entity.localBoundingBox)
        }
    }

    func testImportNonInsertEntitiesHaveIdentityTransform() throws {
        let dxf = """
        0
        SECTION
          2
        ENTITIES
          0
        LINE
          8
        0
         10
        10.0
         20
        20.0
         30
        0.0
         11
        100.0
         21
        200.0
         31
        0.0
          0
        CIRCLE
          8
        0
         10
        30.0
         20
        40.0
         30
        0.0
         40
        15.0
          0
        ENDSEC
          0
        EOF
        """
        let doc = try importDXFString(dxf)
        let entities = doc.allEntities
        XCTAssertEqual(entities.count, 2)

        for entity in entities {
            XCTAssertEqual(entity.transform, Transform3D.identity, "Non-INSERT entity transform should be identity")

            if let geom = doc.resolvedGeometry(for: entity) {
                for prim in geom {
                    switch prim {
                    case .line(let start, let end, _):
                        XCTAssertEqual(start.x, 10.0)
                        XCTAssertEqual(start.y, -20.0)
                        XCTAssertEqual(end.x, 100.0)
                        XCTAssertEqual(end.y, -200.0)
                    case .circle(let center, let radius, _):
                        XCTAssertEqual(center.x, 30.0)
                        XCTAssertEqual(center.y, -40.0)
                        XCTAssertEqual(radius, 15.0)
                    default:
                        XCTFail("Unexpected primitive type")
                    }
                }
            } else {
                XCTFail("Entity should have resolved geometry")
            }
        }
    }

    func testImportDXFWithUnderlineText() throws {
        let dxf = """
        0
        SECTION
          2
        ENTITIES
          0
        TEXT
          8
        0
         10
        10.0
         20
        20.0
         30
        0.0
         40
        5.0
          1
        %%uGREAT ROOM
          0
        ENDSEC
          0
        EOF
        """
        let doc = try importDXFString(dxf)
        let entities = doc.allEntities
        XCTAssertEqual(entities.count, 1)
        
        let textEntity = entities[0]
        XCTAssertEqual(textEntity.xdata["dxf.text"], .string("%%uGREAT ROOM"))
    }

    func testCleanMTextFormattingDirect() {
        let input1 = "{\\pxqc;\\Farchquik.shx|c0;SHEAR PANELS, 3/8\" OSB}"
        let cleaned1 = DXFEntityConverter.cleanMTextFormatting(input1)
        XCTAssertEqual(cleaned1, "SHEAR PANELS, 3/8\" OSB")

        let input2 = "{¥pxqc;¥Farchquik.shx|c0;SHEAR PANELS, 3/8\" OSB}"
        let cleaned2 = DXFEntityConverter.cleanMTextFormatting(input2)
        XCTAssertEqual(cleaned2, "SHEAR PANELS, 3/8\" OSB")
    }

    func testImportDXFWithMTextWrapping() throws {
        let dxf = """
        0
        SECTION
          2
        ENTITIES
          0
        MTEXT
          8
        0
         10
        10.0
         20
        20.0
         30
        0.0
         40
        6.4
         41
        69.6875
          1
        {\\pxqc;\\Farchquik.shx|c0;SHEAR PANELS, 3/8\" OSB MIN. W/ 6\" EDGE & 12\" FIELD NAILING}
          0
        ENDSEC
          0
        EOF
        """
        let doc = try importDXFString(dxf)
        let entities = doc.allEntities
        XCTAssertEqual(entities.count, 1)
        
        let textEntity = entities[0]
        XCTAssertEqual(textEntity.xdata["dxf.text"], .string("SHEAR PANELS, 3/8\" OSB MIN. W/ 6\" EDGE & 12\" FIELD NAILING"))
        XCTAssertEqual(textEntity.xdata["dxf.mtextWidth"], .double(69.6875))
        XCTAssertEqual(textEntity.xdata["dxf.alignH"], .int(0)) // Left
        XCTAssertEqual(textEntity.xdata["dxf.alignV"], .int(3)) // Top
    }

    func testSHXShapeFontWrapping() throws {
        let fontFile = findTestFile("Fonts/simplex.shx")
        let url = URL(fileURLWithPath: fontFile)
        let font = try SHXShapeFont(url: url)
        
        let text = "SHEAR PANELS, 3/8\" OSB MIN. W/ 6\" EDGE & 12\" FIELD NAILING"
        
        // Render with huge maxWidth -> should fit in 1 line
        let primitivesSingle = font.renderText(text, origin: .zero, height: 6.4, alignH: 0, alignV: 0, maxWidth: 1000.0)
        
        // Render with small maxWidth -> should wrap into multiple lines
        let primitivesWrapped = font.renderText(text, origin: .zero, height: 6.4, alignH: 0, alignV: 0, maxWidth: 69.6875)
        
        XCTAssertGreaterThan(primitivesSingle.count, 0)
        XCTAssertGreaterThan(primitivesWrapped.count, 0)
        
        // Extents: Single line should be flat vertically (no vertical layout offset spacing)
        // Let's check the y values of the points in lines
        var singleYValues = Set<Double>()
        for case .line(let start, let end, _) in primitivesSingle {
            singleYValues.insert(round(start.y * 10.0) / 10.0)
            singleYValues.insert(round(end.y * 10.0) / 10.0)
        }
        
        var wrappedYValues = Set<Double>()
        for case .line(let start, let end, _) in primitivesWrapped {
            wrappedYValues.insert(round(start.y * 10.0) / 10.0)
            wrappedYValues.insert(round(end.y * 10.0) / 10.0)
        }
        
        // The wrapped lines should span much more Y variations (since there are multiple line heights)
        XCTAssertGreaterThan(wrappedYValues.count, singleYValues.count)
    }

    func testImportDXFWithPolylineBulge() throws {
        let dxf = """
        0
        SECTION
          2
        ENTITIES
          0
        LWPOLYLINE
          8
        0
         90
        2
         70
        0
         10
        0.0
         20
        0.0
         42
        1.0
         10
        0.0
         20
        2.0
          0
        ENDSEC
          0
        EOF
        """

        let doc = try importDXFString(dxf)
        let entities = doc.allEntities
        XCTAssertEqual(entities.count, 1)

        guard let entity = entities.first,
              let geom = doc.resolvedGeometry(for: entity),
              case .polyline(let path, _) = geom.first
        else {
            return XCTFail("Expected one bulge-aware polyline primitive")
        }

        XCTAssertEqual(geom.count, 1)
        XCTAssertEqual(path.vertices.count, 2)
        XCTAssertFalse(path.isClosed)
        XCTAssertEqual(path.vertices[0].bulge, -1.0, accuracy: 0.000001)

        let rendered = path.tessellatedPoints()
        XCTAssertGreaterThan(rendered.map(\.x).max() ?? 0, 0.9)
        XCTAssertEqual(rendered.last?.x ?? 1, 0.0, accuracy: 0.001)
        XCTAssertEqual(rendered.last?.y ?? 0, -2.0, accuracy: 0.001)
    }

    func testImportDXFWithPolylineBulgeNegative() throws {
        let dxf = """
        0
        SECTION
          2
        ENTITIES
          0
        LWPOLYLINE
          8
        0
         90
        2
         70
        0
         10
        0.0
         20
        0.0
         42
        -1.0
         10
        0.0
         20
        2.0
          0
        ENDSEC
          0
        EOF
        """

        let doc = try importDXFString(dxf)
        let entities = doc.allEntities
        XCTAssertEqual(entities.count, 1)

        guard let entity = entities.first,
              let geom = doc.resolvedGeometry(for: entity),
              case .polyline(let path, _) = geom.first
        else {
            return XCTFail("Expected one bulge-aware polyline primitive")
        }

        XCTAssertEqual(geom.count, 1)
        XCTAssertEqual(path.vertices.count, 2)
        XCTAssertEqual(path.vertices[0].bulge, 1.0, accuracy: 0.000001)

        let rendered = path.tessellatedPoints()
        XCTAssertLessThan(rendered.map(\.x).min() ?? 0, -0.9)
        XCTAssertEqual(rendered.last?.x ?? 1, 0.0, accuracy: 0.001)
        XCTAssertEqual(rendered.last?.y ?? 0, -2.0, accuracy: 0.001)
    }

    func testImportDXFWithHatchFills() throws {
        // The HATCH boundaries below are polyline loops, so group 92 must
        // carry the Polyline bit: 3 = External (1) | Polyline (2), followed
        // by 72 (has bulges) / 73 (closed) / 93 (vertex count). A bare
        // 92 = 1 declares an edge-defined loop instead, and the 10/20 pairs
        // are then read as edge data, not polyline vertices.
        //
        // DXF with HATCH (solid fill)
        let hatchSolidDXF = """
        0
        SECTION
          2
        ENTITIES
          0
        HATCH
          8
        0
          2
        SOLID
         70
        1
         71
        0
         91
        1
         92
        3
         72
        0
         73
        1
         93
        4
         10
        0.0
         20
        0.0
         10
        10.0
         20
        0.0
         10
        10.0
         20
        10.0
         10
        0.0
         20
        10.0
         97
        0
          0
        ENDSEC
          0
        EOF
        """
        let docSolid = try importDXFString(hatchSolidDXF)
        XCTAssertEqual(docSolid.allEntities.count, 1)
        let solidEntity = try XCTUnwrap(docSolid.allEntities.first)
        let solidGeom = try XCTUnwrap(docSolid.resolvedGeometry(for: solidEntity))
        // Native representation: a solid hatch imports as a complex-polygon
        // fill plus a boundary carrier polyline, not a lone fillPolygon.
        let fills: [[Vector3]] = solidGeom.compactMap { prim in
            if case .fillComplexPolygon(let outer, _, _) = prim { return outer }
            return nil
        }
        XCTAssertEqual(fills.count, 1, "Expected one fillComplexPolygon for solid hatch")
        let corners = try XCTUnwrap(fills.first)
        // Vertex Y is negated during import: (0,0), (10,0), (10,-10), (0,-10).
        // Compared as a set: winding order is the tessellator's choice.
        func hasCorner(_ pts: [Vector3], _ x: Double, _ y: Double) -> Bool {
            pts.contains { abs($0.x - x) < 0.001 && abs($0.y - y) < 0.001 }
        }
        XCTAssertTrue(hasCorner(corners, 0, 0))
        XCTAssertTrue(hasCorner(corners, 10, 0))
        XCTAssertTrue(hasCorner(corners, 10, -10))
        XCTAssertTrue(hasCorner(corners, 0, -10))

        // DXF with HATCH (pattern fill - ANSI31/lines)
        let hatchPatternDXF = """
        0
        SECTION
          2
        ENTITIES
          0
        HATCH
          8
        0
          2
        ANSI31
         70
        0
         71
        0
         91
        1
         92
        3
         72
        0
         73
        1
         93
        4
         10
        0.0
         20
        0.0
         10
        10.0
         20
        0.0
         10
        10.0
         20
        10.0
         10
        0.0
         20
        10.0
         97
        0
         41
        1.0
         52
        45.0
          0
        ENDSEC
          0
        EOF
        """
        let docPattern = try importDXFString(hatchPatternDXF)
        XCTAssertEqual(docPattern.allEntities.count, 1)
        let patternEntity = try XCTUnwrap(docPattern.allEntities.first)
        let patternGeom = try XCTUnwrap(docPattern.resolvedGeometry(for: patternEntity))
        // Native representation: a pattern hatch imports as a single
        // hatchPath primitive; the pattern lines are generated from it at
        // render time, not stored in the document geometry.
        let hatchPaths: [(boundary: CADPolyline, pattern: String, scale: Double)] =
            patternGeom.compactMap { prim in
                if case .hatchPath(let boundary, _, let pattern, let scale, _, _, _) = prim {
                    return (boundary, pattern, scale)
                }
                return nil
            }
        XCTAssertEqual(hatchPaths.count, 1, "Expected one hatchPath for pattern hatch")
        let hatch = try XCTUnwrap(hatchPaths.first)
        XCTAssertEqual(hatch.pattern, "ANSI31")
        XCTAssertEqual(hatch.scale, 1.0, accuracy: 0.001)
        let boundaryPts = hatch.boundary.tessellatedPoints()
        XCTAssertTrue(hasCorner(boundaryPts, 0, 0))
        XCTAssertTrue(hasCorner(boundaryPts, 10, 0))
        XCTAssertTrue(hasCorner(boundaryPts, 10, -10))
        XCTAssertTrue(hasCorner(boundaryPts, 0, -10))
    }

    /// Group 92 bit 8 marks a hatch "textbox" loop: the rectangle around
    /// text that the hatch must never paint over. It is invisible to
    /// island-detection parity — a textbox loop nested inside an island
    /// (unfilled) must NOT become a filled region of its own. Mirrors the
    /// title-band hatch in "Vivienda Unifamiliar 2.dwg" (loops 92=7/22/136),
    /// which imported as a solid block behind "ESPECIFICACIONES TECNICAS".
    func testHatchTextboxLoopInsideIslandIsNotFilled() throws {
        let dxf = """
        0
        SECTION
          2
        ENTITIES
          0
        HATCH
          8
        0
          2
        SOLID
         70
        1
         71
        0
         91
        3
         92
        7
         72
        0
         73
        1
         93
        4
         10
        0.0
         20
        0.0
         10
        20.0
         20
        0.0
         10
        20.0
         20
        10.0
         10
        0.0
         20
        10.0
         97
        0
         92
        22
         72
        0
         73
        1
         93
        4
         10
        1.0
         20
        1.0
         10
        19.0
         20
        1.0
         10
        19.0
         20
        9.0
         10
        1.0
         20
        9.0
         97
        0
         92
        136
         93
        4
         72
        1
         10
        5.0
         20
        6.0
         11
        15.0
         21
        6.0
         72
        1
         10
        15.0
         20
        6.0
         11
        15.0
         21
        4.0
         72
        1
         10
        15.0
         20
        4.0
         11
        5.0
         21
        4.0
         72
        1
         10
        5.0
         20
        4.0
         11
        5.0
         21
        6.0
         97
        0
         75
        0
          0
        ENDSEC
          0
        EOF
        """
        let doc = try importDXFString(dxf)
        let entity = try XCTUnwrap(doc.allEntities.first)
        let geom = try XCTUnwrap(doc.resolvedGeometry(for: entity))
        let fills: [(outer: [Vector3], holes: [[Vector3]])] = geom.compactMap { prim in
            if case .fillComplexPolygon(let outer, let holes, _) = prim { return (outer, holes) }
            return nil
        }
        XCTAssertEqual(fills.count, 1,
                       "Textbox loop inside an island must not become a second filled region")
        let fill = try XCTUnwrap(fills.first)
        // Y is negated at import: outer (0,0)-(20,10) → y in [-10, 0].
        XCTAssertEqual(fill.outer.map(\.x).min() ?? .nan, 0.0, accuracy: 0.001)
        XCTAssertEqual(fill.outer.map(\.x).max() ?? .nan, 20.0, accuracy: 0.001)
        XCTAssertEqual(fill.holes.count, 1, "Only the inner island rect is a hole")
        let hole = try XCTUnwrap(fill.holes.first)
        XCTAssertEqual(hole.map(\.x).min() ?? .nan, 1.0, accuracy: 0.001)
        XCTAssertEqual(hole.map(\.x).max() ?? .nan, 19.0, accuracy: 0.001)
    }

    /// A textbox loop lying in filled area must punch a hole so the hatch
    /// does not paint over the text.
    func testHatchTextboxLoopInFilledAreaBecomesHole() throws {
        let dxf = """
        0
        SECTION
          2
        ENTITIES
          0
        HATCH
          8
        0
          2
        SOLID
         70
        1
         71
        0
         91
        2
         92
        7
         72
        0
         73
        1
         93
        4
         10
        0.0
         20
        0.0
         10
        20.0
         20
        0.0
         10
        20.0
         20
        10.0
         10
        0.0
         20
        10.0
         97
        0
         92
        136
         93
        4
         72
        1
         10
        5.0
         20
        6.0
         11
        15.0
         21
        6.0
         72
        1
         10
        15.0
         20
        6.0
         11
        15.0
         21
        4.0
         72
        1
         10
        15.0
         20
        4.0
         11
        5.0
         21
        4.0
         72
        1
         10
        5.0
         20
        4.0
         11
        5.0
         21
        6.0
         97
        0
         75
        0
          0
        ENDSEC
          0
        EOF
        """
        let doc = try importDXFString(dxf)
        let entity = try XCTUnwrap(doc.allEntities.first)
        let geom = try XCTUnwrap(doc.resolvedGeometry(for: entity))
        let fills: [(outer: [Vector3], holes: [[Vector3]])] = geom.compactMap { prim in
            if case .fillComplexPolygon(let outer, let holes, _) = prim { return (outer, holes) }
            return nil
        }
        XCTAssertEqual(fills.count, 1)
        let fill = try XCTUnwrap(fills.first)
        XCTAssertEqual(fill.holes.count, 1,
                       "Textbox loop in filled area must become a hole")
        let hole = try XCTUnwrap(fill.holes.first)
        XCTAssertEqual(hole.map(\.x).min() ?? .nan, 5.0, accuracy: 0.001)
        XCTAssertEqual(hole.map(\.x).max() ?? .nan, 15.0, accuracy: 0.001)
        XCTAssertEqual(hole.map(\.y).min() ?? .nan, -6.0, accuracy: 0.001)
        XCTAssertEqual(hole.map(\.y).max() ?? .nan, -4.0, accuracy: 0.001)
    }

    /// Regression for D815F in "Vivienda Unifamiliar 2.dwg": a textbox loop
    /// (group 92 bit 8) straddling two abutting outer boundary rectangles must
    /// exclude the text area from BOTH regions without inverting parity outside
    /// either outer loop.
    func testHatchTextboxStraddlingTwoAbuttingOuterLoopsExcludesBoth() throws {
        func makeStraddlingDXF(solid: Bool, style: Int) -> String {
            let patternName = solid ? "SOLID" : "ANSI31"
            let solidFlag = solid ? 1 : 0
            let patternTail = solid ? "" : " 41\n1.0\n 52\n0.0\n"
            return """
            0
            SECTION
              2
            ENTITIES
              0
            HATCH
              8
            0
              2
            \(patternName)
             70
            \(solidFlag)
             71
            0
             91
            3
             92
            7
             72
            0
             73
            1
             93
            4
             10
            0.0
             20
            3.0
             10
            10.0
             20
            3.0
             10
            10.0
             20
            10.0
             10
            0.0
             20
            10.0
             97
            0
             92
            7
             72
            0
             73
            1
             93
            4
             10
            0.0
             20
            0.0
             10
            10.0
             20
            0.0
             10
            10.0
             20
            3.0
             10
            0.0
             20
            3.0
             97
            0
             92
            136
             93
            4
             72
            1
             10
            3.0
             20
            8.0
             11
            7.0
             21
            8.0
             72
            1
             10
            7.0
             20
            8.0
             11
            7.0
             21
            1.0
             72
            1
             10
            7.0
             20
            1.0
             11
            3.0
             21
            1.0
             72
            1
             10
            3.0
             20
            1.0
             11
            3.0
             21
            8.0
             97
            0
             75
            \(style)
             76
            1
            \(patternTail) 98
            0
              0
            ENDSEC
              0
            EOF
            """
        }

        func strictlyInsideTextbox(_ p: Vector3) -> Bool {
            p.x > 3.01 && p.x < 6.99 && p.y > -7.99 && p.y < -1.01
        }

        // 1. Patterned ANSI31, hStyle = 1 (Outer) and hStyle = 0 (Normal)
        for style in [1, 0] {
            let doc = try importDXFString(makeStraddlingDXF(solid: false, style: style))
            let entity = try XCTUnwrap(doc.allEntities.first)
            let geom = try XCTUnwrap(doc.resolvedGeometry(for: entity))

            let hatchPaths = geom.compactMap { prim -> (boundary: CADPolyline, holes: [CADPolyline], pattern: String, scale: Double, angle: Double)? in
                if case .hatchPath(let boundary, let holes, let pattern, let scale, let angle, _, _) = prim {
                    return (boundary, holes, pattern, scale, angle)
                }
                return nil
            }
            XCTAssertEqual(hatchPaths.count, 2, "style=\(style): expected 2 filled regions")

            let carriers = geom.compactMap { prim -> CADPolyline? in
                if case .polyline(let path, _) = prim, path.isHatchBoundaryCarrier { return path }
                return nil
            }
            XCTAssertEqual(carriers.count, 3, "style=\(style): must preserve all 3 boundary carriers")
            XCTAssertTrue(carriers.contains { (($0.hatchLoopType ?? 0) & 8) != 0 })

            var upperMarginLines = 0
            var lowerMarginLines = 0
            for region in hatchPaths {
                let lines = DXFHatchGenerator.generatePatternHatch(
                    outer: region.boundary.tessellatedPoints(),
                    holes: region.holes.map { $0.tessellatedPoints() },
                    patternName: region.pattern,
                    scale: region.scale,
                    angleDegrees: region.angle * 180.0 / .pi
                )
                XCTAssertFalse(lines.isEmpty)
                for prim in lines {
                    guard case .line(let s, let e, _) = prim else { continue }
                    let mid = Vector3(x: (s.x + e.x) * 0.5, y: (s.y + e.y) * 0.5, z: 0)
                    XCTAssertFalse(strictlyInsideTextbox(s), "style=\(style): line start inside textbox: \(s)")
                    XCTAssertFalse(strictlyInsideTextbox(e), "style=\(style): line end inside textbox: \(e)")
                    XCTAssertFalse(strictlyInsideTextbox(mid), "style=\(style): line mid inside textbox: \(mid)")
                    if mid.y < -3.05 && mid.y > -9.95 { upperMarginLines += 1 }
                    if mid.y > -2.95 && mid.y < -0.05 { lowerMarginLines += 1 }
                }
            }
            XCTAssertGreaterThan(upperMarginLines, 0, "style=\(style): upper region should be hatched")
            XCTAssertGreaterThan(lowerMarginLines, 0, "style=\(style): lower region should be hatched")
        }

        // 2. SOLID, hStyle = 1 (Outer)
        let solidDoc = try importDXFString(makeStraddlingDXF(solid: true, style: 1))
        let solidEntity = try XCTUnwrap(solidDoc.allEntities.first)
        let solidGeom = try XCTUnwrap(solidDoc.resolvedGeometry(for: solidEntity))
        let fills = solidGeom.compactMap { prim -> (outer: [Vector3], holes: [[Vector3]])? in
            if case .fillComplexPolygon(let outer, let holes, _) = prim { return (outer, holes) }
            return nil
        }
        XCTAssertEqual(fills.count, 2)
        var upperTriangles = 0
        var lowerTriangles = 0
        for fill in fills {
            let spec = CADTessellator.computeMultiLoopFillSpecs(
                outer: fill.outer, holes: fill.holes, transform: .identity,
                color: (255, 255, 255, 255), z: 0)
            XCTAssertEqual(spec.corners.count % 3, 0)
            XCTAssertGreaterThan(spec.corners.count, 0)
            var idx = 0
            while idx + 2 < spec.corners.count {
                let a = spec.corners[idx]
                let b = spec.corners[idx + 1]
                let c = spec.corners[idx + 2]
                let centroid = Vector3(
                    x: Double(a.x + b.x + c.x) / 3.0,
                    y: Double(a.y + b.y + c.y) / 3.0,
                    z: 0)
                XCTAssertFalse(strictlyInsideTextbox(centroid), "solid triangle centroid inside textbox: \(centroid)")
                if centroid.y < -3.05 { upperTriangles += 1 }
                if centroid.y > -2.95 { lowerTriangles += 1 }
                idx += 3
            }
        }
        XCTAssertGreaterThan(upperTriangles, 0)
        XCTAssertGreaterThan(lowerTriangles, 0)
    }

    /// A textbox loop overhanging past the outer boundary must not invert
    /// parity or fill outside the outer boundary.
    func testHatchTextboxOverhangingSingleOuterLoopDoesNotInvertOutside() throws {
        let dxf = """
        0
        SECTION
          2
        ENTITIES
          0
        HATCH
          8
        0
          2
        ANSI31
         70
        0
         71
        0
         91
        2
         92
        7
         72
        0
         73
        1
         93
        4
         10
        0.0
         20
        2.0
         10
        10.0
         20
        2.0
         10
        10.0
         20
        10.0
         10
        0.0
         20
        10.0
         97
        0
         92
        136
         93
        4
         72
        1
         10
        3.0
         20
        6.0
         11
        7.0
         21
        6.0
         72
        1
         10
        7.0
         20
        6.0
         11
        7.0
         21
        0.0
         72
        1
         10
        7.0
         20
        0.0
         11
        3.0
         21
        0.0
         72
        1
         10
        3.0
         20
        0.0
         11
        3.0
         21
        6.0
         97
        0
         75
        0
         76
        1
         41
        1.0
         52
        0.0
         98
        0
          0
        ENDSEC
          0
        EOF
        """
        let doc = try importDXFString(dxf)
        let entity = try XCTUnwrap(doc.allEntities.first)
        let geom = try XCTUnwrap(doc.resolvedGeometry(for: entity))
        let hatch = try XCTUnwrap(geom.compactMap { prim -> (CADPolyline, [CADPolyline], String, Double, Double)? in
            if case .hatchPath(let b, let h, let p, let s, let a, _, _) = prim { return (b, h, p, s, a) }
            return nil
        }.first)

        let lines = DXFHatchGenerator.generatePatternHatch(
            outer: hatch.0.tessellatedPoints(),
            holes: hatch.1.map { $0.tessellatedPoints() },
            patternName: hatch.2,
            scale: hatch.3,
            angleDegrees: hatch.4 * 180.0 / .pi
        )
        XCTAssertFalse(lines.isEmpty)
        for prim in lines {
            guard case .line(let s, let e, _) = prim else { continue }
            let mid = Vector3(x: (s.x + e.x) * 0.5, y: (s.y + e.y) * 0.5, z: 0)
            // Nothing outside outer [0, 10] x [-10, -2]
            XCTAssertGreaterThanOrEqual(mid.x, -1e-6)
            XCTAssertLessThanOrEqual(mid.x, 10.0 + 1e-6)
            XCTAssertGreaterThanOrEqual(mid.y, -10.0 - 1e-6)
            XCTAssertLessThanOrEqual(mid.y, -2.0 + 1e-6)
            // Nothing inside textbox [3, 7] x [-6, 0]
            let inTextbox = mid.x > 3.01 && mid.x < 6.99 && mid.y > -5.99 && mid.y < -0.01
            XCTAssertFalse(inTextbox, "line midpoint inside overhanging textbox: \(mid)")
        }
    }

    /// A textbox overlapping an island hole and another textbox must not
    /// cause double-hole even-odd parity inversion in overlap zones.
    func testHatchTextboxOverlappingIslandAndOverlappingTextboxes() throws {
        let dxf = """
        0
        SECTION
          2
        ENTITIES
          0
        HATCH
          8
        0
          2
        ANSI31
         70
        0
         71
        0
         91
        4
         92
        7
         72
        0
         73
        1
         93
        4
         10
        0.0
         20
        0.0
         10
        20.0
         20
        0.0
         10
        20.0
         20
        20.0
         10
        0.0
         20
        20.0
         97
        0
         92
        22
         72
        0
         73
        1
         93
        4
         10
        2.0
         20
        2.0
         10
        10.0
         20
        2.0
         10
        10.0
         20
        10.0
         10
        2.0
         20
        10.0
         97
        0
         92
        136
         93
        4
         72
        1
         10
        8.0
         20
        12.0
         11
        14.0
         21
        12.0
         72
        1
         10
        14.0
         20
        12.0
         11
        14.0
         21
        4.0
         72
        1
         10
        14.0
         20
        4.0
         11
        8.0
         21
        4.0
         72
        1
         10
        8.0
         20
        4.0
         11
        8.0
         21
        12.0
         97
        0
         92
        136
         93
        4
         72
        1
         10
        12.0
         20
        14.0
         11
        18.0
         21
        14.0
         72
        1
         10
        18.0
         20
        14.0
         11
        18.0
         21
        6.0
         72
        1
         10
        18.0
         20
        6.0
         11
        12.0
         21
        6.0
         72
        1
         10
        12.0
         20
        6.0
         11
        12.0
         21
        14.0
         97
        0
         75
        0
         76
        1
         41
        1.0
         52
        0.0
         98
        0
          0
        ENDSEC
          0
        EOF
        """
        let doc = try importDXFString(dxf)
        let entity = try XCTUnwrap(doc.allEntities.first)
        let geom = try XCTUnwrap(doc.resolvedGeometry(for: entity))
        let hatch = try XCTUnwrap(geom.compactMap { prim -> (CADPolyline, [CADPolyline], String, Double, Double)? in
            if case .hatchPath(let b, let h, let p, let s, let a, _, _) = prim { return (b, h, p, s, a) }
            return nil
        }.first)

        let lines = DXFHatchGenerator.generatePatternHatch(
            outer: hatch.0.tessellatedPoints(),
            holes: hatch.1.map { $0.tessellatedPoints() },
            patternName: hatch.2,
            scale: hatch.3,
            angleDegrees: hatch.4 * 180.0 / .pi
        )
        XCTAssertFalse(lines.isEmpty)
        for prim in lines {
            guard case .line(let s, let e, _) = prim else { continue }
            let mid = Vector3(x: (s.x + e.x) * 0.5, y: (s.y + e.y) * 0.5, z: 0)
            let inIsland = mid.x > 2.01 && mid.x < 9.99 && mid.y > -9.99 && mid.y < -2.01
            let inTextboxA = mid.x > 8.01 && mid.x < 13.99 && mid.y > -11.99 && mid.y < -4.01
            let inTextboxB = mid.x > 12.01 && mid.x < 17.99 && mid.y > -13.99 && mid.y < -6.01
            XCTAssertFalse(inIsland, "line midpoint inside island hole: \(mid)")
            XCTAssertFalse(inTextboxA, "line midpoint inside textbox A: \(mid)")
            XCTAssertFalse(inTextboxB, "line midpoint inside textbox B: \(mid)")
        }
    }

    func testDXFHatchGeneratorOuterHolesIntervalSubtraction() throws {
        let outer = [
            Vector3(x: 0, y: 2, z: 0),
            Vector3(x: 10, y: 2, z: 0),
            Vector3(x: 10, y: 10, z: 0),
            Vector3(x: 0, y: 10, z: 0),
        ]
        // Protruding hole [3,7]x[0,6] + overlapping hole [5,9]x[4,8]
        let holeA = [
            Vector3(x: 3, y: 0, z: 0),
            Vector3(x: 7, y: 0, z: 0),
            Vector3(x: 7, y: 6, z: 0),
            Vector3(x: 3, y: 6, z: 0),
        ]
        let holeB = [
            Vector3(x: 5, y: 4, z: 0),
            Vector3(x: 9, y: 4, z: 0),
            Vector3(x: 9, y: 8, z: 0),
            Vector3(x: 5, y: 8, z: 0),
        ]
        let lines = DXFHatchGenerator.generatePatternHatch(
            outer: outer,
            holes: [holeA, holeB],
            patternName: "ANSI31",
            scale: 1.0,
            angleDegrees: 0.0
        )
        XCTAssertFalse(lines.isEmpty)
        for prim in lines {
            guard case .line(let s, let e, _) = prim else { continue }
            for pt in [s, e, Vector3(x: (s.x + e.x) * 0.5, y: (s.y + e.y) * 0.5, z: 0)] {
                XCTAssertGreaterThanOrEqual(pt.x, -1e-6)
                XCTAssertLessThanOrEqual(pt.x, 10.0 + 1e-6)
                XCTAssertGreaterThanOrEqual(pt.y, 2.0 - 1e-6)
                XCTAssertLessThanOrEqual(pt.y, 10.0 + 1e-6)
            }
            let mid = Vector3(x: (s.x + e.x) * 0.5, y: (s.y + e.y) * 0.5, z: 0)
            XCTAssertFalse(mid.x > 3.01 && mid.x < 6.99 && mid.y > 0.01 && mid.y < 5.99, "inside holeA: \(mid)")
            XCTAssertFalse(mid.x > 5.01 && mid.x < 8.99 && mid.y > 4.01 && mid.y < 7.99, "inside holeB: \(mid)")
        }
    }

    func testEntityStylesAndDashing() throws {
        // DXF with a line styled with line weight, line type, and scale
        let styledDXF = """
        0
        SECTION
          2
        TABLES
          0
        TABLE
          2
        LAYER
          0
        LAYER
          2
        StyledLayer
         70
        0
         62
        1
         370
        35
         6
        DASHED
          0
        ENDTAB
          0
        ENDSEC
          0
        SECTION
          2
        ENTITIES
          0
        LINE
          8
        StyledLayer
          6
        DASHED
         370
        50
         48
        2.5
         10
        0.0
         20
        0.0
         30
        0.0
         11
        100.0
         21
        0.0
         31
        0.0
          0
        ENDSEC
          0
        EOF
        """
        let doc = try importDXFString(styledDXF)
        
        // Verify layer properties are parsed
        if let layer = doc.allLayers.first(where: { $0.name == "StyledLayer" }) {
            XCTAssertEqual(layer.lineWeight, 0.35, accuracy: 0.001) // 35 in DXF is 0.35mm
            XCTAssertEqual(layer.lineType, "DASHED")
        } else {
            XCTFail("Layer StyledLayer not found")
        }

        // Verify entity properties are parsed and stored in xdata
        XCTAssertEqual(doc.allEntities.count, 1)
        if let entity = doc.allEntities.first {
            XCTAssertEqual(entity.xdata["dxf.lineType"], .string("DASHED"))
            XCTAssertEqual(entity.xdata["dxf.lineWeight"], .double(0.50)) // 50 in DXF is 0.50mm
            XCTAssertEqual(entity.xdata["dxf.lineTypeScale"], .double(2.5))
        }
    }

    func testCADRendererBridgeStyling() async throws {
        // Create a snapshot with styled entities and layers
        let layerID = UUID()
        let layer = Layer(
            handle: layerID,
            name: "StyledLayer",
            isVisible: true,
            lineWeight: 0.35,
            color: .red,
            lineType: "DASHED"
        )
        
        let lineEntity = CADEntity(
            handle: UUID(),
            layerID: layerID,
            blockID: nil,
            localGeometry: [.line(start: Vector3(x: 0, y: 0, z: 0), end: Vector3(x: 100, y: 0, z: 0))],
            transform: .identity
        )
        
        var snapLayers = [UUID: Layer]()
        snapLayers[layerID] = layer
        var snapEntities = [UUID: CADEntity]()
        snapEntities[lineEntity.handle] = lineEntity
        
        let snapshot = CADDocumentSnapshot(
            layers: snapLayers,
            blocks: [:],
            entities: snapEntities,
            constraints: [:],
            solvedTransforms: [:],
            activeLayerID: layerID,
            unit: .millimeter,
            textStyleFonts: [:]
        )
        
        // Compute PrimitiveSpecs
        let results = await CADRendererBridge.computeSpecs(fromSnapshot: snapshot, simplifyComplexBlocks: false)
        XCTAssertEqual(results.count, 1)
        
        if let result = results.first {
            let specs = result.specs
            // Since lineType is DASHED, the line is subdivided into multiple dash segments
            XCTAssertGreaterThan(specs.count, 1, "Dashed line should be subdivided into multiple specs")
            for spec in specs {
                // computeSpecs produces .lines specs with lineWeight metadata.
                // The actual thick-quad expansion happens at render time in Engine+Loop.
                XCTAssertEqual(spec.type, .lines)
                XCTAssertEqual(spec.points.count, 2, "Each dash segment should have 2 points")
                XCTAssertEqual(spec.lineWeight, 0.35, accuracy: 0.001, "Line weight should be inherited from layer")
            }
        }
    }

    func testPolylineWidthImportAndBridge() async throws {
        // 1. Test importing of LWPOLYLINE with constant width (group code 43)
        let dxf = """
        0
        SECTION
          2
        ENTITIES
          0
        LWPOLYLINE
          8
        0
         90
        2
         70
        0
         43
        3.0
         10
        0.0
         20
        0.0
         10
        10.0
         20
        0.0
          0
        ENDSEC
          0
        EOF
        """
        let doc = try importDXFString(dxf)
        let entities = doc.allEntities
        XCTAssertEqual(entities.count, 1)
        
        guard let entity = entities.first else {
            XCTFail("No entity found")
            return
        }
        
        XCTAssertEqual(entity.xdata["dxf.polylineWidth"], .double(3.0))
        
        // 2. Test that the bridge resolves polylineWidth to geomWidth in specs
        let layerID = entity.layerID
        let layer = Layer(handle: layerID, name: "0")
        var snapLayers = [UUID: Layer]()
        snapLayers[layerID] = layer
        var snapEntities = [UUID: CADEntity]()
        snapEntities[entity.handle] = entity
        
        let snapshot = CADDocumentSnapshot(
            layers: snapLayers,
            blocks: [:],
            entities: snapEntities,
            constraints: [:],
            solvedTransforms: [:],
            activeLayerID: layerID,
            unit: .millimeter,
            textStyleFonts: [:]
        )
        
        let results = await CADRendererBridge.computeSpecs(fromSnapshot: snapshot, simplifyComplexBlocks: false)
        XCTAssertEqual(results.count, 1)
        
        if let result = results.first {
            let specs = result.specs
            XCTAssertEqual(specs.count, 1)
            XCTAssertEqual(specs[0].geomWidth, 3.0)
        }
    }

    /// Tapered polyline segments (`startWidth != endWidth`, such as the
    /// downward arrows `DAD57`/`DAD58`/`DAD90` in `Vivienda Unifamiliar 2.dwg`)
    /// must emit tapered `.fillPolygon` triangles/trapezoids instead of
    /// flattening to a uniform rectangle.
    func testTaperedPolylineEmitsFillPolygonTriangleAndTrapezoid() async throws {
        let layer = Layer(name: "INDICADORES")
        // 3-vertex arrow polyline matching DAD57: (0,0) -> (0,1) constant 0,
        // then (0,1) -> (0,1.2) tapering 0.036 -> 0.0.
        let arrowPath = CADPolyline(vertices: [
            CADPolylineVertex(position: Vector3(x: 0, y: 0, z: 0), startWidth: 0, endWidth: 0),
            CADPolylineVertex(position: Vector3(x: 0, y: 1, z: 0), startWidth: 0.036, endWidth: 0.0),
            CADPolylineVertex(position: Vector3(x: 0, y: 1.2, z: 0), startWidth: 0, endWidth: 0)
        ], isClosed: false)
        // Trapezoid taper 0.04 -> 0.01.
        let trapPath = CADPolyline(vertices: [
            CADPolylineVertex(position: Vector3(x: 2, y: 0, z: 0), startWidth: 0.04, endWidth: 0.01),
            CADPolylineVertex(position: Vector3(x: 2, y: 1, z: 0), startWidth: 0, endWidth: 0)
        ], isClosed: false)
        // Constant width 0.15 -> 0.15 keeps the `.line` stroke path.
        let constPath = CADPolyline(vertices: [
            CADPolylineVertex(position: Vector3(x: 4, y: 0, z: 0), startWidth: 0.15, endWidth: 0.15),
            CADPolylineVertex(position: Vector3(x: 4, y: 1, z: 0), startWidth: 0, endWidth: 0)
        ], isClosed: false)

        let arrowEnt = CADEntity(layerID: layer.handle, localGeometry: [.polyline(path: arrowPath)])
        let trapEnt = CADEntity(layerID: layer.handle, localGeometry: [.polyline(path: trapPath)])
        let constEnt = CADEntity(layerID: layer.handle, localGeometry: [.polyline(path: constPath)])
        let snapshot = CADDocumentSnapshot(
            layers: [layer.handle: layer],
            blocks: [:],
            entities: [
                arrowEnt.handle: arrowEnt,
                trapEnt.handle: trapEnt,
                constEnt.handle: constEnt
            ],
            constraints: [:],
            solvedTransforms: [:],
            activeLayerID: layer.handle,
            unit: .meter,
            textStyleFonts: [:])

        let results = await CADRendererBridge.computeSpecs(fromSnapshot: snapshot, simplifyComplexBlocks: false)
        let byHandle = Dictionary(uniqueKeysWithValues: results.map { ($0.handle, $0.specs) })

        let arrowSpecs = try XCTUnwrap(byHandle[arrowEnt.handle])
        XCTAssertEqual(arrowSpecs.count, 2)
        XCTAssertEqual(arrowSpecs[0].type, .line)
        XCTAssertEqual(arrowSpecs[1].type, .fillRect)
        XCTAssertEqual(arrowSpecs[1].corners.count, 3)

        let trapSpecs = try XCTUnwrap(byHandle[trapEnt.handle])
        XCTAssertEqual(trapSpecs.count, 1)
        XCTAssertEqual(trapSpecs[0].type, .fillRect)
        XCTAssertEqual(trapSpecs[0].corners.count, 6)

        let constSpecs = try XCTUnwrap(byHandle[constEnt.handle])
        XCTAssertEqual(constSpecs.count, 1)
        XCTAssertEqual(constSpecs[0].type, .line)
        XCTAssertEqual(constSpecs[0].geomWidth, 0.15, accuracy: 1e-9)
    }

    func testMergedVeluxLogoHatch() async throws {
        let filePath = "c:/dev/as-built/A_000217.dxf"
        guard FileManager.default.fileExists(atPath: filePath) else {
            print("Skipping testMergedVeluxLogoHatch: file not present.")
            return
        }
        let (_, blocks, _, _, _, _) = try DXFImporter.importDXF(filePath: filePath)
        
        let logoBlock = blocks.first(where: { $0.name == "VELUX_LOGO_ARKITEKT" })
        XCTAssertNotNil(logoBlock)
        
        if let block = logoBlock {
            let complexFills = block.geometry.compactMap { prim -> (outer: [Vector3], holes: [[Vector3]])? in
                if case .fillComplexPolygon(let outer, let holes, _) = prim {
                    return (outer, holes)
                }
                return nil
            }
            
            XCTAssertEqual(complexFills.count, 1)
            if let firstFill = complexFills.first {
                XCTAssertGreaterThan(firstFill.outer.count, 3)
                XCTAssertEqual(firstFill.holes.count, 9)
                
                // Construct a mock entity & snapshot to trigger computeSpecs
                let layerID = UUID()
                let layer = Layer(handle: layerID, name: "VELUX_HATCH")
                let entity = CADEntity(handle: UUID(), layerID: layerID, localGeometry: block.geometry)
                
                var snapLayers = [UUID: Layer]()
                snapLayers[layerID] = layer
                var snapEntities = [UUID: CADEntity]()
                snapEntities[entity.handle] = entity
                
                let snapshot = CADDocumentSnapshot(
                    layers: snapLayers,
                    blocks: [:],
                    entities: snapEntities,
                    constraints: [:],
                    solvedTransforms: [:],
                    activeLayerID: layerID,
                    unit: .millimeter,
                    textStyleFonts: [:]
                )
                
                print("--- RUNNING BRIDGE SPECS FOR VELUX HATCH ---")
                let results = await CADRendererBridge.computeSpecs(fromSnapshot: snapshot, simplifyComplexBlocks: false)
                XCTAssertEqual(results.count, 1)
                print("Bridge compute completed.")
                
                print("--- VELUX LOGO BLOCK GEOMETRY ---")
                for (idx, prim) in block.geometry.enumerated() {
                    switch prim {
                    case .fillComplexPolygon(let outer, let holes, _):
                        print("  [\(idx)] fillComplexPolygon: outer=\(outer.count), holes=\(holes.count)")
                    case .fillPolygon(let pts, _):
                        print("  [\(idx)] fillPolygon: pts=\(pts.count)")
                    case .polygon(let pts, _):
                        print("  [\(idx)] polygon: pts=\(pts.count)")
                    case .line(let s, let e, _):
                        print("  [\(idx)] line: \(s) to \(e)")
                    case .circle(let c, let r, _):
                        print("  [\(idx)] circle: center=\(c), radius=\(r)")
                    case .arc(let c, let r, let s, let e, _):
                        print("  [\(idx)] arc: center=\(c), radius=\(r), sweep=\(s) to \(e)")
                    default:
                        print("  [\(idx)] other: \(prim)")
                    }
                }
            }
        }
    }

    func testImportDXFWithLeader() throws {
        let dxf = """
        0
        SECTION
          2
        ENTITIES
          0
        LEADER
          8
        0
          3
        STANDARD
         71
        1
         72
        0
         73
        3
         76
        3
         40
        2.5
         41
        10.0
         10
        10.0
         20
        10.0
         30
        0.0
         10
        20.0
         20
        20.0
         30
        0.0
         10
        30.0
         20
        20.0
         30
        0.0
          0
        ENDSEC
          0
        EOF
        """

        let doc = try importDXFString(dxf)
        let entities = doc.allEntities
        XCTAssertEqual(entities.count, 1, "Expected 1 LEADER entity")

        if let entity = entities.first, let geom = doc.resolvedGeometry(for: entity) {
            var lineCount = 0
            var fillPolyCount = 0
            
            for prim in geom {
                switch prim {
                case .line:
                    lineCount += 1
                case .fillPolygon(let points, _):
                    XCTAssertEqual(points.count, 3, "Arrowhead should be a triangle")
                    fillPolyCount += 1
                default:
                    XCTFail("Unexpected primitive type: \(prim)")
                }
            }
            
            XCTAssertEqual(fillPolyCount, 1, "Expected 1 filled arrowhead")
            // The leader vertices already carry the landing
            // ((20,-20) -> (30,-20) after Y negation); no separate underline
            // segment is synthesized from the 41 text-width group.
            XCTAssertEqual(lineCount, 2, "Expected 2 leader line segments")
        }
    }

    func testImportDXFWithLeaderOffset() throws {
        let dxf = """
        0
        SECTION
          2
        ENTITIES
          0
        LEADER
          8
        0
          3
        STANDARD
         71
        1
         72
        0
         73
        3
         76
        3
         40
        2.5
         41
        10.0
        213
        2.0
         10
        10.0
         20
        10.0
         30
        0.0
         10
        20.0
         20
        20.0
         30
        0.0
         10
        30.0
         20
        20.0
         30
        0.0
          0
        ENDSEC
          0
        EOF
        """

        let doc = try importDXFString(dxf)
        let entities = doc.allEntities
        XCTAssertEqual(entities.count, 1, "Expected 1 LEADER entity")

        if let entity = entities.first, let geom = doc.resolvedGeometry(for: entity) {
            var lineCount = 0
            var fillPolyCount = 0
            var lastLineStart: Vector3 = .zero
            var lastLineEnd: Vector3 = .zero
            
            for prim in geom {
                switch prim {
                case .line(let start, let end, _):
                    lineCount += 1
                    lastLineStart = start
                    lastLineEnd = end
                case .fillPolygon(let points, _):
                    XCTAssertEqual(points.count, 3, "Arrowhead should be a triangle")
                    fillPolyCount += 1
                default:
                    XCTFail("Unexpected primitive type: \(prim)")
                }
            }
            
            XCTAssertEqual(fillPolyCount, 1, "Expected 1 filled arrowhead")
            XCTAssertEqual(lineCount, 2, "Expected 2 line segments")
            
            // Groups 41 (text width) and 213 (annotation offset) are
            // annotation metrics; they do not synthesize stored geometry.
            // The last segment is the vertex-defined landing itself,
            // (20, -20) -> (30, -20) after Y negation, unaffected by the
            // 213 offset.
            XCTAssertEqual(lastLineStart.x, 20.0, accuracy: 0.001)
            XCTAssertEqual(lastLineEnd.x, 30.0, accuracy: 0.001)
            XCTAssertEqual(lastLineStart.y, -20.0, accuracy: 0.001)
            XCTAssertEqual(lastLineEnd.y, -20.0, accuracy: 0.001)
        }
    }

    // MARK: - MTEXT alignment code and LEADER arrow scale/orientation

    func testMTextAlignmentCodeDoesNotCenterParagraph() throws {
        // AutoCAD writes \A1; (stacked-text vertical alignment, default
        // center) at the start of nearly every MTEXT string. It must not be
        // treated as paragraph justification.
        // Note: \PW/ contains a genuine \P paragraph break, so this parses
        // as two paragraphs (matching the two rendered lines).
        let formatted = MTEXTFormatter.parse("\\A1;PROVIDE 20 MIN. DOOR\\PW/ SELF CLOSING HINGES")
        XCTAssertEqual(formatted.paragraphs.count, 2)
        for paragraph in formatted.paragraphs {
            XCTAssertEqual(paragraph.alignment, 0, "\\A1; must leave paragraph alignment at inherit (0)")
        }
        XCTAssertNil(formatted.paragraphs[0].stackAlignment, "default \\A1; carries no explicit stack alignment")
        let serialized = MTEXTFormatter.serialize(formatted)
        XCTAssertFalse(serialized.contains("qc"), "round-trip must not emit paragraph-center justification, got: \(serialized)")
    }

    func testMTextExplicitStackAlignmentRoundTrips() throws {
        let formatted = MTEXTFormatter.parse("\\A0;\\S1#2; done")
        XCTAssertEqual(formatted.paragraphs[0].stackAlignment, 0)
        XCTAssertEqual(formatted.paragraphs[0].alignment, 0)
        XCTAssertTrue(MTEXTFormatter.serialize(formatted).contains("\\A0;"))

        let plain = MTEXTFormatter.parse("just text")
        XCTAssertNil(plain.paragraphs[0].stackAlignment)
        XCTAssertFalse(MTEXTFormatter.serialize(plain).contains("\\A"))
    }

    func testImportDXFWithMTextAlignmentCodeStaysLeftAnchored() throws {
        // Mirrors floorplan.dxf handle 1450: width-0 MTEXT, attachment 1
        // (top-left), raw text starting with \A1;.
        let dxf = """
        0
        SECTION
          2
        ENTITIES
          0
        MTEXT
          8
        0
         10
        100.0
         20
        50.0
         30
        0.0
         40
        6.0
         41
        0.0
         71
        1
          1
        \\A1;PROVIDE 20 MIN. DOOR\\PW/ SELF CLOSING HINGES
          0
        ENDSEC
          0
        EOF
        """
        let doc = try importDXFString(dxf)
        let entities = doc.allEntities
        XCTAssertEqual(entities.count, 1)
        let entity = try XCTUnwrap(entities.first)
        XCTAssertEqual(entity.xdata["dxf.alignH"], .int(0))
        XCTAssertEqual(entity.xdata["dxf.alignV"], .int(3))
        guard case .string(let json) = entity.xdata["dxf.formattedText"] else {
            return XCTFail("expected dxf.formattedText xdata")
        }
        let formatted = try JSONDecoder().decode(
            FormattedText.self, from: Data(json.utf8))
        XCTAssertEqual(formatted.paragraphs[0].alignment, 0,
                       "\\A1; must not center the paragraph")
    }

    func testImportDXFWithMTextCenterAttachmentDecomposesJustification() throws {
        // MTEXT group 71 = 5 is middle-center; the bridge renders from
        // dxf.alignH/dxf.alignV, which must reflect the attachment point.
        let dxf = """
        0
        SECTION
          2
        ENTITIES
          0
        MTEXT
          8
        0
         10
        100.0
         20
        50.0
         30
        0.0
         40
        6.0
         41
        0.0
         71
        5
          1
        CENTERED NOTE
          0
        ENDSEC
          0
        EOF
        """
        let doc = try importDXFString(dxf)
        let entity = try XCTUnwrap(doc.allEntities.first)
        XCTAssertEqual(entity.xdata["dxf.alignH"], .int(1))
        XCTAssertEqual(entity.xdata["dxf.alignV"], .int(2))
    }

    func testImportDXFWithLegacyLeaderAppliesDimscale() throws {
        // DIMSTYLE BIGDIM: DIMSCALE 32, DIMASZ 0.15625 -> effective arrow 5.0.
        let dxf = """
        0
        SECTION
          2
        TABLES
          0
        TABLE
          2
        DIMSTYLE
         70
        1
          0
        DIMSTYLE
          2
        BIGDIM
         40
        32.0
         41
        0.15625
        140
        2.5
          0
        ENDTAB
          0
        ENDSEC
          0
        SECTION
          2
        ENTITIES
          0
        LEADER
          8
        0
          3
        BIGDIM
         71
        1
         72
        0
         76
        3
         10
        10.0
         20
        10.0
         30
        0.0
         10
        20.0
         20
        10.0
         30
        0.0
         10
        30.0
         20
        10.0
         30
        0.0
          0
        ENDSEC
          0
        EOF
        """
        let doc = try importDXFString(dxf)
        let entity = try XCTUnwrap(doc.allEntities.first)
        let geom = try XCTUnwrap(doc.resolvedGeometry(for: entity))
        let tip = Vector3(x: 10.0, y: -10.0, z: 0.0)
        var arrowPoints: [Vector3] = []
        for prim in geom {
            if case .fillPolygon(let points, _) = prim {
                arrowPoints = points
            }
        }
        XCTAssertEqual(arrowPoints.count, 3, "expected closed-filled arrowhead triangle")
        XCTAssertTrue(arrowPoints.contains(where: { $0.distance(to: tip) < 1e-9 }),
                      "arrowhead tip must sit on the leader's first vertex")
        // Axial extent: the triangle corners flare sideways, so project onto
        // the leader direction instead of measuring corner distance.
        let axis5 = Vector3(x: 1.0, y: 0.0, z: 0.0)
        let projections5 = arrowPoints.map { ($0 - tip).dot(axis5) }
        XCTAssertEqual(projections5.max() ?? 0, 5.0, accuracy: 0.01,
                       "arrowhead extent must be DIMASZ x DIMSCALE (0.15625 x 32)")
        XCTAssertEqual(projections5.min() ?? 0, 0.0, accuracy: 1e-9,
                       "arrowhead base must start at the leader tip")
    }

    func testImportDXFWithLegacyLeaderCustomArrowOrientation() throws {
        // Block authored per AutoCAD convention: tip at origin, body in -X,
        // unit size. Rendered arrow must extend from the tip toward the tail.
        let dxf = """
        0
        SECTION
          2
        TABLES
          0
        TABLE
          2
        DIMSTYLE
         70
        1
          0
        DIMSTYLE
          2
        CUSTDIM
          5
        MYARROW
         40
        1.0
         41
        2.0
          0
        ENDTAB
          0
        ENDSEC
          0
        SECTION
          2
        BLOCKS
          0
        BLOCK
          8
        0
          2
        MYARROW
         70
        0
         10
        0.0
         20
        0.0
         30
        0.0
          0
        LINE
          8
        0
         10
        0.0
         20
        0.0
         30
        0.0
         11
        -1.0
         21
        0.2
         31
        0.0
          0
        LINE
          8
        0
         10
        0.0
         20
        0.0
         30
        0.0
         11
        -1.0
         21
        -0.2
         31
        0.0
          0
        ENDBLK
          0
        ENDSEC
          0
        SECTION
          2
        ENTITIES
          0
        LEADER
          8
        0
          3
        CUSTDIM
         71
        1
         72
        0
         76
        2
         10
        0.0
         20
        0.0
         30
        0.0
         10
        10.0
         20
        0.0
         30
        0.0
          0
        ENDSEC
          0
        EOF
        """
        let doc = try importDXFString(dxf)
        let entity = try XCTUnwrap(doc.allEntities.first)
        let geom = try XCTUnwrap(doc.resolvedGeometry(for: entity))
        let tip = Vector3(x: 0.0, y: 0.0, z: 0.0)
        var arrowEnds: [Vector3] = []
        for prim in geom {
            if case .line(let start, let end, _) = prim {
                // Leader segment is 10 long; arrow strokes are ~2 long.
                if start.distance(to: end) < 5.0 {
                    arrowEnds.append(start.distance(to: tip) < 1e-9 ? end : start)
                }
            }
        }
        XCTAssertEqual(arrowEnds.count, 2, "expected two custom arrow strokes, got \(geom)")
        for end in arrowEnds {
            XCTAssertGreaterThanOrEqual(end.x, -1e-9,
                "arrow body must extend toward the tail (+X), not past the tip")
        }
        let extent = arrowEnds.map { $0.distance(to: tip) }.max() ?? 0
        XCTAssertEqual(extent, 2.0, accuracy: 0.05,
                       "unit block scaled by DIMASZ (2.0) x DIMSCALE (1.0)")
    }

    func testImportDXFWithLegacyLeaderDimstyleOverrideScale() throws {
        // Per-entity DSTYLE XData overrides DIMASZ (41) and DIMSCALE (40):
        // effective arrow = 0.5 x 8.0 = 4.0.
        let dxf = """
        0
        SECTION
          2
        ENTITIES
          0
        LEADER
          8
        0
          3
        DSTY
         71
        1
         72
        0
         76
        2
        1001
        ACAD
        1000
        DSTYLE
        1002
        {
        1070
        41
        1040
        0.5
        1070
        40
        1040
        8.0
        1002
        }
         10
        0.0
         20
        0.0
         30
        0.0
         10
        10.0
         20
        0.0
         30
        0.0
          0
        ENDSEC
          0
        EOF
        """
        let doc = try importDXFString(dxf)
        let entity = try XCTUnwrap(doc.allEntities.first)
        let geom = try XCTUnwrap(doc.resolvedGeometry(for: entity))
        let tip = Vector3(x: 0.0, y: 0.0, z: 0.0)
        var arrowPoints: [Vector3] = []
        for prim in geom {
            if case .fillPolygon(let points, _) = prim {
                arrowPoints = points
            }
        }
        XCTAssertEqual(arrowPoints.count, 3)
        let axis4 = Vector3(x: 1.0, y: 0.0, z: 0.0)
        let projections4 = arrowPoints.map { ($0 - tip).dot(axis4) }
        XCTAssertEqual(projections4.max() ?? 0, 4.0, accuracy: 0.01,
                       "DSTYLE DIMASZ override (0.5) x DIMSCALE override (8.0)")
        XCTAssertEqual(projections4.min() ?? 0, 0.0, accuracy: 1e-9,
                       "arrowhead base must start at the leader tip")
    }

    func testBlockNestedLegacyLeaderHonorsDStyleArrowSizeAndDimclrdColor() throws {
        // Mirrors ZPATA / DAD64: LEADER nested in a block on yellow layer `cotas`,
        // referencing DIMSTYLE `acero` (DIMSCALE=0, DIMASZ=0.08, DIMCLRD=8 gray,
        // DIMBLK=_ArchTick), with per-entity DSTYLE overrides DIMASZ=0.15,
        // DIMLDRBLK=0 (handle 0 -> closed filled), DIMSCALE=1.0.
        let dxf = """
        0
        SECTION
          2
        TABLES
          0
        TABLE
          2
        LAYER
         70
             2
          0
        LAYER
          2
        0
         70
             0
         62
             7
          6
        CONTINUOUS
          0
        LAYER
          2
        cotas
         70
             0
         62
            50
          6
        CONTINUOUS
          0
        ENDTAB
          0
        TABLE
          2
        DIMSTYLE
         70
             1
          0
        DIMSTYLE
          2
        acero
         70
             0
          5
        _ArchTick
         40
        0.0
         41
        0.08
        176
             8
          0
        ENDTAB
          0
        ENDSEC
          0
        SECTION
          2
        BLOCKS
          0
        BLOCK
          8
        0
          2
        ZPATA_LEADER
         70
             0
         10
        0.0
         20
        0.0
         30
        0.0
          3
        ZPATA_LEADER
          0
        LEADER
          8
        cotas
          3
        acero
         71
        1
         72
        0
         73
        3
         76
        3
         10
        -0.15
         20
        1.65
         30
        0.0
         10
        2.33
         20
        2.53
         30
        0.0
         10
        3.99
         20
        2.53
         30
        0.0
        1001
        ACAD
        1000
        DSTYLE
        1002
        {
        1070
        41
        1040
        0.15
        1070
        341
        1005
        0
        1070
        40
        1040
        1.0
        1070
        77
        1070
        0
        1002
        }
          0
        ENDBLK
          0
        ENDSEC
          0
        SECTION
          2
        ENTITIES
          0
        INSERT
          8
        0
          2
        ZPATA_LEADER
         10
        0.0
         20
        0.0
         30
        0.0
          0
        ENDSEC
          0
        EOF
        """
        let tmpFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("test_block_leader_\(UUID().uuidString).dxf")
        try dxf.write(to: tmpFile, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: tmpFile) }

        let result = try DXFImporter.importDXF(filePath: tmpFile.path)
        let block = try XCTUnwrap(result.blocks.first { $0.name == "ZPATA_LEADER" })

        var arrowIndices: [Int] = []
        var arrowPoints: [Vector3] = []
        var arrowColor: ColorRGBA?
        for (idx, prim) in block.geometry.enumerated() {
            if case .fillPolygon(let points, let color) = prim {
                arrowIndices.append(idx)
                arrowPoints = points
                arrowColor = color
            }
        }
        XCTAssertEqual(arrowIndices.count, 1)
        XCTAssertEqual(arrowPoints.count, 3)

        let tip = Vector3(x: -0.15, y: -1.65, z: 0.0)
        let next = Vector3(x: 2.33, y: -2.53, z: 0.0)
        let dir = (next - tip).normalized
        let perp = Vector3(x: -dir.y, y: dir.x, z: 0.0)
        let along = arrowPoints.map { ($0 - tip).dot(dir) }
        let across = arrowPoints.map { ($0 - tip).dot(perp) }

        XCTAssertEqual(along.min() ?? -1, 0.0, accuracy: 1e-6)
        XCTAssertEqual(along.max() ?? -1, 0.15, accuracy: 1e-6)
        XCTAssertEqual((across.max() ?? 0) - (across.min() ?? 0), 0.15 * 0.375, accuracy: 1e-6)

        let expectedGray = DXFColorTable.aciToRGBA(8, color24: -1)
        XCTAssertEqual(arrowColor, expectedGray)
        if let idx = arrowIndices.first {
            XCTAssertEqual(block.primitiveStyles[idx]?.color, expectedGray)
        }
    }

    func testDumpLosAngelesLayers() throws {
        let filePath = findTestFile("los-angeles.dxf")
        guard FileManager.default.fileExists(atPath: filePath) else {
            print("Skipping testDumpLosAngelesLayers: los-angeles.dxf not found.")
            return
        }
        let (layers, _, entities, _, _, _) = try DXFImporter.importDXF(filePath: filePath)
        print("--- los-angeles.dxf LAYERS ---")
        for layer in layers {
            print("Layer name: \(layer.name), lineWeight: \(layer.lineWeight), color: \(layer.color)")
        }

        var maxPolylineWidth = 0.0
        var entitiesWithPolylineWidth = 0
        var maxWeight = 0.0
        var entitiesWithExplicitWeight = 0
        var countGreaterThan025 = 0
        var sampleWeights: [Double] = []

        var entityTypeCounts: [String: Int] = [:]

        for entity in entities {
            let typeStr: String
            if entity.blockID != nil {
                typeStr = "INSERT(block)"
            } else if let geom = entity.localGeometry {
                typeStr = "LOOSE(\(geom.map { "\($0)" }.joined(separator: ",")))"
            } else {
                typeStr = "EMPTY"
            }
            entityTypeCounts[typeStr, default: 0] += 1

            if let pwv = entity.xdata["dxf.polylineWidth"], case .double(let d) = pwv {
                entitiesWithPolylineWidth += 1
                if d > maxPolylineWidth {
                    maxPolylineWidth = d
                }
            }
            if let lwv = entity.xdata["dxf.lineWeight"], case .double(let d) = lwv {
                entitiesWithExplicitWeight += 1
                if d > maxWeight {
                    maxWeight = d
                }
            }
            
            // Resolve actual weight using layer table
            let layerID = entity.layerID
            let layer = layers.first(where: { $0.handle == layerID })
            let lw: Double
            if let lwv = entity.xdata["dxf.lineWeight"], case .double(let d) = lwv {
                lw = d
            } else if let l = layer {
                lw = l.lineWeight
            } else {
                lw = 0.25
            }
            
            if lw > 0.25 {
                countGreaterThan025 += 1
                if sampleWeights.count < 10 {
                    sampleWeights.append(lw)
                }
            }
        }
        
        print("--- Entity statistics ---")
        print("Total entities: \(entities.count)")
        print("Entity type counts:")
        for (k, v) in entityTypeCounts.sorted(by: { $0.value > $1.value }) {
            let prefix = k.prefix(100) // Truncate if long
            print("  \(prefix): \(v)")
        }
    }
    @MainActor
    func testMechanicalSampleImportsModelAndNamedSheets() throws {
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sampleURL = repositoryRoot.appendingPathComponent("Mechanical Sample.dxf")
        guard FileManager.default.fileExists(atPath: sampleURL.path) else {
            throw XCTSkip("Mechanical Sample.dxf is not available")
        }

        let imported = try DXFImporter.importDXFViews(filePath: sampleURL.path)
        XCTAssertEqual(imported.views.map(\.name), [
            "Model",
            "Assembly",
            "Casting Locator and Support",
            "Gearmotor Mount",
        ])
        XCTAssertEqual(imported.views.first?.kind, .model)
        XCTAssertTrue(imported.views.dropFirst().allSatisfy { $0.kind == .sheet })
        XCTAssertTrue(imported.views.allSatisfy { !$0.entities.isEmpty })
        XCTAssertGreaterThan(imported.views[0].entities.count, 100)
        XCTAssertTrue(imported.views.dropFirst().allSatisfy { $0.entities.count > 1 })
        XCTAssertTrue(imported.views.dropFirst().allSatisfy {
            $0.entities.contains(where: { $0.blockID != nil })
        })
        let assemblyPaperBlock = try XCTUnwrap(
            imported.blocks.first(where: { $0.name == "*Paper_Space3" })
        )
        XCTAssertGreaterThan(
            assemblyPaperBlock.geometry.count, 150,
            "Assembly sheet should include expanded anonymous dimension blocks"
        )
        XCTAssertTrue(
            assemblyPaperBlock.geometry.contains(where: {
                if case .text(_, let text, _, _, _, _, _, _, _) = $0 {
                    return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }
                return false
            }),
            "Assembly sheet should preserve text from anonymous dimension blocks"
        )
        let gearmotorView = try XCTUnwrap(
            imported.views.first(where: { $0.name == "Gearmotor Mount" })
        )
        XCTAssertGreaterThan(
            gearmotorView.entities.count, 1_000,
            "Gearmotor sheet should include its status-1 contextual model viewport"
        )
    }

    @MainActor
    func testPirateShipOwnerlessEntitiesRemainInModelSpace() throws {
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sampleURL = repositoryRoot.appendingPathComponent(
            "#186-841 - KOMPAN, Inc. - Pirate Ship.dxf"
        )
        guard FileManager.default.fileExists(atPath: sampleURL.path) else {
            throw XCTSkip("Pirate Ship DXF is not available")
        }

        let imported = try DXFImporter.importDXFViews(filePath: sampleURL.path)
        let model = try XCTUnwrap(imported.views.first)
        XCTAssertEqual(model.kind, .model)
        XCTAssertGreaterThan(
            model.entities.count, 3_500,
            "Entities without 330/67 tags implicitly belong to model space"
        )
    }

    @MainActor
    func testMlineImportAndHandlePreservation() throws {
        let dxfContent = """
          0
        SECTION
          2
        ENTITIES
          0
        MLINE
          5
        6DC3
        330
        1F
        100
        AcDbEntity
          8
        B-WALL-2
        100
        AcDbMline
          2
        STANDARD
        340
        18
         40
        100.0
         70
             1
         71
             1
         72
             2
         73
             2
         10
        1250.0
         20
        20506.5
         30
        0.0
        210
        0.0
        220
        0.0
        230
        1.0
         11
        1250.0
         21
        20506.5
         31
        0.0
         12
        1.0
         22
        0.0
         32
        0.0
         13
        0.0
         23
        1.0
         33
        0.0
         74
             2
         41
        50.0
         41
        0.0
         75
             0
         74
             2
         41
        -50.0
         41
        0.0
         75
             0
         11
        2025.0
         21
        20506.5
         31
        0.0
         12
        1.0
         22
        0.0
         32
        0.0
         13
        0.0
         23
        1.0
         33
        0.0
         74
             2
         41
        50.0
         41
        0.0
         75
             0
         74
             2
         41
        -50.0
         41
        0.0
         75
             0
          0
        ENDSEC
          0
        SECTION
          2
        OBJECTS
          0
        MLINESTYLE
          5
        18
        100
        AcDbMlineStyle
          2
        STANDARD
         70
             0
          3
        
         62
           256
         51
        90.0
         52
        90.0
         71
             2
         49
        0.5
         62
           256
          6
        BYLAYER
         49
        -0.5
         62
           256
          6
        BYLAYER
          0
        ENDSEC
          0
        EOF
        """

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("test_mline_\(UUID().uuidString).dxf")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        try dxfContent.write(to: tempURL, atomically: true, encoding: .utf8)

        let imported = try DXFImporter.importDXFViews(filePath: tempURL.path)
        XCTAssertEqual(imported.entities.count, 1)
        let entity = try XCTUnwrap(imported.entities.first)
        XCTAssertEqual(entity.xdata["dxf.handle"], .string("6DC3"))
        XCTAssertEqual(entity.xdata["dxf.mlineStyle"], .string("STANDARD"))
        XCTAssertEqual(entity.xdata["dxf.mlineScale"], .double(100.0))
        XCTAssertEqual(entity.xdata["dxf.mlineJustification"], .int(1))

        let geometry = try XCTUnwrap(entity.localGeometry)
        XCTAssertEqual(geometry.count, 2)
        if case .line(let s1, let e1, _) = geometry[0],
           case .line(let s2, let e2, _) = geometry[1] {
            XCTAssertEqual(s1.x, 1250.0, accuracy: 1e-6)
            XCTAssertEqual(e1.x, 2025.0, accuracy: 1e-6)
            XCTAssertEqual(s1.y, -20556.5, accuracy: 1e-6)
            XCTAssertEqual(e1.y, -20556.5, accuracy: 1e-6)

            XCTAssertEqual(s2.x, 1250.0, accuracy: 1e-6)
            XCTAssertEqual(e2.x, 2025.0, accuracy: 1e-6)
            XCTAssertEqual(s2.y, -20456.5, accuracy: 1e-6)
            XCTAssertEqual(e2.y, -20456.5, accuracy: 1e-6)
        } else {
            XCTFail("Expected 2 line primitives for MLINE")
        }
    }

    @MainActor
    func testOverallViewportDoesNotDuplicateSheet() throws {
        // Regression test: a layout whose only viewport is the overall
        // paper-space viewport (ID 1) must show its paper geometry alone.
        // Projecting model space through it overlays a duplicate copy of any
        // sheet graphics that also exist in model space (ghost double).
        // A layout with no paper geometry at all keeps the synthetic fit
        // fallback so Model-only drawings still populate empty sheets.
        let dxfContent = """
          0
        SECTION
          2
        TABLES
          0
        TABLE
          2
        BLOCK_RECORD
         70
             3
          0
        BLOCK_RECORD
          5
        1
          2
        *MODEL_SPACE
          0
        BLOCK_RECORD
          5
        2
          2
        *Paper_Space
          0
        BLOCK_RECORD
          5
        3
          2
        *Paper_Space0
          0
        BLOCK_RECORD
          5
        4
          2
        *Paper_Space1
          0
        ENDTAB
          0
        ENDSEC
          0
        SECTION
          2
        BLOCKS
          0
        BLOCK
          5
        10
          2
        *MODEL_SPACE
         70
             0
         10
        0.0
         20
        0.0
         30
        0.0
          0
        ENDBLK
          0
        BLOCK
          5
        20
          2
        *Paper_Space
         70
             0
         10
        0.0
         20
        0.0
         30
        0.0
          0
        ENDBLK
          0
        BLOCK
          5
        30
          2
        *Paper_Space0
         70
             0
         10
        0.0
         20
        0.0
         30
        0.0
          0
        ENDBLK
          0
        BLOCK
          5
        31
          2
        *Paper_Space1
         70
             0
         10
        0.0
         20
        0.0
         30
        0.0
          0
        INSERT
          5
        A4
        330
        4
        100
        AcDbEntity
         60
             1
          8
        signature
        100
        AcDbBlockReference
          2
        MISSING_BLOCK
         10
        0.0
         20
        0.0
         30
        0.0
          0
        VIEWPORT
          5
        A5
        330
        4
        100
        AcDbEntity
         67
             1
          8
        0
        100
        AcDbViewport
         10
        4.0
         20
        5.5
         30
        0.0
         40
        8.0
         41
        10.0
         12
        4.0
         22
        5.5
         17
        0.0
         27
        0.0
         37
        0.0
         45
        10.0
         68
             0
         69
             0
          0
        ENDBLK
          0
        ENDSEC
          0
        SECTION
          2
        ENTITIES
          0
        LINE
          5
        A1
        330
        1
        100
        AcDbEntity
          8
        0
        100
        AcDbLine
         10
        0.0
         20
        0.0
         30
        0.0
         11
        10.0
         21
        5.0
         31
        0.0
          0
        LINE
          5
        A2
        330
        2
        100
        AcDbEntity
         67
             1
          8
        0
        100
        AcDbLine
         10
        0.0
         20
        0.0
         30
        0.0
         11
        10.0
         21
        5.0
         31
        0.0
          0
        VIEWPORT
          5
        A3
        330
        2
        100
        AcDbEntity
         67
             1
          8
        0
        100
        AcDbViewport
         10
        5.0
         20
        2.5
         30
        0.0
         40
        10.0
         41
        5.0
         12
        5.0
         22
        2.5
         17
        0.0
         27
        0.0
         37
        0.0
         45
        5.0
         68
             1
         69
             1
          0
        ENDSEC
          0
        SECTION
          2
        OBJECTS
          0
        LAYOUT
          5
        50
        330
        0
        100
        AcDbLayout
          1
        Model
         70
             1
         71
             0
         10
        0.0
         20
        0.0
         11
        12.0
         21
        9.0
        330
        1
          0
        LAYOUT
          5
        51
        330
        0
        100
        AcDbLayout
          1
        PDF
         70
             1
         71
             1
         10
        0.0
         20
        0.0
         11
        8.5
         21
        11.0
        330
        2
          0
        LAYOUT
          5
        52
        330
        0
        100
        AcDbLayout
          1
        EMPTY
         70
             1
         71
             2
         10
        0.0
         20
        0.0
         11
        8.5
         21
        11.0
        330
        3
          0
        LAYOUT
          5
        53
        330
        0
        100
        AcDbLayout
          1
        LEGACY
         70
             1
         71
             3
         10
        0.0
         20
        0.0
         11
        8.5
         21
        11.0
        330
        4
          0
        ENDSEC
          0
        EOF
        """

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("test_sheet_ghost_\(UUID().uuidString).dxf")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        try dxfContent.write(to: tempURL, atomically: true, encoding: .utf8)

        let imported = try DXFImporter.importDXFViews(filePath: tempURL.path)
        XCTAssertEqual(imported.views.map(\.name), ["Model", "PDF", "EMPTY", "LEGACY"])

        let pdfView = try XCTUnwrap(imported.views.first(where: { $0.name == "PDF" }))
        XCTAssertEqual(pdfView.kind, .sheet)
        XCTAssertEqual(
            pdfView.entities.count, 1,
            "PDF sheet must show its paper line only; the overall viewport (ID 1) must not project model space on top"
        )
        XCTAssertFalse(
            pdfView.entities.contains(where: { $0.xdata["dxf.viewport.projected"] == .bool(true) }),
            "No model entity may be projected into a sheet that has no floating viewport"
        )

        let emptyView = try XCTUnwrap(imported.views.first(where: { $0.name == "EMPTY" }))
        XCTAssertEqual(emptyView.entities.count, 1)
        XCTAssertEqual(
            emptyView.entities.first?.xdata["dxf.viewport.synthetic"], .bool(true),
            "Effectively-empty sheets keep the synthetic fit fallback"
        )

        // A legacy layout whose paper holds only an invisible INSERT and
        // switched-off viewports (like SS-5's Layout1) is also effectively
        // empty: it still gets the model fit instead of rendering blank.
        let legacyView = try XCTUnwrap(imported.views.first(where: { $0.name == "LEGACY" }))
        XCTAssertEqual(legacyView.entities.count, 1)
        XCTAssertEqual(
            legacyView.entities.first?.xdata["dxf.viewport.synthetic"], .bool(true),
            "A sheet with only invisible/raster paper content keeps the synthetic fit fallback"
        )
    }

    // MARK: - Legacy panned-viewport recentering (SHEET 5 UPHILL)

    /// Minimal UPHILL-like sheet: one centred Window/Fit viewport whose
    /// stored view centre misses the model title frame by ~8.5% of the model
    /// window (real ASD151 numbers, rounded). `model` selects the model
    /// content: `.frame` draws the 223.34 x 134.34 title border the viewport
    /// should centre on, `.scrap` a lone line that forms no frame.
    private enum LegacyPanModel { case frame, scrap }
    private func uphillDXFLines(_ out: inout [String], model: LegacyPanModel) {
        // Valid hex handles (B0-B3): non-hex handles all parse to 0 and
        // collapse downstream, starving frame detection. Lines are appended
        // as explicit code/value rows (joined with "\n" by the caller) so no
        // triple-quoted block seam can glue an entity boundary shut.
        func line(_ handle: String, _ layer: String,
                  _ ax: Double, _ ay: Double, _ bx: Double, _ by: Double) {
            out += ["0", "LINE", "5", handle, "330", "1",
                    "100", "AcDbEntity", "8", layer,
                    "100", "AcDbLine",
                    "10", "\(ax)", "20", "\(ay)", "30", "0.0",
                    "11", "\(bx)", "21", "\(by)", "31", "0.0"]
        }
        switch model {
        case .frame:
            line("B0", "Border", -49.676, 31.594, 173.663, 31.594)
            line("B1", "Border", 173.663, 31.594, 173.663, 165.937)
            line("B2", "Border", 173.663, 165.937, -49.676, 165.937)
            line("B3", "Border", -49.676, 165.937, -49.676, 31.594)
        case .scrap:
            line("B0", "0", 0.0, 100.0, 10.0, 90.0)
        }
    }
    private func uphillLikeDXF(plotFlags: Int, model: LegacyPanModel) -> String {
        var modelRows: [String] = []
        uphillDXFLines(&modelRows, model: model)
        let modelEntities = modelRows.joined(separator: "\n")
        return """
          0
        SECTION
          2
        TABLES
          0
        TABLE
          2
        BLOCK_RECORD
         70
            2
          0
        BLOCK_RECORD
          5
        1
          2
        *MODEL_SPACE
          0
        BLOCK_RECORD
          5
        2
          2
        *Paper_Space
          0
        ENDTAB
          0
        ENDSEC
          0
        SECTION
          2
        BLOCKS
          0
        BLOCK
          5
        10
          2
        *MODEL_SPACE
         70
            0
         10
        0.0
         20
        0.0
         30
        0.0
          0
        ENDBLK
          0
        BLOCK
          5
        20
          2
        *Paper_Space
         70
            0
         10
        0.0
         20
        0.0
         30
        0.0
          0
        ENDBLK
          0
        ENDSEC
          0
        SECTION
          2
        ENTITIES
        \(modelEntities)
          0
        VIEWPORT
          5
        A5
        330
        2
        100
        AcDbEntity
         67
            1
          8
        0
        100
        AcDbViewport
         10
        845.657
         20
        288.702
         30
        0.0
         40
        499.827
         41
        300.678
         12
        42.372
         22
        98.771
         17
        0.0
         27
        0.0
         37
        0.0
         45
        138.353
         50
        0.0
         51
        0.0
         68
            2
         69
            2
          0
        ENDSEC
          0
        SECTION
          2
        OBJECTS
          0
        LAYOUT
          5
        50
        330
        0
        100
        AcDbLayout
          1
        Model
         70
            1
         71
            0
         10
        0.0
         20
        0.0
         11
        12.0
         21
        9.0
        330
        1
          0
        LAYOUT
          5
        51
        330
        0
        100
        AcDbPlotSettings
         44
        279.4
         45
        431.8
         40
        5.027
         41
        5.027
         42
        5.027
         43
        5.027
         46
        7.874
         47
        0.0
         48
        602.98
         49
        142.71
         140
        1088.32
         141
        434.67
         142
        1.0
         143
        29.23048850197423
         70
        \(plotFlags)
         72
            0
         73
            1
         74
            4
         75
            0
        100
        AcDbLayout
          1
        UPHILL
         70
            1
         71
            1
         10
        0.0
         20
        0.0
         11
        12.0
         21
        9.0
        330
        2
          0
        ENDSEC
          0
        EOF
        """
    }

    private func importUphillLike(plotFlags: Int, model: LegacyPanModel) throws
        -> (view: DXFDrawingView, viewport: DXFImporter.SheetViewport)
    {
        let tmpFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("uphill_\(UUID().uuidString).dxf")
        defer { try? FileManager.default.removeItem(at: tmpFile) }
        try uphillLikeDXF(plotFlags: plotFlags, model: model)
            .write(to: tmpFile, atomically: true, encoding: .utf8)
        let imported = try DXFImporter.importDXFViews(filePath: tmpFile.path)
        let view = try XCTUnwrap(imported.views.first(where: { $0.name == "UPHILL" }))
        let viewport = try XCTUnwrap(view.storedViewportDefinitions.first(where: { $0.id == 2 }))
        return (view, viewport)
    }

    /// A centred Window/Fit sheet whose floating viewport is panned off the
    /// model title frame must recenter the view on the frame (SHEET 5 UPHILL:
    /// stored centre (42.372, 98.771) vs frame centre (61.9935, 98.7655), a
    /// 19.62-unit X-only miss that printed as a 105pt right-edge spill).
    func testLegacyPannedViewportRecentersOnModelFrame() throws {
        let (view, viewport) = try importUphillLike(plotFlags: 692, model: .frame)
        // The definition itself is repaired: view centre lands on the frame.
        XCTAssertEqual(viewport.viewCenterX, 61.9935, accuracy: 1e-6)
        XCTAssertEqual(viewport.viewCenterY, 98.7655, accuracy: 1e-6)
        // The paper frame does not move: only the view recenters.
        XCTAssertEqual(viewport.paperRect.minX, 845.657 - 499.827 / 2.0, accuracy: 1e-9)
        XCTAssertEqual(viewport.paperRect.maxX, 845.657 + 499.827 / 2.0, accuracy: 1e-9)
        // The projected frame lands exactly on the paper frame.
        let projected = view.entities.filter {
            $0.xdata["dxf.viewport.projected"] == .bool(true)
        }
        XCTAssertFalse(projected.isEmpty, "expected projected frame geometry")
        var union: BoundingBox3D? = nil
        for entity in projected {
            guard let box = entity.worldBoundingBox else { continue }
            if let u = union {
                union = u.union(with: box)
            } else {
                union = box
            }
        }
        let bounds = try XCTUnwrap(union)
        let rect = viewport.paperRect
        XCTAssertEqual((bounds.min.x + bounds.max.x) * 0.5,
                       (rect.minX + rect.maxX) * 0.5, accuracy: 1e-6)
        XCTAssertEqual((bounds.min.y + bounds.max.y) * 0.5,
                       (rect.minY + rect.maxY) * 0.5, accuracy: 1e-6)
        XCTAssertGreaterThanOrEqual(bounds.min.x, rect.minX - 1e-6)
        XCTAssertGreaterThanOrEqual(bounds.min.y, rect.minY - 1e-6)
        XCTAssertLessThanOrEqual(bounds.max.x, rect.maxX + 1e-6)
        XCTAssertLessThanOrEqual(bounds.max.y, rect.maxY + 1e-6)
    }

    /// Same sheet without the Center flag: the stored view must pass through
    /// untouched (faithful import wins when the sheet is not centred).
    func testLegacyPannedViewportSkippedWhenNotCentered() throws {
        let (_, viewport) = try importUphillLike(plotFlags: 688, model: .frame)
        XCTAssertEqual(viewport.viewCenterX, 42.372, accuracy: 1e-9)
        XCTAssertEqual(viewport.viewCenterY, 98.771, accuracy: 1e-9)
    }

    /// Same centred sheet but no closed model frame: nothing to recenter on,
    /// so the stored view must pass through untouched.
    func testLegacyPannedViewportSkippedWithoutModelFrame() throws {
        let (_, viewport) = try importUphillLike(plotFlags: 692, model: .scrap)
        XCTAssertEqual(viewport.viewCenterX, 42.372, accuracy: 1e-9)
        XCTAssertEqual(viewport.viewCenterY, 98.771, accuracy: 1e-9)
    }

    /// A centre miss far below visibility (decimal dust, as on centred
    /// sheets) must not rewrite the stored definition.
    func testLegacyPannedViewportIgnoresSubvisibleOffset() {
        let layerID = UUID()
        func line(_ ax: Double, _ ay: Double, _ bx: Double, _ by: Double) -> CADEntity {
            CADEntity(layerID: layerID, localGeometry: [.line(
                start: Vector3(x: ax, y: ay, z: 0),
                end: Vector3(x: bx, y: by, z: 0))])
        }
        let entities = [
            line(-49.676, -31.594, 173.663, -31.594),
            line(173.663, -31.594, 173.663, -165.937),
            line(173.663, -165.937, -49.676, -165.937),
            line(-49.676, -165.937, -49.676, -31.594),
        ]
        XCTAssertEqual(DXFImporter.legacyModelFrames(in: entities).count, 1)
        let settings = CADPlotSettings(plotFlags: 692, plotType: 4)
        // 0.002 model units off the frame centre: ratio ~1e-5, no repair.
        let almost = DXFImporter.SheetViewport(
            paperCenterX: 845.657, paperCenterY: 288.702,
            paperWidth: 499.827, paperHeight: 300.678,
            status: 2, id: 2,
            viewCenterX: 61.9915, viewCenterY: 98.7655,
            viewTargetX: 0, viewTargetY: 0,
            viewHeight: 138.353, twistAngle: 0,
            layerName: "0")
        let kept = DXFImporter.recenteredLegacyFloatingViewports(
            [almost], settings: settings,
            modelEntities: entities, sheetName: "UPHILL")
        XCTAssertEqual(kept.count, 1)
        XCTAssertEqual(kept.first?.viewCenterX ?? 0, 61.9915, accuracy: 1e-12)
        XCTAssertEqual(kept.first?.viewCenterY ?? 0, 98.7655, accuracy: 1e-12)
    }

    /// Two same-size frames fighting over one viewport (runner-up inside
    /// 25%) stays faithful instead of guessing which detail the author meant.
    func testLegacyPannedViewportSkippedWhenFramesAmbiguous() {
        let layerID = UUID()
        func line(_ ax: Double, _ ay: Double, _ bx: Double, _ by: Double) -> CADEntity {
            CADEntity(layerID: layerID, localGeometry: [.line(
                start: Vector3(x: ax, y: ay, z: 0),
                end: Vector3(x: bx, y: by, z: 0))])
        }
        var segments: [(Double, Double, Double, Double)] = [
            (-49.676, -31.594, 173.663, -31.594),
            (173.663, -31.594, 173.663, -165.937),
            (173.663, -165.937, -49.676, -165.937),
            (-49.676, -165.937, -49.676, -31.594),
        ]
        // Decoy frame, same size, centred 15% of a window width away.
        segments += [
            (-34.797, -31.595, 188.543, -31.595),
            (188.543, -31.595, 188.543, -165.947),
            (188.543, -165.947, -34.797, -165.947),
            (-34.797, -165.947, -34.797, -31.595),
        ]
        let entities = segments.map { line($0.0, $0.1, $0.2, $0.3) }
        XCTAssertEqual(DXFImporter.legacyModelFrames(in: entities).count, 2)
        let settings = CADPlotSettings(plotFlags: 692, plotType: 4)
        let panned = DXFImporter.SheetViewport(
            paperCenterX: 845.657, paperCenterY: 288.702,
            paperWidth: 499.827, paperHeight: 300.678,
            status: 2, id: 2,
            viewCenterX: 42.372, viewCenterY: 98.771,
            viewTargetX: 0, viewTargetY: 0,
            viewHeight: 138.353, twistAngle: 0,
            layerName: "0")
        let kept = DXFImporter.recenteredLegacyFloatingViewports(
            [panned], settings: settings,
            modelEntities: entities, sheetName: "UPHILL")
        XCTAssertEqual(kept.count, 1)
        XCTAssertEqual(kept.first?.viewCenterX ?? 0, 42.372, accuracy: 1e-9)
        XCTAssertEqual(kept.first?.viewCenterY ?? 0, 98.771, accuracy: 1e-9)
    }

    /// Repairing an already-repaired definition is a no-op, so DXF/EAB
    /// round-trips of the corrected centre cannot drift or oscillate.
    func testLegacyPannedViewportRepairIsIdempotent() {
        let layerID = UUID()
        func line(_ ax: Double, _ ay: Double, _ bx: Double, _ by: Double) -> CADEntity {
            CADEntity(layerID: layerID, localGeometry: [.line(
                start: Vector3(x: ax, y: ay, z: 0),
                end: Vector3(x: bx, y: by, z: 0))])
        }
        // World coords (Y-negated) of the UPHILL title frame.
        let frame: [(Double, Double, Double, Double)] = [
            (-49.676, -31.594, 173.663, -31.594),
            (173.663, -31.594, 173.663, -165.937),
            (173.663, -165.937, -49.676, -165.937),
            (-49.676, -165.937, -49.676, -31.594),
        ]
        let entities = frame.map { line($0.0, $0.1, $0.2, $0.3) }
        let frames = DXFImporter.legacyModelFrames(in: entities)
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(frames.first?.minX ?? 0, -49.676, accuracy: 1e-9)
        XCTAssertEqual(frames.first?.maxY ?? 0, -31.594, accuracy: 1e-9)
        let settings = CADPlotSettings(plotFlags: 692, plotType: 4)
        // Already centred on the frame: the repair must leave it alone.
        let centred = DXFImporter.SheetViewport(
            paperCenterX: 845.657, paperCenterY: 288.702,
            paperWidth: 499.827, paperHeight: 300.678,
            status: 2, id: 2,
            viewCenterX: 61.9935, viewCenterY: 98.7655,
            viewTargetX: 0, viewTargetY: 0,
            viewHeight: 138.353, twistAngle: 0,
            layerName: "0")
        let kept = DXFImporter.recenteredLegacyFloatingViewports(
            [centred], settings: settings,
            modelEntities: entities, sheetName: "UPHILL")
        XCTAssertEqual(kept.count, 1)
        XCTAssertEqual(kept.first?.viewCenterX ?? 0, 61.9935, accuracy: 1e-9)
        XCTAssertEqual(kept.first?.viewCenterY ?? 0, 98.7655, accuracy: 1e-9)
        // Panned off the frame: the repair recenters it.
        let panned = DXFImporter.SheetViewport(
            paperCenterX: 845.657, paperCenterY: 288.702,
            paperWidth: 499.827, paperHeight: 300.678,
            status: 2, id: 2,
            viewCenterX: 42.372, viewCenterY: 98.771,
            viewTargetX: 0, viewTargetY: 0,
            viewHeight: 138.353, twistAngle: 0,
            layerName: "0")
        let fixed = DXFImporter.recenteredLegacyFloatingViewports(
            [panned], settings: settings,
            modelEntities: entities, sheetName: "UPHILL")
        XCTAssertEqual(fixed.count, 1)
        XCTAssertEqual(fixed.first?.viewCenterX ?? 0, 61.9935, accuracy: 1e-6)
        XCTAssertEqual(fixed.first?.viewCenterY ?? 0, 98.7655, accuracy: 1e-6)
    }

    /// An edge-defined SOLID hatch whose boundary loop is open (last edge
    /// end far from first edge start, like river hatch 39ED in
    /// historical-center-of-krasnoyarsk.dwg) must not be chord-filled.
    /// AutoCAD reports an open hatch boundary as an error; filling it paints
    /// the implicit closing chord across the drawing. A closed loop in the
    /// same hatch still fills.
    func testOpenSolidHatchLoopIsNotFilled() throws {
        // Loop 1: U-shape, three 10-unit sides, 10-unit gap — must be dropped.
        // Loop 2: closed 5-unit square at (100,100) — must fill.
        let dxf = """
        0
        SECTION
          2
        ENTITIES
          0
        HATCH
          8
        0
          2
        SOLID
         70
        1
         71
        0
         91
        2
         92
        1
         93
        3
         72
        1
         10
        0.0
         20
        0.0
         11
        10.0
         21
        0.0
         72
        1
         10
        10.0
         20
        0.0
         11
        10.0
         21
        10.0
         72
        1
         10
        10.0
         20
        10.0
         11
        0.0
         21
        10.0
         97
        0
         92
        1
         93
        4
         72
        1
         10
        100.0
         20
        100.0
         11
        105.0
         21
        100.0
         72
        1
         10
        105.0
         20
        100.0
         11
        105.0
         21
        105.0
         72
        1
         10
        105.0
         20
        105.0
         11
        100.0
         21
        105.0
         72
        1
         10
        100.0
         20
        105.0
         11
        100.0
         21
        100.0
         97
        0
         75
        0
         76
        1
          0
        ENDSEC
          0
        EOF
        """
        let doc = try importDXFString(dxf)
        var fills: [[Vector3]] = []
        for entity in doc.allEntities {
            guard let geom = doc.resolvedGeometry(for: entity) else { continue }
            for prim in geom {
                if case .fillComplexPolygon(let outer, _, _) = prim {
                    fills.append(outer)
                }
            }
        }
        XCTAssertEqual(
            fills.count, 1,
            "Only the closed loop must fill (got \(fills.map(\.count)))")
        let xs = fills[0].map(\.x)
        XCTAssertGreaterThanOrEqual(xs.min() ?? 0, 100.0, "Fill must be the square, not the U")
    }

    /// Edge stitching must preserve stored file order when every joint
    /// already connects: greedy nearest-neighbor stitching can take a
    /// wrong branch at shared vertices on dense maps (river hatch 9017),
    /// reordering edges and opening a closed loop.
    func testStitchHatchPathsPreservesFileOrder() {
        func edge(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double) -> CADPolyline {
            CADPolyline(points: [
                Vector3(x: x1, y: y1, z: 0), Vector3(x: x2, y: y2, z: 0),
            ])
        }
        // Open U in file order: kept as-is, still open.
        let u = [
            edge(0, 0, 10, 0), edge(10, 0, 10, 10), edge(10, 10, 0, 10),
        ]
        let stitchedU = DXFEntityConverter.stitchHatchPathsInFileOrder(u, toleranceSquared: 1.0)
        let uPts = try? XCTUnwrap(stitchedU?.tessellatedPoints())
        XCTAssertFalse(stitchedU?.isClosed ?? true, "Open loop must stay open, not chord-closed")
        XCTAssertEqual(uPts?.first, Vector3(x: 0, y: 0, z: 0))
        XCTAssertEqual(uPts?.last, Vector3(x: 0, y: 10, z: 0))
        // Closed square in file order: closed, order preserved.
        let square = [
            edge(0, 0, 10, 0), edge(10, 0, 10, 10),
            edge(10, 10, 0, 10), edge(0, 10, 0, 0),
        ]
        let stitchedSquare = DXFEntityConverter.stitchHatchPathsInFileOrder(square, toleranceSquared: 1.0)
        XCTAssertTrue(stitchedSquare?.isClosed ?? false)
        // Closed loop repeats its first point at the end (4 edges + closure).
        XCTAssertEqual(stitchedSquare?.tessellatedPoints().count, 5)
        // Unordered input falls back to greedy: in-order returns nil.
        let shuffled = [square[2], square[0], square[3], square[1]]
        XCTAssertNil(DXFEntityConverter.stitchHatchPathsInFileOrder(shuffled, toleranceSquared: 1.0))
    }

    /// Regression (`Vivienda Unifamiliar 2.dwg` handle `DAD2F`): 8 abutting
    /// boundary loops sharing edges and corner vertices must all classify as
    /// depth-0 outer regions with 0 holes under Normal, Outer, and Ignore styles.
    func testAbuttingMultiLoopHatchClassifiesAllLoopsAsOuterRegions() throws {
        // Exact DXF loop coordinates from DAD2F (y values pre-flipped as stored in CAD space).
        let loopCoords: [(type: Int, pts: [(Double, Double)])] = [
            (7, [(0.7355317049614314, -3.027881840620239), (0.3482248112175057, -3.027881840620239),
                 (0.3482248112175057, -2.7874733020464646), (0.6952443941804631, -2.7874733020464646)]),
            (7, [(0.3482248112175057, -3.027881840620239), (0.10781627264350391, -3.027881840620239),
                 (0.10781627264350391, -1.8130828147584452), (0.3482248112175057, -1.6728531283738448)]),
            (7, [(0.3482248112175057, -1.6728531283738448), (0.10781627264350391, -1.8130828147584452),
                 (0.10781627264350391, 0.33211815937966094), (0.3482248112175057, 0.33211815937966094)]),
            (7, [(0.3482248112175057, 0.33211815937966094), (0.10781627264350391, 0.33211815937966094),
                 (0.10781627264350391, 0.5328992496195042), (0.17575322085372136, 0.5725266979536627),
                 (0.3482248112175057, 0.5725266979536627)]),
            (7, [(-0.23640105909498743, 0.33211815937966094), (-3.7321837273564142, 0.33211815937966094),
                 (-3.7321837273564142, 0.5725266979536627), (0.10781627264350391, 0.5725266979536627),
                 (0.10781627264350391, 0.5328992496195042), (0.033102167435117735, 0.4893187029215369)]),
            (23, [(0.10781627264350391, 0.33211815937966094), (-0.23640105909476006, 0.33211815937966094),
                  (0.033102167435117735, 0.4893187029215369), (0.10781627264350391, 0.5328992496195042)]),
            (7, [(-3.7321837273564142, -3.027881840620239), (-3.972592265930416, -3.027881840620239),
                 (-3.972592265930416, -2.7874733020464646), (-3.972592265930416, 0.5725266979536627),
                 (-3.7321837273564142, 0.5725266979536627), (-3.7321837273564142, 0.33211815937966094)]),
            (7, [(-3.972592265930416, -3.027881840620239), (-4.380008583916833, -3.027881840620239),
                 (-4.4202958946978015, -2.7874733020464646), (-3.972592265930416, -2.7874733020464646)]),
        ]

        let paths = loopCoords.map { entry in
            CADPolyline(
                points: entry.pts.map { Vector3(x: $0.0, y: $0.1, z: 0) },
                isClosed: true,
                hatchLoopType: entry.type)
        }
        for style in [0, 1, 2] {
            let regions = DXFEntityConverter.classifyHatchPathRegions(paths: paths, islandStyle: style)
            XCTAssertEqual(regions.count, 8, "All 8 abutting loops must be outer regions for style=\(style)")
            XCTAssertTrue(regions.allSatisfy { $0.holes.isEmpty }, "Abutting loops must produce 0 holes for style=\(style)")
        }

        // Solid DXF import + export round-trip exercises DXFWriterBridge.classifyHatchPaths as well.
        var loopLines: [String] = []
        for entry in loopCoords {
            loopLines.append(" 92\n\(entry.type)\n 72\n0\n 73\n1\n 93\n\(entry.pts.count)")
            for (x, y) in entry.pts {
                loopLines.append(" 10\n\(x)\n 20\n\(-y)")
            }
            loopLines.append(" 97\n0")
        }
        let dxf = """
          0
        SECTION
          2
        ENTITIES
          0
        HATCH
          8
        0
        100
        AcDbEntity
        100
        AcDbHatch
         10
        0.0
         20
        0.0
         30
        0.0
        210
        0.0
        220
        0.0
        230
        1.0
          2
        SOLID
         70
        1
         71
        0
         91
        \(loopCoords.count)
        \(loopLines.joined(separator: "\n"))
         75
        0
         76
        1
         98
        0
          0
        ENDSEC
          0
        EOF
        """
        let doc = try importDXFString(dxf)
        var fills: [(outerCount: Int, holes: Int)] = []
        for entity in doc.allEntities {
            guard let geom = doc.resolvedGeometry(for: entity) else { continue }
            for prim in geom {
                if case .fillComplexPolygon(let outer, let holes, _) = prim {
                    fills.append((outer.count, holes.count))
                }
            }
        }
        XCTAssertEqual(fills.count, 8)
        XCTAssertTrue(fills.allSatisfy { $0.holes == 0 })

        let outURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("abutting_hatch_\(UUID().uuidString).dxf")
        defer { try? FileManager.default.removeItem(at: outURL) }
        try DXFExporter.export(document: doc, to: outURL)

        let reimported = CADDocument()
        try reimported.importDXF(url: outURL)
        var reimportedFills = 0
        var reimportedHoles = 0
        for entity in reimported.allEntities {
            guard let geom = reimported.resolvedGeometry(for: entity) else { continue }
            for prim in geom {
                if case .fillComplexPolygon(_, let holes, _) = prim {
                    reimportedFills += 1
                    reimportedHoles += holes.count
                }
            }
        }
        XCTAssertEqual(reimportedFills, 8)
        XCTAssertEqual(reimportedHoles, 0)
    }

    func testTangentHoleAndNonConvexCShapedIslandNestAccurately() {
        let outer = CADPolyline(points: [
            Vector3(x: 0, y: 0, z: 0),
            Vector3(x: 100, y: 0, z: 0),
            Vector3(x: 100, y: 100, z: 0),
            Vector3(x: 0, y: 100, z: 0),
        ], isClosed: true)

        // Hole tangent to the outer left edge (x = 0) at two vertices and a shared vertical edge.
        let tangentHole = CADPolyline(points: [
            Vector3(x: 0, y: 20, z: 0),
            Vector3(x: 40, y: 20, z: 0),
            Vector3(x: 40, y: 80, z: 0),
            Vector3(x: 0, y: 80, z: 0),
        ], isClosed: true)
        let tangentRegions = DXFEntityConverter.classifyHatchPathRegions(
            paths: [outer, tangentHole],
            islandStyle: 0)
        XCTAssertEqual(tangentRegions.count, 1)
        XCTAssertEqual(tangentRegions[0].holes.count, 1)

        // Non-convex C-shaped island whose centroid (around x=53, y=50) lies outside itself.
        let cShape = CADPolyline(points: [
            Vector3(x: 20, y: 20, z: 0),
            Vector3(x: 80, y: 20, z: 0),
            Vector3(x: 80, y: 35, z: 0),
            Vector3(x: 35, y: 35, z: 0),
            Vector3(x: 35, y: 65, z: 0),
            Vector3(x: 80, y: 65, z: 0),
            Vector3(x: 80, y: 80, z: 0),
            Vector3(x: 20, y: 80, z: 0),
        ], isClosed: true)
        let cHoleRegions = DXFEntityConverter.classifyHatchPathRegions(
            paths: [outer, cShape],
            islandStyle: 0)
        XCTAssertEqual(cHoleRegions.count, 1)
        XCTAssertEqual(cHoleRegions[0].holes.count, 1)

        // With an intermediate hole enclosing the C-shape, Normal mode nests it at depth 2.
        let middleHole = CADPolyline(points: [
            Vector3(x: 10, y: 10, z: 0),
            Vector3(x: 90, y: 10, z: 0),
            Vector3(x: 90, y: 90, z: 0),
            Vector3(x: 10, y: 90, z: 0),
        ], isClosed: true)
        let cIslandRegions = DXFEntityConverter.classifyHatchPathRegions(
            paths: [outer, middleHole, cShape],
            islandStyle: 0)
        XCTAssertEqual(cIslandRegions.count, 2)
        XCTAssertEqual(cIslandRegions[0].holes.count, 1)
        XCTAssertEqual(cIslandRegions[1].holes.count, 0)
    }

    // MARK: - Inactive layout VIEWPORTs with group 69 = -1

    private func multiViewportMinusOneDXF(includeOffDuplicates: Bool = false) -> String {
        var rows: [String] = [
            "0", "SECTION", "2", "TABLES",
            "0", "TABLE", "2", "LAYER", "70", "3",
            "0", "LAYER", "5", "31", "2", "0", "70", "0", "62", "7", "6", "Continuous",
            "0", "LAYER", "5", "32", "2", "FROZEN_A", "70", "0", "62", "1", "6", "Continuous",
            "0", "LAYER", "5", "33", "2", "FROZEN_B", "70", "0", "62", "3", "6", "Continuous",
            "0", "ENDTAB",
            "0", "TABLE", "2", "BLOCK_RECORD", "70", "2",
            "0", "BLOCK_RECORD", "5", "1", "2", "*MODEL_SPACE",
            "0", "BLOCK_RECORD", "5", "2", "2", "*Paper_Space",
            "0", "ENDTAB",
            "0", "ENDSEC",
            "0", "SECTION", "2", "BLOCKS",
            "0", "BLOCK", "5", "10", "2", "*MODEL_SPACE", "70", "0", "10", "0.0", "20", "0.0", "30", "0.0",
            "0", "ENDBLK",
            "0", "BLOCK", "5", "20", "2", "*Paper_Space", "70", "0", "10", "0.0", "20", "0.0", "30", "0.0",
            "0", "ENDBLK",
            "0", "ENDSEC",
            "0", "SECTION", "2", "ENTITIES",
            // Model line inside VP 1 (near (15, 10))
            "0", "LINE", "5", "B0", "330", "1", "100", "AcDbEntity", "8", "FROZEN_A", "100", "AcDbLine",
            "10", "12.0", "20", "10.0", "30", "0.0", "11", "18.0", "21", "10.0", "31", "0.0",
            // Model line inside VP 2 (near (105, 100))
            "0", "LINE", "5", "B1", "330", "1", "100", "AcDbEntity", "8", "FROZEN_B", "100", "AcDbLine",
            "10", "102.0", "20", "100.0", "30", "0.0", "11", "108.0", "21", "100.0", "31", "0.0",
            // System paper-space viewport (68=1, 69=-1)
            "0", "VIEWPORT", "5", "A0C6", "330", "2", "100", "AcDbEntity", "67", "1", "8", "0",
            "100", "AcDbViewport",
            "10", "20.0", "20", "10.0", "30", "0.0", "40", "40.0", "41", "20.0",
            "68", "1", "69", "-1",
            "12", "20.0", "22", "10.0", "17", "0.0", "27", "0.0", "37", "0.0",
            "45", "20.0", "51", "0.0", "90", "32864",
            // Floating VP 1 (68=2, 69=-1, rectangular, freezes FROZEN_A=32)
            "0", "VIEWPORT", "5", "A0CA", "330", "2", "100", "AcDbEntity", "67", "1", "8", "0",
            "100", "AcDbViewport",
            "10", "10.0", "20", "10.0", "30", "0.0", "40", "10.0", "41", "10.0",
            "68", "2", "69", "-1",
            "12", "15.0", "22", "10.0", "17", "0.0", "27", "0.0", "37", "0.0",
            "45", "10.0", "51", "0.0", "90", "49216", "331", "32",
            // Floating VP 2 (68=3, 69=-1, non-rectangular clip 90=114752 + 340=A4F1, freezes FROZEN_B=33)
            "0", "VIEWPORT", "5", "A4FA", "330", "2", "100", "AcDbEntity", "67", "1", "8", "0",
            "100", "AcDbViewport",
            "10", "30.0", "20", "10.0", "30", "0.0", "40", "10.0", "41", "10.0",
            "68", "3", "69", "-1",
            "12", "105.0", "22", "100.0", "17", "0.0", "27", "0.0", "37", "0.0",
            "45", "10.0", "51", "0.0", "90", "114752", "331", "33", "340", "A4F1",
        ]
        if includeOffDuplicates {
            rows += [
                "0", "VIEWPORT", "5", "A500", "330", "2", "100", "AcDbEntity", "67", "1", "8", "0",
                "100", "AcDbViewport",
                "10", "5.0", "20", "5.0", "30", "0.0", "40", "4.0", "41", "4.0",
                "68", "0", "69", "-1",
                "12", "0.0", "22", "0.0", "17", "0.0", "27", "0.0", "37", "0.0",
                "45", "4.0", "51", "0.0", "90", "32832",
                "0", "VIEWPORT", "5", "A501", "330", "2", "100", "AcDbEntity", "67", "1", "8", "0",
                "100", "AcDbViewport",
                "10", "15.0", "20", "5.0", "30", "0.0", "40", "4.0", "41", "4.0",
                "68", "0", "69", "-1",
                "12", "0.0", "22", "0.0", "17", "0.0", "27", "0.0", "37", "0.0",
                "45", "4.0", "51", "0.0", "90", "32832",
            ]
        }
        rows += [
            "0", "ENDSEC",
            "0", "SECTION", "2", "OBJECTS",
            "0", "LAYOUT", "5", "50", "330", "0", "100", "AcDbLayout",
            "1", "Model", "70", "1", "71", "0", "10", "0.0", "20", "0.0", "11", "12.0", "21", "9.0", "330", "1",
            "0", "LAYOUT", "5", "51", "330", "0", "100", "AcDbLayout",
            "1", "Assembly", "70", "1", "71", "1", "10", "0.0", "20", "0.0", "11", "12.0", "21", "9.0", "330", "2",
            "0", "ENDSEC",
            "0", "EOF",
        ]
        return rows.joined(separator: "\n")
    }

    func testMultiViewportInactiveLayoutWithMinusOneIDsPreservesAllAndClipMetadata() throws {
        let tmpFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("vp_minus_one_\(UUID().uuidString).dxf")
        defer { try? FileManager.default.removeItem(at: tmpFile) }
        try multiViewportMinusOneDXF().write(to: tmpFile, atomically: true, encoding: .utf8)

        let imported = try DXFImporter.importDXFViews(filePath: tmpFile.path)
        let view = try XCTUnwrap(imported.views.first(where: { $0.name == "Assembly" }))
        XCTAssertEqual(view.storedViewportDefinitions.map(\.id), [2, 3])
        XCTAssertEqual(view.storedViewportDefinitions.map(\.stableID), ["VPID-2", "VPID-3"])
        XCTAssertFalse(view.storedViewportDefinitions[0].hasNonRectangularClip)
        XCTAssertTrue(view.storedViewportDefinitions[1].hasNonRectangularClip)

        let frozenAID = try XCTUnwrap(imported.layers.first(where: { $0.name == "FROZEN_A" })?.handle)
        let frozenBID = try XCTUnwrap(imported.layers.first(where: { $0.name == "FROZEN_B" })?.handle)
        XCTAssertEqual(view.viewportOverrides["VPID-2"]?[ViewportIdentity.layerKey(frozenAID)]?.frozen, true)
        XCTAssertNil(view.viewportOverrides["VPID-2"]?[ViewportIdentity.layerKey(frozenBID)])
        XCTAssertEqual(view.viewportOverrides["VPID-3"]?[ViewportIdentity.layerKey(frozenBID)]?.frozen, true)
        XCTAssertNil(view.viewportOverrides["VPID-3"]?[ViewportIdentity.layerKey(frozenAID)])

        let vp2Projected = view.entities.filter { $0.xdata["dxf.viewport.id"] == .int(2) }
        let vp3Projected = view.entities.filter { $0.xdata["dxf.viewport.id"] == .int(3) }
        XCTAssertEqual(vp2Projected.count, 1)
        XCTAssertEqual(vp3Projected.count, 1)
        XCTAssertNil(vp2Projected[0].xdata["dxf.viewport.nonRectClip"])
        XCTAssertEqual(vp3Projected[0].xdata["dxf.viewport.nonRectClip"], .bool(true))
    }

    @MainActor
    func testTabManagerSwitchToViewPreservesMultiViewportMinusOneIDsAndEditsIndependently() throws {
        let tmpFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("vp_minus_one_tab_\(UUID().uuidString).dxf")
        defer { try? FileManager.default.removeItem(at: tmpFile) }
        try multiViewportMinusOneDXF().write(to: tmpFile, atomically: true, encoding: .utf8)

        let imported = try DXFImporter.importDXFViews(filePath: tmpFile.path)
        let views = DrawingViewFactory.makeDrawingViews(from: imported, sourceFileName: tmpFile.lastPathComponent)
        let modelDoc = try XCTUnwrap(views.first(where: { $0.kind == .model })?.document)
        let manager = TabManager()
        manager.addTab(DocumentTab(document: modelDoc, displayName: "MinusOne", drawingViews: views))
        let sheetIdx = try XCTUnwrap(views.firstIndex(where: { $0.name == "Assembly" }))
        XCTAssertTrue(manager.switchToView(at: sheetIdx))

        let sheetDoc = views[sheetIdx].document
        let vp2AfterSwitch = sheetDoc.entitiesView.filter { $0.xdata["dxf.viewport.id"] == .int(2) }
        let vp3AfterSwitch = sheetDoc.entitiesView.filter { $0.xdata["dxf.viewport.id"] == .int(3) }
        XCTAssertEqual(vp2AfterSwitch.count, 1)
        XCTAssertEqual(vp3AfterSwitch.count, 1)

        let scale2Before = try XCTUnwrap(manager.activeSheetViewports().first(where: { $0.id == 2 })?.scale)
        XCTAssertTrue(manager.updateActiveSheetViewport(id: 3, scale: 0.5))
        let vp2AfterEdit = try XCTUnwrap(manager.activeSheetViewports().first(where: { $0.id == 2 }))
        let vp3AfterEdit = try XCTUnwrap(manager.activeSheetViewports().first(where: { $0.id == 3 }))
        XCTAssertEqual(vp2AfterEdit.scale, scale2Before, accuracy: 1e-9)
        XCTAssertEqual(vp3AfterEdit.scale, 0.5, accuracy: 1e-9)

        let createdID = try XCTUnwrap(manager.createSheetViewport(
            paperX1: 1, paperY1: 1, paperX2: 5, paperY2: 5))
        XCTAssertEqual(createdID, 4)
    }

    func testMultipleOffViewportsWithMinusOneIDAndZeroStatusReceiveDistinctIDs() throws {
        let tmpFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("vp_off_dups_\(UUID().uuidString).dxf")
        defer { try? FileManager.default.removeItem(at: tmpFile) }
        try multiViewportMinusOneDXF(includeOffDuplicates: true)
            .write(to: tmpFile, atomically: true, encoding: .utf8)

        let imported = try DXFImporter.importDXFViews(filePath: tmpFile.path)
        let view = try XCTUnwrap(imported.views.first(where: { $0.name == "Assembly" }))
        let ids = view.storedViewportDefinitions.map(\.id)
        let stableIDs = view.storedViewportDefinitions.map(\.stableID)
        XCTAssertEqual(ids.count, 4)
        XCTAssertEqual(Set(ids).count, 4)
        XCTAssertTrue(ids.allSatisfy { $0 >= 2 })
        XCTAssertEqual(Set(stableIDs).count, 4)
    }

    func testEABRoundtripPreservesNonRectangularClipAndKeepsRectangularBytesUnchanged() throws {
        let rectLocked = DXFImporter.SheetViewport(
            paperCenterX: 10, paperCenterY: 10, paperWidth: 20, paperHeight: 10,
            status: 2, id: 2, viewCenterX: 0, viewCenterY: 0,
            viewTargetX: 0, viewTargetY: 0, viewHeight: 10, twistAngle: 0,
            layerName: "VIEWPORT", stableID: "VPID-2",
            isLocked: true, hasNonRectangularClip: false)
        let docRect = CADDocument()
        docRect.storedViewportDefinitions = [rectLocked]
        let rectURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("eab_vp_rect_\(UUID().uuidString).eab")
        defer { try? FileManager.default.removeItem(at: rectURL) }
        try EABWriter.write(
            views: [DrawingView(name: "Layout1", kind: .sheet, document: docRect)],
            to: rectURL)
        let rectData = try Data(contentsOf: rectURL)
        let rectViews = try EABReader.readViews(from: rectData)
        let rectRead = try XCTUnwrap(rectViews.first?.document.storedViewportDefinitions)
        XCTAssertEqual(rectRead.count, 1)
        XCTAssertTrue(rectRead[0].isLocked)
        XCTAssertFalse(rectRead[0].hasNonRectangularClip)

        let nonRect = DXFImporter.SheetViewport(
            paperCenterX: 30, paperCenterY: 10, paperWidth: 10, paperHeight: 10,
            status: 3, id: 3, viewCenterX: 50, viewCenterY: 50,
            viewTargetX: 0, viewTargetY: 0, viewHeight: 20, twistAngle: 0,
            layerName: "VIEWPORT", stableID: "VPID-3",
            isLocked: false, hasNonRectangularClip: true)
        let bothFlags = DXFImporter.SheetViewport(
            paperCenterX: 40, paperCenterY: 10, paperWidth: 10, paperHeight: 10,
            status: 4, id: 4, viewCenterX: 60, viewCenterY: 60,
            viewTargetX: 0, viewTargetY: 0, viewHeight: 20, twistAngle: 0,
            layerName: "VIEWPORT", stableID: "VPID-4",
            isLocked: true, hasNonRectangularClip: true)
        let docClip = CADDocument()
        docClip.storedViewportDefinitions = [rectLocked, nonRect, bothFlags]
        let clipURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("eab_vp_clip_\(UUID().uuidString).eab")
        defer { try? FileManager.default.removeItem(at: clipURL) }
        try EABWriter.write(
            views: [DrawingView(name: "Layout1", kind: .sheet, document: docClip)],
            to: clipURL)
        let clipData = try Data(contentsOf: clipURL)
        let clipViews = try EABReader.readViews(from: clipData)
        let clipRead = try XCTUnwrap(clipViews.first?.document.storedViewportDefinitions)
        XCTAssertEqual(clipRead.count, 3)
        XCTAssertTrue(clipRead[0].isLocked)
        XCTAssertFalse(clipRead[0].hasNonRectangularClip)
        XCTAssertFalse(clipRead[1].isLocked)
        XCTAssertTrue(clipRead[1].hasNonRectangularClip)
        XCTAssertTrue(clipRead[2].isLocked)
        XCTAssertTrue(clipRead[2].hasNonRectangularClip)
    }
}
