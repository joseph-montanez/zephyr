import Foundation

// =========================================================================
// MARK: - DWGClassesReader
//
// Reads the AcDb:Classes section into ordered class entries (object
// type = 500 + index). Ported from acadrust
// src/io/dwg/dwg_stream_readers/classes_reader.rs (MPL-2.0; see
// NativeDWGCodec.swift for the full provenance chain).
// =========================================================================

public struct DWGClassEntry: Sendable {
    public var dxfName: String
    public var cppClassName: String
    public var applicationName: String
    public var proxyFlags: Int32
    public var instanceCount: Int32
    public var wasZombie: Bool
    public var isEntity: Bool
    public var classNumber: Int16
    public var itemClassId: Int16
    public var dwgVersion: Int32
    public var maintenanceVersion: Int32
    public var unknown1: Int32
    public var unknown2: Int32
}

public enum DWGClassesReader {

    private static let startSentinel: [UInt8] = [
        0x8D, 0xA1, 0xC4, 0xB8, 0xC4, 0xA9, 0xF8, 0xC5,
        0xC0, 0xDC, 0xF4, 0x5F, 0xE7, 0xCF, 0xB6, 0x8A,
    ]

    private static func hasSectionExtraRL(dxfVersionRaw: String, maintenanceVersion: UInt8) -> Bool {
        let probe = DWGBitReader(data: [], tier: .ac24, dxfVersionRaw: dxfVersionRaw)
        return (probe.isAtLeast("AC1024") && maintenanceVersion > 3) || dxfVersionRaw == "AC1032"
    }

    public static func readClasses(
        data: [UInt8], tier: DWGFileTier,
        dxfVersionRaw: String, maintenanceVersion: UInt8
    ) throws -> [DWGClassEntry] {
        guard data.count >= 34 else {
            throw DWGHeaderError.invalidFormat("Classes section too short")
        }
        guard Array(data.prefix(16)) == startSentinel else {
            throw DWGHeaderError.invalidFormat("Classes section start sentinel mismatch")
        }
        let sectionSizeRaw = Int32(bitPattern:
            UInt32(data[16]) | (UInt32(data[17]) << 8) | (UInt32(data[18]) << 16) | (UInt32(data[19]) << 24))
        guard sectionSizeRaw >= 0 else {
            throw DWGHeaderError.invalidFormat("Classes section size \(sectionSizeRaw)")
        }
        let sectionSize = Int(sectionSizeRaw)
        var dataStart = 20
        if hasSectionExtraRL(dxfVersionRaw: dxfVersionRaw, maintenanceVersion: maintenanceVersion) {
            dataStart += 4
        }
        guard data.count >= dataStart + sectionSize + 2 + 16 else {
            throw DWGHeaderError.truncated("Classes section data")
        }
        let sectionData = Array(data[dataStart..<(dataStart + sectionSize)])
        let reader = DWGBitReader(data: sectionData, tier: tier, dxfVersionRaw: dxfVersionRaw)

        let endBit: Int64
        if reader.isAtLeast("AC1021") {
            let totalSizeBits = reader.readRawLong()
            let streamStart = reader.positionInBits()
            let textStart = reader.setPositionByFlag(totalSizeBits - 1)
            reader.setPositionInBits(streamStart)
            endBit = textStart
        } else {
            endBit = Int64(sectionSize) * 8
        }

        var maxClassNumber: Int16 = .max
        if reader.isAtLeast("AC1018") {
            maxClassNumber = reader.readBitShort()
            _ = reader.readByte()
            _ = reader.readByte()
            _ = reader.readBit()
        }

        var classes: [DWGClassEntry] = []
        while reader.positionInBits() < endBit {
            let classNumber = reader.readBitShort()
            if classNumber < 500 || classNumber > maxClassNumber { break }
            let proxyFlags = Int32(reader.readBitShort())
            let applicationName = reader.readVariableText()
            let cppClassName = reader.readVariableText()
            let dxfName = reader.readVariableText()
            let wasZombie = reader.readBit()
            let itemClassId = reader.readBitShort()
            var entry = DWGClassEntry(
                dxfName: dxfName, cppClassName: cppClassName,
                applicationName: applicationName, proxyFlags: proxyFlags,
                instanceCount: 0, wasZombie: wasZombie,
                isEntity: itemClassId == 0x1F2,
                classNumber: classNumber, itemClassId: itemClassId,
                dwgVersion: 0, maintenanceVersion: 0, unknown1: 0, unknown2: 0)
            if reader.isAtLeast("AC1018") {
                entry.instanceCount = reader.readBitLong()
                entry.dwgVersion = reader.readBitLong()
                entry.maintenanceVersion = reader.readBitLong()
                entry.unknown1 = reader.readBitLong()
                entry.unknown2 = reader.readBitLong()
            }
            classes.append(entry)
        }
        return classes
    }
}
