import XCTest
@testable import ZephyrCore

/// Regression tests for the option-list layout overrun (THEME picker).
///
/// Two overruns were reported on smaller screens:
///
/// - the description column sat at a fixed 260pt offset, so labels wider
///   than that (THEME's `MACCHIATO [catppuccin-macchiato]` is the canary)
///   had their descriptions drawn back over them, reading "…rk theme";
/// - the command-line popup was a fixed 1000pt wide, so its origin went
///   negative and the window ran off both screen edges.
///
/// `FeatureOptionLayoutPolicy` measures the widest label of the current
/// list, places the column past it, and fits the description into the
/// remaining width instead.
final class FeatureOptionLayoutTests: XCTestCase {

    /// Deterministic 10pt-per-character measure (no ImGui font metrics needed).
    private func measure(_ text: String) -> Float { Float(text.count) * 10 }

    // MARK: - Command-line popup width

    func testCommandLineWidthCapsAtMaxOnWideDisplays() {
        XCTAssertEqual(
            FeatureOptionLayoutPolicy.commandLineWidth(displayWidth: 1920), 1000)
    }

    func testCommandLineWidthShrinksToKeepEdgeMarginsOnSmallDisplays() {
        // An 800-wide display: 760pt wide, leaving 20pt clear on each side.
        let width = FeatureOptionLayoutPolicy.commandLineWidth(displayWidth: 800)
        XCTAssertEqual(width, 760)
        XCTAssertEqual((800 - width) / 2, FeatureOptionLayoutPolicy.commandLineEdgeMargin)
    }

    func testCommandLineWidthFloorsAtMinimum() {
        XCTAssertEqual(
            FeatureOptionLayoutPolicy.commandLineWidth(displayWidth: 300), 320)
    }

    func testCommandLineWidthNeverExceedsDisplayMinusMargins() {
        for displayWidth in stride(from: Float(400), through: Float(1200), by: Float(37)) {
            let width = FeatureOptionLayoutPolicy.commandLineWidth(displayWidth: displayWidth)
            XCTAssertLessThanOrEqual(width, displayWidth - 40, "dw=\(displayWidth)")
        }
    }

    // MARK: - Description column

    func testDescriptionColumnClearsWidestLabel() {
        let x = FeatureOptionLayoutPolicy.descriptionColumnX(
            widestLabelWidth: 300, markerWidth: 14, padX: 4)
        XCTAssertEqual(x, 4 + 14 + 300 + FeatureOptionLayoutPolicy.descriptionColumnGap)
        // The old fixed 260pt column overlapped a 300pt label; this clears it.
        XCTAssertGreaterThan(x, 260)
        XCTAssertGreaterThanOrEqual(x - FeatureOptionLayoutPolicy.descriptionColumnGap, 300)
    }

    func testDescriptionColumnWithNoLabels() {
        XCTAssertEqual(
            FeatureOptionLayoutPolicy.descriptionColumnX(
                widestLabelWidth: 0, markerWidth: 14, padX: 4),
            4 + 14 + FeatureOptionLayoutPolicy.descriptionColumnGap)
    }

    /// The reported case: THEME's option labels against the description column.
    func testThemeLikeLabelsClearTheDescriptionColumn() {
        // Label strings exactly as the renderer builds them from
        // FeatureCommandTextOption (value + bracketed aliases).
        let labels = [
            "DARK [dark]",
            "LIGHT [light]",
            "LATTE [catppuccin-latte]",
            "FRAPPE [catppuccin-frappe]",
            "MACCHIATO [catppuccin-macchiato]",
            "MOCHA [catppuccin-mocha]",
            "CANDY [cotton-candy]",
            "GALAXY [galactic-purple]",
            "NEXT",
        ]
        let marker: Float = 14
        let padX: Float = 4
        let widest = labels.map(measure).max() ?? 0

        // The old fixed 260pt column overlapped the canary: this is the bug.
        XCTAssertGreaterThan(measure("MACCHIATO [catppuccin-macchiato]"), 260)

        let x = FeatureOptionLayoutPolicy.descriptionColumnX(
            widestLabelWidth: widest, markerWidth: marker, padX: padX)
        for label in labels {
            // Label (incl. marker + pad) ends before the column starts,
            // with a full gap to spare: nothing to draw over.
            XCTAssertLessThanOrEqual(
                padX + marker + measure(label) + FeatureOptionLayoutPolicy.descriptionColumnGap,
                x,
                "\(label) would overrun the description column at \(x)")
        }
    }

    // MARK: - Fitting descriptions to remaining width

    func testFittedReturnsTextUnchangedWhenItFits() {
        XCTAssertEqual(
            FeatureOptionLayoutPolicy.fitted("Dark theme", maxWidth: 200, measure: measure),
            "Dark theme")
    }

    func testFittedTruncatesWithEllipsisToMaxWidth() {
        let fitted = FeatureOptionLayoutPolicy.fitted(
            "Cycle to the next theme", maxWidth: 100, measure: measure)
        XCTAssertTrue(fitted.hasSuffix("..."))
        XCTAssertLessThanOrEqual(measure(fitted), 100)
        XCTAssertLessThan(fitted.count, "Cycle to the next theme".count)
    }

    func testFittedReturnsEmptyWhenNothingFits() {
        XCTAssertEqual(
            FeatureOptionLayoutPolicy.fitted("Dark theme", maxWidth: 20, measure: measure), "")
        XCTAssertEqual(
            FeatureOptionLayoutPolicy.fitted("Dark theme", maxWidth: 0, measure: measure), "")
        XCTAssertEqual(
            FeatureOptionLayoutPolicy.fitted("", maxWidth: 100, measure: measure), "")
    }

    func testFittedNeverExceedsMaxWidth() {
        let texts = [
            "MACCHIATO [catppuccin-macchiato]",
            "Dark theme",
            "Cycle to the next theme",
        ]
        for maxWidth in [Float(30), Float(50), Float(77), Float(130)] {
            for text in texts {
                let fitted = FeatureOptionLayoutPolicy.fitted(
                    text, maxWidth: maxWidth, measure: measure)
                if !fitted.isEmpty {
                    XCTAssertLessThanOrEqual(
                        measure(fitted), maxWidth, "\(fitted) in \(maxWidth)")
                }
            }
        }
    }
}
