// Sources/ZephyrCore/Commands/GroupCommand.swift
import Foundation
import CSDL3
import ImGui
import SwiftSDL

/// GROUP / UNGROUP, Phase 2.2f: named selection groups over
/// `CADDocument.groups` (`CADGroup`).
///
/// GROUP takes the pre-selection (or a click-pick loop when empty), then
/// asks for a name defaulting to the next LT-style anonymous `*A<n>` name,
/// and creates the group with one undo entry.
///
/// UNGROUP follows AutoCAD's prompts and pick semantics:
///   - `Select group or [Name]:` — picking an object resolves through
///     ordinary group selection (`CADDocument.ungroupCandidates`:
///     PICKSTYLE bit 0 on and the group selectable), so a member of an
///     unselectable group, or any member while PICKSTYLE is 0, does not
///     dissolve by pick. One resolved group dissolves immediately.
///     A pre-selected resolved group dissolves at once (noun/verb).
///   - More than one resolved group pauses at
///     `Object is a member of more than one group … [Accept/Next]:`,
///     highlighting one candidate at a time (outermost first);
///     Accept/Enter dissolves only the highlighted group.
///   - `ALL` asks `Explode <n> groups? [Yes/No]:` and dissolves every
///     group as one undo entry.
///   - `Name`/`N` asks `Enter group name or [?]:`; `?` lists groups in
///     the command history, a name (any case) dissolves that group.
/// Dissolving never touches member entities — only the group entry goes.
@MainActor
public final class GroupCommand: FeatureCommand {

    public enum Mode {
        case group
        case ungroup
    }

    // MARK: - Keyword resolvers (pure, headless-testable)

    public enum PickToken: Equatable {
        case all
        case name
        case empty
        case unknown(String)
    }

    public enum NameToken: Equatable {
        case list
        case empty
        case named(String)
    }

    public enum ResolveToken: Equatable {
        case accept
        case next
        case unknown
    }

    public enum ConfirmToken: Equatable {
        case yes
        case no
        case invalid
    }

    public static func resolvePickToken(_ text: String) -> PickToken {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch trimmed.uppercased() {
        case "": return .empty
        case "ALL": return .all
        case "N", "NAME": return .name
        default: return .unknown(trimmed)
        }
    }

    public static func resolveNameToken(_ text: String) -> NameToken {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "?" { return .list }
        if trimmed.isEmpty { return .empty }
        return .named(trimmed)
    }

    public static func resolveResolveToken(_ text: String) -> ResolveToken {
        switch text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() {
        case "", "A", "ACCEPT": return .accept
        case "N", "NEXT": return .next
        default: return .unknown
        }
    }

    public static func resolveConfirmToken(_ text: String) -> ConfirmToken {
        switch text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() {
        case "Y", "YES": return .yes
        case "N", "NO": return .no
        default: return .invalid
        }
    }

    // MARK: - State

    private enum Phase {
        case pick
        case name
        case ungroupPick
        case ungroupName
        case ungroupResolve(candidates: [CADGroup], index: Int)
        case confirmAll
    }

    private let mode: Mode
    private var phase: Phase = .pick
    private var pendingName = ""
    /// Selection replaced by Accept/Next candidate highlighting; nil
    /// outside the resolve phase. Restored (idempotently) in `cancel`,
    /// which the processor calls on every finish.
    private var savedSelection: Set<UUID>?

    public init(mode: Mode) {
        self.mode = mode
    }

    public var isSnappingEnabled: Bool { false }

    public func start(engine: PhrostEngine, processor: CADCommandProcessor) {
        processor.promptInputKind = .token
        switch mode {
        case .group:
            if !engine.cadSelection.selectedHandles.isEmpty {
                advance(engine: engine, processor: processor)
            } else {
                phase = .pick
                processor.commandPrompt = "Select objects for group, then press Enter:"
            }
        case .ungroup:
            phase = .ungroupPick
            // Noun/verb: a pre-selected handle that resolves to a
            // selectable group dissolves it (or opens Accept/Next)
            // immediately, like AutoCAD's select-group-then-Ungroup.
            if let handle = preselectedUngroupHandle(engine: engine) {
                if resolveUngroupPick(handle: handle, engine: engine, processor: processor) == .finished {
                    processor.finishFeatureCommand(engine: engine)
                }
            } else {
                processor.commandPrompt = "Select group or [Name]:"
            }
        }
    }

    public func cancel(engine: PhrostEngine, processor: CADCommandProcessor) {
        restoreSavedSelection(engine: engine)
        processor.promptInputKind = .token
        processor.commandPrompt = "Command cancelled."
    }

    public func getDrawingSnapPoints() -> [Vector3] { [] }

    public func handleMouseClick(
        worldX: Double, worldY: Double,
        engine: PhrostEngine, processor: CADCommandProcessor
    ) -> CommandResult {
        switch phase {
        case .pick:
            let threshold = 8.0 / max(engine.camera.zoom, 0.001)
            guard let handle = engine.cadSelection.hitTest(
                worldX: worldX,
                worldY: worldY,
                document: engine.document,
                threshold: threshold,
                simplifyComplexBlocks: engine.simplifyComplexBlocks
            ) else {
                return .handled
            }
            let shiftHeld = engine.io?.pointee.KeyShift ?? false
            if shiftHeld {
                engine.cadSelection.removeFromSelection(handle)
            } else {
                engine.cadSelection.addToSelection(handle)
            }
            processor.commandPrompt =
                "Select objects for group, then press Enter " +
                "(\(engine.cadSelection.selectedCount) selected)"
            return .handled
        case .ungroupPick:
            let threshold = 8.0 / max(engine.camera.zoom, 0.001)
            guard let handle = engine.cadSelection.hitTest(
                worldX: worldX,
                worldY: worldY,
                document: engine.document,
                threshold: threshold,
                simplifyComplexBlocks: engine.simplifyComplexBlocks
            ) else {
                return .handled
            }
            return resolveUngroupPick(handle: handle, engine: engine, processor: processor)
        case .ungroupResolve, .ungroupName, .confirmAll:
            // Keyword phases: canvas clicks choose nothing.
            return .handled
        case .name:
            return .continue
        }
    }

    public func handleMouseMotion(
        worldX: Double, worldY: Double,
        engine: PhrostEngine, processor: CADCommandProcessor
    ) {}

    public func handleKeyDown(
        scancode: SDL_Scancode,
        engine: PhrostEngine, processor: CADCommandProcessor
    ) -> CommandResult {
        switch scancode {
        case SDL_SCANCODE_ESCAPE:
            return .finished
        case SDL_SCANCODE_RETURN, SDL_SCANCODE_KP_ENTER:
            return handleCommandText("", engine: engine, processor: processor)
        default:
            return .continue
        }
    }

    public func handleCommandText(
        _ text: String, engine: PhrostEngine, processor: CADCommandProcessor
    ) -> CommandResult {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch phase {
        case .pick:
            guard trimmed.isEmpty else { return .continue }
            return advance(engine: engine, processor: processor)
        case .name:
            let name = trimmed.isEmpty ? pendingName : trimmed
            guard let group = engine.document.createGroup(
                named: name, members: Array(engine.cadSelection.selectedHandles))
            else {
                processor.commandPrompt = "Group not created; nothing selected."
                return .finished
            }
            engine.tabManager.markActiveDirty()
            print("[CAD] GROUP: Group '\(group.name)' created with "
                + "\(group.members.count) object\(group.members.count == 1 ? "" : "s").")
            processor.commandPrompt =
                "Group '\(group.name)' created with \(group.members.count) " +
                "object\(group.members.count == 1 ? "" : "s")."
            return .finished
        case .ungroupPick:
            switch Self.resolvePickToken(text) {
            case .empty:
                print("[CAD] UNGROUP: Nothing changed.")
                processor.commandPrompt = "Nothing changed."
                return .finished
            case .all:
                guard !engine.document.groups.isEmpty else {
                    print("[CAD] UNGROUP: There are no groups in the drawing.")
                    processor.commandPrompt = "There are no groups in the drawing."
                    return .finished
                }
                phase = .confirmAll
                processor.commandPrompt = confirmAllPrompt(engine: engine)
                return .continue
            case .name:
                phase = .ungroupName
                processor.commandPrompt = "Enter group name or [?]:"
                return .continue
            case .unknown:
                processor.commandPrompt = "Select group or [Name]:"
                return .continue
            }
        case .ungroupName:
            switch Self.resolveNameToken(text) {
            case .list:
                listGroups(engine: engine)
                processor.commandPrompt = "Enter group name or [?]:"
                return .continue
            case .empty:
                phase = .ungroupPick
                processor.commandPrompt = "Select group or [Name]:"
                return .continue
            case .named(let name):
                guard let key = engine.document.groups.keys.first(where: {
                    $0.caseInsensitiveCompare(name) == .orderedSame
                }) else {
                    processor.commandPrompt = "Group '\(name)' not found."
                    return .continue
                }
                return dissolve(named: key, engine: engine, processor: processor)
            }
        case .ungroupResolve(let candidates, let index):
            switch Self.resolveResolveToken(text) {
            case .accept:
                let name = candidates[index].name
                restoreSavedSelection(engine: engine)
                return dissolve(named: name, engine: engine, processor: processor)
            case .next:
                let nextIndex = (index + 1) % candidates.count
                phase = .ungroupResolve(candidates: candidates, index: nextIndex)
                applyCandidateHighlight(engine: engine)
                processor.commandPrompt = resolvePrompt(candidates: candidates, index: nextIndex)
                return .continue
            case .unknown:
                processor.commandPrompt = resolvePrompt(candidates: candidates, index: index)
                return .continue
            }
        case .confirmAll:
            switch Self.resolveConfirmToken(text) {
            case .yes:
                let removed = engine.document.ungroupAllGroups()
                engine.tabManager.markActiveDirty()
                print("[CAD] UNGROUP: \(removed) group\(removed == 1 ? "" : "s") removed.")
                processor.commandPrompt =
                    "\(removed) group\(removed == 1 ? "" : "s") removed."
                return .finished
            case .no:
                phase = .ungroupPick
                processor.commandPrompt = "Select group or [Name]:"
                return .continue
            case .invalid:
                processor.commandPrompt = confirmAllPrompt(engine: engine)
                return .continue
            }
        }
    }

    /// Option chips only in the Accept/Next phase, where bare Enter must
    /// mean Accept (the GUI submits the highlighted chip on empty input).
    /// Other phases take typed keywords instead, so Enter keeps its
    /// plain meaning there (finish at pick, re-prompt at confirm).
    public func commandTextOptions(for input: String) -> [FeatureCommandTextOption] {
        guard case .ungroupResolve = phase else { return [] }
        return [
            FeatureCommandTextOption(
                value: "ACCEPT", title: "Accept", aliases: ["A"],
                description: "Ungroup the highlighted group"),
            FeatureCommandTextOption(
                value: "NEXT", title: "Next", aliases: ["N"],
                description: "Cycle to the next group"),
        ]
    }

    public func renderOverlay(cam: CameraTransform, engine: PhrostEngine) {}

    // MARK: - Private: GROUP pick step

    /// Runs after the GROUP pick step. Returns the command result for the
    /// caller's context (Enter key or immediate pre-selection).
    @discardableResult
    private func advance(
        engine: PhrostEngine, processor: CADCommandProcessor
    ) -> CommandResult {
        guard !engine.cadSelection.selectedHandles.isEmpty else {
            processor.commandPrompt = "Nothing selected; nothing changed."
            return .finished
        }
        phase = .name
        pendingName = engine.document.nextAnonymousGroupName()
        processor.commandPrompt = "Group name <\(pendingName)>:"
        return .continue
    }

    // MARK: - Private: UNGROUP resolution

    /// First pre-selected handle that resolves to a selectable group,
    /// preferring the last individually picked handle. Deterministic:
    /// remaining handles are tried in UUID order.
    private func preselectedUngroupHandle(engine: PhrostEngine) -> UUID? {
        let selected = engine.cadSelection.selectedHandles
        guard !selected.isEmpty else { return nil }
        if let last = engine.cadSelection.lastSelectedHandle,
           selected.contains(last),
           !engine.document.ungroupCandidates(containing: last).isEmpty {
            return last
        }
        return selected.sorted { $0.uuidString < $1.uuidString }.first {
            !engine.document.ungroupCandidates(containing: $0).isEmpty
        }
    }

    /// Shared pick resolution for clicks and pre-selection. Zero
    /// candidates keeps the command in the pick phase; one dissolves;
    /// more enter the Accept/Next resolve phase with the first
    /// (outermost) candidate highlighted.
    private func resolveUngroupPick(
        handle: UUID, engine: PhrostEngine, processor: CADCommandProcessor
    ) -> CommandResult {
        let candidates = engine.document.ungroupCandidates(containing: handle)
        switch candidates.count {
        case 0:
            processor.commandPrompt =
                "Object is not in a selectable group; nothing changed."
            return .handled
        case 1:
            return dissolve(named: candidates[0].name, engine: engine, processor: processor)
        default:
            phase = .ungroupResolve(candidates: candidates, index: 0)
            savedSelection = engine.cadSelection.selectedHandles
            applyCandidateHighlight(engine: engine)
            processor.commandPrompt = resolvePrompt(candidates: candidates, index: 0)
            return .handled
        }
    }

    /// Removes one group (members stay), one undo entry. The terminal
    /// message goes to history via `print` — the prompt is cleared by
    /// `finishFeatureCommand` on the way out.
    @discardableResult
    private func dissolve(
        named name: String, engine: PhrostEngine, processor: CADCommandProcessor
    ) -> CommandResult {
        guard engine.document.ungroup(named: name) else {
            processor.commandPrompt = "Group '\(name)' not found."
            return .handled
        }
        engine.tabManager.markActiveDirty()
        print("[CAD] UNGROUP: Group '\(name)' removed.")
        processor.commandPrompt = "Group '\(name)' removed."
        return .finished
    }

    private func listGroups(engine: PhrostEngine) {
        let groups = engine.document.groups.values.sorted { $0.name < $1.name }
        guard !groups.isEmpty else {
            print("[CAD] UNGROUP: No groups in the drawing.")
            return
        }
        for group in groups {
            print("[CAD] UNGROUP: \(group.name) "
                + "(\(group.members.count) object\(group.members.count == 1 ? "" : "s"))")
        }
    }

    private func confirmAllPrompt(engine: PhrostEngine) -> String {
        let count = engine.document.groups.count
        return "Explode \(count) group\(count == 1 ? "" : "s")? [Yes/No]:"
    }

    private func resolvePrompt(candidates: [CADGroup], index: Int) -> String {
        "Object is a member of more than one group: "
            + "'\(candidates[index].name)' [Accept/Next]:"
    }

    // MARK: - Private: Accept/Next highlighting (selection swap)

    /// Shows the currently indexed candidate as the selection. The
    /// pre-resolve selection is saved on first entry and restored by
    /// `restoreSavedSelection` (Accept, Esc, and every finish via
    /// `cancel`).
    private func applyCandidateHighlight(engine: PhrostEngine) {
        guard case .ungroupResolve(let candidates, let index) = phase else { return }
        if savedSelection == nil {
            savedSelection = engine.cadSelection.selectedHandles
        }
        let live = Set(candidates[index].members.filter {
            engine.document.entity(for: $0) != nil
        })
        engine.cadSelection.selectedHandles = live
        engine.cadSelection._selectionGeneration &+= 1
    }

    private func restoreSavedSelection(engine: PhrostEngine) {
        guard let saved = savedSelection else { return }
        savedSelection = nil
        engine.cadSelection.selectedHandles = saved.filter {
            engine.document.entity(for: $0) != nil
        }
        engine.cadSelection._selectionGeneration &+= 1
    }
}
