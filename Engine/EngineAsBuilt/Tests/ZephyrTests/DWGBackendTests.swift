import XCTest
import Foundation
@testable import ZephyrCore

/// Backend toggle + funnel wiring for DWG I/O. ODA is the default.
final class DWGBackendTests: XCTestCase {

    private static let backendKey = "Zephyr.DWGBackend"

    private func savedBackend() -> String? {
        UserDefaults.standard.string(forKey: Self.backendKey)
    }

    private func restoreBackend(_ raw: String?) {
        if let raw {
            UserDefaults.standard.set(raw, forKey: Self.backendKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.backendKey)
        }
    }

    func testBackendDefaultsToODAWhenUnset() throws {
        try XCTSkipIf(
            ProcessInfo.processInfo.environment["ZEPHYR_DWG_BACKEND"] != nil,
            "ZEPHYR_DWG_BACKEND override is set for this process")
        let saved = savedBackend()
        UserDefaults.standard.removeObject(forKey: Self.backendKey)
        defer { restoreBackend(saved) }
        XCTAssertEqual(DWGBackend.current, .oda)
        XCTAssertFalse(DWGBackend.useNative)
    }

    func testEnvironmentOverrideMirrorsProcessEnv() {
        let raw = ProcessInfo.processInfo.environment["ZEPHYR_DWG_BACKEND"]
        XCTAssertEqual(
            DWGBackend.environmentOverride?.rawValue, raw?.lowercased(),
            "the accessor must report exactly what the getter honors")
        if let pinned = DWGBackend.environmentOverride {
            XCTAssertEqual(DWGBackend.current, pinned,
                           "a pinned backend must win over the stored value")
        }
    }

    func testBackendPersistsRoundtrip() throws {
        try XCTSkipIf(
            ProcessInfo.processInfo.environment["ZEPHYR_DWG_BACKEND"] != nil,
            "ZEPHYR_DWG_BACKEND override wins over the stored value")
        let saved = savedBackend()
        defer { restoreBackend(saved) }
        DWGBackend.current = .native
        XCTAssertEqual(DWGBackend.current, .native)
        XCTAssertTrue(DWGBackend.useNative)
        DWGBackend.current = .oda
        XCTAssertEqual(DWGBackend.current, .oda)
    }

    func testFunnelAvailabilityMirrorsODAUnderODABackend() throws {
        try XCTSkipIf(
            ProcessInfo.processInfo.environment["ZEPHYR_DWG_BACKEND"] != nil,
            "ZEPHYR_DWG_BACKEND override wins over the stored value")
        let saved = savedBackend()
        defer { restoreBackend(saved) }
        DWGBackend.current = .oda
        XCTAssertEqual(DWGFileIO.isAvailable, ODADWGConverter.isAvailable)
    }

    func testNativeReadAC21CorpusSucceeds() throws {
        let saved = savedBackend()
        defer { restoreBackend(saved) }
        DWGBackend.current = .native
        XCTAssertTrue(DWGFileIO.isAvailable)
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Tools/bench/golden/twolines-AC1021.dwg")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("missing fixture twolines-AC1021.dwg")
        }
        let imported = try DWGFileIO.syncReadImport(url: url)
        XCTAssertEqual(imported.entities.count, 2)
    }

    func testNativeWriteThrowsNotImplemented() {
        let saved = savedBackend()
        defer { restoreBackend(saved) }
        DWGBackend.current = .native
        let url = URL(fileURLWithPath: "/tmp/native-stub-probe.dwg")
        XCTAssertThrowsError(
            try DWGFileIO.syncWriteDWGViews(views: [], to: url)
        ) { error in
            XCTAssertTrue(error is NativeDWGError, "got \(type(of: error)): \(error)")
        }
    }

    func testNativeRawDXFHelperMaterializesDXF() throws {
        let saved = savedBackend()
        defer { restoreBackend(saved) }
        DWGBackend.current = .native
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Tools/bench/golden/twolines-AC1021.dwg")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("missing fixture twolines-AC1021.dwg")
        }
        // Materialization decodes natively and re-exports DXF; the
        // result must be a real DXF that imports back.
        let byteCount = try DWGFileIO.withSyncDXF(fromDWG: url) { tmp in
            let imported = try DXFImporter.importDXFViews(filePath: tmp.path)
            return imported.entities.count
        }
        XCTAssertEqual(byteCount, 2)
    }

    func testNativeVersionTiers() throws {
        // Matches acadrust DwgVersion::from_dxf_version tiers.
        XCTAssertEqual(try NativeDWGVersion(dxfVersion: .r2018), .ac24)
        XCTAssertEqual(try NativeDWGVersion(dxfVersion: .r2013), .ac24)
        XCTAssertEqual(try NativeDWGVersion(dxfVersion: .r2010), .ac24)
        XCTAssertEqual(try NativeDWGVersion(dxfVersion: .r2007), .ac21)
        XCTAssertEqual(try NativeDWGVersion(dxfVersion: .r2004), .ac18)
        XCTAssertEqual(try NativeDWGVersion(dxfVersion: .r2000), .ac15)
        XCTAssertEqual(try NativeDWGVersion(dxfVersion: .r14), .ac12)
        XCTAssertEqual(try NativeDWGVersion(dxfVersion: .r13), .ac12)
        XCTAssertEqual(try NativeDWGVersion(dxfVersion: .r12), .ac9)
        XCTAssertEqual(try NativeDWGVersion(dxfVersion: .r10), .ac9)
        XCTAssertThrowsError(try NativeDWGVersion(dxfVersion: .unknown))
    }

    func testNativeErrorDirectsToODA() throws {
        let saved = savedBackend()
        defer { restoreBackend(saved) }
        DWGBackend.current = .native
        let url = URL(fileURLWithPath: "/tmp/native-stub-probe.dwg")
        do {
            try DWGFileIO.syncWriteDWGViews(views: [], to: url)
            XCTFail("expected notImplemented")
        } catch let error as NativeDWGError {
            XCTAssertNotNil(error.errorDescription)
            XCTAssertTrue(error.errorDescription?.contains("ODA") ?? false)
        } catch {
            XCTFail("wrong error type: \(error)")
        }
    }
}
