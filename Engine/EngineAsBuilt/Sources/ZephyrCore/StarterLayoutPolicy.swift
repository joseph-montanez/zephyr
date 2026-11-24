import Foundation

// =========================================================================
// MARK: - StarterLayout
// =========================================================================
//
// First-run workspace presets offered by the onboarding popup. The popup
// records the pick in `EngineUIManager.starterLayout` (persisted as a raw
// string in `UserSettings`); the flags and dock arrangement are the source
// of truth afterwards, so later user customization is never overwritten.
//
//   .full — ribbon docked on top, Layers + Properties tabbed on the left,
//           Blocks on the right, radial nav shown.
//   .semi — ribbon docked on top and radial nav shown; side panels hidden.
//   .blank — no ribbon, no side panels, no nav; only file tabs + canvas.
//

public enum StarterLayout: String, Sendable, Equatable, CaseIterable {
    case full
    case semi
    case blank

    public var displayName: String {
        switch self {
        case .full: return "Full"
        case .semi: return "Semi"
        case .blank: return "Blank"
        }
    }

    public var blurb: String {
        switch self {
        case .full:
            return "Ribbon on top, Layers and Properties tabbed on the left, "
                + "Blocks on the right, navigation control shown. "
                + "The best starting point for discovering Zephyr."
        case .semi:
            return "Ribbon and navigation control only. "
                + "A cleaner canvas with commands close at hand."
        case .blank:
            return "Just the drawing area and file tabs. "
                + "Nothing else until you need it."
        }
    }
}

// MARK: - Chrome flags

/// App-global (non-panel) visibility a preset implies. File tabs stay on
/// in every preset; only the ribbon and the radial nav vary.
public struct StarterLayoutChrome: Sendable, Equatable {
    public var ribbonVisible: Bool
    public var radialNavVisible: Bool
    public var fileTabsVisible: Bool

    public init(ribbonVisible: Bool, radialNavVisible: Bool, fileTabsVisible: Bool) {
        self.ribbonVisible = ribbonVisible
        self.radialNavVisible = radialNavVisible
        self.fileTabsVisible = fileTabsVisible
    }
}

// MARK: - Policy

/// Pure preset rules: which chrome shows and what the main window's panel
/// layout becomes. ImGui-free so the mapping is unit-testable — the same
/// convention as StatusBarUIPolicy / PropertiesPanelUIPolicy.
public enum StarterLayoutPolicy {
    public static func visibility(for layout: StarterLayout) -> StarterLayoutChrome {
        switch layout {
        case .full, .semi:
            return StarterLayoutChrome(
                ribbonVisible: true, radialNavVisible: true, fileTabsVisible: true)
        case .blank:
            return StarterLayoutChrome(
                ribbonVisible: false, radialNavVisible: false, fileTabsVisible: true)
        }
    }

    /// Whether a preset turns the background grid on. Full and Semi show
    /// the grid; Blank leaves the current state alone (nil = preserve),
    /// so re-applying Blank never clobbers a deliberate grid choice.
    public static func gridVisible(for layout: StarterLayout) -> Bool? {
        switch layout {
        case .full, .semi:
            return true
        case .blank:
            return nil
        }
    }

    /// The `.main` slot layout a preset implies. Auxiliary panels (Draw
    /// palette, Data Table, Xref, Sheet Set) are explicitly hidden in every
    /// preset so the result is deterministic instead of inheriting prior
    /// state.
    public static func mainPanelLayout(for layout: StarterLayout) -> WindowPanelLayout {
        switch layout {
        case .full:
            return WindowPanelLayout(
                layersPanelVisible: true,
                drawPaletteVisible: false,
                blockPanelVisible: true,
                dataTablePanelVisible: false,
                showPropertiesPanel: true,
                xrefPanelVisible: false,
                sheetSetManagerActive: false)
        case .semi, .blank:
            return WindowPanelLayout()
        }
    }
}

// MARK: - Application

@MainActor
extension EngineUIManager {
    /// Applies a starter preset: global chrome flags plus the main window's
    /// panel layout, and arms the one-shot dock rebuild consumed by
    /// `WorkspaceDockLayout` (`.blank` needs no rebuild — hiding the
    /// windows is enough).
    public func applyStarterLayout(_ layout: StarterLayout) {
        if cleanScreenActive {
            exitCleanScreen()
        }
        let chrome = StarterLayoutPolicy.visibility(for: layout)
        ribbonVisible = chrome.ribbonVisible
        radialNavVisible = chrome.radialNavVisible
        fileTabsVisible = chrome.fileTabsVisible
        panelStore.set(StarterLayoutPolicy.mainPanelLayout(for: layout), for: .main)
        starterLayout = layout
        pendingStarterDockLayout = (layout == .blank) ? nil : layout
    }
}
