import Foundation

// =========================================================================
// MARK: - DWG ACAD_TABLE, TABLESTYLE, and CELLSTYLEMAP decoders
//
// Ported from acadrust (MPL-2.0; ACadSharp MIT provenance — see
// NativeDWGCodec.swift for the full provenance chain):
//   - src/io/dwg/dwg_stream_readers/object_reader/entities.rs
//     (`read_table`, `read_table_content`, `read_table_cell`,
//     `read_table_cell_content`, `read_table_cell_data`, `read_cad_value`,
//     `read_cell_style`, `read_cell_content_format`,
//     `read_legacy_table_style_override`)
//   - src/io/dwg/dwg_stream_readers/object_reader/objects.rs
//     (`read_table_style`, `read_named_table_cell_style`,
//     `read_table_cell_style_data`, `read_legacy_table_row_style`)
//   - src/io/dwg/dwg_stream_readers/object_reader/data_objects.rs
//     (`CELLSTYLEMAP`)
// =========================================================================

public struct DWGTableBorderRecord: Sendable {
    public var edge: Int32 = 0
    public var overrideFlags: Int32 = 0
    public var borderType: Int32 = 0
    public var color: DWGColorValue = .byBlock
    public var lineWeight: Int32 = 0
    public var lineTypeHandle: UInt64 = 0
    public var invisible: Int32 = 0
    public var doubleSpacing: Double = 0

    public init(
        edge: Int32 = 0, overrideFlags: Int32 = 0, borderType: Int32 = 0,
        color: DWGColorValue = .byBlock, lineWeight: Int32 = 0,
        lineTypeHandle: UInt64 = 0, invisible: Int32 = 0, doubleSpacing: Double = 0
    ) {
        self.edge = edge
        self.overrideFlags = overrideFlags
        self.borderType = borderType
        self.color = color
        self.lineWeight = lineWeight
        self.lineTypeHandle = lineTypeHandle
        self.invisible = invisible
        self.doubleSpacing = doubleSpacing
    }
}

public struct DWGTableBreakSegment: Sendable {
    public var position: Vector3 = .zero
    public var height: Double = 0
    public var unknown: Int32 = 0

    public init(position: Vector3 = .zero, height: Double = 0, unknown: Int32 = 0) {
        self.position = position
        self.height = height
        self.unknown = unknown
    }
}

public struct DWGTableBreakRange: Sendable {
    public var position: Vector3 = .zero
    public var startRow: Int32 = 0
    public var endRow: Int32 = 0

    public init(position: Vector3 = .zero, startRow: Int32 = 0, endRow: Int32 = 0) {
        self.position = position
        self.startRow = startRow
        self.endRow = endRow
    }
}

public struct DWGTableBreakData: Sendable {
    public var options: Int32 = 0
    public var flowDirection: Int32 = 0
    public var spacing: Double = 0
    public var unknown1: Int32 = 0
    public var unknown2: Int32 = 0
    public var segments: [DWGTableBreakSegment] = []
    public var ranges: [DWGTableBreakRange] = []

    public init() {}
}

public struct DWGTableFieldReference: Sendable {
    public var fieldHandle: UInt64 = 0
    public var evaluatorID: String = ""
    public var fieldCode: String = ""
    public var childHandles: [UInt64] = []

    public init(fieldHandle: UInt64 = 0) {
        self.fieldHandle = fieldHandle
    }
}

public struct DWGTableBlockContent: Sendable {
    public var blockHandle: UInt64 = 0
    public var scale: Double = 1
    public var attributeHandles: [UInt64] = []
    public var attributeValues: [String] = []

    public init(blockHandle: UInt64 = 0) {
        self.blockHandle = blockHandle
    }
}

public struct DWGTableCellContentFormatData: Sendable {
    public static let alignmentBit: UInt32 = 0x10
    public static let textStyleBit: UInt32 = 0x40
    public static let textHeightBit: UInt32 = 0x80

    public var overrideFlags: Int32 = 0
    public var propertyFlags: Int32 = 0
    public var alignment: Int32 = 0
    public var textStyleHandle: UInt64 = 0
    public var textHeight: Double = 0

    public init(
        overrideFlags: Int32 = 0,
        propertyFlags: Int32 = 0,
        alignment: Int32 = 0,
        textStyleHandle: UInt64 = 0,
        textHeight: Double = 0
    ) {
        self.overrideFlags = overrideFlags
        self.propertyFlags = propertyFlags
        self.alignment = alignment
        self.textStyleHandle = textStyleHandle
        self.textHeight = textHeight
    }

    public func sets(_ flag: UInt32) -> Bool {
        (UInt32(bitPattern: overrideFlags | propertyFlags) & flag) == flag
    }

    public func explicitAlignment() -> Int? {
        guard sets(Self.alignmentBit) else { return nil }
        let code = Int(alignment)
        return (1...9).contains(code) ? code : nil
    }

    public func explicitTextStyleHandle() -> UInt64? {
        guard sets(Self.textStyleBit), textStyleHandle != 0 else { return nil }
        return textStyleHandle
    }

    public func explicitTextHeight() -> Double? {
        guard sets(Self.textHeightBit), textHeight > 1e-9 else { return nil }
        return textHeight
    }
}

public struct DWGTableCellStyleData: Sendable {
    public var overrideFlags: Int32 = 0
    public var propertyFlags: Int32 = 0
    /// True for pre-R2010 `readLegacyTableCellData` overrides, where
    /// bit 0x01 = alignment, 0x10 = textStyle, 0x20 = textHeight.
    public var isLegacyOverride: Bool = false
    public var contentFormat: DWGTableCellContentFormatData = DWGTableCellContentFormatData()
    public var hasMargins: Bool = false
    public var verticalMargin: Double = 0
    public var horizontalMargin: Double = 0
    public var backgroundColor: DWGColorValue? = nil
    public var contentLayout: Int32 = 0
    public var borders: [DWGTableBorderRecord] = []

    public init(
        overrideFlags: Int32 = 0,
        propertyFlags: Int32 = 0,
        isLegacyOverride: Bool = false,
        contentFormat: DWGTableCellContentFormatData = DWGTableCellContentFormatData(),
        hasMargins: Bool = false,
        verticalMargin: Double = 0,
        horizontalMargin: Double = 0,
        backgroundColor: DWGColorValue? = nil,
        contentLayout: Int32 = 0,
        borders: [DWGTableBorderRecord] = []
    ) {
        self.overrideFlags = overrideFlags
        self.propertyFlags = propertyFlags
        self.isLegacyOverride = isLegacyOverride
        self.contentFormat = contentFormat
        self.hasMargins = hasMargins
        self.verticalMargin = verticalMargin
        self.horizontalMargin = horizontalMargin
        self.backgroundColor = backgroundColor
        self.contentLayout = contentLayout
        self.borders = borders
    }

    public func explicitAlignment() -> Int? {
        let code = Int(contentFormat.alignment)
        guard (1...9).contains(code) else { return nil }
        if isLegacyOverride {
            return (overrideFlags & 0x01) != 0 ? code : nil
        }
        let bits = UInt32(bitPattern:
            overrideFlags | propertyFlags | contentFormat.overrideFlags | contentFormat.propertyFlags)
        return (bits & DWGTableCellContentFormatData.alignmentBit) != 0 ? code : nil
    }

    public func explicitTextStyleHandle() -> UInt64? {
        guard contentFormat.textStyleHandle != 0 else { return nil }
        if isLegacyOverride {
            return (overrideFlags & 0x10) != 0 ? contentFormat.textStyleHandle : nil
        }
        let bits = UInt32(bitPattern:
            overrideFlags | propertyFlags | contentFormat.overrideFlags | contentFormat.propertyFlags)
        return (bits & DWGTableCellContentFormatData.textStyleBit) != 0
            ? contentFormat.textStyleHandle : nil
    }

    public func explicitTextHeight() -> Double? {
        guard contentFormat.textHeight > 1e-9 else { return nil }
        if isLegacyOverride {
            return (overrideFlags & 0x20) != 0 ? contentFormat.textHeight : nil
        }
        let bits = UInt32(bitPattern:
            overrideFlags | propertyFlags | contentFormat.overrideFlags | contentFormat.propertyFlags)
        return (bits & DWGTableCellContentFormatData.textHeightBit) != 0
            ? contentFormat.textHeight : nil
    }
}

public struct DWGNamedTableCellStyle: Sendable {
    public var id: Int32
    public var styleType: Int32
    public var name: String
    public var cellStyle: DWGTableCellStyleData?

    public init(id: Int32, styleType: Int32, name: String, cellStyle: DWGTableCellStyleData?) {
        self.id = id
        self.styleType = styleType
        self.name = name
        self.cellStyle = cellStyle
    }
}

public struct DWGTableRowStyleData: Sendable {
    public var textStyleHandle: UInt64 = 0
    public var textHeight: Double = 0
    public var alignment: Int? = nil

    public init(textStyleHandle: UInt64 = 0, textHeight: Double = 0, alignment: Int? = nil) {
        self.textStyleHandle = textStyleHandle
        self.textHeight = textHeight
        self.alignment = alignment
    }
}

public struct DWGTableStyleData: Sendable {
    public var name: String = ""
    public var horizontalMargin: Double? = nil
    public var verticalMargin: Double? = nil
    public var titleSuppressed: Bool = false
    public var headerSuppressed: Bool = false
    public var cellStyleMapHandle: UInt64 = 0
    public var dataRowStyle: DWGTableRowStyleData = DWGTableRowStyleData()
    public var titleRowStyle: DWGTableRowStyleData = DWGTableRowStyleData()
    public var headerRowStyle: DWGTableRowStyleData = DWGTableRowStyleData()
    public var namedCellStylesByID: [Int32: DWGNamedTableCellStyle] = [:]

    public init() {}
}

public struct DWGTableCellValue: Sendable {
    public var rawText: String = ""
    public var formattedValue: String = ""
    public var numericFallback: String? = nil

    public init(rawText: String = "", formattedValue: String = "", numericFallback: String? = nil) {
        self.rawText = rawText
        self.formattedValue = formattedValue
        self.numericFallback = numericFallback
    }

    public var displayText: String {
        if !formattedValue.isEmpty { return formattedValue }
        if !rawText.isEmpty { return rawText }
        return numericFallback ?? ""
    }
}

public struct DWGTableCellContentData: Sendable {
    /// 1 = Value, 2 = Field, 4 = Block.
    public var contentType: Int32 = 0
    public var value: DWGTableCellValue = DWGTableCellValue()
    public var format: DWGTableCellContentFormatData? = nil
    public var field: DWGTableFieldReference? = nil
    public var block: DWGTableBlockContent? = nil

    public init(
        contentType: Int32 = 0,
        value: DWGTableCellValue = DWGTableCellValue(),
        format: DWGTableCellContentFormatData? = nil,
        field: DWGTableFieldReference? = nil,
        block: DWGTableBlockContent? = nil
    ) {
        self.contentType = contentType
        self.value = value
        self.format = format
        self.field = field
        self.block = block
    }
}

public struct DWGTableCellData: Sendable {
    public var contents: [DWGTableCellContentData] = []
    public var style: DWGTableCellStyleData? = nil
    public var styleID: Int32 = 0
    public var isMerged: Bool = false
    public var mergeWidth: Int = 1
    public var mergeHeight: Int = 1

    public init(
        contents: [DWGTableCellContentData] = [],
        style: DWGTableCellStyleData? = nil,
        styleID: Int32 = 0,
        isMerged: Bool = false,
        mergeWidth: Int = 1,
        mergeHeight: Int = 1
    ) {
        self.contents = contents
        self.style = style
        self.styleID = styleID
        self.isMerged = isMerged
        self.mergeWidth = mergeWidth
        self.mergeHeight = mergeHeight
    }
}

public struct DWGTableColumnData: Sendable {
    public var name: String
    public var width: Double
    public var style: DWGTableCellStyleData?
    public var styleID: Int32

    public init(name: String, width: Double, style: DWGTableCellStyleData? = nil, styleID: Int32 = 0) {
        self.name = name
        self.width = width
        self.style = style
        self.styleID = styleID
    }
}

public struct DWGTableRowData: Sendable {
    public var height: Double
    public var cells: [DWGTableCellData]
    public var style: DWGTableCellStyleData?
    public var styleID: Int32

    public init(
        height: Double,
        cells: [DWGTableCellData] = [],
        style: DWGTableCellStyleData? = nil,
        styleID: Int32 = 0
    ) {
        self.height = height
        self.cells = cells
        self.style = style
        self.styleID = styleID
    }
}

public struct DWGTableCellRange: Sendable {
    public var topRow: Int
    public var leftCol: Int
    public var bottomRow: Int
    public var rightCol: Int

    public init(topRow: Int, leftCol: Int, bottomRow: Int, rightCol: Int) {
        self.topRow = topRow
        self.leftCol = leftCol
        self.bottomRow = bottomRow
        self.rightCol = rightCol
    }
}

public struct DWGLegacyTableStyleOverride: Sendable {
    public var titleSuppressed: Bool? = nil
    public var headerSuppressed: Bool? = nil
    public var horizontalCellMargin: Double? = nil
    public var verticalCellMargin: Double? = nil
    /// Keyed by bit slot: 0 = data (0x4000), 1 = title (0x8000), 2 = header (0x10000).
    public var rowAlignmentsBySlot: [Int: Int] = [:]

    public init() {}
}

public struct DWGTableEntityData: Sendable {
    public var insert: DWGInsertData
    public var horizontalDirection: Vector3
    public var styleHandle: UInt64
    public var columns: [DWGTableColumnData]
    public var rows: [DWGTableRowData]
    public var baseStyle: DWGTableCellStyleData?
    public var mergedRanges: [DWGTableCellRange]
    public var legacyStyleOverride: DWGLegacyTableStyleOverride?
    public var breakData: DWGTableBreakData? = nil
    public var fieldHandles: [UInt64] = []
    public var hasLinkedData: Bool = false

    public init(
        insert: DWGInsertData,
        horizontalDirection: Vector3,
        styleHandle: UInt64,
        columns: [DWGTableColumnData],
        rows: [DWGTableRowData],
        baseStyle: DWGTableCellStyleData? = nil,
        mergedRanges: [DWGTableCellRange] = [],
        legacyStyleOverride: DWGLegacyTableStyleOverride? = nil,
        breakData: DWGTableBreakData? = nil,
        fieldHandles: [UInt64] = [],
        hasLinkedData: Bool = false
    ) {
        self.insert = insert
        self.horizontalDirection = horizontalDirection
        self.styleHandle = styleHandle
        self.columns = columns
        self.rows = rows
        self.baseStyle = baseStyle
        self.mergedRanges = mergedRanges
        self.legacyStyleOverride = legacyStyleOverride
        self.breakData = breakData
        self.fieldHandles = fieldHandles
        self.hasLinkedData = hasLinkedData
    }
}

// MARK: - Shared Table Bitstream Helpers

enum DWGTableStreamHelpers {

    /// General/String CAD value: BL byte count then raw bytes in main stream
    /// (R2007+ = UTF-16LE minus trailing NUL, else CP1252 / UTF-8).
    static func readStringCADValue(_ r: DWGMergedReader, r2007Plus: Bool) -> String {
        let rawLen = r.readBitLong()
        let len = Int(r.checkedMainCount(Int64(rawLen), bitsPerItem: 8))
        guard len > 0 else { return "" }
        let bytes = r.readBytes(len)
        if r2007Plus {
            let n = max(0, min(len, bytes.count) - 2)
            var units: [UInt16] = []
            units.reserveCapacity(n / 2)
            var i = 0
            while i + 1 < n {
                units.append(UInt16(bytes[i]) | (UInt16(bytes[i + 1]) << 8))
                i += 2
            }
            return String(decoding: units, as: UTF16.self)
                .replacingOccurrences(of: "\0", with: "")
        }
        let storedLen = min(len, bytes.count)
        let end = (storedLen > 0 && bytes[storedLen - 1] == 0) ? storedLen - 1 : storedLen
        let slice = [UInt8](bytes[0..<end])
        let decoded = String(bytes: slice, encoding: .windowsCP1252)
            ?? String(decoding: slice, as: UTF8.self)
        return decoded.replacingOccurrences(of: "\0", with: "")
    }

    static func readCADValue(
        _ r: DWGMergedReader, r2007Plus: Bool, modernSchema: Bool
    ) -> DWGTableCellValue {
        var flags: Int32 = 0
        if r2007Plus {
            flags = r.readBitLong()
        }
        let storedType = r.readBitLong()
        let typeCode = modernSchema ? storedType : (storedType & ~0x200)
        var val = DWGTableCellValue()

        // TABLE_value_fields: R2007+ flag bit 0 suppresses the value body.
        if !r2007Plus || (flags & 1) == 0 {
            switch typeCode {
            case 0, 1:
                let v = r.readBitLong()
                if !r2007Plus && typeCode == 1 {
                    val.numericFallback = String(v)
                }
            case 2:
                let v = r.readBitDouble()
                if !r2007Plus {
                    val.numericFallback = String(format: "%g", v)
                }
            case 4:
                val.rawText = readStringCADValue(r, r2007Plus: r2007Plus)
            case 8:
                let n = r.readBitLong()
                if n > 0 {
                    let count = Int(r.checkedMainCount(Int64(n), bitsPerItem: 8))
                    _ = r.readBytes(count)
                }
            case 0x10:
                let n = r.readBitLong()
                if n > 0 { _ = r.read2RawDouble() }
            case 0x20:
                let n = r.readBitLong()
                if n > 0 { _ = r.read3RawDouble() }
            case 0x40:
                _ = r.readHandle()
            case 0x80, 0x100:
                break
            case 0x200:
                val.rawText = readStringCADValue(r, r2007Plus: r2007Plus)
            default:
                break
            }
        }

        if r2007Plus {
            let unitType = r.readBitLong()
            _ = r.readVariableText() // format
            if unitType != 12 {
                val.formattedValue = r.readVariableText()
            }
        }
        return val
    }

    static func readCellContentFormat(_ r: DWGMergedReader) -> DWGTableCellContentFormatData {
        let overrideFlags = r.readBitLong()
        let propertyFlags = r.readBitLong()
        _ = r.readBitLong() // value_data_type
        _ = r.readBitLong() // value_unit_type
        _ = r.readVariableText() // value_format
        _ = r.readBitDouble() // rotation
        _ = r.readBitDouble() // scale
        let alignment = r.readBitLong()
        _ = r.readCmTrueColor() // color
        let textStyleHandle = r.readHandle()
        let textHeight = r.readBitDouble()
        return DWGTableCellContentFormatData(
            overrideFlags: overrideFlags,
            propertyFlags: propertyFlags,
            alignment: alignment,
            textStyleHandle: textStyleHandle,
            textHeight: textHeight)
    }

    static func readCellStyle(
        _ r: DWGMergedReader, forTableStyle: Bool = false
    ) -> DWGTableCellStyleData? {
        _ = r.readBitLong() // style_type
        let dataFlags = r.readBitShort()
        if dataFlags == 0 { return nil }
        let overrideFlags = r.readBitLong()
        let propertyFlags = r.readBitLong() // merge_flags in TABLESTYLE
        let backgroundColor = r.readCmTrueColor()
        let contentLayout = r.readBitLong()
        let contentFormat = readCellContentFormat(r)
        let marginFlags = r.readBitShort()
        let hasMargins = forTableStyle ? (marginFlags != 0) : ((marginFlags & 0x01) != 0)
        var vMargin = 0.0
        var hMargin = 0.0
        if hasMargins {
            vMargin = r.readBitDouble() // top / vertical margin
            hMargin = r.readBitDouble() // left / horizontal margin
            _ = r.readBitDouble() // bottom
            _ = r.readBitDouble() // right
            _ = r.readBitDouble() // horizontal spacing
            _ = r.readBitDouble() // vertical spacing
        }
        var borders: [DWGTableBorderRecord] = []
        let nborders = Int(r.checkedCount(Int64(r.readBitLong())))
        for _ in 0..<nborders {
            let edge = r.readBitLong()
            let validEdge = forTableStyle
                ? (edge != 0)
                : (edge == 1 || edge == 2 || edge == 4 || edge == 8 || edge == 0x10 || edge == 0x20)
            if validEdge {
                let borderOverride = r.readBitLong()
                let borderType = r.readBitLong()
                let borderColor = r.readCmTrueColor()
                let lineWeight = r.readBitLong()
                let lineTypeHandle = r.readHandle()
                let invisible = r.readBitLong()
                let doubleSpacing = r.readBitDouble()
                borders.append(DWGTableBorderRecord(
                    edge: edge, overrideFlags: borderOverride, borderType: borderType,
                    color: borderColor, lineWeight: lineWeight,
                    lineTypeHandle: lineTypeHandle, invisible: invisible,
                    doubleSpacing: doubleSpacing))
            }
            if r.hasError { break }
        }
        return DWGTableCellStyleData(
            overrideFlags: overrideFlags,
            propertyFlags: propertyFlags,
            isLegacyOverride: false,
            contentFormat: contentFormat,
            hasMargins: hasMargins,
            verticalMargin: vMargin,
            horizontalMargin: hMargin,
            backgroundColor: backgroundColor,
            contentLayout: contentLayout,
            borders: borders)
    }

    static func readNamedTableCellStyle(_ r: DWGMergedReader) -> DWGNamedTableCellStyle {
        let style = readCellStyle(r, forTableStyle: true)
        let id = r.readBitLong()
        let styleType = r.readBitLong()
        let name = r.readVariableText()
        return DWGNamedTableCellStyle(id: id, styleType: styleType, name: name, cellStyle: style)
    }

    static func readCustomTableData(_ r: DWGMergedReader, r2007Plus: Bool) {
        _ = r.readVariableText()
        _ = readCADValue(r, r2007Plus: r2007Plus, modernSchema: true)
    }

    static func applyCellStyle(_ style: DWGTableCellStyleData, to row: inout DWGTableRowStyleData) {
        let format = style.contentFormat
        let code = Int(format.alignment)
        if (1...9).contains(code) {
            row.alignment = code
        }
        if format.textHeight > 1e-9 {
            row.textHeight = format.textHeight
        }
        if format.textStyleHandle != 0 {
            row.textStyleHandle = format.textStyleHandle
        }
    }
}

// MARK: - Entity Decoders (ACAD_TABLE)

extension DWGEntityDecoders {

    private static func readTableCellContent(
        _ r: DWGMergedReader, r2007Plus: Bool
    ) -> DWGTableCellContentData {
        let contentType = r.readBitLong()
        var value = DWGTableCellValue()
        var field: DWGTableFieldReference?
        var block: DWGTableBlockContent?
        switch contentType {
        case 1:
            value = DWGTableStreamHelpers.readCADValue(r, r2007Plus: r2007Plus, modernSchema: true)
        case 2:
            field = DWGTableFieldReference(fieldHandle: r.readHandle())
        case 4:
            block = DWGTableBlockContent(blockHandle: r.readHandle())
        default:
            break
        }
        let natts = Int(r.checkedCount(Int64(r.readBitLong())))
        var attHandles: [UInt64] = []
        var attValues: [String] = []
        for _ in 0..<natts {
            attHandles.append(r.readHandle())
            attValues.append(r.readVariableText())
            _ = r.readBitLong()
            if r.hasError { break }
        }
        if block != nil {
            block?.attributeHandles = attHandles
            block?.attributeValues = attValues
        }
        var format: DWGTableCellContentFormatData?
        if r.readBitShort() != 0 {
            format = DWGTableStreamHelpers.readCellContentFormat(r)
        }
        return DWGTableCellContentData(
            contentType: contentType, value: value, format: format,
            field: field, block: block)
    }

    private static func readTableCell(
        _ r: DWGMergedReader, r2007Plus: Bool
    ) -> DWGTableCellData {
        _ = r.readBitLong() // state
        _ = r.readVariableText() // tooltip
        _ = r.readBitLong() // custom_data
        let ndata = Int(r.checkedCount(Int64(r.readBitLong())))
        for _ in 0..<ndata {
            DWGTableStreamHelpers.readCustomTableData(r, r2007Plus: r2007Plus)
            if r.hasError { break }
        }
        let hasLinkedData = (r.readBitLong() & 1) != 0
        if hasLinkedData {
            _ = r.readHandle()
            _ = r.readBitLong()
            _ = r.readBitLong()
            _ = r.readBitLong()
        }
        let ncontents = Int(r.checkedCount(Int64(r.readBitLong())))
        var contents: [DWGTableCellContentData] = []
        contents.reserveCapacity(ncontents)
        for _ in 0..<ncontents {
            contents.append(readTableCellContent(r, r2007Plus: r2007Plus))
            if r.hasError { break }
        }
        let cellStyle = DWGTableStreamHelpers.readCellStyle(r)
        let cellStyleID = r.readBitLong()
        if r.readBitLong() != 0 { // has_geometry
            _ = r.readBitLong() // geometry_data_flag
            _ = r.readBitDouble() // width_with_gap
            _ = r.readBitDouble() // height_with_gap
            _ = r.readHandle() // geometry_handle
            let geomCount = Int(r.checkedCount(Int64(r.readBitLong())))
            for _ in 0..<geomCount {
                _ = r.read3BitDouble() // distance_to_top_left
                _ = r.read3BitDouble() // distance_to_center
                _ = r.readBitDouble() // width
                _ = r.readBitDouble() // height
                _ = r.readBitDouble() // outer_width
                _ = r.readBitDouble() // outer_height
                _ = r.readBitLong() // flags
                if r.hasError { break }
            }
        }
        return DWGTableCellData(contents: contents, style: cellStyle, styleID: cellStyleID)
    }

    private static func readTableContent(
        _ r: DWGMergedReader, r2007Plus: Bool
    ) -> (
        columns: [DWGTableColumnData],
        rows: [DWGTableRowData],
        baseStyle: DWGTableCellStyleData?,
        mergedRanges: [DWGTableCellRange],
        styleHandle: UInt64,
        fieldHandles: [UInt64]
    ) {
        _ = r.readVariableText() // name
        _ = r.readVariableText() // description

        let ncols = Int(r.checkedCount(Int64(r.readBitLong())))
        var columns: [DWGTableColumnData] = []
        columns.reserveCapacity(ncols)
        for _ in 0..<ncols {
            let colName = r.readVariableText()
            _ = r.readBitLong() // custom_data
            let ndata = Int(r.checkedCount(Int64(r.readBitLong())))
            for _ in 0..<ndata {
                DWGTableStreamHelpers.readCustomTableData(r, r2007Plus: r2007Plus)
                if r.hasError { break }
            }
            let colStyle = DWGTableStreamHelpers.readCellStyle(r)
            let colStyleID = r.readBitLong()
            let width = r.readBitDouble()
            columns.append(DWGTableColumnData(
                name: colName, width: width, style: colStyle, styleID: colStyleID))
            if r.hasError { break }
        }

        let nrows = Int(r.checkedCount(Int64(r.readBitLong())))
        var rows: [DWGTableRowData] = []
        rows.reserveCapacity(nrows)
        for _ in 0..<nrows {
            let ncells = Int(r.checkedCount(Int64(r.readBitLong())))
            var cells: [DWGTableCellData] = []
            cells.reserveCapacity(ncells)
            for _ in 0..<ncells {
                cells.append(readTableCell(r, r2007Plus: r2007Plus))
                if r.hasError { break }
            }
            _ = r.readBitLong() // row custom_data
            let ndata = Int(r.checkedCount(Int64(r.readBitLong())))
            for _ in 0..<ndata {
                DWGTableStreamHelpers.readCustomTableData(r, r2007Plus: r2007Plus)
                if r.hasError { break }
            }
            let rowStyle = DWGTableStreamHelpers.readCellStyle(r)
            let rowStyleID = r.readBitLong()
            let height = r.readBitDouble()
            rows.append(DWGTableRowData(
                height: height, cells: cells, style: rowStyle, styleID: rowStyleID))
            if r.hasError { break }
        }

        var fieldHandles: [UInt64] = []
        let nfields = Int(r.checkedCount(Int64(r.readBitLong())))
        for _ in 0..<nfields {
            fieldHandles.append(r.readHandle())
            if r.hasError { break }
        }
        let baseStyle = DWGTableStreamHelpers.readCellStyle(r)
        let nranges = Int(r.checkedCount(Int64(r.readBitLong())))
        var mergedRanges: [DWGTableCellRange] = []
        mergedRanges.reserveCapacity(nranges)
        for _ in 0..<nranges {
            let topRow = max(0, Int(r.readBitLong()))
            let leftCol = max(0, Int(r.readBitLong()))
            let bottomRow = max(0, Int(r.readBitLong()))
            let rightCol = max(0, Int(r.readBitLong()))
            mergedRanges.append(DWGTableCellRange(
                topRow: topRow, leftCol: leftCol, bottomRow: bottomRow, rightCol: rightCol))
            if r.hasError { break }
        }
        let styleHandle = r.readHandle()
        return (columns, rows, baseStyle, mergedRanges, styleHandle, fieldHandles)
    }

    private static func readLegacyTableCellData(
        _ r: DWGMergedReader, r2007Plus: Bool
    ) -> DWGTableCellData {
        let ctype = r.readBitShort() // 1 = text, 2 = block
        _ = r.readByte() // edge_flags
        let merged = r.readBit()
        _ = r.readBit() // auto_fit
        let mergeWidth = Int(r.readBitLong())
        let mergeHeight = Int(r.readBitLong())
        _ = r.readBitDouble() // rotation
        let valueHandle = r.readHandle()

        var contents: [DWGTableCellContentData] = []
        switch ctype {
        case 1:
            if valueHandle == 0 && !r2007Plus {
                let text = r.readVariableText()
                contents.append(DWGTableCellContentData(
                    contentType: 1, value: DWGTableCellValue(rawText: text)))
            } else if valueHandle != 0 {
                // R2007+ legacy text cells reference a FIELD/text
                // value object; retain the handle for write-back.
                contents.append(DWGTableCellContentData(
                    contentType: 1, value: DWGTableCellValue(),
                    field: DWGTableFieldReference(fieldHandle: valueHandle)))
            }
        case 2:
            let blockScale = r.readBitDouble()
            var block = DWGTableBlockContent(blockHandle: valueHandle)
            block.scale = blockScale
            if r.readBit() {
                let natts = Int(r.checkedCount(Int64(r.readBitShort())))
                for _ in 0..<natts {
                    block.attributeHandles.append(r.readHandle())
                    _ = r.readBitShort()
                    block.attributeValues.append(r.readVariableText())
                    if r.hasError { break }
                }
            }
            contents.append(DWGTableCellContentData(contentType: 4, block: block))
        default:
            break
        }

        var cellStyle: DWGTableCellStyleData?
        if r.readBit() { // per-cell style override
            let flags = r.readBitLong()
            let virtualEdge = r.readByte()
            var format = DWGTableCellContentFormatData()
            if flags & 0x01 != 0 { format.alignment = Int32(r.readBitShort()) }
            if flags & 0x02 != 0 { _ = r.readBit() } // fill enabled (inverted)
            if flags & 0x04 != 0 { _ = r.readCmTrueColor() } // background color
            if flags & 0x08 != 0 { _ = r.readCmTrueColor() } // content color
            if flags & 0x10 != 0 { format.textStyleHandle = r.readHandle() }
            if flags & 0x20 != 0 { format.textHeight = r.readBitDouble() }
            for edge in 0..<4 where (virtualEdge & (1 << edge)) == 0 {
                if flags & (0x40 << edge) != 0 { _ = r.readCmTrueColor() }
                if flags & (0x400 << edge) != 0 { _ = r.readBitShort() }
                if flags & (0x4000 << edge) != 0 { _ = r.readBitShort() }
            }
            cellStyle = DWGTableCellStyleData(
                overrideFlags: flags,
                isLegacyOverride: true,
                contentFormat: format)
        }

        if r2007Plus {
            _ = r.readBitLong() // flag
            let val = DWGTableStreamHelpers.readCADValue(r, r2007Plus: true, modernSchema: true)
            contents.append(DWGTableCellContentData(contentType: 1, value: val))
        }

        return DWGTableCellData(
            contents: contents,
            style: cellStyle,
            isMerged: merged,
            mergeWidth: max(1, mergeWidth),
            mergeHeight: max(1, mergeHeight))
    }

    private static func readLegacyTableStyleOverride(
        _ r: DWGMergedReader
    ) -> DWGLegacyTableStyleOverride {
        let flags = r.readBitLong()
        var value = DWGLegacyTableStyleOverride()
        if flags & 0x0001 != 0 { value.titleSuppressed = r.readBit() }
        if flags & 0x0002 != 0 { value.headerSuppressed = true }
        if flags & 0x0004 != 0 { _ = r.readBitShort() } // flow_direction
        if flags & 0x0008 != 0 { value.horizontalCellMargin = r.readBitDouble() }
        if flags & 0x0010 != 0 { value.verticalCellMargin = r.readBitDouble() }
        for bit: Int32 in [0x0020, 0x0040, 0x0080] where flags & bit != 0 {
            _ = r.readCmTrueColor()
        }
        for bit: Int32 in [0x0100, 0x0200, 0x0400] where flags & bit != 0 {
            _ = r.readBit()
        }
        for bit: Int32 in [0x0800, 0x1000, 0x2000] where flags & bit != 0 {
            _ = r.readCmTrueColor()
        }
        for (slot, bit): (Int, Int32) in [(0, 0x4000), (1, 0x8000), (2, 0x10000)]
        where flags & bit != 0 {
            value.rowAlignmentsBySlot[slot] = Int(r.readBitShort())
        }
        for bit: Int32 in [0x20000, 0x40000, 0x80000] where flags & bit != 0 {
            _ = r.readHandle()
        }
        for bit: Int32 in [0x100000, 0x200000, 0x400000] where flags & bit != 0 {
            _ = r.readBitDouble()
        }
        return value
    }

    public static func readTable(
        _ r: DWGMergedReader,
        r13_14Only: Bool,
        r2004Plus: Bool,
        r2007Plus: Bool,
        r2010Plus: Bool,
        r2013Plus: Bool
    ) -> DWGTableEntityData {
        let insert = readInsert(r, r13_14Only: r13_14Only, r2004Plus: r2004Plus)

        if r2010Plus {
            _ = r.readByte() // unknown_byte
            _ = r.readHandle() // unknown_handle
            _ = r.readBitLong() // unknown_long1
            if r2013Plus {
                _ = r.readBitLong() // unknown_long2
            } else {
                _ = r.readBit() // r2010 unknown_bit
            }

            let content = readTableContent(r, r2007Plus: r2007Plus)
            _ = r.readBitShort() // unknown_short
            let horizontalDirection = r.read3BitDouble()

            var breakData: DWGTableBreakData?
            if r.readBitLong() != 0 { // break data present
                var breaks = DWGTableBreakData()
                breaks.options = r.readBitLong()
                breaks.flowDirection = r.readBitLong()
                breaks.spacing = r.readBitDouble()
                breaks.unknown1 = r.readBitLong()
                breaks.unknown2 = r.readBitLong()
                let num = Int(r.checkedCount(Int64(r.readBitLong())))
                for _ in 0..<num {
                    let pos = r.read3BitDouble()
                    let height = r.readBitDouble()
                    let unknown = r.readBitLong()
                    breaks.segments.append(DWGTableBreakSegment(
                        position: pos, height: height, unknown: unknown))
                    if r.hasError { break }
                }
                breakData = breaks
            }
            var breakRanges: [DWGTableBreakRange] = []
            let nranges = Int(r.checkedCount(Int64(r.readBitLong())))
            for _ in 0..<nranges {
                let pos = r.read3BitDouble()
                let startRow = r.readBitLong()
                let endRow = r.readBitLong()
                breakRanges.append(DWGTableBreakRange(
                    position: pos, startRow: startRow, endRow: endRow))
                if r.hasError { break }
            }
            if breakData != nil {
                breakData?.ranges = breakRanges
            } else if !breakRanges.isEmpty {
                var breaks = DWGTableBreakData()
                breaks.ranges = breakRanges
                breakData = breaks
            }

            return DWGTableEntityData(
                insert: insert,
                horizontalDirection: horizontalDirection,
                styleHandle: content.styleHandle,
                columns: content.columns,
                rows: content.rows,
                baseStyle: content.baseStyle,
                mergedRanges: content.mergedRanges,
                breakData: breakData,
                fieldHandles: content.fieldHandles,
                hasLinkedData: content.fieldHandles.isEmpty == false)
        }

        // Pre-R2010 flat format.
        _ = r.readBitShort() // value_flags
        let horizontalDirection = r.read3BitDouble()
        var ncols = Int(r.checkedCount(Int64(r.readBitLong())))
        var nrows = Int(r.checkedCount(Int64(r.readBitLong())))
        if r.checkedCount(Int64(ncols) * Int64(nrows)) != Int64(ncols) * Int64(nrows) {
            ncols = 0
            nrows = 0
        }
        var columns: [DWGTableColumnData] = []
        columns.reserveCapacity(ncols)
        for _ in 0..<ncols {
            columns.append(DWGTableColumnData(name: "", width: r.readBitDouble()))
            if r.hasError { break }
        }
        var rows: [DWGTableRowData] = []
        rows.reserveCapacity(nrows)
        for _ in 0..<nrows {
            rows.append(DWGTableRowData(height: r.readBitDouble()))
            if r.hasError { break }
        }
        let styleHandle = r.readHandle()
        for ri in 0..<nrows where ri < rows.count {
            var cells: [DWGTableCellData] = []
            cells.reserveCapacity(ncols)
            for _ in 0..<ncols {
                cells.append(readLegacyTableCellData(r, r2007Plus: r2007Plus))
                if r.hasError { break }
            }
            rows[ri].cells = cells
            if r.hasError { break }
        }

        var legacyOverride: DWGLegacyTableStyleOverride?
        if r.readBit() {
            legacyOverride = readLegacyTableStyleOverride(r)
        }
        if r.readBit() { // border colors
            let flags = r.readBitLong()
            for bit in 0..<18 where (flags & (1 << bit)) != 0 {
                _ = r.readCmTrueColor()
            }
        }
        if r.readBit() { // border line weights
            let flags = r.readBitLong()
            for bit in 0..<18 where (flags & (1 << bit)) != 0 {
                _ = r.readBitShort()
            }
        }
        if r.readBit() { // border visibility
            let flags = r.readBitLong()
            for bit in 0..<18 where (flags & (1 << bit)) != 0 {
                _ = r.readBitShort()
            }
        }

        return DWGTableEntityData(
            insert: insert,
            horizontalDirection: horizontalDirection,
            styleHandle: styleHandle,
            columns: columns,
            rows: rows,
            legacyStyleOverride: legacyOverride)
    }
}

// MARK: - Object Decoders (TABLESTYLE, CELLSTYLEMAP)

extension DWGTableDecoders {

    private static func readLegacyTableRowStyle(
        _ r: DWGMergedReader, r2007Plus: Bool
    ) -> DWGTableRowStyleData {
        let textStyleHandle = r.readHandle()
        let textHeight = r.readBitDouble()
        let alignCode = Int(r.readBitShort())
        _ = r.readCmTrueColor() // text color
        _ = r.readCmTrueColor() // fill color
        _ = r.readBit() // fill enabled
        for _ in 0..<6 {
            _ = r.readBitShort() // line weight
            _ = r.readBit() // visibility
            _ = r.readCmTrueColor() // border color
        }
        if r2007Plus {
            _ = r.readBitLong() // data_type
            _ = r.readBitLong() // unit_type
            _ = r.readVariableText() // format_string
        }
        return DWGTableRowStyleData(
            textStyleHandle: textStyleHandle,
            textHeight: textHeight,
            alignment: (1...9).contains(alignCode) ? alignCode : nil)
    }

    public static func readTableStyle(
        _ r: DWGMergedReader, r2007Plus: Bool, r2010Plus: Bool
    ) -> DWGTableStyleData {
        var style = DWGTableStyleData()
        if !r2010Plus {
            style.name = r.readVariableText()
            _ = r.readBitShort() // flow_direction
            let flags = r.readBitShort()
            style.horizontalMargin = r.readBitDouble()
            style.verticalMargin = r.readBitDouble()
            style.titleSuppressed = r.readBit() || (flags & 1 != 0)
            style.headerSuppressed = r.readBit() || (flags & 2 != 0)
            style.dataRowStyle = readLegacyTableRowStyle(r, r2007Plus: r2007Plus)
            style.titleRowStyle = readLegacyTableRowStyle(r, r2007Plus: r2007Plus)
            style.headerRowStyle = readLegacyTableRowStyle(r, r2007Plus: r2007Plus)
            return style
        }

        _ = r.readByte() // unknown_byte
        style.name = r.readVariableText()
        let flagsLong = r.readBitLong()
        style.titleSuppressed = (flagsLong & 1) != 0
        style.headerSuppressed = (flagsLong & 2) != 0
        _ = r.readBitLong() // unknown_long2
        style.cellStyleMapHandle = r.readHandle()

        let baseStyle = DWGTableStreamHelpers.readNamedTableCellStyle(r)
        if let cs = baseStyle.cellStyle {
            if cs.hasMargins {
                style.horizontalMargin = cs.horizontalMargin
                style.verticalMargin = cs.verticalMargin
            }
            DWGTableStreamHelpers.applyCellStyle(cs, to: &style.dataRowStyle)
        }

        let overrideCount = min(Int(r.checkedCount(Int64(r.readBitLong()))), 64)
        for _ in 0..<overrideCount {
            let key = r.readBitLong()
            let named = DWGTableStreamHelpers.readNamedTableCellStyle(r)
            let storeKey = named.id != 0 ? named.id : key
            style.namedCellStylesByID[storeKey] = named
            if let cs = named.cellStyle {
                switch named.name.uppercased() {
                case "_TITLE":
                    DWGTableStreamHelpers.applyCellStyle(cs, to: &style.titleRowStyle)
                case "_HEADER":
                    DWGTableStreamHelpers.applyCellStyle(cs, to: &style.headerRowStyle)
                case "_DATA":
                    if style.horizontalMargin == nil && cs.hasMargins {
                        style.horizontalMargin = cs.horizontalMargin
                    }
                    if style.verticalMargin == nil && cs.hasMargins {
                        style.verticalMargin = cs.verticalMargin
                    }
                    DWGTableStreamHelpers.applyCellStyle(cs, to: &style.dataRowStyle)
                default:
                    break
                }
            }
            if r.hasError { break }
        }
        return style
    }

    public static func readCellStyleMap(_ r: DWGMergedReader) -> [DWGNamedTableCellStyle] {
        let count = min(Int(r.checkedCount(Int64(r.readBitLong()))), 256)
        var styles: [DWGNamedTableCellStyle] = []
        styles.reserveCapacity(count)
        for _ in 0..<count {
            styles.append(DWGTableStreamHelpers.readNamedTableCellStyle(r))
            if r.hasError { break }
        }
        return styles
    }
}
