import Foundation

// MARK: - UpdateChannel

public enum UpdateChannel: String, Codable, Sendable, CaseIterable {
    case stable
    case nightly

    public var displayName: String {
        switch self {
        case .stable: return "Stable"
        case .nightly: return "Nightly"
        }
    }
}

// MARK: - InstallMode

/// How this copy of Zephyr was installed. Drives which release asset
/// the updater downloads and how it installs. Detected at runtime —
/// a portable copy on a machine that also has the installed copy is
/// still portable (exe-dir vs registry InstallLocation comparison).
public enum InstallMode: String, Sendable, Equatable {
    case windowsInstalled
    case windowsPortable
    case macBundle
    case linuxPortable
    case linuxAppImage
    case linuxFlatpak
    case linuxSnap
    case dev

    public var isSelfUpdating: Bool {
        switch self {
        case .windowsInstalled, .windowsPortable, .macBundle, .linuxPortable:
            return true
        case .linuxAppImage, .linuxFlatpak, .linuxSnap, .dev:
            return false
        }
    }

    /// Manual command shown instead of a download button.
    public var externalUpdateCommand: String? {
        switch self {
        case .linuxFlatpak: return "flatpak update com.zephyr.cad"
        case .linuxSnap: return "snap refresh zephyr"
        case .linuxAppImage: return "Download the new AppImage and replace this file"
        default: return nil
        }
    }
}

public enum InstallModeDetector {

    public static func detect() -> InstallMode {
        if AppInfo.isDevBuild {
            // Dev builds have no stable install identity; never auto-update.
            // A packaged build with version 0.0.x is nightly, not dev — the
            // .build-path check in isDevBuild is the real signal. Keep dev
            // last so real nightlies still detect as portable/installed.
            // Only treat as dev when explicitly flagged.
            if ProcessInfo.processInfo.environment["ZEPHYR_DEV"] == "1" { return .dev }
            if Bundle.main.executableURL?.path.contains(".build") == true { return .dev }
        }
        let env = ProcessInfo.processInfo.environment
        if FileManager.default.fileExists(atPath: "/.flatpak-info") { return .linuxFlatpak }
        if env["SNAP"] != nil { return .linuxSnap }
        if env["APPIMAGE"] != nil { return .linuxAppImage }
#if os(Windows)
        return windowsMode()
#elseif os(macOS)
        return .macBundle
#else
        return .linuxPortable
#endif
    }

#if os(Windows)
    private static func windowsMode() -> InstallMode {
        // Installed iff the shared Inno AppId's InstallLocation equals the
        // running exe's directory. Registry access failure => portable
        // (safe default: never run a privileged installer from portable).
        // Uses `reg query` via Process so no Win32 registry imports are
        // needed (Swift/WINSDK surface for HKEY_* is unavailable).
        guard let installLocation = windowsInstalledLocation(),
              let exeDir = Bundle.main.executableURL?.deletingLastPathComponent().path else {
            return .windowsPortable
        }
        let normalize = { (s: String) in s.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "\\/ ")) }
        return normalize(installLocation) == normalize(exeDir) ? .windowsInstalled : .windowsPortable
    }

    private static func windowsInstalledLocation() -> String? {
        let process = Process()
        let windir = ProcessInfo.processInfo.environment["WINDIR"] ?? "C:\\Windows"
        let regExe = windir.trimmingCharacters(in: CharacterSet(charactersIn: "\\/")) + "\\System32\\reg.exe"
        // Prefer System32 reg.exe; fall back to PATH lookup.
        if FileManager.default.fileExists(atPath: regExe) {
            process.executableURL = URL(fileURLWithPath: regExe)
        } else {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["reg", "query"]
            // Fall through to args below only in PATH mode; handled by caller variant.
            process.arguments = nil
            process.executableURL = URL(fileURLWithPath: windir + "\\System32\\reg.exe")
        }
        process.arguments = [
            "query", "HKLM\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\{598E20D1-3D26-4435-9012-DF1C69A3D68C}",
            "/v", "InstallLocation",
        ]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.contains("InstallLocation") {
                // Format: InstallLocation    REG_SZ    C:\Program Files\Zephyr
                let parts = trimmed.split(separator: "\t", omittingEmptySubsequences: true).map { $0.trimmingCharacters(in: .whitespaces) }
                if let last = parts.last, !last.isEmpty, last != "REG_SZ" {
                    return last
                }
            }
        }
        return nil
    }
#endif
}

// MARK: - Release models (GitHub API)

public struct GitHubRelease: Codable, Sendable {
    public var tagName: String
    public var name: String?
    public var body: String?
    public var draft: Bool
    public var prerelease: Bool
    public var publishedAt: String?
    public var htmlUrl: String?
    public var assets: [GitHubAsset]

    public init(tagName: String, name: String? = nil, body: String? = nil,
                draft: Bool = false, prerelease: Bool = false,
                publishedAt: String? = nil, htmlUrl: String? = nil,
                assets: [GitHubAsset] = []) {
        self.tagName = tagName; self.name = name; self.body = body
        self.draft = draft; self.prerelease = prerelease
        self.publishedAt = publishedAt; self.htmlUrl = htmlUrl; self.assets = assets
    }

    private enum CodingKeys: String, CodingKey {
        case tagName = "tag_name", name, body, draft, prerelease
        case publishedAt = "published_at", htmlUrl = "html_url", assets
    }
}

public struct GitHubAsset: Codable, Sendable {
    public var name: String
    public var browserDownloadUrl: String
    public var sizeBytes: Int64
    public var digest: String?

    public init(name: String, browserDownloadUrl: String, sizeBytes: Int64 = 0, digest: String? = nil) {
        self.name = name; self.browserDownloadUrl = browserDownloadUrl
        self.sizeBytes = sizeBytes; self.digest = digest
    }

    private enum CodingKeys: String, CodingKey {
        case name
        case browserDownloadUrl = "browser_download_url"
        case sizeBytes = "size"
        case digest
    }

    /// Lower-cased hex digest without the "sha256:" prefix, if present.
    public var expectedSHA256: String? {
        guard let d = digest?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !d.isEmpty else { return nil }
        return d.hasPrefix("sha256:") ? String(d.dropFirst(7)) : d
    }
}

// MARK: - Check result

public struct UpdateInfo: Sendable {
    public var version: SemanticVersion
    public var versionString: String
    public var tagName: String
    public var releaseNotes: String?
    public var publishedAt: Date?
    public var asset: GitHubAsset
    public var channel: UpdateChannel
    public var isSkipped: Bool

    public init(version: SemanticVersion, versionString: String, tagName: String,
                releaseNotes: String?, publishedAt: Date?, asset: GitHubAsset,
                channel: UpdateChannel, isSkipped: Bool = false) {
        self.version = version; self.versionString = versionString; self.tagName = tagName
        self.releaseNotes = releaseNotes; self.publishedAt = publishedAt
        self.asset = asset; self.channel = channel; self.isSkipped = isSkipped
    }
}

public enum UpdateCheckError: Error, Sendable, Equatable {
    case offline
    case rateLimited
    case upToDate
    case noAssetForPlatform
    case devBuildUnavailable
    case badResponse(String)
}
