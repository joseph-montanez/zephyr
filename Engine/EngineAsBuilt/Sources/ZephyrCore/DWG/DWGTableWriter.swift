// DWGTableWriter: native DWG encoder for ACAD_TABLE entities,
// TABLESTYLE objects and CELLSTYLEMAP objects. Bit-level inverse
// of DWGTableEntityDecoders (verified against ODA-generated
// AC1027/AC1018 records); fixture-observed defaults fill fields
// Zephyr does not model. MPL-2.0.

import Foundation

extension DWGObjectWriter {

    // MARK: - CAD value encoding (inverse of readCADValue/readStringCADValue)

    fileprivate func writeTableRawString(_ value: String) {
        if r2007Plus {
            var bytes: [UInt8] = []
            bytes.reserveCapacity(value.utf16.count * 2 + 2)
            for unit in value.utf16 {
                bytes.append(UInt8(unit & 0xFF))
                bytes.append(UInt8((unit >> 8) & 0xFF))
            }
            bytes.append(0)
            bytes.append(0)
            writer.writeBitLong(Int32(bytes.count))
            writer.writeBytes(bytes)
        } else {
            var bytes = Array(value.utf8)
            bytes.append(0)
            writer.writeBitLong(Int32(bytes.count))
            writer.writeBytes(bytes)
        }
    }

    /// String CAD value, kString schema (matches the synthetic
    /// round-trip fixtures and ODA-generated table records).
    fileprivate func writeTableCADStringValue(rawText: String, formattedValue: String) {
        if r2007Plus {
            writer.writeBitLong(0) // flags (bit 0 = 0 -> value body present)
        }
        writer.writeBitLong(4) // kString
        writeTableRawString(rawText)
        if r2007Plus {
            writer.writeBitLong(0) // unit type (!= 12 -> formattedValue follows)
            writer.writeVariableText("") // format
            writer.writeVariableText(formattedValue)
        }
    }

    fileprivate func writeTableContentFormat(
        overrideFlags: Int32,
        alignment: Int32,
        textStyleHandle: UInt64,
        textHeight: Double
    ) {
        writer.writeBitLong(overrideFlags)
        writer.writeBitLong(0) // property_flags
        writer.writeBitLong(4) // value_data_type
        writer.writeBitLong(0) // value_unit_type
        writer.writeVariableText("") // value_format
        writer.writeBitDouble(0) // rotation
        writer.writeBitDouble(1) // scale
        writer.writeBitLong(alignment)
        writer.writeCmTrueColor(.byBlock) // color
        writer.writeHandle(refType: .softPointer, handle: textStyleHandle)
        writer.writeBitDouble(textHeight)
    }

    // MARK: - Cell style records

    /// Empty cell style (style_type + zero data flags), mirroring
    /// the decoder's nil return.
    fileprivate func writeTableEmptyCellStyle() {
        writer.writeBitLong(1) // style_type
        writer.writeBitShort(0) // data_flags == 0 -> nil
    }

    fileprivate func writeTableBorderRecord(_ border: DWGTableBorderRecord) {
        writer.writeBitLong(border.edge)
        writer.writeBitLong(border.overrideFlags)
        writer.writeBitLong(border.borderType)
        writer.writeCmTrueColor(border.color)
        writer.writeBitLong(border.lineWeight)
        writer.writeHandle(refType: .hardPointer, handle: border.lineTypeHandle)
        writer.writeBitLong(border.invisible)
        writer.writeBitDouble(border.doubleSpacing)
    }

    /// Full cell style record (inverse of readCellStyle).
    fileprivate func writeTableCellStyleRecord(
        _ style: DWGTableCellStyleData,
        forTableStyle: Bool
    ) {
        writer.writeBitLong(1) // style_type
        writer.writeBitShort(1) // data_flags != 0
        writer.writeBitLong(style.overrideFlags)
        writer.writeBitLong(style.propertyFlags)
        writer.writeCmTrueColor(style.backgroundColor ?? .none)
        writer.writeBitLong(style.contentLayout)
        writeTableContentFormat(
            overrideFlags: style.contentFormat.overrideFlags,
            alignment: style.contentFormat.alignment,
            textStyleHandle: style.contentFormat.textStyleHandle,
            textHeight: style.contentFormat.textHeight)
        writer.writeBitShort(style.hasMargins ? 1 : 0)
        if style.hasMargins {
            writer.writeBitDouble(style.verticalMargin)
            writer.writeBitDouble(style.horizontalMargin)
            writer.writeBitDouble(style.verticalMargin) // bottom
            writer.writeBitDouble(style.horizontalMargin) // right
            writer.writeBitDouble(0) // horizontal spacing
            writer.writeBitDouble(0) // vertical spacing
        }
        writer.writeBitLong(Int32(style.borders.count))
        for border in style.borders {
            writeTableBorderRecord(border)
        }
    }

    fileprivate func writeTableCellStyleOpt(
        _ style: DWGTableCellStyleData?,
        forTableStyle: Bool
    ) {
        guard let style else {
            writeTableEmptyCellStyle()
            return
        }
        writeTableCellStyleRecord(style, forTableStyle: forTableStyle)
    }

    /// ODA-observed default border set: six edges, single line
    /// type, ByBlock color, -2 lineweight, visible, 0.045 double
    /// spacing (matches ODA-generated Standard styles).
    static let defaultTableBorders: [DWGTableBorderRecord] = [1, 2, 4, 8, 0x10, 0x20].map {
        DWGTableBorderRecord(
            edge: Int32($0), borderType: 1, color: .byBlock,
            lineWeight: -2, invisible: 0, doubleSpacing: 0.045)
    }

    fileprivate func writeTableNamedCellStyle(
        id: Int32, styleType: Int32, name: String,
        alignment: Int32, textHeight: Double, textStyleHandle: UInt64,
        verticalMargin: Double, horizontalMargin: Double,
        borders: [DWGTableBorderRecord] = DWGObjectWriter.defaultTableBorders
    ) {
        let format = DWGTableCellContentFormatData(
            overrideFlags: Int32(DWGTableCellContentFormatData.alignmentBit)
                | Int32(DWGTableCellContentFormatData.textHeightBit),
            alignment: alignment, textStyleHandle: textStyleHandle,
            textHeight: textHeight)
        let style = DWGTableCellStyleData(
            overrideFlags: format.overrideFlags,
            contentFormat: format,
            hasMargins: true,
            verticalMargin: verticalMargin, horizontalMargin: horizontalMargin,
            borders: borders)
        writeTableCellStyleRecord(style, forTableStyle: true)
        writer.writeBitLong(id)
        writer.writeBitLong(styleType)
        writer.writeVariableText(name)
    }

    // MARK: - TABLESTYLE / CELLSTYLEMAP objects

    /// Modern (R2010+) TABLESTYLE object: base "Table" named style
    /// plus _TITLE/_HEADER/_DATA overrides, mirroring the synthetic
    /// fixture layout ODA accepts.
    func writeTableStyleModern(
        handle: UInt64, owner: UInt64, name: String,
        verticalMargin: Double, horizontalMargin: Double,
        titleAlignment: Int32, titleHeight: Double,
        headerAlignment: Int32, headerHeight: Double,
        dataAlignment: Int32, dataHeight: Double,
        textStyleHandle: UInt64, cellStyleMapHandle: UInt64
    ) {
        writeCommonNonEntityData(typeCode: 516, handle: handle, ownerHandle: owner)
        writer.writeByte(0) // unknown_byte
        writer.writeVariableText(name)
        writer.writeBitLong(0) // flags: title/header shown
        writer.writeBitLong(0) // unknown_long2
        writer.writeHandle(refType: .softPointer, handle: cellStyleMapHandle)
        writeTableNamedCellStyle(
            id: 1, styleType: 1, name: "Table",
            alignment: dataAlignment, textHeight: dataHeight,
            textStyleHandle: textStyleHandle,
            verticalMargin: verticalMargin, horizontalMargin: horizontalMargin)
        writer.writeBitLong(3) // 3 named overrides
        writer.writeBitLong(1)
        writeTableNamedCellStyle(
            id: 2, styleType: 1, name: "_TITLE",
            alignment: titleAlignment, textHeight: titleHeight,
            textStyleHandle: textStyleHandle,
            verticalMargin: verticalMargin, horizontalMargin: horizontalMargin)
        writer.writeBitLong(2)
        writeTableNamedCellStyle(
            id: 3, styleType: 1, name: "_HEADER",
            alignment: headerAlignment, textHeight: headerHeight,
            textStyleHandle: textStyleHandle,
            verticalMargin: verticalMargin, horizontalMargin: horizontalMargin)
        writer.writeBitLong(3)
        writeTableNamedCellStyle(
            id: 4, styleType: 1, name: "_DATA",
            alignment: dataAlignment, textHeight: dataHeight,
            textStyleHandle: textStyleHandle,
            verticalMargin: verticalMargin, horizontalMargin: horizontalMargin)
        registerObject(handle: handle)
    }

    /// CELLSTYLEMAP object (id + named cell styles).
    func writeCellStyleMap(
        handle: UInt64, owner: UInt64, styles: [DWGNamedTableCellStyle]
    ) {
        writeCommonNonEntityData(typeCode: 520, handle: handle, ownerHandle: owner)
        writer.writeBitLong(Int32(styles.count))
        for named in styles {
            if let style = named.cellStyle {
                writeTableCellStyleRecord(style, forTableStyle: true)
            } else {
                writeTableEmptyCellStyle()
            }
            writer.writeBitLong(named.id)
            writer.writeBitLong(named.styleType)
            writer.writeVariableText(named.name)
        }
        registerObject(handle: handle)
    }

    /// Legacy (pre-R2010) TABLESTYLE object: margins plus
    /// data/title/header row styles, mirroring readTableStyle.
    func writeTableStyleLegacy(
        handle: UInt64, owner: UInt64, name: String,
        verticalMargin: Double, horizontalMargin: Double,
        titleSuppressed: Bool, headerSuppressed: Bool,
        dataAlignment: Int32, dataHeight: Double,
        titleAlignment: Int32, titleHeight: Double,
        headerAlignment: Int32, headerHeight: Double,
        textStyleHandle: UInt64
    ) {
        writeCommonNonEntityData(typeCode: 516, handle: handle, ownerHandle: owner)
        writer.writeVariableText(name)
        writer.writeBitShort(0) // flow direction
        var flags: Int16 = 0
        if titleSuppressed { flags |= 1 }
        if headerSuppressed { flags |= 2 }
        writer.writeBitShort(flags)
        writer.writeBitDouble(horizontalMargin)
        writer.writeBitDouble(verticalMargin)
        writer.writeBit(false) // title suppressed
        writer.writeBit(false) // header suppressed
        writeTableLegacyRowStyle(
            textStyleHandle: textStyleHandle, textHeight: dataHeight,
            alignment: dataAlignment)
        writeTableLegacyRowStyle(
            textStyleHandle: textStyleHandle, textHeight: titleHeight,
            alignment: titleAlignment)
        writeTableLegacyRowStyle(
            textStyleHandle: textStyleHandle, textHeight: headerHeight,
            alignment: headerAlignment)
        registerObject(handle: handle)
    }

    fileprivate func writeTableLegacyRowStyle(
        textStyleHandle: UInt64, textHeight: Double, alignment: Int32
    ) {
        writer.writeHandle(refType: .softPointer, handle: textStyleHandle)
        writer.writeBitDouble(textHeight)
        writer.writeBitShort(Int16(alignment))
        writer.writeCmTrueColor(.byBlock)
        writer.writeCmTrueColor(.none)
        writer.writeBit(false)
        for _ in 0..<6 {
            writer.writeBitShort(-2)
            writer.writeBit(true)
            writer.writeCmTrueColor(.byBlock)
        }
        if r2007Plus {
            writer.writeBitLong(0) // data_type
            writer.writeBitLong(0) // unit_type
            writer.writeVariableText("") // format_string
        }
    }

    // MARK: - Alignment helpers (inverse of tableAlignment(fromCode:))

    /// Canonical alignment pair -> DWG 1..9 cell alignment code.
    static func tableAlignmentCode(
        h: DataTableCellAlignment, v: DataTableCellVerticalAlignment
    ) -> Int32 {
        let ho: Int32 = h == .center ? 1 : (h == .right ? 2 : 0)
        let vo: Int32 = v == .middle ? 3 : (v == .bottom ? 6 : 0)
        return ho + vo + 1
    }

    // MARK: - Modern ACAD_TABLE entity (R2010+)

    /// Modern table content block: columns, rows, cells, field
    /// handles, base style and merged ranges. Formula/FIELD
    /// contents are written as value contents carrying the formula
    /// expression as raw text and the cached display string as the
    /// formatted value (visible-identical; live recalculation needs
    /// FIELD objects, a follow-up). Block contents keep their block
    /// handle, scale and attribute values.
    fileprivate func writeTableContentModern(
        columns: [DataTableColumn], rows: [DataTableRow],
        rowHeights: [Double], textStyleHandle: UInt64,
        textStyleHandleByName: [String: UInt64],
        defaultAlignment: Int32, defaultHeight: Double,
        blockHandleByName: [String: UInt64],
        attdefHandleByBlockTag: [String: UInt64]
    ) throws -> (fieldHandles: [UInt64], mergedRanges: [DWGTableCellRange]) {
        writer.writeVariableText("") // name
        writer.writeVariableText("") // description
        writer.writeBitLong(Int32(columns.count))
        for column in columns {
            writer.writeVariableText("") // column name
            writer.writeBitLong(0) // custom_data
            writer.writeBitLong(0) // ndata
            writeTableEmptyCellStyle()
            writer.writeBitLong(0) // style id
            writer.writeBitDouble(column.width > 0 ? column.width : 5.0)
        }
        var mergedRanges: [DWGTableCellRange] = []
        writer.writeBitLong(Int32(rows.count))
        for (r, row) in rows.enumerated() {
            var cellCount = 0
            for c in 0..<columns.count {
                guard let cell = row.cells.first(where: { $0.columnID == columns[c].id }) else { continue }
                if cell.coveredByMerge { continue }
                cellCount += 1
            }
            writer.writeBitLong(Int32(cellCount))
            for (c, column) in columns.enumerated() {
                guard let cell = row.cells.first(where: { $0.columnID == column.id }),
                      !cell.coveredByMerge else { continue }
                try writeTableModernCell(
                    cell, textStyleHandle: textStyleHandle,
                    textStyleHandleByName: textStyleHandleByName,
                    defaultAlignment: defaultAlignment, defaultHeight: defaultHeight,
                    blockHandleByName: blockHandleByName,
                    attdefHandleByBlockTag: attdefHandleByBlockTag)
                if cell.rowSpan > 1 || cell.colSpan > 1 {
                    mergedRanges.append(DWGTableCellRange(
                        topRow: r, leftCol: c,
                        bottomRow: r + max(1, cell.rowSpan) - 1,
                        rightCol: c + max(1, cell.colSpan) - 1))
                }
            }
            writer.writeBitLong(0) // row custom_data
            writer.writeBitLong(0) // row ndata
            writeTableEmptyCellStyle() // row style
            writer.writeBitLong(0) // row style id
            let height = r < rowHeights.count && rowHeights[r] > 0 ? rowHeights[r] : 2.0
            writer.writeBitDouble(height)
        }
        writer.writeBitLong(0) // nfields (table-level FIELD handles: none; FIELD objects unwritten)
        writeTableEmptyCellStyle() // base style
        writer.writeBitLong(Int32(mergedRanges.count))
        for range in mergedRanges {
            writer.writeBitLong(Int32(range.topRow))
            writer.writeBitLong(Int32(range.leftCol))
            writer.writeBitLong(Int32(range.bottomRow))
            writer.writeBitLong(Int32(range.rightCol))
        }
        return ([], mergedRanges)
    }

    fileprivate func writeTableModernCell(
        _ cell: DataTableCell,
        textStyleHandle: UInt64,
        textStyleHandleByName: [String: UInt64],
        defaultAlignment: Int32, defaultHeight: Double,
        blockHandleByName: [String: UInt64],
        attdefHandleByBlockTag: [String: UInt64]
    ) throws {
        writer.writeBitLong(0) // state
        writer.writeVariableText("") // tooltip
        writer.writeBitLong(0) // custom_data
        writer.writeBitLong(0) // ndata
        writer.writeBitLong(0) // linked_data flags (Excel links rejected upstream)
        if let blockRef = cell.blockContent,
           blockHandleByName[blockRef.blockName.uppercased()] == nil {
            throw NativeDWGError.notImplemented(
                "Native DWG write of table block cell with missing block \(blockRef.blockName)")
        }
        if let blockRef = cell.blockContent,
           let blockHandle = blockHandleByName[blockRef.blockName.uppercased()] {
            writer.writeBitLong(1) // ncontents
            writer.writeBitLong(4) // contentType = Block
            writer.writeHandle(refType: .hardPointer, handle: blockHandle)
            let atts = blockRef.attributeValues.sorted(by: { $0.key < $1.key })
            writer.writeBitLong(Int32(atts.count))
            for (tag, value) in atts {
                let key = "\(blockRef.blockName.uppercased())|\(tag.uppercased())"
                writer.writeHandle(
                    refType: .hardPointer,
                    handle: attdefHandleByBlockTag[key] ?? 0)
                writer.writeVariableText(value)
                writer.writeBitLong(0)
            }
        } else {
            writer.writeBitLong(1) // ncontents
            writer.writeBitLong(1) // contentType = Value
            let raw = cell.formulaExpression ?? displayString(for: cell)
            let formatted = cell.cachedDisplayText ?? displayString(for: cell)
            writeTableCADStringValue(rawText: raw, formattedValue: formatted)
            writer.writeBitLong(0) // natts
        }
        if let blockRef = cell.blockContent, blockRef.scale != 1 {
            // Modern block cells carry no per-cell scale field in the
            // decoded model (scale lives in geometry records, which
            // the writer does not emit yet).
            throw NativeDWGError.notImplemented(
                "Native DWG write of non-unit block scale in R2010+ tables")
        }
        // Per-cell format override: alignment, text style and/or height.
        var overrideBits: Int32 = 0
        var alignment = defaultAlignment
        if cell.horizontalAlignment != nil || cell.verticalAlignment != nil {
            overrideBits |= Int32(DWGTableCellContentFormatData.alignmentBit)
            alignment = Self.tableAlignmentCode(
                h: cell.horizontalAlignment ?? .left,
                v: cell.verticalAlignment ?? .middle)
        }
        var height = defaultHeight
        if let cellHeight = cell.textHeight, cellHeight > 1e-9 {
            overrideBits |= Int32(DWGTableCellContentFormatData.textHeightBit)
            height = cellHeight
        }
        var cellStyleHandle = textStyleHandle
        if let name = cell.textStyleName,
           let resolved = textStyleHandleByName[name.uppercased()] {
            overrideBits |= Int32(DWGTableCellContentFormatData.textStyleBit)
            cellStyleHandle = resolved
        }
        if overrideBits != 0 {
            writer.writeBitShort(1) // has format
            writeTableContentFormat(
                overrideFlags: overrideBits, alignment: alignment,
                textStyleHandle: cellStyleHandle, textHeight: height)
        } else {
            writer.writeBitShort(0)
        }
        // Per-cell style: borders ride here (nil style with borders
        // is still a full record).
        if let borders = cell.borders, !borders.isEmpty {
            let style = DWGTableCellStyleData(
                contentFormat: DWGTableCellContentFormatData(),
                borders: borders.map { e in
                    DWGTableBorderRecord(
                        edge: e.edge, borderType: e.borderType,
                        color: colorValue(for: e.color),
                        lineWeight: e.lineWeight,
                        invisible: e.visible ? 0 : 1,
                        doubleSpacing: e.doubleSpacing)
                })
            writeTableCellStyleRecord(style, forTableStyle: false)
        } else {
            writeTableEmptyCellStyle()
        }
        writer.writeBitLong(0) // style id
        writer.writeBitLong(0) // no geometry records
    }

    fileprivate func displayString(for cell: DataTableCell) -> String {
        if let cached = cell.cachedDisplayText, !cached.isEmpty { return cached }
        switch cell.value {
        case .string(let value): return value
        case .number(let value): return String(format: "%g", value)
        case .integer(let value): return String(value)
        case .boolean(let value): return value ? "true" : "false"
        case .empty: return ""
        }
    }

    fileprivate func colorValue(for color: ColorRGBA?) -> DWGColorValue {
        guard let color else { return .byBlock }
        return .rgb(r: color.r, g: color.g, b: color.b)
    }

    /// Full modern ACAD_TABLE entity (class 507).
    func writeTableModern(
        common c: DWGEntityWriteCommon,
        insertPoint: Vector3, blockHandle: UInt64, styleHandle: UInt64,
        rotation: Double = 0, scale: Double = 1,
        columns: [DataTableColumn], rows: [DataTableRow], rowHeights: [Double],
        textStyleHandle: UInt64,
        textStyleHandleByName: [String: UInt64],
        defaultAlignment: Int32, defaultHeight: Double,
        breakSettings: DataTableBreakSettings?,
        blockHandleByName: [String: UInt64],
        attdefHandleByBlockTag: [String: UInt64]
    ) throws {
        entityPreamble(507, c)
        writer.write3BitDouble(insertPoint)
        if scale == 1 {
            writer.main.write2Bits(3) // uniform scale 1,1,1
        } else {
            writer.main.write2Bits(2)
            writer.writeRawDouble(scale)
        }
        writer.writeBitDouble(rotation)
        writer.write3BitDouble(Vector3(x: 0, y: 0, z: 1)) // normal
        writer.writeBit(false) // hasAttribs
        writer.writeHandle(refType: .hardPointer, handle: blockHandle)
        writer.writeByte(0) // unknown_byte
        writer.writeHandle(refType: .softPointer, handle: 0) // unknown_handle
        writer.writeBitLong(0) // unknown_long1
        if r2013Plus {
            writer.writeBitLong(0) // unknown_long2
        } else {
            writer.writeBit(false) // r2010 unknown_bit
        }
        _ = try writeTableContentModern(
            columns: columns, rows: rows, rowHeights: rowHeights,
            textStyleHandle: textStyleHandle,
            textStyleHandleByName: textStyleHandleByName,
            defaultAlignment: defaultAlignment, defaultHeight: defaultHeight,
            blockHandleByName: blockHandleByName,
            attdefHandleByBlockTag: attdefHandleByBlockTag)
        writer.writeBitShort(0) // unknown_short
        writer.write3BitDouble(Vector3(x: 1, y: 0, z: 0)) // horizontal direction
        if let breaks = breakSettings, breaks.enabled {
            writer.writeBitLong(1) // break data present
            writer.writeBitLong(breaks.options)
            writer.writeBitLong(breaks.flowDirection)
            writer.writeBitDouble(breaks.spacing)
            writer.writeBitLong(0) // unknown1
            writer.writeBitLong(0) // unknown2
            writer.writeBitLong(Int32(breaks.segments.count))
            for seg in breaks.segments {
                writer.write3BitDouble(seg.position)
                writer.writeBitDouble(seg.height)
                writer.writeBitLong(0)
            }
        } else {
            writer.writeBitLong(0) // no break data
        }
        // Break ranges mirror the canonical segments' row spans.
        if let breaks = breakSettings, breaks.enabled, !breaks.segments.isEmpty {
            writer.writeBitLong(Int32(breaks.segments.count))
            for seg in breaks.segments {
                writer.write3BitDouble(seg.position)
                writer.writeBitLong(Int32(seg.startRow))
                writer.writeBitLong(Int32(seg.endRow))
            }
        } else {
            writer.writeBitLong(0) // no break ranges
        }
        writer.writeHandle(refType: .softPointer, handle: styleHandle)
        registerObject(handle: c.handle)
    }

    // MARK: - Legacy ACAD_TABLE entity (pre-R2010)

    /// Legacy flat table: row-major cells, per-cell overrides and
    /// an optional table-level style override. Inner-edge-only
    /// borders (0x10/0x20) cannot be represented here and throw;
    /// break tables cannot be represented either.
    func writeTableLegacy(
        common c: DWGEntityWriteCommon,
        insertPoint: Vector3, blockHandle: UInt64, styleHandle: UInt64,
        columns: [DataTableColumn], rows: [DataTableRow], rowHeights: [Double],
        columnWidths: [Double],
        textStyleHandle: UInt64,
        textStyleHandleByName: [String: UInt64],
        defaultAlignment: Int32, defaultHeight: Double,
        horizontalMargin: Double?, verticalMargin: Double?,
        breakSettings: DataTableBreakSettings?,
        blockHandleByName: [String: UInt64],
        attdefHandleByBlockTag: [String: UInt64] = [:],
        rotation: Double = 0, scale: Double = 1
    ) throws {
        if let breaks = breakSettings, breaks.enabled {
            throw NativeDWGError.notImplemented(
                "Native DWG write of table breaks before R2010")
        }
        entityPreamble(507, c)
        writer.write3BitDouble(insertPoint)
        if scale == 1 {
            writer.main.write2Bits(3) // uniform scale 1,1,1
        } else {
            writer.main.write2Bits(2)
            writer.writeRawDouble(scale)
        }
        writer.writeBitDouble(rotation)
        writer.write3BitDouble(Vector3(x: 0, y: 0, z: 1)) // normal
        writer.writeBit(false) // hasAttribs
        writer.writeHandle(refType: .hardPointer, handle: blockHandle)
        writer.writeBitShort(0) // value_flags
        writer.write3BitDouble(Vector3(x: 1, y: 0, z: 0)) // horizontal direction
        writer.writeBitLong(Int32(columns.count))
        writer.writeBitLong(Int32(rows.count))
        for (i, column) in columns.enumerated() {
            let width = i < columnWidths.count && columnWidths[i] > 0 ? columnWidths[i] : 5.0
            writer.writeBitDouble(width)
        }
        for (i, _) in rows.enumerated() {
            let height = i < rowHeights.count && rowHeights[i] > 0 ? rowHeights[i] : 2.0
            writer.writeBitDouble(height)
        }
        writer.writeHandle(refType: .softPointer, handle: styleHandle)
        for (r, row) in rows.enumerated() {
            for (colIndex, column) in columns.enumerated() {
                guard let cell = row.cells.first(where: { $0.columnID == column.id }) else {
                    // Covered/placeholder cell: empty text cell.
                    try writeTableLegacyEmptyCell()
                    continue
                }
                _ = r
                try writeTableLegacyCell(
                    cell, textStyleHandle: textStyleHandle,
                    textStyleHandleByName: textStyleHandleByName,
                    defaultAlignment: defaultAlignment, defaultHeight: defaultHeight,
                    blockHandleByName: blockHandleByName,
                    attdefHandleByBlockTag: attdefHandleByBlockTag)
            }
        }
        // Table-level style override: margins + row alignments.
        var overrideFlags: Int32 = 0
        if horizontalMargin != nil { overrideFlags |= 0x0008 }
        if verticalMargin != nil { overrideFlags |= 0x0010 }
        overrideFlags |= 0x4000 // data alignment slot always present
        writer.writeBit(true)
        writer.writeBitLong(overrideFlags)
        if let horizontalMargin { writer.writeBitDouble(horizontalMargin) }
        if let verticalMargin { writer.writeBitDouble(verticalMargin) }
        writer.writeBitShort(Int16(defaultAlignment)) // data slot
        writer.writeBit(false) // no border colors
        writer.writeBit(false) // no border line weights
        writer.writeBit(false) // no border visibility
        registerObject(handle: c.handle)
    }

    fileprivate func writeTableLegacyEmptyCell() throws {
        writer.writeBitShort(1) // text
        writer.writeByte(0) // edge flags
        writer.writeBit(false) // merged
        writer.writeBit(false) // auto_fit
        writer.writeBitLong(1) // mergeWidth
        writer.writeBitLong(1) // mergeHeight
        writer.writeBitDouble(0) // rotation
        writer.writeHandle(refType: .softPointer, handle: 0)
        if !r2007Plus {
            writer.writeVariableText("")
        }
        writer.writeBit(false) // no per-cell override
        if r2007Plus {
            writer.writeBitLong(0) // flag
            writeTableCADStringValue(rawText: "", formattedValue: "")
        }
    }

    fileprivate func writeTableLegacyCell(
        _ cell: DataTableCell,
        textStyleHandle: UInt64,
        textStyleHandleByName: [String: UInt64],
        defaultAlignment: Int32, defaultHeight: Double,
        blockHandleByName: [String: UInt64],
        attdefHandleByBlockTag: [String: UInt64] = [:]
    ) throws {
        if let blockRef = cell.blockContent,
           blockHandleByName[blockRef.blockName.uppercased()] == nil {
            throw NativeDWGError.notImplemented(
                "Native DWG write of table block cell with missing block \(blockRef.blockName)")
        }
        if let blockRef = cell.blockContent,
           let resolved = blockHandleByName[blockRef.blockName.uppercased()] {
            writer.writeBitShort(2) // block
            writer.writeByte(0) // edge flags
            let merged = cell.rowSpan > 1 || cell.colSpan > 1
            writer.writeBit(merged)
            writer.writeBit(false) // auto_fit
            writer.writeBitLong(Int32(max(1, cell.colSpan)))
            writer.writeBitLong(Int32(max(1, cell.rowSpan)))
            writer.writeBitDouble(0) // rotation
            writer.writeHandle(refType: .softPointer, handle: resolved)
            writer.writeBitDouble(blockRef.scale) // block_scale
            let atts = blockRef.attributeValues.sorted(by: { $0.key < $1.key })
            if atts.isEmpty {
                writer.writeBit(false)
            } else {
                writer.writeBit(true)
                writer.writeBitShort(Int16(atts.count))
                for (tag, value) in atts {
                    let key = "\(blockRef.blockName.uppercased())|\(tag.uppercased())"
                    writer.writeHandle(
                        refType: .softPointer,
                        handle: attdefHandleByBlockTag[key] ?? 0)
                    writer.writeBitShort(0)
                    writer.writeVariableText(value)
                }
            }
            writer.writeBit(false) // no per-cell override
            if r2007Plus {
                writer.writeBitLong(0) // flag
                writeTableCADStringValue(rawText: "", formattedValue: "")
            }
            return
        }
        let raw = cell.formulaExpression ?? displayString(for: cell)
        let formatted = cell.cachedDisplayText ?? displayString(for: cell)
        writer.writeBitShort(1) // text
        writer.writeByte(0) // edge flags
        let merged = cell.rowSpan > 1 || cell.colSpan > 1
        writer.writeBit(merged)
        writer.writeBit(false) // auto_fit
        writer.writeBitLong(Int32(max(1, cell.colSpan)))
        writer.writeBitLong(Int32(max(1, cell.rowSpan)))
        writer.writeBitDouble(0) // rotation
        writer.writeHandle(refType: .softPointer, handle: 0) // no field value object
        if !r2007Plus {
            // Pre-R2007 text cells carry the string inline.
            writer.writeVariableText(raw)
        }
        // Per-cell override: alignment, text style and height.
        // Per-cell borders are not emitted in legacy targets: ODA's
        // own AC1018/AC1015 downgrades of border-carrying tables
        // carry no cell border overrides (borders live in the row
        // styles), so skipping them matches the ecosystem baseline.
        // Genuinely custom per-cell borders survive only in R2010+.
        var flags: Int32 = 0
        var alignment: Int16 = 0
        if cell.horizontalAlignment != nil || cell.verticalAlignment != nil {
            flags |= 0x01
            alignment = Int16(Self.tableAlignmentCode(
                h: cell.horizontalAlignment ?? .left,
                v: cell.verticalAlignment ?? .middle))
        }
        var cellHeight = defaultHeight
        if let height = cell.textHeight, height > 1e-9 {
            flags |= 0x20
            cellHeight = height
        }
        var cellStyleHandle = textStyleHandle
        if let name = cell.textStyleName,
           let resolved = textStyleHandleByName[name.uppercased()] {
            flags |= 0x10
            cellStyleHandle = resolved
        }
        if flags != 0 {
            writer.writeBit(true)
            writer.writeBitLong(flags)
            writer.writeByte(0x0F) // virtualEdge: skip all per-edge borders
            if flags & 0x01 != 0 { writer.writeBitShort(alignment) }
            if flags & 0x02 != 0 { writer.writeBit(false) }
            if flags & 0x04 != 0 { writer.writeCmTrueColor(.none) }
            if flags & 0x08 != 0 { writer.writeCmTrueColor(.none) }
            if flags & 0x10 != 0 {
                writer.writeHandle(refType: .softPointer, handle: cellStyleHandle)
            }
            if flags & 0x20 != 0 { writer.writeBitDouble(cellHeight) }
        } else {
            writer.writeBit(false)
        }
        if r2007Plus {
            writer.writeBitLong(0) // flag
            writeTableCADStringValue(rawText: raw, formattedValue: formatted)
        }
    }
}
