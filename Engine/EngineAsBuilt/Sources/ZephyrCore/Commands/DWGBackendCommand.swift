import Foundation
import SwiftSDL

/// DWGBACKEND: switch DWG I/O between the ODA FileConverter and the
/// built-in native codec, then reload the active DWG tab from disk so
/// the two readers can be A/B compared on the spot. Mirrors
/// AutoContrastCommand's prompt/toggle shape.
@MainActor
public final class DWGBackendCommand: FeatureCommand {

    public init() {}

    public func start(engine: PhrostEngine, processor: CADCommandProcessor) {
        processor.commandPrompt = Self.promptText()
        processor.commandLineActive = true
        processor.commandBuffer = ""
    }

    public func cancel(engine: PhrostEngine, processor: CADCommandProcessor) {
        processor.commandPrompt = nil
    }

    public func handleMouseClick(
        worldX: Double, worldY: Double,
        engine: PhrostEngine, processor: CADCommandProcessor
    ) -> CommandResult { .handled }

    public func handleMouseMotion(
        worldX: Double, worldY: Double,
        engine: PhrostEngine, processor: CADCommandProcessor
    ) {}

    public func renderOverlay(cam: CameraTransform, engine: PhrostEngine) {}

    public func handleKeyDown(
        scancode: SDL_Scancode,
        engine: PhrostEngine, processor: CADCommandProcessor
    ) -> CommandResult {
        if scancode == SDL_SCANCODE_RETURN || scancode == SDL_SCANCODE_KP_ENTER {
            Self.apply(Self.toggled(), engine: engine)
            processor.commandPrompt = nil
            return .finished
        }
        if scancode == SDL_SCANCODE_ESCAPE {
            processor.commandPrompt = nil
            return .finished
        }
        return .continue
    }

    public func handleCommandText(
        _ text: String,
        engine: PhrostEngine, processor: CADCommandProcessor
    ) -> CommandResult {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if trimmed.isEmpty || trimmed == "TOGGLE" {
            Self.apply(Self.toggled(), engine: engine)
            return .finished
        }
        if trimmed == "ODA" {
            Self.apply(.oda, engine: engine)
            return .finished
        } else if trimmed == "NATIVE" {
            Self.apply(.native, engine: engine)
            return .finished
        } else {
            processor.commandPrompt = "Invalid option. \(Self.promptText())"
            processor.commandLineActive = true
            processor.commandBuffer = ""
            return .handled
        }
    }

    public func commandTextOptions(for input: String) -> [FeatureCommandTextOption] {
        [
            .init(value: "ODA", title: "ODA", description: "DWG via the ODA FileConverter (external tool)"),
            .init(value: "NATIVE", title: "Native", description: "DWG via the built-in native codec")
        ].filter { $0.matches(input) }
    }

    public func activeOptionValues(engine: PhrostEngine) -> Set<String> {
        [DWGBackend.current == .oda ? "ODA" : "NATIVE"]
    }

    // MARK: - Shared apply (feature command + direct command-line parse)

    static func toggled() -> DWGBackend {
        DWGBackend.current == .oda ? .native : .oda
    }

    static func promptText() -> String {
        "Enter DWG backend [ODA/Native] <\(DWGBackend.current.displayName)>:"
    }

    /// Set the backend and, when the active tab is a DWG file, reload
    /// it in place so the new reader's result is on screen at once.
    /// Reload refusals (unsaved edits etc.) are reported, not hidden.
    static func apply(_ backend: DWGBackend, engine: PhrostEngine) {
        if let pinned = DWGBackend.environmentOverride {
            print("[CAD] DWG backend is pinned to \(pinned.displayName) by ZEPHYR_DWG_BACKEND; unset it to toggle in-app.")
            return
        }
        DWGBackend.current = backend
        print("[CAD] DWG backend: \(backend.displayName)")

        let tabManager = engine.tabManager
        guard let url = tabManager.activeFileURL,
              url.pathExtension.lowercased() == "dwg" else {
            print("[CAD] Applies to the next DWG open/save.")
            return
        }
        switch tabManager.reloadActiveTabFromDisk() {
        case .started(let fileName):
            print("[CAD] Reloading \(fileName) with the \(backend.displayName) backend…")
        case .noFile:
            print("[CAD] Applies to the next DWG open/save.")
        case .unsavedChanges:
            print("[CAD] Active drawing has unsaved changes — not reloaded. Save or discard, then toggle again.")
        case .alreadyLoading:
            print("[CAD] A load is already in progress — backend applies to the next DWG open/save.")
        case .blockEditorActive:
            print("[CAD] Block editor is active — not reloaded. Finish block editing, then toggle again.")
        }
    }
}
