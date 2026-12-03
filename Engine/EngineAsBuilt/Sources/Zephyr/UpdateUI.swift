import Foundation
import ImGui
import ZephyrCore

// MARK: - UpdateUI
//
// Renders the update banner + modal from UpdateStore.shared. Must be
// called once per frame from AppUI.render, but ONLY in the main
// window (floats render the same AppUI per window — gating prevents
// duplicate modals).
//
// ImGui Swift bindings in this repo: igBegin/igEnd, igButton,
// ImGuiTextV / ImGuiTextWrappedV, ImGuiSetNextWindowPos/Size,
// ImGuiSpacing, igSameLine.

@MainActor
enum UpdateUI {

    static func render(engine: PhrostEngine) {
        if engine.ui.isFloatFrame { return }
        let store = UpdateStore.shared
        renderBanner(engine: engine)
        if store.isModalVisible { renderModal(engine: engine) }
    }

    // MARK: Banner (top of tab bar, dismissible)

    private static func renderBanner(engine: PhrostEngine) {
        guard case .available(let info) = UpdateStore.shared.phase else { return }
        var open: Bool = true
        ImGuiSetNextWindowPos(ImVec2(x: 16, y: 80), Int32(ImGuiCond_Always.rawValue), ImVec2(x: 0, y: 0))
        ImGuiSetNextWindowSize(ImVec2(x: 420, y: 0), Int32(ImGuiCond_Always.rawValue))
        if igBegin("Update available", &open, Int32(ImGuiWindowFlags_AlwaysAutoResize.rawValue)) {
            ImGuiTextV("Zephyr \(info.versionString) is available.")
            ImGuiTextV("You have \(AppInfo.currentVersionString).")
            if igButton("View update", ImVec2(x: 0, y: 0)) {
                UpdateStore.shared.isModalVisible = true
            }
            igSameLine(0, 8)
            if igButton("Later", ImVec2(x: 0, y: 0)) {
                UpdateStore.shared.isModalVisible = false
            }
        }
        igEnd()
        if !open { UpdateStore.shared.dismiss() }
        _ = engine
    }

    // MARK: Modal

    private static func renderModal(engine: PhrostEngine) {
        let store = UpdateStore.shared
        var open: Bool = true
        ImGuiSetNextWindowSize(ImVec2(x: 520, y: 0), Int32(ImGuiCond_Always.rawValue))
        ImGuiSetNextWindowPos(ImVec2(x: 0, y: 0), Int32(ImGuiCond_Always.rawValue), ImVec2(x: 0.5, y: 0.35))
        let flags = Int32(ImGuiWindowFlags_NoCollapse.rawValue)
        if !igBegin("Check for Updates", &open, flags) {
            igEnd()
            if !open { store.dismiss() }
            return
        }
        switch store.phase {
        case .idle:
            renderIdle(engine: engine)
        case .checking:
            ImGuiTextV("Checking for updates…")
            ImGuiTextV("\(UpdateState.load().channel.displayName) channel")
        case .upToDate:
            ImGuiTextV("You're up to date.")
            ImGuiTextV("\(AppInfo.currentVersionString)  •  \(UpdateState.load().channel.displayName) (checked just now)")
            if igButton("Close", ImVec2(x: 0, y: 0)) { store.dismiss() }
        case .available(let info):
            renderAvailable(info: info, engine: engine)
        case .downloading(let info, let progress):
            renderDownloading(info: info, progress: progress)
        case .downloaded(let info, _):
            renderDownloaded(info: info, engine: engine)
        case .installing:
            ImGuiTextV("Installing… Zephyr will restart.")
            ImGuiTextV("Do not close this window.")
        case .failed(let message):
            ImGuiTextWrappedV(message)
            if igButton("Retry check", ImVec2(x: 0, y: 0)) { store.requestManualCheck() }
            igSameLine(0, 8)
            if igButton("Close", ImVec2(x: 0, y: 0)) { store.dismiss() }
        case .externalInstall(let command, let message):
            ImGuiTextWrappedV(message)
            ImGuiTextV("Run: \(command)")
            if igButton("Close", ImVec2(x: 0, y: 0)) { store.dismiss() }
        case .devUnavailable:
            ImGuiTextWrappedV("Update checks aren't available in dev builds.")
            if igButton("Close", ImVec2(x: 0, y: 0)) { store.dismiss() }
        }
        igEnd()
        if !open { store.dismiss() }
    }

    private static func renderIdle(engine: PhrostEngine) {
        ImGuiTextV("No update pending.")
        if igButton("Check now", ImVec2(x: 0, y: 0)) { UpdateStore.shared.requestManualCheck() }
        igSameLine(0, 8)
        if igButton("Close", ImVec2(x: 0, y: 0)) { UpdateStore.shared.dismiss() }
        _ = engine
    }

    private static func renderAvailable(info: UpdateInfo, engine: PhrostEngine) {
        let store = UpdateStore.shared
        ImGuiTextV("Version \(info.versionString) is available.")
        ImGuiTextV("You have \(AppInfo.currentVersionString)  •  \(info.channel.displayName) channel")
        if info.isSkipped { ImGuiTextV("Previously skipped — showing again because you checked manually.") }
        if let notes = info.releaseNotes, !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            ImGuiSpacing()
            ImGuiTextV("Release notes:")
            let trimmed = Array(notes.components(separatedBy: "\n").prefix(12)).joined(separator: "\n")
            ImGuiTextWrappedV(trimmed)
        }
        ImGuiSpacing()
        let state = UpdateState.load()
        if ImGuiRadioButton("Stable", state.channel == .stable) { store.setChannel(.stable) }
        igSameLine(0, 8)
        if ImGuiRadioButton("Nightly", state.channel == .nightly) { store.setChannel(.nightly) }

        let blocker = UpdateStore.installBlocker(engine: engine)
        if let blocker { ImGuiTextWrappedV(blocker) }

        if igButton("Download update", ImVec2(x: 0, y: 0)) { store.startDownload() }
        igSameLine(0, 8)
        if igButton("Skip this version", ImVec2(x: 0, y: 0)) { store.skipCurrentVersion() }
        igSameLine(0, 8)
        if igButton("Close", ImVec2(x: 0, y: 0)) { store.dismiss() }
    }

    private static func renderDownloading(info: UpdateInfo, progress: UpdateProgress) {
        ImGuiTextV("Downloading \(info.asset.name)…")
        if let frac = progress.fraction {
            ImGuiTextV(String(format: "%.0f%% — %lld KB / \(formatMB(progress.totalBytes))",
                              frac * 100, progress.bytesDownloaded / 1024))
        } else {
            ImGuiTextV("Downloaded \(progress.bytesDownloaded) bytes…")
        }
        ImGuiTextV("Verifying checksum after download.")
        if igButton("Cancel", ImVec2(x: 0, y: 0)) {
            UpdateStore.shared.dismiss()
        }
    }

    private static func renderDownloaded(info: UpdateInfo, engine: PhrostEngine) {
        let store = UpdateStore.shared
        ImGuiTextV("Version \(info.versionString) downloaded and verified.")
        ImGuiTextV("\(info.asset.name)  •  \(formatMB(info.asset.sizeBytes))")
        ImGuiTextWrappedV("Installing quits Zephyr and restarts it with the new version.")
        let blocker = UpdateStore.installBlocker(engine: engine)
        if let blocker { ImGuiTextWrappedV(blocker) }
        if igButton("Install now", ImVec2(x: 0, y: 0)) {
            if UpdateStore.installBlocker(engine: engine) == nil {
                store.startInstall(engine: engine)
            }
        }
        igSameLine(0, 8)
        if igButton("Later", ImVec2(x: 0, y: 0)) {
            store.isModalVisible = false
        }
    }

    private static func formatMB(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "unknown size" }
        return String(format: "%.1f MB", Double(bytes) / 1_048_576.0)
    }
}
