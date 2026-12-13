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

    public static var current: DWGBackend {
        get {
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
