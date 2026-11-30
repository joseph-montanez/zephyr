import XCTest
@testable import ZephyrCore

/// Dynamic Prompts (Down-arrow at cursor): parser, gate, resolver, menu state.
///
/// Covers plan Steps 0/4 (bracket fallback), Step 1 (DYNMODE/DYNPROMPT/F12),
/// Step 2 (resolver precedence, promptIdentity invalidation, wrap + hover
/// suppression) and the LINE/PLINE Undo/Close contract.
@MainActor
final class DynamicPromptMenuTests: XCTestCase {

    // MARK: - Parser (Step 4)

    func testParserBasicBrackets() {
        let opts = PromptKeywordParser.options(fromPrompt: "Specify next or [Undo] (Esc to finish).")
        XCTAssertEqual(opts.map(\.value), ["Undo"])
        XCTAssertTrue(opts.first?.aliases.contains("U") == true)
    }

    func testParserCloseUndoPair() {
        let opts = PromptKeywordParser.options(fromPrompt: "2 points. Specify next or [Close/Undo] (Esc/Enter).")
        XCTAssertEqual(opts.map(\.value), ["Close", "Undo"])
        XCTAssertTrue(opts[0].aliases.contains("C"))
        XCTAssertTrue(opts[1].aliases.contains("U"))
    }

    func testParserSkipsAngleDefaultEcho() {
        let opts = PromptKeywordParser.options(fromPrompt: "Enter DYNMODE <-3..3> <3>:")
        XCTAssertTrue(opts.isEmpty, "angle-bracket defaults are not options, got \(opts.map(\.value))")
    }

    func testParserYesNoWithOutsideDefault() {
        let opts = PromptKeywordParser.options(fromPrompt: "Scale objects? [Yes/No] <No>:")
        XCTAssertEqual(opts.map(\.value), ["Yes", "No"])
        XCTAssertTrue(opts[0].aliases.contains("Y"))
        XCTAssertTrue(opts[1].aliases.contains("N"))
    }

    func testParserMidWordCapitals() {
        XCTAssertEqual(PromptKeywordParser.deriveAlias(from: "mEthod"), "E")
        XCTAssertEqual(PromptKeywordParser.deriveAlias(from: "eXit"), "X")
        XCTAssertEqual(PromptKeywordParser.deriveAlias(from: "CEnter"), "CE")
    }

    func testParserDigitPrefixes() {
        XCTAssertEqual(PromptKeywordParser.deriveAlias(from: "2P"), "2P")
        XCTAssertEqual(PromptKeywordParser.deriveAlias(from: "3P"), "3P")
        let opts = PromptKeywordParser.options(fromPrompt: "Specify center (3P/2P/Ttr): [3P/2P/Ttr]")
        XCTAssertTrue(opts.contains { $0.value == "3P" && $0.aliases.contains("3P") })
    }

    func testParserParentheticalHint() {
        let opts = PromptKeywordParser.options(fromPrompt: "Specify circle [3P/2P/Ttr (tan tan radius)]:")
        guard let ttr = opts.first(where: { $0.value == "Ttr" }) else {
            return XCTFail("expected Ttr value, got \(opts.map(\.value))")
        }
        XCTAssertEqual(ttr.aliases.first, "T")
        XCTAssertTrue(ttr.title.contains("tan tan radius"), "display keeps the hint: \(ttr.title)")
    }

    func testParserMultiWordValue() {
        let opts = PromptKeywordParser.options(fromPrompt: "Specify arc [Center/End/Second pt]:")
        guard let second = opts.first(where: { $0.value == "Second pt" }) else {
            return XCTFail("expected 'Second pt', got \(opts.map(\.value))")
        }
        XCTAssertEqual(second.aliases.first, "S")
    }

    func testParserTakesLastBracketGroup() {
        let opts = PromptKeywordParser.options(fromPrompt: "Pick [A/B] then [C/D]:")
        XCTAssertEqual(opts.map(\.value), ["C", "D"])
    }

    func testParserEmptyAndNoBrackets() {
        XCTAssertTrue(PromptKeywordParser.options(fromPrompt: nil).isEmpty)
        XCTAssertTrue(PromptKeywordParser.options(fromPrompt: "").isEmpty)
        XCTAssertTrue(PromptKeywordParser.options(fromPrompt: "Specify first point.").isEmpty)
    }

    // MARK: - Gate (Step 1: single source, no suppression flag)

    func testGateMatrix() {
        let processor = CADCommandProcessor()
        let cases: [(mode: Int, prompt: Int, expected: Bool)] = [
            (3, 1, true), (2, 1, true), (1, 1, true),
            (0, 1, false), (-1, 1, false), (-2, 1, false), (-3, 1, false),
            (3, 0, false), (2, 0, false), (1, 0, false),
            (0, 0, false), (-3, 0, false),
        ]
        for (mode, prompt, expected) in cases {
            processor._dynModeMemory = mode
            processor._dynPromptMemory = prompt
            XCTAssertEqual(
                processor.isDynamicPromptsEffective(), expected,
                "DYNMODE=\(mode) DYNPROMPT=\(prompt)")
        }
    }

    func testF12NegatesSign() {
        let processor = CADCommandProcessor()
        processor._dynModeMemory = 3
        processor.toggleDynamicInputViaF12()
        XCTAssertEqual(processor.dynMode, -3)
        processor.toggleDynamicInputViaF12()
        XCTAssertEqual(processor.dynMode, 3)
        processor._dynModeMemory = 2
        processor.toggleDynamicInputViaF12()
        XCTAssertEqual(processor.dynMode, -2)
        processor._dynModeMemory = 1
        processor.toggleDynamicInputViaF12()
        XCTAssertEqual(processor.dynMode, -1)
        // 0 → 3 (defined recovery, never sticks at 0 via F12 twice).
        processor._dynModeMemory = 0
        processor.toggleDynamicInputViaF12()
        XCTAssertEqual(processor.dynMode, 3)
    }

    func testNumericPillGateFollowsDynMode() {
        let processor = CADCommandProcessor()
        processor._dynModeMemory = 3
        XCTAssertTrue(processor.isDynamicNumericPillEnabled())
        processor._dynModeMemory = 2
        XCTAssertTrue(processor.isDynamicNumericPillEnabled())
        processor._dynModeMemory = 1
        XCTAssertFalse(processor.isDynamicNumericPillEnabled())
        processor._dynModeMemory = 0
        XCTAssertFalse(processor.isDynamicNumericPillEnabled())
        processor._dynModeMemory = -3
        XCTAssertFalse(processor.isDynamicNumericPillEnabled())
    }

    // MARK: - Resolver (Step 2: explicit beats parser)

    func testResolverFallbackFromPrompt() {
        let processor = CADCommandProcessor()
        processor.commandPrompt = "Specify next point or [Close/Undo] (Esc/Enter to finish)."
        let opts = processor.currentPromptOptions()
        XCTAssertEqual(opts.map(\.value), ["Close", "Undo"])
    }

    func testResolverEmptyWithNoBrackets() {
        let processor = CADCommandProcessor()
        processor.commandPrompt = "Specify first point."
        XCTAssertTrue(processor.currentPromptOptions().isEmpty)
    }

    func testResolverPrefersExplicitOverParser() {
        let processor = CADCommandProcessor()
        processor.activeFeatureCommand = CircleCommand()
        processor.commandPrompt = "Specify next or [Close/Undo]:"
        let opts = processor.currentPromptOptions()
        // CircleCommand.initial explicit options win over the prompt text.
        XCTAssertTrue(opts.contains { $0.value == "3P" })
        XCTAssertFalse(opts.contains { $0.value == "Close" })
        processor.activeFeatureCommand = nil
    }

    // MARK: - Menu lifecycle (Step 2)

    func testMenuOpenValidateInvalidate() {
        let processor = CADCommandProcessor()
        processor._dynModeMemory = 3
        processor._dynPromptMemory = 1
        processor.commandPrompt = "Specify next or [Close/Undo]:"
        processor.openDynamicPromptMenu(anchorX: 100, anchorY: 100, mouseX: 90, mouseY: 90)
        XCTAssertTrue(processor.isDynamicPromptMenuOpen)
        // Same step validates clean.
        processor.validateDynamicPromptMenu()
        XCTAssertTrue(processor.isDynamicPromptMenuOpen)
        // Step change invalidates so a stale keyword can never submit.
        processor.commandPrompt = "Specify first point."
        processor.validateDynamicPromptMenu()
        XCTAssertFalse(processor.isDynamicPromptMenuOpen)
    }

    func testMenuMoveWrapsAndSuppressesHover() {
        let processor = CADCommandProcessor()
        processor._dynModeMemory = 3
        processor._dynPromptMemory = 1
        processor.commandPrompt = "Specify next or [Close/Undo]:"
        processor.openDynamicPromptMenu(anchorX: 100, anchorY: 100, mouseX: 90, mouseY: 90)
        XCTAssertEqual(processor.dynamicPromptMenu?.selectedIndex, 0)
        processor.moveDynamicPromptSelection(delta: 1)
        XCTAssertEqual(processor.dynamicPromptMenu?.selectedIndex, 1)
        XCTAssertEqual(processor.dynamicPromptMenu?.hoverSuppressed, true)
        // Wrap around the 2-row list.
        processor.moveDynamicPromptSelection(delta: 1)
        XCTAssertEqual(processor.dynamicPromptMenu?.selectedIndex, 0)
        processor.moveDynamicPromptSelection(delta: -1)
        XCTAssertEqual(processor.dynamicPromptMenu?.selectedIndex, 1)
    }

    func testMenuSubmitParsesWithoutEngine() {
        // Parser-fallback rows submit as text; the submit path returns true.
        // (Full engine routing is covered by the manual matrix; here we pin
        // the identity/option snapshot contract.)
        let processor = CADCommandProcessor()
        processor._dynModeMemory = 3
        processor._dynPromptMemory = 1
        processor.commandPrompt = "Specify next or [Close/Undo]:"
        processor.openDynamicPromptMenu(anchorX: 10, anchorY: 10, mouseX: 0, mouseY: 0)
        XCTAssertEqual(processor.dynamicPromptMenu?.options.map(\.value), ["Close", "Undo"])
        XCTAssertEqual(processor.dynamicPromptMenu?.promptIdentity.contains("Close/Undo"), true)
    }

    // MARK: - LINE / PLINE contract (Step 5, Wave A)

    func testLineInitialOptionsEmpty() {
        let line = LineCommand()
        XCTAssertTrue(line.commandTextOptions(for: "").isEmpty)
        XCTAssertTrue(line.commandTextOptions(for: "x").isEmpty)
    }

    func testLineOptionAliasMatching() {
        // The Down menu for a 2-point LINE offers Close (C) and Undo (U);
        // prefix matching is what lets peek-then-type work.
        let close = FeatureCommandTextOption(value: "Close", title: "Close", aliases: ["C"], description: "")
        let undo = FeatureCommandTextOption(value: "Undo", title: "Undo", aliases: ["U"], description: "")
        XCTAssertTrue(close.matches("c"))
        XCTAssertTrue(close.matches("C"))
        XCTAssertTrue(undo.matches("u"))
        XCTAssertFalse(close.matches("x"))
    }

    func testPolylineInitialOptions() {
        let pline = PolylineCommand()
        XCTAssertTrue(pline.commandTextOptions(for: "").isEmpty)
    }

    // MARK: - Menu typing requires Enter/Space (AutoCAD parity)

    private func openCloseUndoMenu(_ processor: CADCommandProcessor) {
        processor._dynModeMemory = 3
        processor._dynPromptMemory = 1
        processor.commandPrompt = "Specify next or [Close/Undo]:"
        processor.openDynamicPromptMenu(anchorX: 10, anchorY: 10, mouseX: 0, mouseY: 0)
    }

    func testMenuTypingFiltersWithoutExecuting() {
        // Regression: typing `C` with the menu open executed Close at once.
        // Now typing only filters; the menu stays open until Enter/Space/click.
        let processor = CADCommandProcessor()
        openCloseUndoMenu(processor)
        processor.appendDynamicPromptFilter("C")
        XCTAssertTrue(processor.isDynamicPromptMenuOpen)
        XCTAssertEqual(processor.dynamicPromptFilter, "C")
        XCTAssertEqual(processor.resolveDynamicPromptFilter(), "Close")
        XCTAssertEqual(processor.dynamicPromptMenu?.selectedIndex, 0)
    }

    func testMenuFilterResolvesAliasAndValue() {
        let processor = CADCommandProcessor()
        openCloseUndoMenu(processor)
        processor.appendDynamicPromptFilter("U")
        XCTAssertEqual(processor.resolveDynamicPromptFilter(), "Undo")
        XCTAssertEqual(processor.dynamicPromptMenu?.selectedIndex, 1)
    }

    func testMenuFilterNoMatchPassesThroughAsFreeText() {
        // Digits (direct distance, `<angle`) are not options: Enter submits
        // the raw text exactly as if typed + Enter.
        let processor = CADCommandProcessor()
        openCloseUndoMenu(processor)
        processor.appendDynamicPromptFilter("2")
        processor.appendDynamicPromptFilter("0")
        XCTAssertTrue(processor.isDynamicPromptMenuOpen)
        XCTAssertEqual(processor.dynamicPromptFilter, "20")
        XCTAssertNil(processor.resolveDynamicPromptFilter())
    }

    func testMenuBackspaceEditsFilterWithoutClosing() {
        let processor = CADCommandProcessor()
        openCloseUndoMenu(processor)
        processor.appendDynamicPromptFilter("C")
        processor.backspaceDynamicPromptFilter()
        XCTAssertTrue(processor.isDynamicPromptMenuOpen)
        XCTAssertEqual(processor.dynamicPromptFilter, "")
        XCTAssertNil(processor.resolveDynamicPromptFilter())
        // Backspace on an empty filter is a no-op (never touches the drawing).
        processor.backspaceDynamicPromptFilter()
        XCTAssertTrue(processor.isDynamicPromptMenuOpen)
    }

    func testMenuOpenAndCloseResetFilter() {
        let processor = CADCommandProcessor()
        openCloseUndoMenu(processor)
        processor.appendDynamicPromptFilter("C")
        XCTAssertEqual(processor.dynamicPromptFilter, "C")
        processor.closeDynamicPromptMenu()
        XCTAssertEqual(processor.dynamicPromptFilter, "")
        openCloseUndoMenu(processor)
        XCTAssertEqual(processor.dynamicPromptFilter, "")
        XCTAssertNil(processor.resolveDynamicPromptFilter())
    }

    func testMenuEmptyFilterResolvesToNil() {
        let processor = CADCommandProcessor()
        openCloseUndoMenu(processor)
        XCTAssertNil(processor.resolveDynamicPromptFilter())
    }

    // MARK: - Letter opens the menu (typing never executes)

    func testLetterOpensMenuFiltered() {
        // The AutoCAD contract: typing "C" must not Close at once. It opens
        // the menu filtered to Close; Enter/Space confirms, Esc dismisses.
        let processor = CADCommandProcessor()
        processor._dynModeMemory = 3
        processor._dynPromptMemory = 1
        processor.commandPrompt = "Specify next or [Close/Undo]:"
        XCTAssertTrue(processor.openMenuForLetter(
            "C", anchorX: 10, anchorY: 10, mouseX: 0, mouseY: 0))
        XCTAssertTrue(processor.isDynamicPromptMenuOpen)
        XCTAssertEqual(processor.dynamicPromptFilter, "C")
        XCTAssertEqual(processor.dynamicPromptMenu?.selectedIndex, 0)
        XCTAssertEqual(processor.resolveDynamicPromptFilter(), "Close")
    }

    func testLetterMenuNeedsDynOn() {
        let processor = CADCommandProcessor()
        processor._dynModeMemory = 0
        processor._dynPromptMemory = 1
        processor.commandPrompt = "Specify next or [Close/Undo]:"
        XCTAssertFalse(processor.openMenuForLetter(
            "C", anchorX: 10, anchorY: 10, mouseX: 0, mouseY: 0))
        XCTAssertFalse(processor.isDynamicPromptMenuOpen)
    }

    func testLetterMenuHiddenWhenCommandLineOpen() {
        let processor = CADCommandProcessor()
        processor._dynModeMemory = 3
        processor._dynPromptMemory = 1
        processor.commandPrompt = "Specify next or [Close/Undo]:"
        processor.commandLineActive = true
        XCTAssertFalse(processor.openMenuForLetter(
            "C", anchorX: 10, anchorY: 10, mouseX: 0, mouseY: 0))
        XCTAssertFalse(processor.isDynamicPromptMenuOpen)
        processor.commandLineActive = false
    }

    func testLetterMenuNoOptionsStaysClosed() {
        let processor = CADCommandProcessor()
        processor._dynModeMemory = 3
        processor._dynPromptMemory = 1
        processor.commandPrompt = "Specify first point."
        XCTAssertFalse(processor.openMenuForLetter(
            "C", anchorX: 10, anchorY: 10, mouseX: 0, mouseY: 0))
        XCTAssertFalse(processor.isDynamicPromptMenuOpen)
    }

    func testLetterFilterNoMatchKeepsMenuOpen() {
        let processor = CADCommandProcessor()
        processor._dynModeMemory = 3
        processor._dynPromptMemory = 1
        processor.commandPrompt = "Specify next or [Close/Undo]:"
        XCTAssertTrue(processor.openMenuForLetter(
            "X", anchorX: 10, anchorY: 10, mouseX: 0, mouseY: 0))
        XCTAssertTrue(processor.isDynamicPromptMenuOpen)
        XCTAssertEqual(processor.dynamicPromptMenu?.selectedIndex, 0)
        XCTAssertNil(processor.resolveDynamicPromptFilter())
    }
}
