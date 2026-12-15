import XCTest
import Foundation
@testable import ZephyrCore

/// Regression coverage for MTEXT paragraph alignment (`\p` codes)
/// in native DWG import. AutoCAD 2008+ stores the full MTEXT
/// contents in an "ACAD_MTEXT_2008_RT" XRECORD in the entity's
/// extension dictionary; the legacy MTEXT text field omits the
/// `\p` paragraph codes, so centered/right paragraphs rendered
/// left-aligned (e.g. "CIMENTACIÓN / CISTERNA" in Vivienda
/// Unifamiliar 2.dwg).
final class DWGMText2008Tests: XCTestCase {

    private func xrecordReader(blob: [UInt8]) -> DWGMergedReader {
        let w = DWGBitWriter(tier: .ac24, dxfVersionRaw: "AC1027")
        w.writeBitLong(Int32(blob.count))
        w.writeBytes(blob)
        let main = DWGBitReader(data: w.toBytes(), tier: .ac24, dxfVersionRaw: "AC1027")
        return DWGMergedReader(main: main, text: nil, handle: nil, dxfVersionRaw: "AC1027")
    }

    private func u16le(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)] }

    func testReadXrecordTextExtractsUnicodeStringItem() {
        let contents = "\\pxqc;Hello\\PWorld"
        var blob: [UInt8] = []
        blob += u16le(40) // group 40: double
        blob += [UInt8](repeating: 0, count: 8)
        blob += u16le(1) // group 1: string
        blob += u16le(contents.utf16.count)
        for u in contents.utf16 { blob += [UInt8(u & 0xFF), UInt8(u >> 8)] }
        blob += u16le(70) // group 70: short, after the string
        blob += u16le(3)

        let merged = xrecordReader(blob: blob)
        let text = DWGTableDecoders.readXrecordText(merged, r2007Plus: true)
        XCTAssertEqual(text, contents)
        XCTAssertFalse(merged.hasError)
    }

    func testReadXrecordTextExtractsLegacyStringItem() {
        var blob: [UInt8] = []
        blob += u16le(1)
        blob += u16le(5)
        blob += [UInt8]("HELLO".utf8)

        let merged = xrecordReader(blob: blob)
        let text = DWGTableDecoders.readXrecordText(merged, r2007Plus: false)
        XCTAssertEqual(text, "HELLO")
        XCTAssertFalse(merged.hasError)
    }

    func testReadXrecordTextUnknownCodeReturnsNil() {
        var blob: [UInt8] = []
        blob += u16le(4711)
        blob += u16le(0)
        let merged = xrecordReader(blob: blob)
        XCTAssertNil(DWGTableDecoders.readXrecordText(merged, r2007Plus: true))
    }

    func testNativeDWGReadsMText2008ParagraphAlignment() throws {
        let path = #"C:\Users\xingo\Downloads\houses_a_floor_dwg_plan_for_autocad_65814\Vivienda Unifamiliar 2.dwg"#
        try XCTSkipUnless(
            FileManager.default.fileExists(atPath: path),
            "Vivienda Unifamiliar 2.dwg not present on this machine")
        let (result, report) = try NativeDWGCodec.readImportWithReport(
            from: URL(fileURLWithPath: path))
        XCTAssertEqual(report.failedRecords, 0, "\(report)")

        let model = result.views.first(where: { $0.name == "Model" })?.entities ?? result.entities
        var cisterna: CADEntity?
        var pxCount = 0
        func scan(_ xdataList: [[String: XDataValue]]) {
            for xdata in xdataList {
                if case .string(let raw)? = xdata["dxf.mtextRaw"], raw.contains("\\px") {
                    pxCount += 1
                }
            }
        }
        scan(model.map(\.xdata))
        scan(result.blocks.flatMap { Array($0.primitiveXData.values) })
        for entity in model {
            let origin = entity.transform.transformPoint(.zero)
            guard abs(origin.x - 1365.1673354354052) < 0.001,
                  abs(origin.y + 1782.8928229282487) < 0.001 else { continue }
            cisterna = entity
        }
        let entity = try XCTUnwrap(cisterna, "CIMENTACIÓN/CISTERNA MTEXT not found")
        guard case .string(let raw)? = entity.xdata["dxf.mtextRaw"] else {
            XCTFail("missing dxf.mtextRaw")
            return
        }
        XCTAssertTrue(raw.hasPrefix("\\pxqc;"), "raw should carry centered paragraph code: \(raw)")
        guard case .string(let formatted)? = entity.xdata["dxf.formattedText"] else {
            XCTFail("missing dxf.formattedText")
            return
        }
        XCTAssertTrue(
            formatted.contains("\"alignment\":1"),
            "paragraphs should be centered (alignment 1): \(formatted)")
        XCTAssertGreaterThanOrEqual(pxCount, 150, "expected most ACAD_MTEXT_2008_RT records decoded")
    }
}
