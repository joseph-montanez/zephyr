import Foundation

// =========================================================================
// MARK: - DWGBackend
//
// Single decision point for DWG I/O: built-in native codec vs. ODA
// FileConverter CLI. Every DWG read/write path goes through DWGFileIO,
// which consults this setting; no call site references ODADWGConverter
// directly (except the first-run setup availability check).
//
// Default is ODA until native-codec parity gates pass. Persisted in
// UserDefaults (like DXFVersion.preferredExport), not settings.json.
// =========================================================================

public enum DWGBackend: String, Sendable, CaseIterable {
    /// DWG via the ODA FileConverter CLI (external tool, status quo).
    case oda
    /// Built-in pure-Swift DWG codec ported from acadrust (no external tool).
    case native

    private static let defaultsKey = "Zephyr.DWGBackend"

    /// Environment override for manual testing. The in-app toggle is
    /// the DWGBACKEND command; this variable still pins the backend
    /// for the whole process when set (UserDefaults.standard does not
    /// persist across process launches with corelibs Foundation on
    /// Windows, so the pin is also the durable way to test native):
    ///   $env:ZEPHYR_DWG_BACKEND = 'native'   (or 'oda')
    private static let environmentKey = "ZEPHYR_DWG_BACKEND"

    /// The backend pinned by `ZEPHYR_DWG_BACKEND`, when set and valid.
    /// While pinned, writes to `current` have no effect — the toggle
    /// command surfaces this instead of silently doing nothing.
    public static var environmentOverride: DWGBackend? {
        guard let raw = ProcessInfo.processInfo.environment[environmentKey] else {
            return nil
        }
        return DWGBackend(rawValue: raw.lowercased())
    }

    public static var current: DWGBackend {
        get {
            if let backend = environmentOverride {
                return backend
            }
            guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
                  let backend = DWGBackend(rawValue: raw) else {
                return .oda
            }
            return backend
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey)
        }
    }

    public static var useNative: Bool { current == .native }

    public var displayName: String {
        switch self {
        case .oda: return "ODA FileConverter"
        case .native: return "Built-in (native)"
        }
    }
}
