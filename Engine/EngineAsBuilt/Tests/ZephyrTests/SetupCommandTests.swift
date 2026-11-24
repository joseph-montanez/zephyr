import XCTest
@testable import ZephyrCore

/// SETUP re-opens the first-run popup after an accidental dismiss:
/// the descriptor is registered, and without an engine the command
/// degrades to a clean clear (the headless convention in
/// `CommandSpaceEnterTests`). The dismissal flag itself is session-only
/// and never reaches the settings file.
@MainActor
final class SetupCommandTests: XCTestCase {

    func testSetupDescriptorRegistered() {
        let desc = CommandDescriptor.allCommands.first {
            $0.canonicalName == "SETUP"
        }
        XCTAssertNotNil(desc, "SETUP must be in the autocomplete registry")
        XCTAssertTrue(desc?.aliases.isEmpty ?? false)
    }

    func testSetupWithoutEngineClearsCleanly() {
        let processor = CADCommandProcessor()
        processor.executeCommand("SETUP")
        XCTAssertEqual(processor.lastExecutedCommand, "SETUP")
        XCTAssertNil(processor.pendingPromptCommand)
        XCTAssertFalse(processor.commandLineActive)
    }

    func testSetupDismissalFlagDefaultsFalseAndUnpersisted() {
        let ui = EngineUIManager()
        XCTAssertFalse(ui.hasCompletedSetup)
        XCTAssertFalse(ui.setupDismissedThisSession)
        // Dismissal is session-only: capture() must not persist it, so a
        // dismissed-but-incomplete setup still shows next launch.
        ui.setupDismissedThisSession = true
        let captured = UserSettings.capture(ui: ui)
        XCTAssertFalse(captured.hasCompletedSetup)
    }
}
