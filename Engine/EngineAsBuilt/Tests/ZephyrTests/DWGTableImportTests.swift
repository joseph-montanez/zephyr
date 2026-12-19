import XCTest
import Foundation
@testable import ZephyrCore

/// Unit and regression coverage for native DWG `ACAD_TABLE`, `TABLESTYLE`,
/// and `CELLSTYLEMAP` decoding.
final class DWGTableImportTests: XCTestCase {

    // MARK: - Synthetic writer helpers

    private func makeMergedReader(from writer: DWGMergedWriter, dxfVersion: String) -> DWGMergedReader {
        let tier = writer.tier
        let main = DWGBitReader(data: writer.main.toBytes(), tier: tier, dxfVersionRaw: dxfVersion)
        let text = DWGBitReader(data: writer.text.toBytes(), tier: tier, dxfVersionRaw: dxfVersion)
        let handle = DWGBitReader(data: writer.handle.toBytes(), tier: tier, dxfVersionRaw: dxfVersion)
        return DWGMergedReader(main: main, text: text, handle: handle, dxfVersionRaw: dxfVersion)
    }

    private func writeInsertBase(
        _ w: DWGMergedWriter,
        insertPoint: Vector3 = Vector3(x: 10, y: 20, z: 0),
        blockHandle: UInt64 = 0x100
    ) {
        w.write3BitDouble(insertPoint)
        w.write2Bits(3) // uniform scale 1,1,1
        w.writeBitDouble(0) // rotation
        w.write3BitDouble(Vector3(x: 0, y: 0, z: 1)) // normal
        w.writeBit(false) // hasAttribs
        w.writeHandle(refType: .hardPointer, handle: blockHandle)
    }

    private func writeStringCADValue(_ w: DWGMergedWriter, _ value: String, r2007Plus: Bool) {
        if r2007Plus {
            var bytes: [UInt8] = []
            for unit in value.utf16 {
                bytes.append(UInt8(unit & 0xFF))
                bytes.append(UInt8((unit >> 8) & 0xFF))
            }
            bytes.append(0)
            bytes.append(0)
            w.writeBitLong(Int32(bytes.count))
            w.writeBytes(bytes)
        } else {
            var bytes = Array(value.utf8)
            bytes.append(0)
            w.writeBitLong(Int32(bytes.count))
            w.writeBytes(bytes)
        }
    }

    private func writeCADStringValue(
        _ w: DWGMergedWriter,
        rawText: String,
        formattedValue: String,
        r2007Plus: Bool
    ) {
        if r2007Plus {
            w.writeBitLong(0) // flags (bit 0 = 0 -> value body present)
        }
        w.writeBitLong(4) // kString
        writeStringCADValue(w, rawText, r2007Plus: r2007Plus)
        if r2007Plus {
            w.writeBitLong(0) // unit type (!= 12 -> formattedValue follows)
            w.writeVariableText("") // format
            w.writeVariableText(formattedValue)
        }
    }

    private func writeCellContentFormat(
        _ w: DWGMergedWriter,
        overrideFlags: Int32 = 0,
        propertyFlags: Int32 = 0,
        alignment: Int32 = 0,
        textStyleHandle: UInt64 = 0,
        textHeight: Double = 0
    ) {
        w.writeBitLong(overrideFlags)
        w.writeBitLong(propertyFlags)
        w.writeBitLong(4) // value_data_type
        w.writeBitLong(0) // value_unit_type
        w.writeVariableText("") // value_format
        w.writeBitDouble(0) // rotation
        w.writeBitDouble(1) // scale
        w.writeBitLong(alignment)
        w.writeCmTrueColor(.byBlock)
        w.writeHandle(refType: .softPointer, handle: textStyleHandle)
        w.writeBitDouble(textHeight)
    }

    private func writeEmptyCellStyle(_ w: DWGMergedWriter) {
        w.writeBitLong(1) // style_type
        w.writeBitShort(0) // data_flags == 0 -> nil
    }

    private func writeFullCellStyle(
        _ w: DWGMergedWriter,
        overrideFlags: Int32 = 0,
        propertyFlags: Int32 = 0,
        alignment: Int32 = 0,
        textStyleHandle: UInt64 = 0,
        textHeight: Double = 0,
        margins: (vertical: Double, horizontal: Double)? = nil
    ) {
        w.writeBitLong(1) // style_type
        w.writeBitShort(1) // data_flags != 0
        w.writeBitLong(overrideFlags)
        w.writeBitLong(propertyFlags)
        w.writeCmTrueColor(.none)
        w.writeBitLong(0) // content_layout
        writeCellContentFormat(
            w,
            overrideFlags: overrideFlags,
            propertyFlags: propertyFlags,
            alignment: alignment,
            textStyleHandle: textStyleHandle,
            textHeight: textHeight)
        if let margins {
            w.writeBitShort(1)
            w.writeBitDouble(margins.vertical)
            w.writeBitDouble(margins.horizontal)
            w.writeBitDouble(margins.vertical)
            w.writeBitDouble(margins.horizontal)
            w.writeBitDouble(0)
            w.writeBitDouble(0)
        } else {
            w.writeBitShort(0)
        }
        w.writeBitLong(0) // border count
    }

    private func writeNamedCellStyle(
        _ w: DWGMergedWriter,
        id: Int32,
        styleType: Int32 = 1,
        name: String,
        alignment: Int32 = 0,
        textHeight: Double = 0,
        margins: (vertical: Double, horizontal: Double)? = nil
    ) {
        writeFullCellStyle(
            w,
            overrideFlags: Int32(DWGTableCellContentFormatData.alignmentBit),
            alignment: alignment,
            textHeight: textHeight,
            margins: margins)
        w.writeBitLong(id)
        w.writeBitLong(styleType)
        w.writeVariableText(name)
    }

    private func writeModernCell(
        _ w: DWGMergedWriter,
        text: String,
        formatted: String? = nil,
        alignmentOverride: Int32? = nil,
        textHeightOverride: Double? = nil
    ) {
        w.writeBitLong(0) // state
        w.writeVariableText("") // tooltip
        w.writeBitLong(0) // custom_data
        w.writeBitLong(0) // ndata
        w.writeBitLong(0) // linked_data flags
        w.writeBitLong(1) // ncontents
        w.writeBitLong(1) // contentType = Value
        writeCADStringValue(w, rawText: text, formattedValue: formatted ?? text, r2007Plus: true)
        w.writeBitLong(0) // natts
        if alignmentOverride != nil || textHeightOverride != nil {
            var flags: UInt32 = 0
            if alignmentOverride != nil { flags |= DWGTableCellContentFormatData.alignmentBit }
            if textHeightOverride != nil { flags |= DWGTableCellContentFormatData.textHeightBit }
            w.writeBitShort(1) // has format
            writeCellContentFormat(
                w,
                overrideFlags: Int32(bitPattern: flags),
                alignment: alignmentOverride ?? 0,
                textHeight: textHeightOverride ?? 0)
        } else {
            w.writeBitShort(0)
        }
        writeEmptyCellStyle(w) // cell style
        w.writeBitLong(0) // style_id
        w.writeBitLong(0) // has_geometry
    }

    // MARK: - Synthetic R2010+ (AC1027) test

    func testSyntheticModernTableAndTableStyleRoundtrip() {
        let styleWriter = DWGMergedWriter(tier: .ac24, dxfVersionRaw: "AC1027")
        styleWriter.writeByte(0) // unknown_byte
        styleWriter.writeVariableText("Standard")
        styleWriter.writeBitLong(0) // flags: neither title nor header suppressed
        styleWriter.writeBitLong(0) // unknown_long2
        styleWriter.writeHandle(refType: .softPointer, handle: 0xFD8) // cellStyleMapHandle
        writeNamedCellStyle(styleWriter, id: 1, name: "Table", alignment: 5, margins: (0.06, 0.08))
        styleWriter.writeBitLong(3) // 3 named overrides
        styleWriter.writeBitLong(1); writeNamedCellStyle(styleWriter, id: 2, name: "_TITLE", alignment: 2, textHeight: 3.0)
        styleWriter.writeBitLong(2); writeNamedCellStyle(styleWriter, id: 3, name: "_HEADER", alignment: 5, textHeight: 2.0)
        styleWriter.writeBitLong(3); writeNamedCellStyle(styleWriter, id: 4, name: "_DATA", alignment: 5, textHeight: 1.8)

        let styleReader = makeMergedReader(from: styleWriter, dxfVersion: "AC1027")
        let tableStyle = DWGTableDecoders.readTableStyle(styleReader, r2007Plus: true, r2010Plus: true)
        XCTAssertFalse(styleReader.hasError)
        XCTAssertEqual(tableStyle.name, "Standard")
        XCTAssertEqual(tableStyle.cellStyleMapHandle, 0xFD8)
        XCTAssertEqual(tableStyle.horizontalMargin ?? -1, 0.08, accuracy: 1e-9)
        XCTAssertEqual(tableStyle.verticalMargin ?? -1, 0.06, accuracy: 1e-9)
        XCTAssertEqual(tableStyle.titleRowStyle.alignment, 2)
        XCTAssertEqual(tableStyle.headerRowStyle.alignment, 5)
        XCTAssertEqual(tableStyle.dataRowStyle.alignment, 5)

        // CELLSTYLEMAP decode
        let mapWriter = DWGMergedWriter(tier: .ac24, dxfVersionRaw: "AC1027")
        mapWriter.writeBitLong(1)
        writeNamedCellStyle(mapWriter, id: 101, name: "Custom", alignment: 4, textHeight: 2.5)
        let mapReader = makeMergedReader(from: mapWriter, dxfVersion: "AC1027")
        let mapStyles = DWGTableDecoders.readCellStyleMap(mapReader)
        XCTAssertFalse(mapReader.hasError)
        XCTAssertEqual(mapStyles.count, 1)
        XCTAssertEqual(mapStyles[0].id, 101)
        XCTAssertEqual(mapStyles[0].name, "Custom")
        XCTAssertEqual(mapStyles[0].cellStyle?.explicitAlignment(), 4)

        // ACAD_TABLE (3 rows x 2 cols, row 0 merged across cols 0..1)
        let tw = DWGMergedWriter(tier: .ac24, dxfVersionRaw: "AC1027")
        writeInsertBase(tw, insertPoint: Vector3(x: 100, y: 200, z: 0), blockHandle: 0x8ED)
        tw.writeByte(0) // unknown_byte
        tw.writeHandle(refType: .softPointer, handle: 0) // unknown_handle
        tw.writeBitLong(0) // unknown_long1
        tw.writeBitLong(0) // unknown_long2 (R2013+)
        tw.writeVariableText("") // name
        tw.writeVariableText("") // description
        tw.writeBitLong(2) // ncols
        for width in [12.0, 24.0] {
            tw.writeVariableText("")
            tw.writeBitLong(0)
            tw.writeBitLong(0)
            writeEmptyCellStyle(tw)
            tw.writeBitLong(0)
            tw.writeBitDouble(width)
        }
        tw.writeBitLong(3) // nrows
        // Row 0 (title)
        tw.writeBitLong(2)
        writeModernCell(tw, text: "Parts List", textHeightOverride: 2.0)
        writeModernCell(tw, text: "")
        tw.writeBitLong(0); tw.writeBitLong(0); writeEmptyCellStyle(tw); tw.writeBitLong(0); tw.writeBitDouble(5.0)
        // Row 1 (header)
        tw.writeBitLong(2)
        writeModernCell(tw, text: "Item")
        writeModernCell(tw, text: "Part")
        tw.writeBitLong(0); tw.writeBitLong(0); writeEmptyCellStyle(tw); tw.writeBitLong(0); tw.writeBitDouble(4.0)
        // Row 2 (data)
        tw.writeBitLong(2)
        writeModernCell(tw, text: "1") // inherits style -> center
        writeModernCell(tw, text: "VW02-210", alignmentOverride: 4) // explicit ML -> left
        tw.writeBitLong(0); tw.writeBitLong(0); writeEmptyCellStyle(tw); tw.writeBitLong(0); tw.writeBitDouble(4.0)

        tw.writeBitLong(0) // nfields
        writeEmptyCellStyle(tw) // base_style
        tw.writeBitLong(1) // nranges
        tw.writeBitLong(0); tw.writeBitLong(0); tw.writeBitLong(0); tw.writeBitLong(1) // merge (0,0)..(0,1)
        tw.writeHandle(refType: .softPointer, handle: 0x65) // style_handle
        tw.writeBitShort(0) // unknown_short
        tw.write3BitDouble(Vector3(x: 1, y: 0, z: 0)) // horizontal direction
        tw.writeBitLong(0) // no break data
        tw.writeBitLong(0) // no break ranges

        let tr = makeMergedReader(from: tw, dxfVersion: "AC1027")
        let decoded = DWGEntityDecoders.readTable(
            tr, r13_14Only: false, r2004Plus: true, r2007Plus: true, r2010Plus: true, r2013Plus: true)
        XCTAssertFalse(tr.hasError)
        XCTAssertEqual(decoded.styleHandle, 0x65)

        let data = DWGDocumentBuilder.buildDataTableData(
            from: decoded, tableStyle: tableStyle, styleNameByHandle: [:], displayBlockPrims: [])
        let table = try! XCTUnwrap(data)
        XCTAssertEqual(table.rows.count, 3)
        XCTAssertEqual(table.columns.count, 2)
        XCTAssertEqual(table.columns.map(\.width), [12.0, 24.0])
        XCTAssertEqual(table.rowHeights, [5.0, 4.0, 4.0])
        XCTAssertEqual(table.rows[0].cells[0].colSpan, 2)
        XCTAssertTrue(table.rows[0].cells[1].coveredByMerge)
        XCTAssertEqual(table.rows[0].cells[0].cachedDisplayText, "Parts List")
        XCTAssertEqual(table.rows[0].cells[0].horizontalAlignment, .center)
        XCTAssertEqual(table.rows[0].cells[0].verticalAlignment, .top)
        XCTAssertEqual(table.rows[1].cells[0].horizontalAlignment, .center)
        XCTAssertEqual(table.rows[2].cells[0].horizontalAlignment, .center)
        XCTAssertEqual(table.rows[2].cells[1].horizontalAlignment, .left)
        XCTAssertEqual(table.textHeight, 2.0, accuracy: 1e-9)
        XCTAssertEqual(table.horizontalTextMargin ?? -1, 0.08, accuracy: 1e-9)
        XCTAssertEqual(table.verticalTextMargin ?? -1, 0.06, accuracy: 1e-9)
    }

    // MARK: - Synthetic pre-R2010 (AC1021) test

    func testSyntheticLegacyTableAndTableStyleRoundtrip() {
        let sw = DWGMergedWriter(tier: .ac21, dxfVersionRaw: "AC1021")
        sw.writeVariableText("Standard")
        sw.writeBitShort(0) // flow direction
        sw.writeBitShort(0) // flags
        sw.writeBitDouble(0.1) // h margin
        sw.writeBitDouble(0.2) // v margin
        sw.writeBit(false) // title suppressed
        sw.writeBit(false) // header suppressed
        for alignment: Int16 in [6, 2, 5] { // data, title, header
            sw.writeHandle(refType: .softPointer, handle: 0x10)
            sw.writeBitDouble(2.5)
            sw.writeBitShort(alignment)
            sw.writeCmTrueColor(.byBlock)
            sw.writeCmTrueColor(.none)
            sw.writeBit(false)
            for _ in 0..<6 {
                sw.writeBitShort(-2)
                sw.writeBit(true)
                sw.writeCmTrueColor(.byBlock)
            }
            sw.writeBitLong(0) // R2007 data_type
            sw.writeBitLong(0) // R2007 unit_type
            sw.writeVariableText("") // R2007 format_string
        }
        let sr = makeMergedReader(from: sw, dxfVersion: "AC1021")
        let style = DWGTableDecoders.readTableStyle(sr, r2007Plus: true, r2010Plus: false)
        XCTAssertFalse(sr.hasError)
        XCTAssertEqual(style.dataRowStyle.alignment, 6)
        XCTAssertEqual(style.titleRowStyle.alignment, 2)
        XCTAssertEqual(style.headerRowStyle.alignment, 5)
        XCTAssertEqual(style.horizontalMargin ?? -1, 0.1, accuracy: 1e-9)
        XCTAssertEqual(style.verticalMargin ?? -1, 0.2, accuracy: 1e-9)

        let tw = DWGMergedWriter(tier: .ac21, dxfVersionRaw: "AC1021")
        writeInsertBase(tw)
        tw.writeBitShort(0) // value_flags
        tw.write3BitDouble(Vector3(x: 1, y: 0, z: 0))
        tw.writeBitLong(2) // ncols
        tw.writeBitLong(3) // nrows (title, header, data)
        tw.writeBitDouble(10.0); tw.writeBitDouble(20.0) // widths
        tw.writeBitDouble(5.0); tw.writeBitDouble(4.0); tw.writeBitDouble(4.0) // heights
        tw.writeHandle(refType: .softPointer, handle: 0x65)

        func writeLegacyCell(_ text: String, alignmentOverride: Int16? = nil, textHeightOverride: Double? = nil) {
            tw.writeBitShort(1) // text
            tw.writeByte(0) // edge flags
            tw.writeBit(false) // merged
            tw.writeBit(false) // auto_fit
            tw.writeBitLong(1) // mergeWidth
            tw.writeBitLong(1) // mergeHeight
            tw.writeBitDouble(0) // rotation
            tw.writeHandle(refType: .softPointer, handle: 0)
            if alignmentOverride != nil || textHeightOverride != nil {
                var flags: Int32 = 0
                if alignmentOverride != nil { flags |= 0x01 }
                if textHeightOverride != nil { flags |= 0x20 }
                tw.writeBit(true)
                tw.writeBitLong(flags)
                tw.writeByte(0) // virtualEdge
                if let alignmentOverride { tw.writeBitShort(alignmentOverride) }
                if let textHeightOverride { tw.writeBitDouble(textHeightOverride) }
            } else {
                tw.writeBit(false)
            }
            tw.writeBitLong(0) // R2007 flag
            writeCADStringValue(tw, rawText: text, formattedValue: text, r2007Plus: true)
        }
        // Row 0: title
        writeLegacyCell("Title", textHeightOverride: 3.0)
        writeLegacyCell("T2")
        // Row 1: header
        writeLegacyCell("H1")
        writeLegacyCell("H2")
        // Row 2: data
        writeLegacyCell("A3")
        writeLegacyCell("B3", alignmentOverride: 4)

        // Legacy style override: override horizontal margin (0x0008) & data alignment (0x4000)
        tw.writeBit(true)
        tw.writeBitLong(0x0008 | 0x4000)
        tw.writeBitDouble(0.35)
        tw.writeBitShort(8) // BC
        tw.writeBit(false) // no border colors
        tw.writeBit(false) // no border line weights
        tw.writeBit(false) // no border visibility

        let tr = makeMergedReader(from: tw, dxfVersion: "AC1021")
        let decoded = DWGEntityDecoders.readTable(
            tr, r13_14Only: false, r2004Plus: true, r2007Plus: true, r2010Plus: false, r2013Plus: false)
        XCTAssertFalse(tr.hasError)
        let built = try! XCTUnwrap(DWGDocumentBuilder.buildDataTableData(
            from: decoded, tableStyle: style, styleNameByHandle: [:], displayBlockPrims: []))
        XCTAssertEqual(built.rows[0].cells[0].cachedDisplayText, "Title")
        XCTAssertEqual(built.rows[0].cells[0].horizontalAlignment, .center)
        XCTAssertEqual(built.rows[0].cells[0].verticalAlignment, .top)
        XCTAssertEqual(built.rows[1].cells[0].horizontalAlignment, .center)
        XCTAssertEqual(built.rows[1].cells[0].verticalAlignment, .middle) // header style = 5
        XCTAssertEqual(built.rows[2].cells[0].horizontalAlignment, .center)
        XCTAssertEqual(built.rows[2].cells[0].verticalAlignment, .bottom) // data overridden by slot 0 = 8
        XCTAssertEqual(built.rows[2].cells[1].horizontalAlignment, .left)
        XCTAssertEqual(built.rows[2].cells[1].verticalAlignment, .middle)
        XCTAssertEqual(built.textHeight, 3.0, accuracy: 1e-9)
        XCTAssertEqual(built.horizontalTextMargin ?? -1, 0.35, accuracy: 1e-9)
    }

    // MARK: - Real-file regression: Drive Roller Assembly Sample.dwg

    func testDriveRollerAssemblySampleImportsPartsListTable() throws {
        let path = #"C:\Users\xingo\Downloads\Drive Roller Assembly Sample.dwg"#
        try XCTSkipUnless(
            FileManager.default.fileExists(atPath: path),
            "Drive Roller Assembly Sample.dwg not present on this machine")

        let (result, report) = try NativeDWGCodec.readImportWithReport(
            from: URL(fileURLWithPath: path))
        XCTAssertEqual(report.failedRecords, 0, "Unexpected failed records: \(report)")

        let modelEntities = result.views.first(where: { $0.name == "Model" })?.entities
            ?? result.entities
        XCTAssertEqual(modelEntities.count, 2438)

        let tableEntity = try XCTUnwrap(
            modelEntities.first { $0.xdata["dxf.handle"] == .string("8EC") },
            "ACAD_TABLE entity 8EC not found in Model space")
        let tableLayer = result.layers.first { $0.handle == tableEntity.layerID }
        XCTAssertEqual(tableLayer?.name, "Table")

        let tablePrim = try XCTUnwrap((tableEntity.localGeometry ?? []).first)
        guard case .table(let data, let origin, _) = tablePrim else {
            return XCTFail("Expected .table primitive on entity 8EC, got \(tablePrim)")
        }

        XCTAssertEqual(origin.x, 280.1079161470793, accuracy: 1e-6)
        XCTAssertEqual(origin.y, -287.0000076293945, accuracy: 1e-6)
        XCTAssertEqual(origin.z, 0, accuracy: 1e-6)

        XCTAssertEqual(data.rows.count, 14)
        XCTAssertEqual(data.columns.count, 5)

        XCTAssertEqual(data.rowHeights[0], 4.3322342304807, accuracy: 1e-6)
        XCTAssertEqual(data.rowHeights[3], 8.82240093440451, accuracy: 1e-6)
        XCTAssertEqual(data.rowHeights[7], 5.555652569349704, accuracy: 1e-6)

        let expectedWidths = [
            13.98433376636399,
            12.52954273978344,
            30.02738343262331,
            28.88188638252109,
            44.46893753162891,
        ]
        XCTAssertEqual(data.columns.count, expectedWidths.count)
        for (actual, expected) in zip(data.columns.map(\.width), expectedWidths) {
            XCTAssertEqual(actual, expected, accuracy: 1e-6)
        }

        // Title row merged across all 5 columns
        let titleCell = data.rows[0].cells[0]
        XCTAssertEqual(titleCell.colSpan, 5)
        XCTAssertEqual(titleCell.rowSpan, 1)
        XCTAssertFalse(titleCell.coveredByMerge)
        XCTAssertTrue(
            (titleCell.cachedDisplayText ?? "").contains("Parts List"),
            "Unexpected title text: \(titleCell.cachedDisplayText ?? "<nil>")")
        for col in 1..<5 {
            XCTAssertTrue(data.rows[0].cells[col].coveredByMerge)
        }

        // Header row texts & alignment
        let headerTexts = data.rows[1].cells.map { $0.cachedDisplayText ?? "" }
        XCTAssertEqual(headerTexts, ["Item", "Qty", "Part Number", "Description", "Comments"])
        for cell in data.rows[1].cells {
            XCTAssertEqual(cell.horizontalAlignment, .center)
            XCTAssertEqual(cell.verticalAlignment, .middle)
        }

        // Sample data rows
        let row2Texts = data.rows[2].cells.map { $0.cachedDisplayText ?? "" }
        XCTAssertEqual(row2Texts, ["1", "1", "VW02-210", "Spl. Gear", "See Drg#VW202-210"])
        let row13Texts = data.rows[13].cells.map { $0.cachedDisplayText ?? "" }
        XCTAssertEqual(
            row13Texts,
            ["25", "1", "VW252-02-0208-5", "Spacer", "See Drg#VW252-0200208-4"])

        // Alignment parity: cols 0 & 1 inherit TABLESTYLE center; cols 2..4 override to left
        XCTAssertEqual(data.rows[2].cells[0].horizontalAlignment, .center)
        XCTAssertEqual(data.rows[2].cells[0].verticalAlignment, .middle)
        XCTAssertEqual(data.rows[2].cells[1].horizontalAlignment, .center)
        XCTAssertEqual(data.rows[2].cells[1].verticalAlignment, .middle)
        for col in 2..<5 {
            XCTAssertEqual(data.rows[2].cells[col].horizontalAlignment, .left)
            XCTAssertEqual(data.rows[2].cells[col].verticalAlignment, .middle)
        }

        XCTAssertEqual(data.textHeight, 2.0, accuracy: 1e-6)
        XCTAssertEqual(data.horizontalTextMargin ?? -1, 0.06, accuracy: 1e-6)
        XCTAssertEqual(data.verticalTextMargin ?? -1, 0.06, accuracy: 1e-6)

        // Tessellator produces grid lines and all non-empty cell texts
        let visuals = DataTableTessellator.generateVisualPrimitives(data: data, origin: origin)
        let lineCount = visuals.reduce(0) { count, prim in
            if case .line = prim { return count + 1 }
            return count
        }
        let textCount = visuals.reduce(0) { count, prim in
            if case .text = prim { return count + 1 }
            return count
        }
        XCTAssertGreaterThan(lineCount, 0)
        // 1 title + 5 headers + 12*5 data cells = 66 non-empty cells
        XCTAssertEqual(textCount, 66)
    }
}
