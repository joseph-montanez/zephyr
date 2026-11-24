import Foundation
import ImGui
import ZephyrCore

// =========================================================================
// MARK: - WorkspaceDockLayout
// =========================================================================
//
// One-shot ImGui DockBuilder pass that realizes a starter preset's panel
// arrangement inside the main window's dockspace. Armed by
// `EngineUIManager.applyStarterLayout(_:)` via `pendingStarterDockLayout`
// and consumed here on the next main-window frame, right after the
// dockspace is submitted.
//
//   .full — top split for the ribbon, left split shared by Layers and
//           Properties (one node, so ImGui renders them as tabs), right
//           split for Blocks, canvas in the passthrough center.
//   .semi — top split for the ribbon only.
//   .blank — no rebuild; hiding the windows is enough.
//
// The pending marker clears only after a successful build. When the
// dockspace root has no size yet (first frame before layout), the pass
// retries next frame instead of tripping ImGui's zero-sized-node assert —
// the same guard `RibbonUI.updateDockedNodeSize` uses. User-dragged
// splitters are never fought: the builder runs exactly once per apply.
//
@MainActor
enum WorkspaceDockLayout {

    /// Exact window names as submitted to `igBegin`, so the builder docks
    /// the right windows (the part after `##` is the ImGui ID).
    static let ribbonWindowName = "Ribbon"
    static let layersWindowName = "Layers##LayersPanel"
    static let propertiesWindowName = "Properties##PropsPanel"
    static let blocksWindowName = "Blocks##BlockPanel"

    /// Runs the pending rebuild when one is armed. No-op otherwise.
    static func applyIfPending(
        engine: PhrostEngine, dockID: ImGuiID, width: Float, height: Float
    ) {
        guard let layout = engine.ui.pendingStarterDockLayout else { return }
        guard dockID != 0 else { return }
        guard let root = ImGuiDockBuilderGetNode(dockID) else { return }
        let rect = ImGuiDockNodeRect(root)
        guard rect.Max.x - rect.Min.x > 1,
              rect.Max.y - rect.Min.y > 1
        else { return }

        ImGuiDockBuilderRemoveNode(dockID)
        // Re-flag the node as a dockspace. The DockSpace flag (1 << 10) is
        // private with no Swift binding; the raw bit is what the builder
        // needs to keep treating this node as a dockspace.
        _ = ImGuiDockBuilderAddNode(dockID, 1 << 10)
        ImGuiDockBuilderSetNodeSize(
            dockID, ImVec2(x: max(width, 1), y: max(height, 1)))

        // Top split first: the returned id is the ribbon node, `center`
        // is rewritten to the remainder. The ribbon's own sizing logic
        // corrects the split to its fitted height on the following frames.
        var center: ImGuiID = dockID
        let top = ImGuiDockBuilderSplitNode(
            center, ImGuiDir_Up, 0.18, nil, &center)

        if layout == .full {
            let left = ImGuiDockBuilderSplitNode(
                center, ImGuiDir_Left, 0.20, nil, &center)
            let right = ImGuiDockBuilderSplitNode(
                center, ImGuiDir_Right, 0.25, nil, &center)
            ImGuiDockBuilderDockWindow(layersWindowName, left)
            ImGuiDockBuilderDockWindow(propertiesWindowName, left)
            ImGuiDockBuilderDockWindow(blocksWindowName, right)
        }
        ImGuiDockBuilderDockWindow(ribbonWindowName, top)
        ImGuiDockBuilderFinish(dockID)

        engine.ui.pendingStarterDockLayout = nil
    }
}
