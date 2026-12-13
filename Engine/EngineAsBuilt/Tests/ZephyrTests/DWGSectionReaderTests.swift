import XCTest
import Foundation
@testable import ZephyrCore

/// Section-buffer extraction vs dwgoracle (acadrust `get_section_buffer`)
/// FNV-1a64 hashes for the committed twolines-* corpus and the external
/// in.dwg sample (skipped when absent). Zero-page AC18 sections must
/// throw, matching upstream's page-capacity rejection.
final class DWGSectionReaderTests: XCTestCase {

    private func goldenURL(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Tools/bench/golden", isDirectory: true)
            .appendingPathComponent(name)
    }

    private func fnv1a64(_ data: [UInt8]) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for b in data {
            hash ^= UInt64(b)
            hash = hash &* 0x100000001b3
        }
        return String(hash, radix: 16)
    }

    private func check(fixture: String, section: String, len: Int, fnv: String) throws {
        let url = goldenURL(fixture)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("missing fixture \(fixture)")
        }
        let data = try NativeDWGCodec.section(url: url, name: section)
        XCTAssertEqual(data.count, len, "\(fixture) \(section) length")
        XCTAssertEqual(fnv1a64(data), fnv, "\(fixture) \(section) hash")
    }

    func testAC1015Sections() throws {
        try check(fixture: "twolines-AC1015.dwg", section: "AcDb:AcDbObjects",
                  len: 2646, fnv: "76f3fb0ee0853d9e")
        try check(fixture: "twolines-AC1015.dwg", section: "AcDb:Header",
                  len: 440, fnv: "f1496dd42cb4b8e5")
        try check(fixture: "twolines-AC1015.dwg", section: "AcDb:Classes",
                  len: 2134, fnv: "6379079aa27bd595")
        try check(fixture: "twolines-AC1015.dwg", section: "AcDb:Handles",
                  len: 112, fnv: "c17af0a821047e5e")
    }

    func testAC1018Sections() throws {
        try check(fixture: "twolines-AC1018.dwg", section: "AcDb:AcDbObjects",
                  len: 2929, fnv: "3f80ea5081a2b10e")
        try check(fixture: "twolines-AC1018.dwg", section: "AcDb:Header",
                  len: 485, fnv: "8e93e67b54744da9")
        try check(fixture: "twolines-AC1018.dwg", section: "AcDb:Classes",
                  len: 2197, fnv: "8d62d082c12f02ac")
        try check(fixture: "twolines-AC1018.dwg", section: "AcDb:Handles",
                  len: 122, fnv: "46a8ad5e9b6f9cec")
    }

    func testAC1027Sections() throws {
        try check(fixture: "twolines-AC1027.dwg", section: "AcDb:AcDbObjects",
                  len: 2930, fnv: "6ab5931e32313b33")
        try check(fixture: "twolines-AC1027.dwg", section: "AcDb:Header",
                  len: 645, fnv: "6733c043f835713b")
        try check(fixture: "twolines-AC1027.dwg", section: "AcDb:Classes",
                  len: 32351, fnv: "ab878b91e563b366")
    }

    func testAC1032Sections() throws {
        try check(fixture: "twolines-AC1032.dwg", section: "AcDb:AcDbObjects",
                  len: 2930, fnv: "fba308ac43984c87")
    }

    func testAC1021Sections() throws {
        try check(fixture: "twolines-AC1021.dwg", section: "AcDb:AcDbObjects",
                  len: 2676, fnv: "ef73004afd5d2c55")
        try check(fixture: "twolines-AC1021.dwg", section: "AcDb:Header",
                  len: 623, fnv: "366c4e08717fb47f")
        try check(fixture: "twolines-AC1021.dwg", section: "AcDb:Classes",
                  len: 3935, fnv: "308d25978d6e2ffe")
        try check(fixture: "twolines-AC1021.dwg", section: "AcDb:Handles",
                  len: 120, fnv: "be3139f44afb6184")
        try check(fixture: "twolines-AC1021.dwg", section: "AcDb:AppInfo",
                  len: 430, fnv: "130ec13532a68f7c")
    }

    func testZeroPageSectionThrows() throws {
        let url = goldenURL("twolines-AC1018.dwg")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("missing fixture")
        }
        XCTAssertThrowsError(try NativeDWGCodec.section(url: url, name: "AcDb:Template")) { error in
            guard case DWGHeaderError.invalidFormat = error else {
                return XCTFail("wrong error: \(error)")
            }
        }
    }

    func testMissingSectionThrows() throws {
        let url = goldenURL("twolines-AC1018.dwg")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("missing fixture")
        }
        XCTAssertThrowsError(try NativeDWGCodec.section(url: url, name: "AcDb:Nope"))
    }

    func testRealWorldSections() throws {
        let url = URL(fileURLWithPath: "C:/dev/tmp_dwg/in.dwg")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("external sample C:/dev/tmp_dwg/in.dwg not present")
        }
        let objects = try NativeDWGCodec.section(url: url, name: "AcDb:AcDbObjects")
        XCTAssertEqual(objects.count, 267119)
        XCTAssertEqual(fnv1a64(objects), "4d0b6025369f4604")
        let header = try NativeDWGCodec.section(url: url, name: "AcDb:Header")
        XCTAssertEqual(header.count, 861)
        XCTAssertEqual(fnv1a64(header), "332e95bbca4a2a52")
        let handles = try NativeDWGCodec.section(url: url, name: "AcDb:Handles")
        XCTAssertEqual(handles.count, 8660)
        XCTAssertEqual(fnv1a64(handles), "3ce0f0d3a9ea0b70")
        // Encrypted section: extraction must refuse until RC4 is ported.
        XCTAssertThrowsError(try NativeDWGCodec.section(url: url, name: "AcDb:FileDepList"))
    }

    func testNegativeAC15RecordCountThrowsNotTrap() {
        var bytes = Array("AC1015".utf8)
        bytes.append(contentsOf: [UInt8](repeating: 0, count: 5))
        bytes.append(15) // maintenance
        bytes.append(0)
        bytes.append(contentsOf: [0, 0, 0, 0]) // preview
        bytes.append(contentsOf: [0x1B, 0x19]) // magic
        bytes.append(contentsOf: [30, 0]) // code page
        bytes.append(contentsOf: [0xFF, 0xFF, 0xFF, 0xFF]) // recordCount = -1
        // Must return (empty locators) or throw — never trap on the range.
        XCTAssertNoThrow(try DWGFileHeader.parseHeaderInfo(bytes: bytes))
    }
}
