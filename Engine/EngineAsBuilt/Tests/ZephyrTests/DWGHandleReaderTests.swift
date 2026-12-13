import XCTest
import Foundation
@testable import ZephyrCore

/// Handles-section reader vs acadrust `read_handles` (dwgoracle dumps):
/// MC/SMC vectors from the upstream test suite plus full-map FNV hashes
/// over the canonical "handle=offset;..." rendering.
final class DWGHandleReaderTests: XCTestCase {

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

    private func checkHandles(url: URL, count: Int, maxHandle: UInt64, fnv: String) throws {
        let section = try NativeDWGCodec.section(url: url, name: "AcDb:Handles")
        let map = try DWGHandleReader.readHandles(data: section)
        XCTAssertEqual(map.count, count)
        XCTAssertEqual(map.keys.max(), maxHandle)
        let canon = map.keys.sorted().map { "\($0)=\(map[$0]!)" }.joined(separator: ";")
        XCTAssertEqual(fnv1a64(canon), fnv)
    }

    func testMCVectors() throws {
        let (v1, n1) = try DWGHandleReader.readMC([0x05], from: 0)
        XCTAssertEqual(v1, 5); XCTAssertEqual(n1, 1)
        let (v2, n2) = try DWGHandleReader.readMC([0xC8, 0x01], from: 0)
        XCTAssertEqual(v2, 200); XCTAssertEqual(n2, 2)
    }

    func testSMCVectors() throws {
        XCTAssertEqual(try DWGHandleReader.readSMC([0x24], from: 0).0, 36)
        XCTAssertEqual(try DWGHandleReader.readSMC([0x64], from: 0).0, -36)
        let (v, n) = try DWGHandleReader.readSMC([0xE4, 0x00], from: 0)
        XCTAssertEqual(v, 100); XCTAssertEqual(n, 2)
    }

    func testTwoHandlesSection() throws {
        let data: [UInt8] = [0x00, 0x07, 0x05, 0xE4, 0x00, 0x03, 0x32, 0x00, 0x00]
        let map = try DWGHandleReader.readHandles(data: data)
        XCTAssertEqual(map.count, 2)
        XCTAssertEqual(map[5], 100)
        XCTAssertEqual(map[8], 150)
    }

    func testOversizeModularCharThrows() {
        var pairs = [UInt8](repeating: 0xFF, count: 10)
        pairs.append(0x01); pairs.append(0x00)
        let size = UInt16(2 + pairs.count)
        var data: [UInt8] = [UInt8(size >> 8), UInt8(size & 0xFF)]
        data.append(contentsOf: pairs)
        data.append(contentsOf: [0, 0])
        XCTAssertThrowsError(try DWGHandleReader.readHandles(data: data))
    }

    func testCorpusAC1015Handles() throws {
        let url = goldenURL("twolines-AC1015.dwg")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("missing fixture")
        }
        try checkHandles(url: url, count: 43, maxHandle: 51, fnv: "8dfb553ec6696408")
    }

    func testCorpusAC1018Handles() throws {
        let url = goldenURL("twolines-AC1018.dwg")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("missing fixture")
        }
        try checkHandles(url: url, count: 47, maxHandle: 52, fnv: "e827b21930290696")
    }

    func testCorpusAC1027Handles() throws {
        let url = goldenURL("twolines-AC1027.dwg")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("missing fixture")
        }
        try checkHandles(url: url, count: 46, maxHandle: 51, fnv: "289c78200f89b6de")
    }

    func testRealWorldHandles() throws {
        let url = URL(fileURLWithPath: "C:/dev/tmp_dwg/in.dwg")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("external sample C:/dev/tmp_dwg/in.dwg not present")
        }
        try checkHandles(url: url, count: 3623, maxHandle: 4050, fnv: "165e8cb9aa414c20")
    }
}
