import Foundation

// =========================================================================
// MARK: - DWG section writers (Handles / Classes / AuxHeader / misc)
//
// Ported from acadrust handle_writer.rs, classes_writer.rs,
// aux_header_writer.rs, and dwg_writer.rs section builders (MPL-2.0;
// see NativeDWGCodec.swift for the provenance chain).
// =========================================================================

public enum DWGHandlesWriter {
    private static let maxChunkTotal = 2032

    public static func writeHandles(
        _ handleMap: [(handle: UInt64, offset: Int64)], sectionOffset: Int64
    ) -> [UInt8] {
        let sorted = handleMap.sorted { $0.handle < $1.handle }
        var output: [UInt8] = []
        var prevHandle: UInt64 = 0
        var prevLoc: Int64 = 0
        var chunkStart = 0
        output.append(contentsOf: [0, 0])

        func finalizeChunk() {
            let chunkLen = output.count - chunkStart
            output[chunkStart] = UInt8((chunkLen >> 8) & 0xFF)
            output[chunkStart + 1] = UInt8(chunkLen & 0xFF)
            let crc = DWGChecksum.crc16(
                seed: DWGChecksum.crc16Seed,
                data: Array(output[chunkStart...]))
            output.append(UInt8(crc >> 8))
            output.append(UInt8(crc & 0xFF))
        }

        for (handle, position) in sorted {
            let loc = position + sectionOffset
            var handleBytes = encodeUnsigned(handle - prevHandle)
            var locBytes = encodeSigned(loc - prevLoc)
            if output.count - chunkStart + handleBytes.count + locBytes.count > maxChunkTotal {
                finalizeChunk()
                chunkStart = output.count
                output.append(contentsOf: [0, 0])
                handleBytes = encodeUnsigned(handle)
                locBytes = encodeSigned(loc)
            }
            output.append(contentsOf: handleBytes)
            output.append(contentsOf: locBytes)
            prevHandle = handle
            prevLoc = loc
        }
        finalizeChunk()
        chunkStart = output.count
        output.append(contentsOf: [0, 0])
        finalizeChunk()
        return output
    }

    static func encodeUnsigned(_ value: UInt64) -> [UInt8] {
        var v = value
        var out: [UInt8] = []
        while v >= 0x80 {
            out.append(UInt8(v & 0x7F) | 0x80)
            v >>= 7
        }
        out.append(UInt8(v))
        return out
    }

    static func encodeSigned(_ value: Int64) -> [UInt8] {
        var out: [UInt8] = []
        if value < 0 {
            var v = -value
            while v >= 64 {
                out.append(UInt8(v & 0x7F) | 0x80)
                v >>= 7
            }
            out.append(UInt8(v) | 0x40)
        } else {
            var v = value
            while v >= 64 {
                out.append(UInt8(v & 0x7F) | 0x80)
                v >>= 7
            }
            out.append(UInt8(v))
        }
        return out
    }
}

public enum DWGClassesWriter {
    private static let startSentinel: [UInt8] = [
        0x8D, 0xA1, 0xC4, 0xB8, 0xC4, 0xA9, 0xF8, 0xC5,
        0xC0, 0xDC, 0xF4, 0x5F, 0xE7, 0xCF, 0xB6, 0x8A,
    ]
    private static let endSentinel: [UInt8] = [
        0x72, 0x5E, 0x3B, 0x47, 0x3B, 0x56, 0x07, 0x3A,
        0x3F, 0x23, 0x0B, 0xA0, 0x18, 0x30, 0x49, 0x75,
    ]

    /// AC1015 default class list (number, dxf, cpp, app, itemClassId),
    /// matching acadrust's AC1015 defaults (oracle-verified).
    public static let defaultClassesAC1015: [DWGClassEntry] = [
        (500, "ACDBDICTIONARYWDFLT", "AcDbDictionaryWithDefault", "ObjectDBX Classes"),
        (501, "DICTIONARYVAR", "AcDbDictionaryVar", "ObjectDBX Classes"),
        (502, "LAYOUT", "AcDbLayout", "ObjectDBX Classes"),
        (503, "ACDBPLACEHOLDER", "AcDbPlaceHolder", "ObjectDBX Classes"),
        (504, "PLOTSETTINGS", "AcDbPlotSettings", "ObjectDBX Classes"),
        (505, "SCALE", "AcDbScale", "ObjectDBX Classes"),
        (506, "MESH", "AcDbSubDMesh", "AcDbSubDMesh|Description: ACAD subD mesh"),
        (507, "ACAD_TABLE", "AcDbTable", "ObjectDBX Classes"),
        (508, "WIPEOUT", "AcDbWipeout", "WipeOut|ACAD Express Tool|www.autodesk.com"),
        (509, "IMAGE", "AcDbRasterImage", "ISM"),
        (510, "PDFREFERENCE", "AcDbPdfReference", "ObjectDBX Classes"),
        (511, "DWFREFERENCE", "AcDbDwfReference", "ObjectDBX Classes"),
        (512, "DGNREFERENCE", "AcDbDgnReference", "ObjectDBX Classes"),
        (513, "MULTILEADER", "AcDbMLeader", "ACDB_MLEADER_CLASS"),
        (514, "OLE2FRAME", "AcDbOle2Frame", "ObjectDBX Classes"),
        (515, "MLINE", "AcDbMline", "ObjectDBX Classes"),
        (516, "TABLESTYLE", "AcDbTableStyle", "ObjectDBX Classes"),
        (517, "MATERIAL", "AcDbMaterial", "ObjectDBX Classes"),
        (518, "VISUALSTYLE", "AcDbVisualStyle", "ObjectDBX Classes"),
        (519, "MLEADERSTYLE", "AcDbMLeaderStyle", "ACDB_MLEADERSTYLE_CLASS"),
        (520, "CELLSTYLEMAP", "AcDbCellStyleMap", "ObjectDBX Classes"),
        (521, "XRECORD", "AcDbXrecord", "ObjectDBX Classes"),
        (522, "SORTENTSTABLE", "AcDbSortentsTable", "ObjectDBX Classes"),
        (523, "WIPEOUTVARIABLES", "AcDbWipeoutVariables", "WipeOut|ACAD Express Tool|www.autodesk.com"),
        (524, "DIMASSOC", "AcDbDimAssoc", "AcDbDimAssoc|Product Desc:     AcDim ARX App For Dimension|Company:          Autodesk|WEB Address:      www.autodesk.com"),
        (525, "TABLECONTENT", "AcDbTableContent", "ObjectDBX Classes"),
        (526, "TABLEGEOMETRY", "AcDbTableGeometry", "ObjectDBX Classes"),
        (527, "RASTERVARIABLES", "AcDbRasterVariables", "ISM"),
        (528, "IMAGEDEF", "AcDbRasterImageDef", "ISM"),
        (529, "IMAGEDEF_REACTOR", "AcDbRasterImageDefReactor", "ISM"),
        (530, "DBCOLOR", "AcDbColor", "ObjectDBX Classes"),
        (531, "GEODATA", "AcDbGeoData", "ObjectDBX Classes"),
        (532, "PDFDEFINITION", "AcDbPdfDefinition", "ObjectDBX Classes"),
        (533, "DWFDEFINITION", "AcDbDwfDefinition", "ObjectDBX Classes"),
        (534, "DGNDEFINITION", "AcDbDgnDefinition", "ObjectDBX Classes"),
        (535, "SPATIAL_FILTER", "AcDbSpatialFilter", "ObjectDBX Classes"),
        (536, "GROUP", "AcDbGroup", "ObjectDBX Classes"),
        (537, "MLINESTYLE", "AcDbMlineStyle", "ObjectDBX Classes"),
    ].map { number, dxf, cpp, app in
        DWGClassEntry(
            dxfName: dxf, cppClassName: cpp, applicationName: app,
            proxyFlags: 0, instanceCount: 0, wasZombie: false,
            isEntity: (506...515).contains(number),
            classNumber: Int16(number),
            itemClassId: (506...515).contains(number) ? 498 : 499,
            dwgVersion: 0, maintenanceVersion: 0, unknown1: 0, unknown2: 0)
    }

    /// Write the Classes section (AC1015/AC1018 layouts).
    public static func writeClasses(
        _ classes: [DWGClassEntry],
        tier: DWGFileTier = .ac15, dxfVersionRaw: String = "AC1015"
    ) -> [UInt8] {
        let r2004Plus = tier == .ac18 || tier == .ac21 || tier == .ac24
        let writer = DWGMergedWriter(tier: tier, dxfVersionRaw: dxfVersionRaw)
        if tier == .ac21 || tier == .ac24 {
            writer.savePositionForSize()
        }
        if r2004Plus {
            writer.writeBitShort(classes.map(\.classNumber).max() ?? 0)
            writer.writeByte(0)
            writer.writeByte(0)
            writer.writeBit(true)
        }
        for entry in classes {
            writer.writeBitShort(entry.classNumber)
            writer.writeBitShort(Int16(clamping: entry.proxyFlags))
            writer.writeVariableText(entry.applicationName)
            writer.writeVariableText(entry.cppClassName)
            writer.writeVariableText(entry.dxfName)
            writer.writeBit(entry.wasZombie)
            writer.writeBitShort(entry.itemClassId)
            if r2004Plus {
                writer.writeBitLong(entry.instanceCount)
                writer.writeBitLong(entry.dwgVersion)
                writer.writeBitLong(entry.maintenanceVersion)
                writer.writeBitLong(entry.unknown1)
                writer.writeBitLong(entry.unknown2)
            }
        }
        let sectionData = writer.merge()
        var output = startSentinel
        var crcContent: [UInt8] = []
        crcContent.append(contentsOf: withUnsafeBytes(of: Int32(sectionData.count).littleEndian) { Array($0) })
        if dxfVersionRaw == "AC1032" {
            crcContent.append(contentsOf: [0, 0, 0, 0])
        }
        crcContent.append(contentsOf: sectionData)
        let crc = DWGChecksum.crc16(seed: DWGChecksum.crc16Seed, data: crcContent)
        output.append(contentsOf: crcContent)
        output.append(UInt8(crc & 0xFF))
        output.append(UInt8(crc >> 8))
        output.append(contentsOf: endSentinel)
        if r2004Plus {
            output.append(contentsOf: [UInt8](repeating: 0, count: 8))
        }
        return output
    }
}

public enum DWGMiscSections {
    public static func objFreeSpace(handleCount: Int, is64Bit: Bool = false) -> [UInt8] {
        if is64Bit {
            var data: [UInt8] = []
            func u64v(_ v: UInt64) { data.append(contentsOf: withUnsafeBytes(of: v.littleEndian) { Array($0) }) }
            u64v(0)
            u64v(UInt64(handleCount))
            u64v(0)
            data.append(4)
            for v: UInt64 in [0x32, 0x64, 0x200, 0xFFFF_FFFF] {
                u64v(v)
                u64v(0)
            }
            return data
        }
        var data: [UInt8] = []
        func i32(_ v: Int32) { data.append(contentsOf: withUnsafeBytes(of: v.littleEndian) { Array($0) }) }
        func u32(_ v: UInt32) { data.append(contentsOf: withUnsafeBytes(of: v.littleEndian) { Array($0) }) }
        i32(0)
        u32(UInt32(handleCount))
        i32(0)
        i32(0)
        u32(0)
        data.append(4)
        u32(0x32); u32(0)
        u32(0x64); u32(0)
        u32(0x200); u32(0)
        u32(0xFFFF_FFFF); u32(0)
        return data
    }

    public static func template(measurement: Int16 = 0) -> [UInt8] {
        var data: [UInt8] = []
        data.append(contentsOf: withUnsafeBytes(of: Int16(0).littleEndian) { Array($0) })
        data.append(contentsOf: withUnsafeBytes(of: measurement.littleEndian) { Array($0) })
        return data
    }

    public static func auxHeader(
        handseed: UInt64, internalVersion: Int16 = 23, r2018Plus: Bool = false
    ) -> [UInt8] {
        let w = DWGBitWriter(tier: .ac15, dxfVersionRaw: "AC1015")
        // R2018+ widens every maintenance field from RS to RL (acadrust
        // aux_header_writer.rs); writing RS there shifts every later field.
        func writeMaintenance() {
            if r2018Plus { w.writeRawLong(0) } else { w.writeRawShort(0) }
        }
        w.writeByte(0xFF); w.writeByte(0x77); w.writeByte(0x01)
        w.writeRawShort(internalVersion)
        writeMaintenance()
        w.writeRawLong(1)
        w.writeRawLong(-1)
        w.writeRawShort(1)
        w.writeRawShort(0)
        w.writeRawLong(0)
        w.writeRawShort(internalVersion)
        writeMaintenance()
        w.writeRawShort(internalVersion)
        writeMaintenance()
        w.writeRawShort(0x0005)
        w.writeRawShort(0x0893)
        w.writeRawShort(0x0005)
        w.writeRawShort(0x0893)
        w.writeRawShort(0)
        w.writeRawShort(1)
        for _ in 0..<5 { w.writeRawLong(0) }
        w.writeRawLong(0); w.writeRawLong(0) // TDCREATE
        w.writeRawLong(0); w.writeRawLong(0) // TDUPDATE
        w.writeRawLong(handseed <= 0x7FFF_FFFF ? Int32(handseed) : -1)
        w.writeRawLong(0) // educational plot stamp
        w.writeRawShort(0)
        w.writeRawShort(1)
        w.writeRawLong(0); w.writeRawLong(0); w.writeRawLong(0)
        w.writeRawLong(1)
        w.writeRawLong(0); w.writeRawLong(0); w.writeRawLong(0); w.writeRawLong(0)
        return w.toBytes()
    }

    private static let previewStart: [UInt8] = [
        0x1F, 0x25, 0x6D, 0x07, 0xD4, 0x36, 0x28, 0x28,
        0x9D, 0x57, 0xCA, 0x3F, 0x9D, 0x44, 0x10, 0x2B,
    ]
    private static let previewEnd: [UInt8] = [
        0xE0, 0xDA, 0x92, 0xF8, 0x2B, 0xC9, 0xD7, 0xD7,
        0x62, 0xA8, 0x35, 0xC0, 0x62, 0xBB, 0xEF, 0xD4,
    ]

    /// Empty SummaryInfo: 8 empty ANSI strings + zero times (58 bytes).
    public static func summaryInfo() -> [UInt8] {
        var data: [UInt8] = []
        for _ in 0..<8 {
            data.append(1); data.append(0); data.append(0)
        }
        data.append(contentsOf: [UInt8](repeating: 0, count: 24))
        data.append(contentsOf: [0, 0])
        data.append(contentsOf: [UInt8](repeating: 0, count: 8))
        return data
    }

    /// Empty SummaryInfo for AC1021+: strings are UTF-16LE (u16 unit
    /// count including the null, then units), 66 bytes total, matching
    /// acadrust `build_summary_info` for R2007.
    public static func summaryInfoUTF16() -> [UInt8] {
        var data: [UInt8] = []
        for _ in 0..<8 {
            data.append(contentsOf: [1, 0, 0, 0])
        }
        data.append(contentsOf: [UInt8](repeating: 0, count: 24))
        data.append(contentsOf: [0, 0])
        data.append(contentsOf: [UInt8](repeating: 0, count: 8))
        return data
    }

    /// Empty file-dependency list (R2007): two zero u32 counts, matching
    /// acadrust's AC1021 output byte for byte.
    public static func fileDepList() -> [UInt8] {
        [UInt8](repeating: 0, count: 8)
    }

    /// Empty revision history.
    public static func revHistory() -> [UInt8] {
        var data: [UInt8] = []
        for v: UInt32 in [0, 0, 1, 0] {
            data.append(contentsOf: withUnsafeBytes(of: v.littleEndian) { Array($0) })
        }
        return data
    }

    /// AppInfo section (R2004+), mirroring app_info_writer.rs.
    public static func appInfo() -> [UInt8] {
        let w = DWGBitWriter(tier: .ac18, dxfVersionRaw: "AC1018")
        w.writeInt(2)
        w.writeTextUnicode("AppInfoDataList")
        w.writeInt(3)
        w.writeBytes([UInt8](repeating: 0, count: 16))
        w.writeTextUnicode("0.1.0")
        w.writeBytes([UInt8](repeating: 0, count: 16))
        w.writeTextUnicode("Generated by Zephyr")
        w.writeBytes([UInt8](repeating: 0, count: 16))
        w.writeTextUnicode(
            "<ProductInformation name=\"Zephyr\" build_version=\"0.1.0\" "
                + "registry_version=\"0.1.0\" install_id_string=\"zephyr\" "
                + "registry_localeID=\"1033\"/>")
        return w.toBytes()
    }

    public static func emptyPreview() -> [UInt8] {
        var out = previewStart
        out.append(contentsOf: withUnsafeBytes(of: UInt32(1).littleEndian) { Array($0) })
        out.append(0)
        out.append(contentsOf: previewEnd)
        return out
    }
}
