import XCTest
import Foundation
@testable import ZephyrCore

/// Native DWG container layer: checksums, AC18 LZ77, and the AC15/AC18
/// file-header + section-map parsers. Ground truth comes from dwgoracle
/// (acadrust DwgReader) dumps of the committed twolines-* corpus and the
/// external in.dwg sample (AC1027, skipped when absent).
final class DWGNativeHeaderTests: XCTestCase {

    private func goldenDir() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Tools/bench/golden", isDirectory: true)
    }

    private func probe(_ name: String) throws -> DWGFileHeaderInfo {
        let url = goldenDir().appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("missing fixture \(name)")
        }
        return try NativeDWGCodec.probe(url: url)
    }

    // MARK: - Checksums

    func testMagicSequenceFirstByteMatchesReference() {
        let seq = DWGChecksum.magicSequence()
        // seed=1 -> 1*0x343FD+0x269EC3 = 0x29D200 -> 0x29 (acadrust vector).
        XCTAssertEqual(seq[0], 0x29)
        XCTAssertEqual(seq, DWGChecksum.magicSequence())
    }

    func testAdler32EmptyMatchesReference() {
        XCTAssertEqual(DWGChecksum.adler32(seed: 1, data: []), 1)
    }

    func testCRC16EmptyMatchesReference() {
        XCTAssertEqual(
            DWGChecksum.crc16(seed: DWGChecksum.crc16Seed, data: []),
            DWGChecksum.crc16Seed)
    }

    // MARK: - AC18 decompressor (vectors from acadrust decompressor tests)

    private func abcdThenMatch(offset: UInt8) -> [UInt8] {
        [0x01, 0x61, 0x62, 0x63, 0x64, 0x70 | ((offset - 1) << 2), 0x00]
    }

    func testOverlappingMatchRepeatsJustWritten() {
        let cases: [(UInt8, [UInt8])] = [
            (1, Array("abcddddddd".utf8)),
            (2, Array("abcdcdcdcd".utf8)),
            (3, Array("abcdbcdbcd".utf8)),
            (4, Array("abcdabcdab".utf8)),
        ]
        for (offset, expected) in cases {
            XCTAssertEqual(
                DWGDecompressAC18.decompress(abcdThenMatch(offset: offset), decompressedSize: 64),
                expected, "offset \(offset)")
        }
    }

    func testMatchStopsAtExpectedSize() {
        XCTAssertEqual(
            DWGDecompressAC18.decompress(abcdThenMatch(offset: 1), decompressedSize: 6),
            Array("abcddd".utf8))
    }

    func testMatchReachingBeforeStartCopiesFromStart() {
        XCTAssertEqual(
            DWGDecompressAC18.decompress(
                [0x01, 0x61, 0x62, 0x63, 0x64, 0x70, 0x18], decompressedSize: 64),
            Array("abcdabcdab".utf8))
    }

    func testMatchWithNothingBeforeItEmitsZeros() {
        XCTAssertEqual(
            DWGDecompressAC18.decompress([0x70, 0x00], decompressedSize: 64),
            [UInt8](repeating: 0, count: 6))
    }

    func testTruncatedLiteralRunKeepsWhatIsThere() {
        XCTAssertEqual(
            DWGDecompressAC18.decompress([0x05, 0x61, 0x62], decompressedSize: 64),
            [0x61, 0x62])
    }

    func testDecompressEmpty() {
        XCTAssertTrue(DWGDecompressAC18.decompress([], decompressedSize: 0).isEmpty)
    }

    // MARK: - Header sniffing

    func testUnknownMagicThrowsUnsupportedVersion() {
        XCTAssertThrowsError(
            try DWGFileHeader.parseHeaderInfo(bytes: Array("ZZ9999".utf8))) { error in
            guard case DWGHeaderError.unsupportedVersion = error else {
                return XCTFail("wrong error: \(error)")
            }
        }
    }

    func testTruncatedFileThrows() {
        XCTAssertThrowsError(try DWGFileHeader.parseHeaderInfo(bytes: [0x41, 0x43, 0x31])) {
            error in
            guard case DWGHeaderError.truncated = error else {
                return XCTFail("wrong error: \(error)")
            }
        }
    }

    func testAC1021Header() throws {
        let info = try probe("twolines-AC1021.dwg")
        XCTAssertEqual(info.versionString, "AC1021")
        XCTAssertEqual(info.tier, .ac21)
        XCTAssertEqual(info.maintenanceVersion, 25)
        XCTAssertEqual(info.codePage, 30)
        XCTAssertEqual(info.securityType, 0)
        XCTAssertTrue(info.warnings.isEmpty, "warnings: \(info.warnings)")
        XCTAssertEqual(
            info.sections.map(\.name).sorted(),
            Self.ac18SectionNames.sorted())
        let objects = try XCTUnwrap(info.sections.first(where: { $0.name == "AcDb:AcDbObjects" }))
        XCTAssertEqual(objects.compressedSize, 2676)
        XCTAssertEqual(objects.decompressedSize, 63488)
        XCTAssertEqual(objects.pageCount, 1)
        XCTAssertEqual(objects.encoding, 4)
        XCTAssertFalse(info.pageRecords.isEmpty)
    }

    // MARK: - AC15 corpus file

    func testAC1015Header() throws {
        let info = try probe("twolines-AC1015.dwg")
        XCTAssertEqual(info.versionString, "AC1015")
        XCTAssertEqual(info.tier, .ac15)
        XCTAssertEqual(info.maintenanceVersion, 15)
        XCTAssertEqual(info.codePage, 30)
        XCTAssertEqual(info.headerCRCValid, true)
        XCTAssertTrue(info.warnings.isEmpty)
        let expectedLocators: Set<String> = [
            "AcDb:Header", "AcDb:Classes", "AcDb:Handles",
            "AcDb:ObjFreeSpace", "AcDb:Template", "AcDb:AuxHeader",
            "AcDb:AcDbObjects",
        ]
        XCTAssertEqual(Set(info.sectionLocators.keys), expectedLocators)
        XCTAssertGreaterThan(info.objectsBaseOffset, 0)
    }

    // MARK: - AC18 corpus files

    private static let ac18SectionNames: [String] = [
        "AcDb:AcDbObjects", "AcDb:AppInfo", "AcDb:AuxHeader",
        "AcDb:Classes", "AcDb:FileDepList", "AcDb:Handles",
        "AcDb:Header", "AcDb:ObjFreeSpace", "AcDb:Preview",
        "AcDb:RevHistory", "AcDb:SummaryInfo", "AcDb:Template",
    ]

    private func checkAC18Corpus(name: String, version: String, tier: DWGFileTier = .ac24) throws {
        let info = try probe(name)
        XCTAssertEqual(info.versionString, version)
        XCTAssertEqual(info.tier, tier)
        XCTAssertEqual(info.codePage, 30)
        XCTAssertEqual(info.securityType, 0)
        XCTAssertTrue(info.warnings.isEmpty, "warnings: \(info.warnings)")
        XCTAssertEqual(
            info.sections.map(\.name).sorted(),
            Self.ac18SectionNames.sorted())
        let objects = try XCTUnwrap(info.sections.first(where: { $0.name == "AcDb:AcDbObjects" }))
        XCTAssertEqual(objects.encoding, 2)
        XCTAssertGreaterThan(objects.compressedSize, 0)
    }

    func testAC1018Header() throws {
        try checkAC18Corpus(name: "twolines-AC1018.dwg", version: "AC1018", tier: .ac18)
    }

    func testAC1024Header() throws {
        try checkAC18Corpus(name: "twolines-AC1024.dwg", version: "AC1024")
    }

    func testAC1027Header() throws {
        let info = try probe("twolines-AC1027.dwg")
        XCTAssertEqual(info.versionString, "AC1027")
        try checkAC18Corpus(name: "twolines-AC1027.dwg", version: "AC1027")
        // Exact oracle values for this fixture.
        let header = try XCTUnwrap(info.sections.first(where: { $0.name == "AcDb:Header" }))
        XCTAssertEqual(header.compressedSize, 645)
        XCTAssertEqual(header.pageCount, 1)
    }

    func testAC1032Header() throws {
        try checkAC18Corpus(name: "twolines-AC1032.dwg", version: "AC1032")
    }

    // MARK: - External real-world sample (oracle ground truth)

    func testRealWorldAC1027Sample() throws {
        let url = URL(fileURLWithPath: "C:/dev/tmp_dwg/in.dwg")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("external sample C:/dev/tmp_dwg/in.dwg not present")
        }
        let info = try NativeDWGCodec.probe(url: url)
        XCTAssertEqual(info.versionString, "AC1027")
        XCTAssertEqual(info.tier, .ac24)
        XCTAssertEqual(info.maintenanceVersion, 55)
        XCTAssertEqual(info.codePage, 30)
        XCTAssertEqual(info.securityType, 0)
        XCTAssertTrue(info.warnings.isEmpty, "warnings: \(info.warnings)")
        // Oracle section list (14, incl. prototype + history sections).
        let names = info.sections.map(\.name).sorted()
        XCTAssertEqual(names.count, 14)
        for expected in ["AcDb:AcDbObjects", "AcDb:AcDsPrototype_1b",
                         "AcDb:AppInfoHistory", "AcDb:Handles", "AcDb:Header"] {
            XCTAssertTrue(names.contains(expected), "missing \(expected) in \(names)")
        }
        let objects = try XCTUnwrap(info.sections.first(where: { $0.name == "AcDb:AcDbObjects" }))
        XCTAssertEqual(objects.compressedSize, 267119)
        XCTAssertEqual(objects.pageCount, 9)
        XCTAssertEqual(objects.encoding, 2)
    }
}
