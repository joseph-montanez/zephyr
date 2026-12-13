import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - UpdateService
//
// Checks GitHub Releases for a newer Zephyr build. Metadata fetch is
// injectable for tests; the binary download reuses the platform split
// from InstallODACommand: curl.exe subprocess on Windows (URLSession is
// unreliable there for large payloads), URLSession download on other
// platforms.

public struct UpdateService: Sendable {

    public static let repoOwner = "joseph-montanez"
    public static let repoName = "zephyr"
    public static let userAgent = "ZephyrCAD/1.0 (+https://joseph-montanez.github.io/zephyr/)"

    /// Injectable metadata fetcher for tests. Returns (data, etag).
    public var fetchJSON: (@Sendable (URL) async throws -> (Data, String?))?

    public init(fetchJSON: (@Sendable (URL) async throws -> (Data, String?))? = nil) {
        self.fetchJSON = fetchJSON
    }

    // MARK: Release endpoints

    public func endpointURL(for channel: UpdateChannel) -> URL {
        switch channel {
        case .stable:
            return URL(string: "https://api.github.com/repos/\(Self.repoOwner)/\(Self.repoName)/releases/latest")!
        case .nightly:
            return URL(string: "https://api.github.com/repos/\(Self.repoOwner)/\(Self.repoName)/releases/tags/nightly")!
        }
    }

    // MARK: Check

    /// Returns UpdateInfo when an update is available, otherwise throws
    /// UpdateCheckError.upToDate / .rateLimited / .offline / etc.
    /// `force` bypasses skippedVersion (manual CHECKUPDATE); background
    /// checks pass force:false. `lastCheckedAt` drives nightly recency.
    public func check(channel: UpdateChannel,
                      currentVersion: SemanticVersion,
                      installMode: InstallMode,
                      force: Bool = false,
                      skippedVersion: String? = UpdateState.load().skippedVersion,
                      lastCheckedAt: Date? = UpdateState.load().lastCheckedAt) async throws -> UpdateInfo {
        if installMode == .dev { throw UpdateCheckError.devBuildUnavailable }
        if let err = ProcessInfo.processInfo.environment["ZEPHYR_NO_UPDATE_CHECK"], !err.isEmpty {
            throw UpdateCheckError.offline
        }
        let data = try await fetchRelease(channel: channel)
        let release = try decodeRelease(data)
        guard !release.draft else { throw UpdateCheckError.upToDate }
        // Stable channel never offers prereleases (nightly tag is one).
        if channel == .stable, release.prerelease { throw UpdateCheckError.upToDate }

        guard let asset = Self.pickAsset(from: release, installMode: installMode) else {
            throw UpdateCheckError.noAssetForPlatform
        }

        let published = release.publishedAt.flatMap { Self.parseISODate($0) }
        let isSkipped = !force && Self.skipMatches(skipped: skippedVersion, tag: release.tagName)
        do {
            let newVersion = try Self.newerVersion(release: release, channel: channel,
                                                     current: currentVersion, publishedAt: published,
                                                     lastCheckedAt: lastCheckedAt, force: force)
            return UpdateInfo(
                version: newVersion,
                versionString: newVersion.displayString,
                tagName: release.tagName,
                releaseNotes: release.body,
                publishedAt: published,
                asset: asset,
                channel: channel,
                isSkipped: isSkipped
            )
        } catch let e as UpdateCheckError {
            if e == .upToDate && isSkipped { /* still up-to-date */ }
            throw e
        }
    }

    /// Nightly tags carry no parseable version ("nightly"): compare by
    /// `publishedAt` vs `lastCheckedAt`. Stable compares semver strictly.
    static func newerVersion(release: GitHubRelease,
                               channel: UpdateChannel,
                               current: SemanticVersion,
                               publishedAt: Date?,
                               lastCheckedAt: Date?,
                               force: Bool) throws -> SemanticVersion {
        if channel == .nightly {
            // Stable user on nightly channel: only offer if the nightly
            // actually postdates the installed build's check baseline.
            // Without dates, force=true is the only way to offer.
            if let pub = publishedAt, let last = lastCheckedAt {
                if pub > last { return current + SemanticVersion(build: 1) }
                // Already seen this build and not forced.
                if !force { throw UpdateCheckError.upToDate }
                return current + SemanticVersion(build: 1)
            }
            // No date info. Manual checks still offer (asset exists);
            // background checks stay quiet.
            if force { return current + SemanticVersion(build: 1) }
            throw UpdateCheckError.upToDate
        }
        guard let remote = SemanticVersion(string: release.tagName) else {
            throw UpdateCheckError.upToDate
        }
        guard remote > current else { throw UpdateCheckError.upToDate }
        return remote
    }

    static func skipMatches(skipped: String?, tag: String) -> Bool {
        guard let skipped, !skipped.isEmpty else { return false }
        return skipped == tag || SemanticVersion(string: skipped) == SemanticVersion(string: tag)
    }

    private func fetchRelease(channel: UpdateChannel) async throws -> Data {
        let url = endpointURL(for: channel)
        if let injected = fetchJSON {
            let (data, _) = try await injected(url)
            return data
        }
        let (data, response) = try await networkGET(url: url)
        if let http = response as? HTTPURLResponse {
            if http.statusCode == 403 || http.statusCode == 429 { throw UpdateCheckError.rateLimited }
            if http.statusCode == 404 { throw UpdateCheckError.upToDate }
            if !(200...299).contains(http.statusCode) {
                throw UpdateCheckError.badResponse("HTTP \(http.statusCode)")
            }
        }
        return data
    }

    private func networkGET(url: URL) async throws -> (Data, URLResponse) {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        do {
            return try await URLSession.shared.data(for: request)
        } catch {
            // NSURLErrorNotConnectedToInternet / timed out etc.
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain {
                throw UpdateCheckError.offline
            }
            throw UpdateCheckError.offline
        }
    }

    func decodeRelease(_ data: Data) throws -> GitHubRelease {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode(GitHubRelease.self, from: data)
        } catch {
            throw UpdateCheckError.badResponse("Could not parse release JSON")
        }
    }

    // MARK: Asset picking (pure, tested)

    public static func pickAsset(from release: GitHubRelease, installMode: InstallMode) -> GitHubAsset? {
        let arch = AppInfo.binaryArch
        let wanted: String
        switch installMode {
        case .windowsInstalled:
            wanted = arch == "arm64" ? "Zephyr-Setup-Windows-arm64.exe" : "Zephyr-Setup-Windows-x64.exe"
        case .windowsPortable:
            wanted = arch == "arm64" ? "Zephyr-Windows-arm64.zip" : "Zephyr-Windows-x64.zip"
        case .macBundle:
            wanted = "Zephyr-macOS-Universal.zip"
        case .linuxPortable:
            wanted = arch == "arm64" ? "Zephyr-Linux-arm64.zip" : "Zephyr-Linux-x64.zip"
        case .linuxAppImage:
            wanted = arch == "arm64" ? "Zephyr-Linux-arm64.AppImage" : "Zephyr-Linux-x64.AppImage"
        case .linuxFlatpak, .linuxSnap, .dev:
            return nil
        }
        // Exact match first, then case-insensitive, then arch-scoped fallback.
        if let a = release.assets.first(where: { $0.name == wanted }) { return a }
        let lower = wanted.lowercased()
        if let a = release.assets.first(where: { $0.name.lowercased() == lower }) { return a }
        // Last resort: any asset containing arch + extension for the OS.
        let ext = (wanted as NSString).pathExtension.lowercased()
        return release.assets.first { $0.name.lowercased().hasSuffix("." + ext) && $0.name.contains(arch) }
    }

    // MARK: Verification (pure, tested)

    public static func verify(fileAt url: URL, expectedSize: Int64?, expectedSHA256: String?) throws {
        let fm = FileManager.default
        let attrs = try fm.attributesOfItem(atPath: url.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        if let expected = expectedSize, expected > 0, size != expected {
            throw NSError(domain: "UpdateService", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Download size mismatch: got \(size) bytes, expected \(expected)."])
        }
        if size == 0 {
            throw NSError(domain: "UpdateService", code: -2,
                          userInfo: [NSLocalizedDescriptionKey: "Download produced no data."])
        }
        if let expectedHash = expectedSHA256?.lowercased(), !expectedHash.isEmpty {
            let actual = try Sha256.hexDigest(ofFileAt: url)
            if actual.lowercased() != expectedHash {
                try? fm.removeItem(at: url)
                throw NSError(domain: "UpdateService", code: -3,
                              userInfo: [NSLocalizedDescriptionKey: "Checksum mismatch — download is corrupt or tampered."])
            }
        }
        // Magic check before we ever execute: never run garbage.
        if url.pathExtension.lowercased() == "exe" {
            guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]), data.count >= 2,
                  data[0] == 0x4D, data[1] == 0x5A else {
                throw NSError(domain: "UpdateService", code: -4,
                              userInfo: [NSLocalizedDescriptionKey: "Downloaded file is not a valid Windows executable."])
            }
        }
    }

    static func parseISODate(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        let f2 = ISO8601DateFormatter()
        return f2.date(from: s)
    }
}
