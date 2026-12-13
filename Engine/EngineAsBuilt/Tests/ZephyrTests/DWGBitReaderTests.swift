import XCTest
import Foundation
@testable import ZephyrCore

/// Bit-reader primitives (hand-computed vectors) and the classes-section
/// reader vs dwgoracle (acadrust `read_classes`) canonical hashes.
final class DWGBitReaderTests: XCTestCase {

    private func goldenURL(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Tools/bench/golden", isDirectory: true)
            .appendingPathComponent(name)
    }

    private func fnv1a64(_ text: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for b in text.utf8 {
            hash ^= UInt64(b)
            hash = hash &* 0x100000001b3
        }
        return String(hash, radix: 16)
    }

    // MARK: - Primitive vectors

    func testReadBitAnd2Bits() {
        // 0b1011_0011: bits MSB-first 1,0 then 2-bit groups 11, 00, 11
        let r = DWGBitReader(data: [0xB3], tier: .ac18, dxfVersionRaw: "AC1018")
        XCTAssertTrue(r.readBit())
        XCTAssertFalse(r.readBit())
        XCTAssertEqual(r.read2Bits(), 3)
        XCTAssertEqual(r.read2Bits(), 0)
        XCTAssertEqual(r.read2Bits(), 3)
        XCTAssertNoThrow(try r.checkError())
    }

    func testBitShortEncodings() {
        // 01 + byte 42  |  10 (=0)  |  11 (=256)  | 00 + raw short -2
        // bits: 01 00101010 10 11 00 11111110 11111111 (+pad)
        let r = DWGBitReader(
            data: [0x4A, 0xAC, 0xFE, 0xFF], tier: .ac18, dxfVersionRaw: "AC1018")
        XCTAssertEqual(r.readBitShort(), 42)
        XCTAssertEqual(r.readBitShort(), 0)
        XCTAssertEqual(r.readBitShort(), 256)
        XCTAssertEqual(r.readBitShort(), -2)
    }

    func testTruncatedReadSetsError() {
        let r = DWGBitReader(data: [0xFF], tier: .ac18, dxfVersionRaw: "AC1018")
        for _ in 0..<8 { XCTAssertTrue(r.readBit()) }
        XCTAssertNoThrow(try r.checkError())
        XCTAssertFalse(r.readBit())
        XCTAssertThrowsError(try r.checkError())
    }

    func testHandleReferenceForms() {
        // SoftPointer (code 4) counter 1 value 0x1A -> byte 0x41, 0x1A (byte-aligned)
        let r = DWGBitReader(data: [0x41, 0x1A], tier: .ac15, dxfVersionRaw: "AC1015")
        let (handle, refType) = r.readHandleReference(0)
        XCTAssertEqual(handle, 0x1A)
        XCTAssertEqual(refType, .softPointer)
    }

    func testModularCharAndShort() {
        let r = DWGBitReader(data: [0xC8, 0x01], tier: .ac18, dxfVersionRaw: "AC1018")
        XCTAssertEqual(r.readModularChar(), 200)
        // MS: 0x34,0x12 -> 0x34 | (0x12<<8) = 0x1234, no continuation (0x12<0x80)
        let r2 = DWGBitReader(data: [0x34, 0x12], tier: .ac18, dxfVersionRaw: "AC1018")
        XCTAssertEqual(r2.readModularShort(), 0x1234)
    }

    // MARK: - Classes vs oracle

    private func checkClasses(url: URL, count: Int, fnv: String) throws {
        let bytes = [UInt8](try Data(contentsOf: url))
        let info = try DWGFileHeader.parseHeaderInfo(bytes: bytes)
        let section = try DWGSectionReader.extract(bytes: bytes, info: info, name: "AcDb:Classes").data
        let classes = try DWGClassesReader.readClasses(
            data: section, tier: info.tier,
            dxfVersionRaw: info.versionString,
            maintenanceVersion: info.maintenanceVersion)
        XCTAssertEqual(classes.count, count)
        let canon = classes.map {
            "\($0.classNumber)|\($0.dxfName)|\($0.cppClassName)|\($0.applicationName)|\($0.itemClassId)|\($0.isEntity)|\($0.instanceCount)"
        }.joined(separator: ";")
        XCTAssertEqual(fnv1a64(canon), fnv)
        XCTAssertEqual(classes.first?.dxfName, "ACDBDICTIONARYWDFLT")
        XCTAssertEqual(classes.first?.classNumber, 500)
    }

    func testClassesAC1015() throws {
        let url = goldenURL("twolines-AC1015.dwg")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("missing fixture")
        }
        try checkClasses(url: url, count: 38, fnv: "44d1263e4af73d49")
    }

    func testClassesAC1018() throws {
        let url = goldenURL("twolines-AC1018.dwg")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("missing fixture")
        }
        try checkClasses(url: url, count: 38, fnv: "8d97e4923f0cfd52")
    }

    func testClassesAC1027TextStream() throws {
        let url = goldenURL("twolines-AC1027.dwg")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("missing fixture")
        }
        try checkClasses(url: url, count: 264, fnv: "b41a6e035bb7c7ad")
    }

    func testClassesAC1032TextStream() throws {
        let url = goldenURL("twolines-AC1032.dwg")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("missing fixture")
        }
        try checkClasses(url: url, count: 264, fnv: "b41a6e035bb7c7ad")
    }

    func testClassesRealWorld() throws {
        let url = URL(fileURLWithPath: "C:/dev/tmp_dwg/in.dwg")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("external sample C:/dev/tmp_dwg/in.dwg not present")
        }
        try checkClasses(url: url, count: 15, fnv: "f64e002a4a57f67d")
    }
}
