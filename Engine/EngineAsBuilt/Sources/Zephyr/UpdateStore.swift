import Foundation
import ZephyrCore

// MARK: - UpdateStore
//
// MainActor singleton bridging UpdateService to the ImGui UI. Owns the
// check/download/install state machine. The CHECKUPDATE command and
// the ribbon menu both funnel through here.
//
// Install ordering (Windows installed): elevate the installer FIRST,
// confirm it started, THEN quit — if the user cancels UAC after the
// app already exited, nothing would relaunch them.

@MainActor
final class UpdateStore {

    static let shared = UpdateStore()

    enum Phase {
        case idle
        case checking
        case upToDate
        case available(UpdateInfo)
        case downloading(UpdateInfo, UpdateProgress)
        case downloaded(UpdateInfo, URL)
        case installing
        case failed(String)
        case externalInstall(command: String, message: String)
        case devUnavailable
    }

    private(set) var phase: Phase = .idle
    private(set) var lastErrorMessage: String?
    /// Set when a manual check found the app current — the modal shows
    /// this instead of staying silent (background checks never do).
    private(set) var manualUpToDateAt: Date?

    /// Shown in the main window only (floats render the same AppUI).
    var isModalVisible: Bool = false
    /// Human-readable status for the command-line echo / banner.
    var statusLine: String = ""

    private var service = UpdateService()
    private var checkTask: Task<Void, Never>?

    /// Original launch args preserved across update-relaunch (notably
    /// --mcp-port). Captured at startup by EngineAsBuiltApp.
    var originalArguments: [String] = []

    private init() {}

    // MARK: Checks

    func startupCheck() {
        guard !UpdateState.load().autoCheckEnabled else {
            maybeBackgroundCheck()
            return
        }
        maybeBackgroundCheck()
    }

    private func maybeBackgroundCheck() {
        if let last = UpdateState.load().lastCheckedAt {
            if Date().timeIntervalSince(last) < 24 * 60 * 60 { return }
        }
        Task { await runCheck(channel: UpdateState.load().channel, force: false, manual: false) }
    }

    func requestManualCheck() {
        isModalVisible = true
        Task { await runCheck(channel: UpdateState.load().channel, force: true, manual: true) }
    }

    func runCheck(channel: UpdateChannel, force: Bool, manual: Bool) async {
        // Re-entering while a check/download runs reopens the modal
        // instead of starting a duplicate.
        if case .checking = phase { isModalVisible = true; return }
        if case .downloading = phase { isModalVisible = true; return }
        phase = .checking
        statusLine = "Checking for updates…"
        let mode = InstallModeDetector.detect()
        if mode == .dev {
            phase = .devUnavailable
            statusLine = "Update checks are not available in dev builds."
            return
        }
        do {
            let info = try await service.check(
                channel: channel,
                currentVersion: AppInfo.currentVersion,
                installMode: mode,
                force: force
            )
            var state = UpdateState.load()
            state.lastCheckedAt = Date()
            state.save()
            if info.isSkipped {
                // Background check: stay silent. Manual check: show marked.
                if manual {
                    phase = .available(info)
                    statusLine = "Version \(info.versionString) is available (previously skipped)."
                } else {
                    phase = .idle
                    statusLine = ""
                }
            } else {
                phase = .available(info)
                statusLine = "Version \(info.versionString) available."
                if !manual { isModalVisible = true }
            }
        } catch let e as UpdateCheckError {
            var state = UpdateState.load()
            state.lastCheckedAt = Date()
            state.save()
            switch e {
            case .upToDate:
                if manual {
                    phase = .upToDate
                    manualUpToDateAt = Date()
                    statusLine = "You're up to date — \(AppInfo.currentVersionString) (\(channel.displayName)), checked just now."
                } else {
                    phase = .idle
                    statusLine = ""
                }
            case .devBuildUnavailable:
                phase = .devUnavailable
                statusLine = "Update checks are not available in dev builds."
            case .noAssetForPlatform:
                phase = .failed("No downloadable update for this install type (\(mode.rawValue)).")
                if manual { isModalVisible = true }
                statusLine = "No update available for this installation."
            case .rateLimited:
                phase = manual ? .failed("GitHub is rate-limiting update checks. Try again later.") : .idle
                if manual { isModalVisible = true }
                statusLine = "Update check rate-limited; will retry later."
            case .offline:
                phase = manual ? .failed("You're offline — cannot check for updates.") : .idle
                if manual { isModalVisible = true }
                statusLine = "Offline — update check failed."
            case .badResponse(let msg):
                phase = .failed(msg)
                if manual { isModalVisible = true }
                statusLine = msg
            }
        } catch {
            phase = manual ? .failed("Update check failed: \(error.localizedDescription)") : .idle
            if manual { isModalVisible = true }
            statusLine = "Update check failed."
        }
    }

    // MARK: User actions

    func dismiss() {
        isModalVisible = false
        // Keep available state so the banner persists until dismissed explicitly.
        if case .upToDate = phase { phase = .idle }
        if case .failed = phase { phase = .idle }
    }

    func skipCurrentVersion() {
        guard case .available(let info) = phase else { return }
        var state = UpdateState.load()
        state.skippedVersion = info.tagName
        state.save()
        phase = .idle
        isModalVisible = false
        statusLine = "Skipped version \(info.versionString)."
    }

    func setChannel(_ channel: UpdateChannel) {
        var state = UpdateState.load()
        state.channel = channel
        state.save()
        // Re-check on the new channel.
        Task { await runCheck(channel: channel, force: true, manual: true) }
    }

    // MARK: Download

    func startDownload() {
        guard case .available(let info) = phase else { return }
        guard let url = URL(string: info.asset.browserDownloadUrl) else {
            phase = .failed("Invalid download URL for \(info.asset.name).")
            isModalVisible = true
            return
        }
        phase = .downloading(info, UpdateProgress(bytesDownloaded: 0, totalBytes: info.asset.sizeBytes))
        isModalVisible = true
        statusLine = "Downloading \(info.asset.name)…"
        Task {
            do {
                let file = try await UpdateDownloader.download(
                    from: url,
                    filename: info.asset.name,
                    totalBytes: info.asset.sizeBytes
                ) { [weak self] progress in
                    Task { @MainActor in
                        if case .downloading(let inf, _) = self?.phase {
                            self?.phase = .downloading(inf, progress)
                        }
                    }
                }
                // Verify before offering install.
                try await Task.detached {
                    try UpdateService.verify(fileAt: file,
                                             expectedSize: info.asset.sizeBytes > 0 ? info.asset.sizeBytes : nil,
                                             expectedSHA256: info.asset.expectedSHA256)
                }.value
                var state = UpdateState.load()
                state.pendingVersion = info.tagName
                state.pendingAssetURL = file.path
                state.save()
                phase = .downloaded(info, file)
                statusLine = "Download verified — ready to install."
            } catch {
                phase = .failed("Download failed: \(error.localizedDescription)")
                isModalVisible = true
                statusLine = "Download failed."
            }
        }
    }

    // MARK: Install

    /// Blocking-until-quit: caller must have ensured no dirty tabs and
    /// no in-flight save/load (checked in UpdateUI before calling).
    /// After a successful spawn, the engine is asked to stop; the
    /// installer/helper relaunches Zephyr.
    func startInstall(engine: PhrostEngine) {
        guard case .downloaded(let info, let file) = phase else { return }
        let mode = InstallModeDetector.detect()
        if !mode.isSelfUpdating {
            if let cmd = mode.externalUpdateCommand {
                phase = .externalInstall(command: cmd, message: "This install type updates via your package manager.")
                isModalVisible = true
            } else {
                phase = .devUnavailable
            }
            return
        }
        phase = .installing
        statusLine = "Installing \(info.versionString)…"
        do {
            switch mode {
            case .windowsInstalled:
                // Re-verify immediately before elevating (TOCTOU).
                try UpdateService.verify(fileAt: file,
                                         expectedSize: info.asset.sizeBytes > 0 ? info.asset.sizeBytes : nil,
                                         expectedSHA256: info.asset.expectedSHA256)
                let args = "/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP- /LAUNCH"
                let started = ElevatedLauncher.launch(path: file.path, arguments: args)
                guard started else {
                    phase = .failed("Could not start the installer (elevation cancelled or failed).")
                    isModalVisible = true
                    return
                }
                // Installer confirmed started — safe to quit now.
                engine.requestStop()
            case .windowsPortable, .linuxPortable, .macBundle:
                PortableApplier.applyAndRelaunch(downloadedFile: file, info: info,
                                                 originalArguments: originalArguments) { [weak self] launched, msg in
                    Task { @MainActor in
                        if launched {
                            engine.requestStop()
                        } else {
                            self?.phase = .failed(msg ?? "Could not launch the updater helper.")
                            self?.isModalVisible = true
                        }
                    }
                }
            default:
                phase = .devUnavailable
            }
        } catch {
            phase = .failed("Pre-install verification failed: \(error.localizedDescription)")
            isModalVisible = true
        }
    }

    /// True when install must be blocked: any dirty tab, or any in-flight
    /// save/load/conversion.
    static func installBlocker(engine: PhrostEngine) -> String? {
        if engine.tabManager.tabs.contains(where: { $0.hasUnsavedChanges }) {
            return "Save or discard changes in all documents before installing."
        }
        if !engine.tabManager.saveStateByTabID.isEmpty || !engine.tabManager.loadStateByTabID.isEmpty {
            return "Wait for background save/load to finish before installing."
        }
        return nil
    }
}
