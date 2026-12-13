import Foundation

// MARK: - SemanticVersion

/// 4-part numeric version (MAJOR.MINOR.PATCH.BUILD) matching rcedit/Inno stamping.
/// Nightly builds are 0.0.<run>.0 so they always sort below real releases.
public struct SemanticVersion: Codable, Sendable, Equatable, Comparable, Hashable {
    public var major: Int
    public var minor: Int
    public var patch: Int
    public var build: Int

    public init(major: Int = 0, minor: Int = 0, patch: Int = 0, build: Int = 0) {
        self.major = max(0, major)
        self.minor = max(0, minor)
        self.patch = max(0, patch)
        self.build = max(0, build)
    }

    public init?(string: String) {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
        if trimmed.isEmpty { return nil }
        // Strip any pre-release suffix after '-'.
        let numeric = trimmed.split(separator: "-", maxSplits: 1).first.map(String.init) ?? trimmed
        let rawParts = numeric.split(separator: ".", omittingEmptySubsequences: true)
        if rawParts.isEmpty { return nil }
        var parts: [Int] = []
        for raw in rawParts {
            // Strict: every component must be numeric. "nightly" or other
            // non-version tags return nil (not 0.0.0).
            guard let n = Int(raw), n >= 0 else { return nil }
            parts.append(n)
        }
        var padded = parts
        while padded.count < 4 { padded.append(0) }
        self.init(major: padded[0], minor: padded[1], patch: padded[2], build: padded[3])
    }

    public var displayString: String {
        if build == 0 { return "\(major).\(minor).\(patch)" }
        return "\(major).\(minor).\(patch).\(build)"
    }

    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }
        return lhs.build < rhs.build
    }

    public var isNightly: Bool { major == 0 && minor == 0 && patch == 0 }
}

extension SemanticVersion: CustomStringConvertible {
    public var description: String { displayString }

    public static func + (lhs: SemanticVersion, rhs: SemanticVersion) -> SemanticVersion {
        SemanticVersion(major: lhs.major + rhs.major, minor: lhs.minor + rhs.minor,
                        patch: lhs.patch + rhs.patch, build: lhs.build + rhs.build)
    }
}

// MARK: - AppInfo

/// Runtime version + install-mode identity. Version is read from where
/// each OS already stamps it — PE resource on Windows, bundle plist on
/// macOS — never from a hand-bumped constant.
public enum AppInfo {

    public static var currentVersion: SemanticVersion { detectVersion() }

    public static var currentVersionString: String { currentVersion.displayString }

    /// True for local dev builds (zero version or .build output dir).
    public static var isDevBuild: Bool {
        if ProcessInfo.processInfo.environment["ZEPHYR_DEV"] == "1" { return true }
        let v = currentVersion
        if v == SemanticVersion() { return true }
        if let exe = Bundle.main.executableURL?.path {
            if exe.contains(".build") || exe.contains("Debug") || exe.contains("debug") { return true }
        }
        return false
    }

    /// Architecture of *this* binary (not the host). An emulated x64 on
    /// ARM64 correctly reports x64 so the updater matches its own arch.
    public static var binaryArch: String {
#if arch(arm64)
        return "arm64"
#else
        return "x64"
#endif
    }

    public static func detectVersion() -> SemanticVersion {
        // Explicit override wins (tests, packaging verification, CI).
        if let override = ProcessInfo.processInfo.environment["ZEPHYR_VERSION"],
           let v = SemanticVersion(string: override) {
            return v
        }
        // VERSION sidecar next to the binary is the primary source on
        // Windows + Linux (CI stages it; see build-windows/linux.yml).
        // The PE resource / bundle plist are still stamped for Explorer /
        // Finder and as a secondary signal, but reading PE resources from
        // Swift on Windows requires WinSDK version-info APIs that are not
        // available in this toolchain, so the sidecar is authoritative.
        if let v = sidecarVersion() { return v }
#if os(macOS)
        if let v = macOSBundleVersion() { return v }
#endif
        return SemanticVersion()
    }

    private static func sidecarVersion() -> SemanticVersion? {
        guard let exeDir = Bundle.main.executableURL?.deletingLastPathComponent() else { return nil }
        let sidecar = exeDir.appendingPathComponent("VERSION")
        if let s = try? String(contentsOf: sidecar, encoding: .utf8) {
            return SemanticVersion(string: s)
        }
        return nil
    }

#if os(macOS)
    private static func macOSBundleVersion() -> SemanticVersion? {
        // Walk up from the executable looking for Info.plist (app bundle).
        var dir = Bundle.main.executableURL?.deletingLastPathComponent()
        for _ in 0..<4 {
            guard let d = dir else { break }
            let plist = d.appendingPathComponent("Info.plist")
            if FileManager.default.fileExists(atPath: plist.path),
               let data = try? Data(contentsOf: plist),
               let dict = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
               let s = dict["CFBundleShortVersionString"] as? String,
               let v = SemanticVersion(string: s) {
                return v
            }
            // Contents/MacOS -> Contents -> .app
            dir = dir?.deletingLastPathComponent()
        }
        if let s = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String {
            return SemanticVersion(string: s)
        }
        return nil
    }
#endif


}
