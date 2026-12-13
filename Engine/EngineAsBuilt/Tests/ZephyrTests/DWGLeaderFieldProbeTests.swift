import XCTest
import Foundation
@testable import ZephyrCore

/// TEMPORARY probe: bit-exact step decode of LEADER records.
final class DWGLeaderFieldProbeTests: XCTestCase {
    func testDumpLeaderFields() throws {
        for label in ["leader-native-keep", "leader-oda"] {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(label).dwg")
            let bytes = [UInt8](try Data(contentsOf: url))
            let info = try DWGFileHeader.parseHeaderInfo(bytes: bytes)
            let objects = try DWGSectionReader.extract(
                bytes: bytes, info: info, name: "AcDb:AcDbObjects").data
            let handlesData = try DWGSectionReader.extract(
                bytes: bytes, info: info, name: "AcDb:Handles").data
            let handleMap = try DWGHandleReader.readHandles(data: handlesData)
            let baseOffset: Int64 = info.sectionLocators.isEmpty ? 0 : info.objectsBaseOffset
            let objectReader = DWGObjectReader(
                data: objects, tier: info.tier, dxfVersionRaw: info.versionString,
                handleMap: handleMap, objectsBaseOffset: baseOffset)
            for entry in objectReader.handlesByOffset() {
                let record = try objectReader.readRecordAt(offset: entry.offset)
                guard record.typeCode == 45 else { continue }
                let r = record.reader
                func pos() -> Int64 { r.main.positionInBits() }
                var log: [String] = []
                _ = objectReader.readCommonData(reader: r, typeCode: 45)
                log.append("objcommon@\(pos())")
                log.append("graphic=\(r.readBit())@\(pos())")
                log.append("mode=\(r.main.read2Bits())@\(pos())")
                log.append("reactors=\(r.readBitLong())@\(pos())")
                log.append("noxdict=\(r.readBit())@\(pos())")
                log.append("ds=\(r.readBit())@\(pos())")
                let enc = r.readEnColor()
                log.append("color=\(enc.color)@\(pos())")
                log.append("ltscale=\(r.readBitDouble())@\(pos())")
                log.append("layerH=\(r.readHandle())@\(pos())")
                log.append("ltflags=\(r.main.read2Bits())@\(pos())")
                log.append("matflags=\(r.main.read2Bits())@\(pos())")
                log.append("shadow=\(r.readByte())@\(pos())")
                log.append("plotflags=\(r.main.read2Bits())@\(pos())")
                log.append("b=\(r.readBit())@\(pos())")
                log.append("b=\(r.readBit())@\(pos())")
                log.append("b=\(r.readBit())@\(pos())")
                log.append("invis=\(r.readBitShort())@\(pos())")
                log.append("lw=\(r.readByte())@\(pos())")
                log.append("unkbit=\(r.readBit())@\(pos())")
                log.append("annot=\(r.readBitShort())@\(pos())")
                log.append("path=\(r.readBitShort())@\(pos())")
                let n = r.readBitLong(); log.append("n=\(n)@\(pos())")
                for i in 0..<Int(n) {
                    _ = r.read3BitDouble(); log.append("v\(i)@\(pos())")
                }
                _ = r.read3BitDouble(); log.append("origin@\(pos())")
                _ = r.read3BitDouble(); log.append("normal@\(pos())")
                _ = r.read3BitDouble(); log.append("horiz@\(pos())")
                _ = r.read3BitDouble(); log.append("blockoff@\(pos())")
                _ = r.read3BitDouble(); log.append("annotoff@\(pos())")
                log.append("hookX=\(r.readBit())@\(pos())")
                log.append("arrow=\(r.readBit())@\(pos())")
                log.append("unkBS=\(r.readBitShort())@\(pos())")
                log.append("b=\(r.readBit())@\(pos())")
                log.append("b=\(r.readBit())@\(pos())")
                log.append("annotH=\(r.readHandle())@\(pos())")
                log.append("dimH=\(r.readHandle())@\(pos())")
                log.append("err=\(r.hasError)")
                print("[\(label)] " + log.joined(separator: " "))
            }
        }
    }
}
