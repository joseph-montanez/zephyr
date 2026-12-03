import XCTest
@testable import ZephyrCore

// Focused regression net for the auto-update check pipeline:
// semver ordering, asset picking, digest verification, and the
// stable/nightly recency rules. No live network — all GitHub JSON
// is inline fixtures injected via fetchJSON.

final class UpdateServiceTests: XCTestCase {

    // MARK: Semver

    func testSemverOrdering() {
        let nightly = SemanticVersion(major: 0, minor: 0, patch: 0, build: 5)
        let v1 = SemanticVersion(major: 1, minor: 0, patch: 0, build: 0)
        XCTAssertTrue(nightly < v1)
        XCTAssertTrue(SemanticVersion(string: "v1.2.3")! > SemanticVersion(string: "1.2.2")!)
        XCTAssertEqual(SemanticVersion(string: "v1.0.0"), SemanticVersion(string: "1.0.0.0"))
        XCTAssertNil(SemanticVersion(string: "nightly"))
        XCTAssertTrue(SemanticVersion(major: 0, minor: 0, patch: 0, build: 0).isNightly)
    }

    func testSemverParsesPrereleaseSuffix() {
        XCTAssertEqual(SemanticVersion(string: "1.2.3-beta.1"), SemanticVersion(major: 1, minor: 2, patch: 3, build: 0))
    }

    // MARK: Asset picking

    func testPickAssetWindowsInstalledX64() {
        let release = GitHubRelease(tagName: "v1.2.0", assets: [
            GitHubAsset(name: "Zephyr-Setup-Windows-x64.exe", browserDownloadUrl: "https://x/1", sizeBytes: 10),
            GitHubAsset(name: "Zephyr-Setup-Windows-arm64.exe", browserDownloadUrl: "https://x/2", sizeBytes: 10),
            GitHubAsset(name: "Zephyr-Windows-x64.zip", browserDownloadUrl: "https://x/3", sizeBytes: 10),
        ])
        // binaryArch-dependent: assert the picked name matches our own arch.
        let expected = AppInfo.binaryArch == "arm64" ? "Zephyr-Setup-Windows-arm64.exe" : "Zephyr-Setup-Windows-x64.exe"
        XCTAssertEqual(UpdateService.pickAsset(from: release, installMode: .windowsInstalled)?.name, expected)
    }

    func testPickAssetWindowsPortable() {
        let release = GitHubRelease(tagName: "v1.2.0", assets: [
            GitHubAsset(name: "Zephyr-Windows-x64.zip", browserDownloadUrl: "https://x/1", sizeBytes: 10),
            GitHubAsset(name: "Zephyr-Windows-arm64.zip", browserDownloadUrl: "https://x/2", sizeBytes: 10),
        ])
        let expected = AppInfo.binaryArch == "arm64" ? "Zephyr-Windows-arm64.zip" : "Zephyr-Windows-x64.zip"
        XCTAssertEqual(UpdateService.pickAsset(from: release, installMode: .windowsPortable)?.name, expected)
    }

    func testPickAssetMacUniversal() {
        let release = GitHubRelease(tagName: "v1.2.0", assets: [
            GitHubAsset(name: "Zephyr-macOS-Universal.zip", browserDownloadUrl: "https://x/1", sizeBytes: 10),
        ])
        XCTAssertEqual(UpdateService.pickAsset(from: release, installMode: .macBundle)?.name, "Zephyr-macOS-Universal.zip")
    }

    func testPickAssetReturnsNilForPackageManaged() {
        let release = GitHubRelease(tagName: "v1.2.0", assets: [
            GitHubAsset(name: "Zephyr-Linux-x64.zip", browserDownloadUrl: "https://x/1", sizeBytes: 10),
        ])
        XCTAssertNil(UpdateService.pickAsset(from: release, installMode: .linuxFlatpak))
        XCTAssertNil(UpdateService.pickAsset(from: release, installMode: .linuxSnap))
        XCTAssertNil(UpdateService.pickAsset(from: release, installMode: .dev))
    }

    // MARK: Stable recency

    func testStableOffersNewer() async throws {
        // Include both arch assets so the test passes on x64 and ARM64 hosts.
        let json = """
        {"tag_name":"v1.2.0","name":"1.2.0","body":"notes","draft":false,"prerelease":false,
         "published_at":"2026-12-01T00:00:00Z",
         "assets":[{"name":"Zephyr-Setup-Windows-x64.exe","browser_download_url":"https://example.com/a.exe","size":123,"digest":"sha256:abc"},
                   {"name":"Zephyr-Setup-Windows-arm64.exe","browser_download_url":"https://example.com/b.exe","size":123,"digest":"sha256:def"}]}
        """.data(using: .utf8)!
        let svc = UpdateService { _ in (json, nil) }
        let current = SemanticVersion(major: 1, minor: 1, patch: 0, build: 0)
        let info = try await svc.check(channel: .stable, currentVersion: current,
                                       installMode: .windowsInstalled, force: false, skippedVersion: nil, lastCheckedAt: nil)
        XCTAssertEqual(info.version, SemanticVersion(major: 1, minor: 2, patch: 0, build: 0))
    }

    func testStableNeverOffersPrerelease() async {
        let json = """
        {"tag_name":"nightly","draft":false,"prerelease":true,"published_at":"2026-12-01T00:00:00Z",
         "assets":[{"name":"Zephyr-Setup-Windows-x64.exe","browser_download_url":"https://example.com/a.exe","size":123},
                   {"name":"Zephyr-Setup-Windows-arm64.exe","browser_download_url":"https://example.com/b.exe","size":123}]}
        """.data(using: .utf8)!
        let svc = UpdateService { _ in (json, nil) }
        do {
            _ = try await svc.check(channel: .stable, currentVersion: SemanticVersion(major: 1, minor: 1, patch: 0, build: 0),
                                    installMode: .windowsInstalled, force: true, skippedVersion: nil, lastCheckedAt: nil)
            XCTFail("prerelease must not be offered on stable channel")
        } catch let e as UpdateCheckError {
            XCTAssertEqual(e, .upToDate)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    func testStableUpToDateThrows() async {
        let json = """
        {"tag_name":"v1.1.0","draft":false,"prerelease":false,"published_at":"2026-12-01T00:00:00Z",
         "assets":[{"name":"Zephyr-Setup-Windows-x64.exe","browser_download_url":"https://example.com/a.exe","size":123},
                   {"name":"Zephyr-Setup-Windows-arm64.exe","browser_download_url":"https://example.com/b.exe","size":123}]}
        """.data(using: .utf8)!
        let svc = UpdateService { _ in (json, nil) }
        do {
            _ = try await svc.check(channel: .stable, currentVersion: SemanticVersion(major: 1, minor: 1, patch: 0, build: 0),
                                    installMode: .windowsInstalled, force: true, skippedVersion: nil, lastCheckedAt: nil)
            XCTFail("same version must throw upToDate")
        } catch let e as UpdateCheckError {
            XCTAssertEqual(e, .upToDate)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    // MARK: Skip behavior (untrusted-input adjacent: skipped must fail closed)

    func testSkipMatches() {
        XCTAssertTrue(UpdateService.skipMatches(skipped: "v1.2.0", tag: "v1.2.0"))
        XCTAssertTrue(UpdateService.skipMatches(skipped: "1.2.0", tag: "v1.2.0"))
        XCTAssertFalse(UpdateService.skipMatches(skipped: "v1.2.0", tag: "v1.3.0"))
        XCTAssertFalse(UpdateService.skipMatches(skipped: nil, tag: "v1.2.0"))
    }

    // MARK: Verification

    func testVerifyRejectsSizeMismatch() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("payload.bin")
        try Data(repeating: 0x41, count: 100).write(to: file)
        XCTAssertThrowsError(try UpdateService.verify(fileAt: file, expectedSize: 99, expectedSHA256: nil))
        try? FileManager.default.removeItem(at: dir)
    }

    func testVerifyAcceptsMatchingHash() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = "hello zephyr".data(using: .utf8)!
        let file = dir.appendingPathComponent("payload.bin")
        try data.write(to: file)
        let hash = Sha256.hexDigest(of: data)
        XCTAssertNoThrow(try UpdateService.verify(fileAt: file, expectedSize: Int64(data.count), expectedSHA256: hash))
        try? FileManager.default.removeItem(at: dir)
    }

    func testVerifyRejectsHashMismatch() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("payload.bin")
        try "actual".data(using: .utf8)!.write(to: file)
        let wrong = Sha256.hexDigest(of: "expected".data(using: .utf8)!)
        XCTAssertThrowsError(try UpdateService.verify(fileAt: file, expectedSize: nil, expectedSHA256: wrong))
        // Failed verification must delete the file.
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        try? FileManager.default.removeItem(at: dir)
    }

    func testVerifyRejectsEmptyFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("payload.bin")
        try Data().write(to: file)
        XCTAssertThrowsError(try UpdateService.verify(fileAt: file, expectedSize: nil, expectedSHA256: nil))
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: SHA-256 known vector

    func testSha256KnownVector() {
        // FIPS 180-4 example: SHA256("abc")
        XCTAssertEqual(Sha256.hexDigest(of: "abc".data(using: .utf8)!),
                       "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(Sha256.hexDigest(of: Data()),
                       "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    }

    // MARK: Host allowlist

    func testAllowedHosts() {
        XCTAssertTrue(UpdateDownloader.allowedHost("github.com"))
        XCTAssertTrue(UpdateDownloader.allowedHost("objects.githubusercontent.com"))
        XCTAssertTrue(UpdateDownloader.allowedHost("media.githubusercontent.com"))
        XCTAssertFalse(UpdateDownloader.allowedHost("evil.com"))
        XCTAssertFalse(UpdateDownloader.allowedHost("github.com.evil.com"))
    }
}
