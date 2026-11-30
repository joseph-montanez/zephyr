import Foundation
import ZephyrLisp

// =========================================================================
// MARK: - Dynamic Prompt Menu (Down-arrow at cursor)
//
// AutoCAD Dynamic Prompts: pressing Down Arrow during any prompt step with
// `[bracket]` keywords opens the options as a clickable list at the cursor.
// Gated by DYNMODE > 0 && DYNPROMPT == 1 (no separate suppression flag;
// F12 negates DYNMODE: 1↔-1, 2↔-2, 3↔-3, 0→3).
// =========================================================================

/// Snapshot of one open Down-arrow menu.
public struct DynamicPromptMenuState: Sendable {
    /// Options frozen at open time (explicit or parser-derived).
    public var options: [FeatureCommandTextOption]
    /// Keyboard highlight index (wraps).
    public var selectedIndex: Int
    /// ImGui absolute logical coords (never framebuffer pixels).
    public var anchorX: Float
    public var anchorY: Float
    /// Identity of the prompt step that produced the menu. Any change
    /// invalidates the menu so a stale keyword can never submit.
    public var promptIdentity: String
    /// Last ImGui mouse pos seen; hover only moves selection on real motion.
    public var lastMouseX: Float
    public var lastMouseY: Float
    /// Set by keyboard nav; cleared only when the mouse actually moves.
    public var hoverSuppressed: Bool

    public init(
        options: [FeatureCommandTextOption],
        selectedIndex: Int = 0,
        anchorX: Float, anchorY: Float,
        promptIdentity: String,
        lastMouseX: Float, lastMouseY: Float
    ) {
        self.options = options
        self.selectedIndex = selectedIndex
        self.anchorX = anchorX
        self.anchorY = anchorY
        self.promptIdentity = promptIdentity
        self.lastMouseX = lastMouseX
        self.lastMouseY = lastMouseY
        self.hoverSuppressed = false
    }
}

@MainActor extension CADCommandProcessor {
    // MARK: - DYN source of truth

    /// App-level DYNMODE (-3…3). Single source of truth; F12 negates it.
    /// Synced to the `DYNMODE` sysvar whenever the engine is attached.
    public var dynMode: Int {
        get {
            if let engine, let v = lispVars.get(
                "DYNMODE", document: engine.document,
                activeCommand: activeCommand)?.asInt {
                return v
            }
            return _dynModeMemory
        }
        set {
            let clamped = max(-3, min(3, newValue))
            _dynModeMemory = clamped
            if let engine {
                _ = lispVars.set("DYNMODE", .int(clamped), document: engine.document)
            }
        }
    }

    /// App-level DYNPROMPT (0/1). Single source of truth alongside dynMode.
    public var dynPrompt: Int {
        get {
            if let engine, let v = lispVars.get(
                "DYNPROMPT", document: engine.document,
                activeCommand: activeCommand)?.asInt {
                return v
            }
            return _dynPromptMemory
        }
        set {
            let clamped = (newValue != 0) ? 1 : 0
            _dynPromptMemory = clamped
            if let engine {
                _ = lispVars.set("DYNPROMPT", .int(clamped), document: engine.document)
            }
        }
    }

    /// Effective gate: dynamic prompts show only when DYNMODE > 0 and DYNPROMPT == 1.
    public func isDynamicPromptsEffective() -> Bool {
        dynMode > 0 && dynPrompt == 1
    }

    /// F12 toggle (like F3/F8/F10): negate sign, 0 → 3.
    public func toggleDynamicInputViaF12() {
        let cur = dynMode
        dynMode = (cur == 0) ? 3 : -cur
        if let engine {
            syncToggleSysvar("DYNMODE", on: dynMode > 0, engine: engine)
            print("[CAD] Dynamic Input: \(dynMode > 0 ? "ON" : "OFF") (DYNMODE=\(dynMode))")
        }
    }

    /// Pull app-level memories from the sysvar store (e.g. after SETVAR).
    public func refreshDynamicInputFromSysvars() {
        if let engine, let v = lispVars.get(
            "DYNMODE", document: engine.document,
            activeCommand: activeCommand)?.asInt {
            _dynModeMemory = max(-3, min(3, v))
        }
        if let engine, let v = lispVars.get(
            "DYNPROMPT", document: engine.document,
            activeCommand: activeCommand)?.asInt {
            _dynPromptMemory = (v != 0) ? 1 : 0
        }
    }

    /// Numeric pill renders only for DYNMODE 2/3. Input routing is untouched
    /// (keystrokes still feed DynamicNumericInput); this gates rendering only.
    public func isDynamicNumericPillEnabled() -> Bool {
        dynMode >= 2
    }

    /// App-level PLINEWID (default polyline width, >= 0). Seeds each PLINE's
    /// pending width pair; Width/Halfwidth commits update it to the ending
    /// width. App-level memory like DYNMODE (no drawing persistence yet).
    public var plineWidth: Double {
        get {
            if let engine, let v = lispVars.get(
                "PLINEWID", document: engine.document,
                activeCommand: activeCommand)?.asDouble {
                return max(0, v)
            }
            return max(0, _plineWidthMemory)
        }
        set {
            let clamped = max(0, newValue.isFinite ? newValue : 0)
            _plineWidthMemory = clamped
            if let engine {
                _ = lispVars.set("PLINEWID", .real(clamped), document: engine.document)
            }
        }
    }

    // MARK: - Prompt identity + resolver

    /// Identity of the current prompt step; any change invalidates the menu.
    public func currentPromptIdentity() -> String? {
        guard commandPrompt != nil || activeFeatureCommand != nil || pendingPromptCommand != nil else {
            return nil
        }
        let cmd = activeCommandDisplayName ?? activeCommand ?? pendingPromptCommand ?? "?"
        return "\(cmd)|\(pendingPromptCommand ?? "")|\(pendingPromptPhaseIndex)|\(commandPrompt ?? "")"
    }

    /// Single-source resolver: explicit feature options → pending options →
    /// processor-native (none today) → `[...]` prompt-string fallback parser.
    public func currentPromptOptions() -> [FeatureCommandTextOption] {
        let buf = commandBuffer
        if let feat = activeFeatureCommand {
            let explicit = feat.commandTextOptions(for: buf)
            if !explicit.isEmpty { return explicit }
        } else if pendingPromptCommand != nil {
            let pending: [FeatureCommandTextOption]
            if let engine {
                pending = pendingPromptOptions(for: buf, engine: engine)
            } else {
                pending = pendingPromptOptions(for: buf)
            }
            if !pending.isEmpty { return pending }
        }
        // Fallback: parse the on-screen prompt itself.
        return PromptKeywordParser.options(fromPrompt: commandPrompt)
    }

    // MARK: - Menu lifecycle

    public var isDynamicPromptMenuOpen: Bool { dynamicPromptMenu != nil }

    /// Open the Down-arrow menu, if allowed. False when there is nothing to
    /// show (or the command line owns the input): callers fall through.
    @discardableResult
    public func openDynamicPromptMenu(anchorX: Float, anchorY: Float, mouseX: Float, mouseY: Float) -> Bool {
        let opts = currentPromptOptions()
        guard !opts.isEmpty, let ident = currentPromptIdentity() else { return false }
        let sel = max(0, min(commandSelectionIndex, opts.count - 1))
        dynamicPromptMenu = DynamicPromptMenuState(
            options: opts, selectedIndex: sel,
            anchorX: anchorX, anchorY: anchorY,
            promptIdentity: ident,
            lastMouseX: mouseX, lastMouseY: mouseY)
        commandSelectionIndex = sel
        dynamicPromptFilter = ""
        return true
    }

    /// Open the menu pre-filtered by one typed letter. Typing alone never
    /// executes: the menu opens, Enter/Space confirms, Esc dismisses. False
    /// when dynamic prompts are off, the command line is open, or the step
    /// offers no options — then the keystroke falls through to normal
    /// routing (command-line seed or ignore).
    @discardableResult
    public func openMenuForLetter(
        _ letter: String, anchorX: Float, anchorY: Float, mouseX: Float, mouseY: Float
    ) -> Bool {
        guard isDynamicPromptsEffective(), !commandLineActive else { return false }
        guard openDynamicPromptMenu(
            anchorX: anchorX, anchorY: anchorY, mouseX: mouseX, mouseY: mouseY) else {
            return false
        }
        if !letter.isEmpty { appendDynamicPromptFilter(letter) }
        return true
    }

    public func closeDynamicPromptMenu() {
        dynamicPromptMenu = nil
        dynamicPromptFilter = ""
    }

    /// Close when the prompt step changed underneath the menu.
    public func validateDynamicPromptMenu() {
        guard let menu = dynamicPromptMenu else { return }
        guard let ident = currentPromptIdentity(), ident == menu.promptIdentity else {
            dynamicPromptMenu = nil
            dynamicPromptFilter = ""
            return
        }
        // Options list itself may have narrowed; re-snapshot and re-apply
        // the typed filter (or clamp the highlight when no filter is set).
        if menu.options.count != currentPromptOptions().count {
            let live = currentPromptOptions()
            if live.isEmpty {
                dynamicPromptMenu = nil
                dynamicPromptFilter = ""
                return
            }
            dynamicPromptMenu?.options = live
            if !dynamicPromptFilter.isEmpty {
                selectFirstFilterMatch()
            } else {
                dynamicPromptMenu?.selectedIndex = max(0, min(menu.selectedIndex, live.count - 1))
                commandSelectionIndex = dynamicPromptMenu?.selectedIndex ?? 0
            }
        }
    }

    public func moveDynamicPromptSelection(delta: Int) {
        guard var menu = dynamicPromptMenu, !menu.options.isEmpty else { return }
        let n = menu.options.count
        var idx = (menu.selectedIndex + delta) % n
        if idx < 0 { idx += n }
        menu.selectedIndex = idx
        menu.hoverSuppressed = true
        dynamicPromptMenu = menu
        commandSelectionIndex = idx
    }

    /// Submit the highlighted row through the same paths as chips/typing.
    @discardableResult
    public func submitDynamicPromptSelected(engine: PhrostEngine) -> Bool {
        guard let menu = dynamicPromptMenu,
              menu.selectedIndex >= 0, menu.selectedIndex < menu.options.count else { return false }
        return routeDynamicPromptSubmit(menu.options[menu.selectedIndex].value, engine: engine)
    }

    /// Enter/Space with the menu open. An empty filter submits the highlight;
    /// typed text resolves to the first matching option (exact value/alias
    /// wins, else prefix) or passes through as free text (distances,
    /// `<angle`, numbers) exactly as if typed + Enter. Typing alone never
    /// executes: this confirm step is what makes it AutoCAD-like.
    @discardableResult
    public func submitDynamicPromptEntry(engine: PhrostEngine) -> Bool {
        let text = dynamicPromptFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            return submitDynamicPromptSelected(engine: engine)
        }
        if let match = resolveDynamicPromptFilter() {
            return routeDynamicPromptSubmit(match, engine: engine)
        }
        return routeDynamicPromptSubmit(text, engine: engine)
    }

    /// Pure resolution of the typed filter (engine-free, unit-testable):
    /// exact value/alias match first, then first prefix match, else nil
    /// (the caller passes the raw text through as free input).
    public func resolveDynamicPromptFilter() -> String? {
        guard let menu = dynamicPromptMenu, !dynamicPromptFilter.isEmpty else { return nil }
        let needle = dynamicPromptFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return nil }
        for opt in menu.options {
            if opt.value.lowercased() == needle { return opt.value }
            if opt.aliases.contains(where: { $0.lowercased() == needle }) { return opt.value }
        }
        for opt in menu.options where opt.matches(dynamicPromptFilter) {
            return opt.value
        }
        return nil
    }

    /// Append one typed character to the menu filter and move the highlight
    /// to the first match. Never executes: Enter/Space/click confirms.
    public func appendDynamicPromptFilter(_ text: String) {
        guard dynamicPromptMenu != nil, !text.isEmpty else { return }
        dynamicPromptFilter += text
        selectFirstFilterMatch()
        dynamicPromptMenu?.hoverSuppressed = true
    }

    /// Backspace edits the filter (never reaches the drawing).
    public func backspaceDynamicPromptFilter() {
        guard dynamicPromptMenu != nil, !dynamicPromptFilter.isEmpty else { return }
        dynamicPromptFilter.removeLast()
        selectFirstFilterMatch()
        dynamicPromptMenu?.hoverSuppressed = true
    }

    /// Highlight the row at `index` (used by click-to-submit).
    public func setDynamicPromptSelection(_ index: Int) {
        guard let menu = dynamicPromptMenu, !menu.options.isEmpty else { return }
        let idx = max(0, min(index, menu.options.count - 1))
        dynamicPromptMenu?.selectedIndex = idx
        commandSelectionIndex = idx
    }

    /// Shared submit routing for highlight, filter match, and free text.
    @discardableResult
    private func routeDynamicPromptSubmit(_ picked: String, engine: PhrostEngine) -> Bool {
        guard dynamicPromptMenu != nil else { return false }
        dynamicPromptMenu = nil
        dynamicPromptFilter = ""
        commandSelectionIndex = 0
        if activeFeatureCommand != nil {
            commandLineActive = false
            commandBuffer = ""
            _ = submitTextToActiveFeatureCommand(picked, engine: engine)
            return true
        }
        if pendingPromptCommand != nil {
            commandLineActive = false
            commandBuffer = ""
            executeCommand(picked)
            return true
        }
        // Parser-fallback rows outside a feature/pending session submit as text.
        commandLineActive = false
        commandBuffer = ""
        executeCommand(picked)
        return true
    }

    /// Move the highlight to the first option matching the typed filter.
    private func selectFirstFilterMatch() {
        guard let menu = dynamicPromptMenu, !dynamicPromptFilter.isEmpty else { return }
        if let idx = menu.options.firstIndex(where: { $0.matches(dynamicPromptFilter) }) {
            dynamicPromptMenu?.selectedIndex = idx
            commandSelectionIndex = idx
        }
    }
}

// MARK: - LispValue int helper (local to avoid cross-module churn)

extension LispValue {
    var asInt: Int? {
        switch self {
        case .int(let i): return i
        case .real(let r): return Int(r)
        default: return nil
        }
    }
}
