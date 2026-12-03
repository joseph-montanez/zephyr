import Foundation

// MARK: - UpdateState
//
// Persisted update preferences + pending-update state. Deliberately
// separate from UserSettings: `UserSettings.capture()` rebuilds the
// whole struct from live UI state on shutdown, which would clobber
// pending-update fields unless threaded through EngineUIManager.
// Stored as update-state.json next to settings.json.

public struct UpdateState: Codable, Sendable {
    public var channel: UpdateChannel
    public var autoCheckEnabled: Bool
    public var skippedVersion: String?
    public var lastCheckedAt: Date?
    public var eTag: String?
    public var pendingVersion: String?
    public var pendingAssetURL: String?

    public init(channel: UpdateChannel = .stable,
                autoCheckEnabled: Bool = true,
                skippedVersion: String? = nil,
                lastCheckedAt: Date? = nil,
                eTag: String? = nil,
                pendingVersion: String? = nil,
                pendingAssetURL: String? = nil) {
        self.channel = channel
        self.autoCheckEnabled = autoCheckEnabled
        self.skippedVersion = skippedVersion
        self.lastCheckedAt = lastCheckedAt
        self.eTag = eTag
        self.pendingVersion = pendingVersion
        self.pendingAssetURL = pendingAssetURL
    }

    public static var `default`: UpdateState { UpdateState() }

    // MARK: Persistence

    public static func stateURL() -> URL? {
        UserSettings.appSupportDirectory()?.appendingPathComponent("update-state.json")
    }

    public static func load() -> UpdateState {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let url = stateURL(),
              FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let state = try? decoder.decode(UpdateState.self, from: data) else {
            return .default
        }
        return state
    }

    public func save() {
        guard let url = Self.stateURL() else { return }
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(self) else { return }
        try? data.write(to: url, options: .atomic)
    }

    public mutating func clearPending() {
        pendingVersion = nil
        pendingAssetURL = nil
    }
}
