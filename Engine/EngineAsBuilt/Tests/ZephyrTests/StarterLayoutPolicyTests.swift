import XCTest
@testable import ZephyrCore

/// Onboarding starter presets: each layout maps to exact chrome flags and
/// a main-window panel layout, and applying one arms the one-shot dock
/// rebuild (except `.blank`, which is visibility-only).
@MainActor
final class StarterLayoutPolicyTests: XCTestCase {

    func testFullShowsRibbonNavAndSidePanels() {
        let chrome = StarterLayoutPolicy.visibility(for: .full)
        XCTAssertTrue(chrome.ribbonVisible)
        XCTAssertTrue(chrome.radialNavVisible)
        XCTAssertTrue(chrome.fileTabsVisible)

        let layout = StarterLayoutPolicy.mainPanelLayout(for: .full)
        XCTAssertTrue(layout.layersPanelVisible)
        XCTAssertTrue(layout.showPropertiesPanel)
        XCTAssertTrue(layout.blockPanelVisible)
        XCTAssertFalse(layout.drawPaletteVisible)
        XCTAssertFalse(layout.dataTablePanelVisible)
        XCTAssertFalse(layout.xrefPanelVisible)
        XCTAssertFalse(layout.sheetSetManagerActive)
    }

    func testSemiShowsRibbonAndNavOnly() {
        let chrome = StarterLayoutPolicy.visibility(for: .semi)
        XCTAssertTrue(chrome.ribbonVisible)
        XCTAssertTrue(chrome.radialNavVisible)
        XCTAssertTrue(chrome.fileTabsVisible)

        let layout = StarterLayoutPolicy.mainPanelLayout(for: .semi)
        XCTAssertFalse(layout.layersPanelVisible)
        XCTAssertFalse(layout.showPropertiesPanel)
        XCTAssertFalse(layout.blockPanelVisible)
        XCTAssertFalse(layout.drawPaletteVisible)
        XCTAssertFalse(layout.dataTablePanelVisible)
        XCTAssertFalse(layout.xrefPanelVisible)
        XCTAssertFalse(layout.sheetSetManagerActive)
    }

    func testBlankHidesAllChromeExceptFileTabs() {
        let chrome = StarterLayoutPolicy.visibility(for: .blank)
        XCTAssertFalse(chrome.ribbonVisible)
        XCTAssertFalse(chrome.radialNavVisible)
        XCTAssertTrue(chrome.fileTabsVisible)

        let layout = StarterLayoutPolicy.mainPanelLayout(for: .blank)
        XCTAssertFalse(layout.layersPanelVisible)
        XCTAssertFalse(layout.showPropertiesPanel)
        XCTAssertFalse(layout.blockPanelVisible)
        XCTAssertFalse(layout.drawPaletteVisible)
        XCTAssertFalse(layout.dataTablePanelVisible)
        XCTAssertFalse(layout.xrefPanelVisible)
        XCTAssertFalse(layout.sheetSetManagerActive)
    }

    func testFullAndSemiTurnGridOnBlankPreservesIt() {
        XCTAssertEqual(StarterLayoutPolicy.gridVisible(for: .full), true)
        XCTAssertEqual(StarterLayoutPolicy.gridVisible(for: .semi), true)
        XCTAssertNil(StarterLayoutPolicy.gridVisible(for: .blank))
    }

    func testDisplayNamesAndBlurbsAreNonEmpty() {
        for layout in StarterLayout.allCases {
            XCTAssertFalse(layout.displayName.isEmpty)
            XCTAssertFalse(layout.blurb.isEmpty)
        }
    }

    func testApplyFullWritesMainSlotAndArmsDockRebuild() {
        let ui = EngineUIManager()
        ui.applyStarterLayout(.full)

        XCTAssertEqual(ui.starterLayout, .full)
        XCTAssertEqual(ui.pendingStarterDockLayout, .full)
        XCTAssertTrue(ui.ribbonVisible)
        XCTAssertTrue(ui.radialNavVisible)
        XCTAssertTrue(ui.fileTabsVisible)

        let main = ui.panelStore.peek(.main)
        XCTAssertNotNil(main)
        XCTAssertTrue(main?.layersPanelVisible ?? false)
        XCTAssertTrue(main?.showPropertiesPanel ?? false)
        XCTAssertTrue(main?.blockPanelVisible ?? false)
        XCTAssertFalse(main?.drawPaletteVisible ?? true)
    }

    func testApplySemiArmsDockRebuild() {
        let ui = EngineUIManager()
        ui.applyStarterLayout(.semi)

        XCTAssertEqual(ui.starterLayout, .semi)
        XCTAssertEqual(ui.pendingStarterDockLayout, .semi)
        XCTAssertTrue(ui.ribbonVisible)
        XCTAssertTrue(ui.radialNavVisible)
        XCTAssertFalse(ui.panelStore.peek(.main)?.layersPanelVisible ?? true)
    }

    func testApplyBlankHidesChromeAndSkipsDockRebuild() {
        let ui = EngineUIManager()
        ui.applyStarterLayout(.full)
        ui.applyStarterLayout(.blank)

        XCTAssertEqual(ui.starterLayout, .blank)
        XCTAssertNil(ui.pendingStarterDockLayout)
        XCTAssertFalse(ui.ribbonVisible)
        XCTAssertFalse(ui.radialNavVisible)
        XCTAssertTrue(ui.fileTabsVisible)
        XCTAssertFalse(ui.panelStore.peek(.main)?.layersPanelVisible ?? true)
        XCTAssertFalse(ui.panelStore.peek(.main)?.blockPanelVisible ?? true)
    }

    func testApplyExitsCleanScreen() {
        let ui = EngineUIManager()
        ui.applyStarterLayout(.full)
        ui.enterCleanScreen()
        XCTAssertTrue(ui.cleanScreenActive)

        ui.applyStarterLayout(.semi)

        XCTAssertFalse(ui.cleanScreenActive)
        XCTAssertTrue(ui.ribbonVisible)
        XCTAssertTrue(ui.radialNavVisible)
    }
}
