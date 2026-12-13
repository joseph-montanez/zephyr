import XCTest
import Foundation
@testable import ZephyrCore

/// Bit writer roundtrips through DWGBitReader, and AC18 compressor
/// roundtrips through DWGDecompressAC18 (including a real extracted
/// section buffer). Writer foundation for the native DWG writer.
final class DWGBitWriterTests: XCTestCase {

    private func reader(_ bytes: [UInt8], raw: String = "AC1018", tier: DWGFileTier = .ac18) -> DWGBitReader {
        DWGBitReader(data: bytes, tier: tier, dxfVersionRaw: raw)
    }

    func testBitShortRoundtrip() {
        let w = DWGBitWriter(tier: .ac18, dxfVersionRaw: "AC1018")
        for v: Int16 in [0, 42, 256, -2, 1000, 255, 1] { w.writeBitShort(v) }
        let r = reader(w.toBytes())
        for expected: Int16 in [0, 42, 256, -2, 1000, 255, 1] {
            XCTAssertEqual(r.readBitShort(), expected)
        }
        XCTAssertFalse(r.hasError)
    }

    func testBitLongDoubleRoundtrip() {
        let w = DWGBitWriter(tier: .ac24, dxfVersionRaw: "AC1027")
        w.writeBitLong(0)
        w.writeBitLong(200)
        w.writeBitLong(-70000)
        w.writeBitDouble(0)
        w.writeBitDouble(1)
        w.writeBitDouble(3.25)
        w.writeBitLongLong(0x0102_0304_0506)
        let r = reader(w.toBytes(), raw: "AC1027", tier: .ac24)
        XCTAssertEqual(r.readBitLong(), 0)
        XCTAssertEqual(r.readBitLong(), 200)
        XCTAssertEqual(r.readBitLong(), -70000)
        XCTAssertEqual(r.readBitDouble(), 0)
        XCTAssertEqual(r.readBitDouble(), 1)
        XCTAssertEqual(r.readBitDouble(), 3.25)
        XCTAssertEqual(r.readBitLongLong(), 0x0102_0304_0506)
        XCTAssertFalse(r.hasError)
    }

    func testDoubleWithDefaultRoundtrip() {
        let w = DWGBitWriter(tier: .ac18, dxfVersionRaw: "AC1018")
        w.writeRawDouble(10.0)
        w.writeBitDoubleWithDefault(10.0, default: 10.0)
        w.writeBitDoubleWithDefault(10.5, default: 10.0)
        w.writeBitDoubleWithDefault(-3.75, default: 10.0)
        let r = reader(w.toBytes())
        XCTAssertEqual(r.readRawDouble(), 10.0)
        XCTAssertEqual(r.readBitDoubleWithDefault(10.0), 10.0)
        XCTAssertEqual(r.readBitDoubleWithDefault(10.0), 10.5)
        XCTAssertEqual(r.readBitDoubleWithDefault(10.0), -3.75)
        XCTAssertFalse(r.hasError)
    }

    func testHandleRoundtrip() {
        let w = DWGBitWriter(tier: .ac18, dxfVersionRaw: "AC1018")
        w.writeHandle(refType: .softPointer, handle: 0x1A2B)
        w.writeHandleRelative(referenceHandle: 100, handle: 101)
        w.writeHandleRelative(referenceHandle: 100, handle: 99)
        w.writeHandleRelative(referenceHandle: 100, handle: 500)
        w.writeHandleRelative(referenceHandle: 500, handle: 100)
        let r = reader(w.toBytes())
        let first = r.readHandleReference(0)
        XCTAssertEqual(first.handle, 0x1A2B)
        XCTAssertEqual(first.refType, .softPointer)
        XCTAssertEqual(r.readHandleRelative(100), 101)
        XCTAssertEqual(r.readHandleRelative(100), 99)
        XCTAssertEqual(r.readHandleRelative(100), 500)
        XCTAssertEqual(r.readHandleRelative(500), 100)
        XCTAssertFalse(r.hasError)
    }

    func testTextRoundtrip() {
        let w = DWGBitWriter(tier: .ac24, dxfVersionRaw: "AC1027")
        w.writeVariableText("Hello DWG")
        w.writeVariableText("")
        w.writeTextUnicode("Uni")
        let r = reader(w.toBytes(), raw: "AC1027", tier: .ac24)
        XCTAssertEqual(r.readVariableText(), "Hello DWG")
        XCTAssertEqual(r.readVariableText(), "")
        XCTAssertEqual(r.readTextUnicode(), "Uni")
        XCTAssertFalse(r.hasError)

        let legacy = DWGBitWriter(tier: .ac15, dxfVersionRaw: "AC1015")
        legacy.writeVariableText("Layer1")
        let lr = reader(legacy.toBytes(), raw: "AC1015", tier: .ac15)
        XCTAssertEqual(lr.readVariableText(), "Layer1")
        XCTAssertFalse(lr.hasError)
    }

    func testObjectTypeRoundtrip() {
        let w = DWGBitWriter(tier: .ac24, dxfVersionRaw: "AC1027")
        for code: Int16 in [19, 51, 500, 0x1F2] { w.writeObjectType(code) }
        let r = reader(w.toBytes(), raw: "AC1027", tier: .ac24)
        for expected: Int16 in [19, 51, 500, 0x1F2] {
            XCTAssertEqual(r.readObjectType(), expected)
        }
        XCTAssertFalse(r.hasError)
    }

    func testModularRoundtrip() throws {
        let w = DWGBitWriter(tier: .ac18, dxfVersionRaw: "AC1018")
        w.writeModularChar(200)
        w.writeModularShort(0x1234)
        w.writeModularShort(0x9ABC)
        let bytes = w.toBytes()
        let (mc, mcLen) = try DWGObjectReader.readModularUnsigned(
            bytes, from: 0, width: 1, payloadBits: 7)
        XCTAssertEqual(mc, 200)
        let (ms1, msLen1) = try DWGObjectReader.readModularUnsigned(
            bytes, from: mcLen, width: 2, payloadBits: 15)
        XCTAssertEqual(ms1, 0x1234)
        let (ms2, _) = try DWGObjectReader.readModularUnsigned(
            bytes, from: mcLen + msLen1, width: 2, payloadBits: 15)
        XCTAssertEqual(ms2, 0x9ABC)
    }

    func testMergedThreeStreamTotalBitsAccounting() {
        let w = DWGMergedWriter(tier: .ac24, dxfVersionRaw: "AC1027")
        w.savePositionForSize()
        var mainBits: Int64 = 32 // RL placeholder
        for i in 0..<100 {
            w.writeBitDouble(Double(i) + 0.5)
            mainBits += 66
        }
        w.writeVariableText("Hello") // BS(5)=10 bits + 5*16 UTF16 = 90 text bits
        w.writeVariableText("")
        let textBits: Int64 = 90 + 2
        w.writeHandle(refType: .hardPointer, handle: 42)
        let expectedTotal = mainBits + textBits + 1 + 16
        let merged = w.merge()
        let rl = Int32(bitPattern:
            UInt32(merged[0]) | (UInt32(merged[1]) << 8)
                | (UInt32(merged[2]) << 16) | (UInt32(merged[3]) << 24))
        XCTAssertEqual(Int64(rl), expectedTotal, "mainBits=\(mainBits)")
    }

    func testAC21CrcProbeVectors() {
        let data = (0..<300).map { UInt8(($0 * 37 + 11) % 256) }
        XCTAssertEqual(
            DWGChecksum.dwgAC21PageChecksum(seed: 0, data: data), 0x8E77_E05D)
        XCTAssertEqual(
            DWGChecksum.dwgAC21MirroredCrc64(seed: 0, dataLength: 300, data: data),
            0x6C3B_34FD_F077_A5F6)
        XCTAssertEqual(
            DWGChecksum.dwgAC21NormalCrc64(seed: 0, dataLength: 300, data: data),
            0x1115_59C4_70C9_6421)
    }

    func testCompressAC21LiteralRoundtrip() {
        for size in [8, 23, 100, 272, 1000] {
            let data = (0..<size).map { UInt8(($0 * 53 + 7) % 256) }
            let compressed = DWGCompressAC21.compressLiteral(data)
            let back = DWGDecompressAC21.decompress(
                source: compressed, initialOffset: 0,
                length: compressed.count, outputSize: size)
            XCTAssertEqual(back, data, "size \(size)")
        }
    }

    func testCompressAC21Roundtrip() {
        func roundtrip(_ data: [UInt8], _ label: String) {
            let compressed = DWGCompressAC21.compress(data)
            let back = DWGDecompressAC21.decompress(
                source: compressed, initialOffset: 0,
                length: compressed.count, outputSize: data.count)
            XCTAssertEqual(back, data, label)
        }
        roundtrip([], "empty")
        roundtrip([1, 2, 3], "tiny")
        roundtrip((0..<8).map { UInt8($0) }, "eight")
        roundtrip((0..<1000).map { UInt8(($0 * 53 + 7) % 256) }, "pattern1000")
        roundtrip([UInt8](repeating: 0, count: 4096), "zeros4k")
        roundtrip([UInt8](repeating: 0xAB, count: 70000), "run70k")
        var text: [UInt8] = []
        for _ in 0..<200 { text.append(contentsOf: [UInt8]("AcDb:Header section map ".utf8)) }
        roundtrip(text, "text-repeat")
        var sparse = [UInt8](repeating: 0, count: 63488)
        for i in stride(from: 0, to: sparse.count, by: 977) { sparse[i] = UInt8(i % 251) }
        roundtrip(sparse, "sparse-page")
        var lcg: [UInt8] = []
        var state: UInt32 = 0x1234_5678
        for _ in 0..<5000 {
            state = state &* 1664525 &+ 1013904223
            lcg.append(UInt8((state >> 24) & 0xFF))
        }
        roundtrip(lcg, "lcg5000")
        // Compressible input must actually shrink.
        let zeros = DWGCompressAC21.compress([UInt8](repeating: 0, count: 4096))
        XCTAssertLessThan(zeros.count, 200)
    }

    func testReedSolomonParityVector() {
        let data = (0..<251).map { UInt8($0 % 251) }
        let encoded = DWGReedSolomon.encode(
            data: data, factor: 1, blockSize: DWGReedSolomon.dataK,
            primPoly: DWGReedSolomon.dataPrimPoly)
        XCTAssertEqual(encoded.count, 255)
        XCTAssertEqual(Array(encoded[251...]), [0x02, 0xA7, 0x81, 0xE8])
    }

    func testReedSolomonEncodeDecodeRoundtrip() {
        let data = (0..<1000).map { UInt8(($0 * 37 + 11) % 256) }
        for (blockSize, poly) in [
            (DWGReedSolomon.dataK, DWGReedSolomon.dataPrimPoly),
            (DWGReedSolomon.systemK, DWGReedSolomon.systemPrimPoly),
        ] {
            let factor = (data.count + blockSize - 1) / blockSize
            let encoded = DWGReedSolomon.encode(
                data: data, factor: factor, blockSize: blockSize, primPoly: poly)
            XCTAssertEqual(encoded.count, factor * 255)
            var decoded = [UInt8](repeating: 0, count: factor * blockSize)
            DWGReedSolomon.decode(
                encoded: encoded, buffer: &decoded, factor: factor, blockSize: blockSize)
            XCTAssertEqual(Array(decoded.prefix(data.count)), data)
        }
    }

    // MARK: - Compressor

    private func roundtrip(_ data: [UInt8]) -> [UInt8] {
        let compressed = DWGCompressAC18().compress(source: data, totalSize: data.count)
        XCTAssertEqual(Array(compressed.suffix(3)), [0x11, 0x00, 0x00])
        return DWGDecompressAC18.decompress(compressed, decompressedSize: data.count)
    }

    func testCompressRoundtripPatterns() {
        let zeros = [UInt8](repeating: 0, count: 1000)
        XCTAssertEqual(roundtrip(zeros), zeros)
        var repeated: [UInt8] = []
        for _ in 0..<100 { repeated.append(contentsOf: Array("ABCDEFGH".utf8)) }
        XCTAssertEqual(roundtrip(repeated), repeated)
        let varied = (0..<5000).map { UInt8(($0 * 31 + 7) % 251) }
        XCTAssertEqual(roundtrip(varied), varied)
        let small = Array("Hello, World! This is a test.".utf8)
        XCTAssertEqual(roundtrip(small), small)
    }

    func testCompressRoundtripRealSection() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Tools/bench/golden/twolines-AC1018.dwg")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("missing fixture")
        }
        let section = try NativeDWGCodec.section(url: url, name: "AcDb:AcDbObjects")
        XCTAssertEqual(roundtrip(section), section)
    }
}
