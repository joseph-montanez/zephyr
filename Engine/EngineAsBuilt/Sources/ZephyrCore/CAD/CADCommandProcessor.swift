import Foundation
import SwiftSDL
import ZephyrLisp

// =========================================================================
// MARK: - CADCommandProcessor
//
// The central command dispatcher for the Zephyr CAD application.
// Manages command registration, execution, and interactive feature command
// lifecycle (start → input events → cancel/finish).
//
// Two command types are supported:
//   1. One-shot commands: Execute immediately on invocation (e.g., ZOOMEXTENTS,
//      UNDO, REDO). These are non-interactive.
//   2. Feature commands: Stateful commands that receive mouse/keyboard input
//      until the user signals completion (e.g., LINE, CIRCLE, HATCH).
//
// The processor also manages the command-line UI state including the input
// buffer, autocomplete matching, and selection index navigation.

// =========================================================================
// MARK: - CommandResult / FeatureCommand Protocol
// =========================================================================

/// Result returned by `FeatureCommand` event handlers.
public struct FeatureCommandTextOption: Sendable, Hashable {
    public let value: String
    public let title: String
    /// Marks the option that represents the live current value (e.g. the
    /// active theme or the ON row of an enabled toggle). The option list
    /// renders active rows with a marker distinct from the keyboard
    /// highlight. Action rows (gateways like "Aspect") are never active.
    public let isActive: Bool
    public let aliases: [String]
    public let description: String

    public init(
        value: String,
        title: String,
        aliases: [String] = [],
        description: String = "",
        isActive: Bool = false
    ) {
        self.value = value
        self.title = title
        self.isActive = isActive
        self.aliases = aliases
        self.description = description
    }

    public func matches(_ input: String) -> Bool {
        let query = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return true }
        return title.lowercased().hasPrefix(query)
            || value.lowercased().hasPrefix(query)
            || aliases.contains { $0.lowercased().hasPrefix(query) }
    }
}

// MARK: - Feature-option row layout policy

/// Row/column layout shared by the option-list renderers
/// (`CommandLineUI.renderFeatureOptions`, `DynamicPromptMenuUI`).
///
/// The description column used to sit at a fixed 260pt offset, so any label
/// wider than that (THEME's `MACCHIATO [catppuccin-macchiato]` is the
/// canary) drew its description back over the label — visibly, as
/// "…rk theme" — and the command-line popup itself was a fixed 1000pt wide,
/// running off the screen on smaller displays. These helpers measure the
/// widest label of the current list and fit the description into whatever
/// remains, so neither overrun can recur.
public enum FeatureOptionLayoutPolicy {
    /// Widest the centered command-line popup ever gets.
    public static let maxCommandLineWidth: Float = 1000
    /// Narrowest command-line popup (matches the passive feature prompt).
    public static let minCommandLineWidth: Float = 320
    /// Clear space kept from each screen edge (40pt total).
    public static let commandLineEdgeMargin: Float = 20

    /// Gap between the widest label and the start of the description column.
    public static let descriptionColumnGap: Float = 24
    /// Smallest remaining width worth drawing a description into.
    public static let minDescriptionWidth: Float = 40

    /// Width of the centered command-line popup for a display `displayWidth`
    /// points wide: capped at `maxCommandLineWidth`, shrunk to keep the edge
    /// margins, floored at `minCommandLineWidth`.
    public static func commandLineWidth(displayWidth: Float) -> Float {
        min(maxCommandLineWidth, max(minCommandLineWidth, displayWidth - commandLineEdgeMargin * 2))
    }

    /// Horizontal position of the description column relative to the row
    /// start: past the marker, the widest label in the list, and one gap.
    public static func descriptionColumnX(
        widestLabelWidth: Float, markerWidth: Float, padX: Float
    ) -> Float {
        padX + markerWidth + widestLabelWidth + descriptionColumnGap
    }

    /// Fits `text` into `maxWidth` points, truncating the tail with "..."
    /// (the codebase's ellipsis spelling) when it does not fit. Returns ""
    /// when nothing — not even the ellipsis — fits.
    public static func fitted(
        _ text: String, maxWidth: Float, measure: (String) -> Float
    ) -> String {
        guard maxWidth > 0, !text.isEmpty else { return "" }
        guard measure(text) > maxWidth else { return text }
        let ellipsis = "..."
        guard measure(ellipsis) < maxWidth else { return "" }
        var kept = text
        while !kept.isEmpty, measure(kept + ellipsis) > maxWidth {
            kept.removeLast()
        }
        return kept.isEmpty ? "" : kept + ellipsis
    }
}

public enum CommandResult {
    /// Command is still active, waiting for more input.
    /// The event was NOT consumed — the engine should fall through to its default behavior.
    case `continue`
    /// The event was consumed by the command — the engine should NOT run its default behavior.
    case handled
    /// Modal prompt input consumed — the command stays active awaiting more
    /// input (used by multi-step command-line flows such as LAYOUT). Behaves
    /// like `handled` for dispatch: anything other than `finished` keeps the
    /// feature command alive.
    case consumed
    /// Command is finished — the processor will call `cancel()` and release it.
    case finished
}

/// Protocol for a stateful, interactive feature command (e.g. CleanSpeckles).
/// The `CADCommandProcessor` routes all unhandled mouse clicks, mouse motion,
/// and key events to the active feature command until it signals `.finished`.
///
/// Conformers must be **class-bound** (`AnyObject`) so the processor can hold
/// a reference and the command can mutate its own internal state.
@MainActor
public protocol FeatureCommand: AnyObject {
    /// Called once when the command becomes active.
    func start(engine: PhrostEngine, processor: CADCommandProcessor)

    /// Called on cancellation (Escape) or when the command finishes normally.
    func cancel(engine: PhrostEngine, processor: CADCommandProcessor)

    /// Left mouse button down in world-space coordinates.
    func handleMouseClick(worldX: Double, worldY: Double, engine: PhrostEngine, processor: CADCommandProcessor) -> CommandResult

    /// Left mouse button release in world-space coordinates.
    func handleMouseUp(worldX: Double, worldY: Double, engine: PhrostEngine, processor: CADCommandProcessor) -> CommandResult

    /// Mouse motion in world-space (called every frame the mouse moves).
    func handleMouseMotion(worldX: Double, worldY: Double, engine: PhrostEngine, processor: CADCommandProcessor)

    /// Key-down events not handled by the main loop (Escape is intercepted before routing).
    func handleKeyDown(scancode: SDL_Scancode, engine: PhrostEngine, processor: CADCommandProcessor) -> CommandResult

    /// Called every frame during `render()` after the crosshair cursor, so the
    /// command can draw visual overlays (selection rectangle, rubber-band lines,
    /// custom cursors, etc.) onto the ImGui foreground draw list.
    /// Use `igGetForegroundDrawList_ViewportPtr(nil)` to draw.
    /// The renderer clips this drawing to the drawing canvas (the area clear
    /// of docked panels such as the ribbon), so overlays never paint over
    /// docked UI. Keep drawing canvas-anchored; anything that must cover UI
    /// belongs in `renderImGui`, not here.
    /// Overlays that must also sit under floating panels (e.g. measurement
    /// lines) may use `igGetBackgroundDrawList(nil)` instead, which renders
    /// before UI windows and takes the same canvas clip.
    func renderOverlay(cam: CameraTransform, engine: PhrostEngine)

    /// Called during the main ImGui rendering phase, allowing the command to
    /// draw standard ImGui windows, popups, and dialogs.
    func renderImGui(engine: PhrostEngine)

    /// Determines whether CAD cursor snapping is active while this command is running.
    var isSnappingEnabled: Bool { get }

    /// In-progress points that should be snap targets during drawing.
    func getDrawingSnapPoints() -> [Vector3]

    /// Called when the user types text into the command line and presses Enter
    /// while this command is active but the text didn't match a registered command.
    /// Returns `.finished` if the command consumed the text and is done;
    /// `.continue` if the text was consumed but the command is still active.
    func handleCommandText(_ text: String, engine: PhrostEngine, processor: CADCommandProcessor) -> CommandResult

    /// Command-line option values that represent the live current setting
    /// (e.g. "ON" for an enabled toggle), used to mark the active row in
    /// the option list. Default empty.
    func activeOptionValues(engine: PhrostEngine) -> Set<String>

    /// Context-sensitive command-line options shown while this feature command
    /// owns the input field.
    func commandTextOptions(for input: String) -> [FeatureCommandTextOption]

    /// Text to seed into the command line when a bare letter key falls
    /// through to the engine with `.continue`. Nil keeps the line closed.
    /// Default: the letter itself when this phase offers chips, so typed
    /// keywords need Enter/Space (or a chip click) to act — never the
    /// keystroke alone.
    func commandLineSeed(forLetter letter: String) -> String?
}

public extension FeatureCommand {
    /// Determines whether CAD cursor snapping is active while this command is running.
    var isSnappingEnabled: Bool { return true }

    /// In-progress points that should be snap targets during drawing.
    /// Default: empty — only multi-point commands override.
    func getDrawingSnapPoints() -> [Vector3] { [] }

    /// Default implementation: does nothing.
    func renderImGui(engine: PhrostEngine) {}
    /// Default: ignore mouse-up (stay active, fall through to default handling).
    func handleMouseUp(worldX: Double, worldY: Double, engine: PhrostEngine, processor: CADCommandProcessor) -> CommandResult { .continue }

    /// Default: ignore command-line text.
    func handleCommandText(_ text: String, engine: PhrostEngine, processor: CADCommandProcessor) -> CommandResult { .continue }

    func commandTextOptions(for input: String) -> [FeatureCommandTextOption] { [] }
    func commandLineSeed(forLetter letter: String) -> String? {
        // Gated on chips: a letter only opens the line when this phase has
        // keywords to answer it. Commands with digit-prefixed keywords
        // (CIRCLE 3P/2P) override to include the already-typed prefix.
        commandTextOptions(for: "").isEmpty ? nil : letter
    }
    func activeOptionValues(engine: PhrostEngine) -> Set<String> { [] }
}

// =========================================================================
// MARK: - Command Metadata (Autocomplete)
// =========================================================================

/// Category for grouping commands in autocomplete suggestions.
public enum CommandCategory: String, CaseIterable, Sendable {
    case draw    = "Draw"
    case modify  = "Modify"
    case view    = "View"
    case layer   = "Layer"
    case block   = "Block"
    case settings = "Settings"
    case lisp    = "Lisp"
}

/// Metadata describing one CAD command for autocomplete and help.
public struct CommandDescriptor: Sendable {
    /// Canonical command name (uppercased, e.g. "MOVE").
    public let canonicalName: String
    /// Alternative short names that trigger the same command.
    public let aliases: [String]
    /// UI grouping category.
    public let category: CommandCategory
    /// Parameter syntax hint displayed in the suggestion popup (e.g. "<name>", "<index|hex>").
    public let syntax: String
    /// One-sentence description of what the command does.
    public let description: String

    /// All strings that match this command (canonical name + all aliases).
    public var allMatches: [String] {
        [canonicalName] + aliases
    }

    public init(
        canonicalName: String,
        aliases: [String] = [],
        category: CommandCategory,
        syntax: String = "",
        description: String = ""
    ) {
        self.canonicalName = canonicalName.uppercased()
        self.aliases = aliases.map { $0.uppercased() }
        self.category = category
        self.syntax = syntax
        self.description = description
    }

    /// Master list of every known command, used for autocomplete matching.
    /// Feature commands that are dynamically registered are added at startup
    /// via `addDynamicDescriptor(_:)`.
    public nonisolated(unsafe) static var allCommands: [CommandDescriptor] = [
        // --- File ---
        CommandDescriptor(canonicalName: "NEW",        aliases: ["N"],             category: .draw,    syntax: "", description: "Create a new blank drawing in a new tab"),
        CommandDescriptor(canonicalName: "OPEN",       aliases: [],                category: .draw,    syntax: "", description: "Open a DXF, DWG or EAB file in a new tab"),
        CommandDescriptor(canonicalName: "CLOSE",      aliases: [],                category: .draw,    syntax: "", description: "Close the active drawing tab"),
        CommandDescriptor(canonicalName: "CLOSEALL",   aliases: [],                category: .draw,    syntax: "", description: "Close all open drawing tabs"),
        CommandDescriptor(canonicalName: "CLOSEALLOTHERS", aliases: [],            category: .draw,    syntax: "", description: "Close all tabs except the active one"),
        CommandDescriptor(canonicalName: "SAVE",       aliases: ["QSAVE"],          category: .draw,    syntax: "", description: "Save the current drawing to its file"),
        CommandDescriptor(canonicalName: "SAVEAS",     aliases: [],                category: .draw,    syntax: "", description: "Save the current drawing as a new file"),
        CommandDescriptor(canonicalName: "DXFVERSION", aliases: ["DXFVER"],        category: .settings, syntax: "[2018|2013|2010|2007|2004|2000|R14|R13|R12|R10]", description: "Set the DXF version used by Save and Save As"),
        CommandDescriptor(canonicalName: "EXPORTPDF",  aliases: ["PDFEXPORT", "EPDF"], category: .draw, syntax: "", description: "Export the current drawing to a PDF file"),
        CommandDescriptor(canonicalName: "-EXPORTPDF", aliases: [],                category: .draw, syntax: "[path]", description: "Export the current layout to PDF from the command line (no dialog)"),
        CommandDescriptor(canonicalName: "PDFIMPORT",  aliases: ["PDFI", "PDF"],   category: .draw,    syntax: "", description: "Import a PDF page as an image underlay"),
        CommandDescriptor(canonicalName: "TABLEFT",    aliases: ["TABL"],          category: .draw,    syntax: "", description: "Move the active drawing tab one position left"),
        CommandDescriptor(canonicalName: "TABRIGHT",   aliases: ["TABR"],          category: .draw,    syntax: "", description: "Move the active drawing tab one position right"),
        CommandDescriptor(canonicalName: "FILETAB",    aliases: [],                category: .draw,    syntax: "", description: "Show the file tabs at the top of the drawing area"),
        CommandDescriptor(canonicalName: "FILETABCLOSE", aliases: [],              category: .draw,    syntax: "", description: "Hide the file tabs at the top of the drawing area"),
        // --- Ribbon (AutoLISP-defined command chrome) ---
        CommandDescriptor(canonicalName: "RIBBON",      aliases: [],               category: .view,    syntax: "", description: "Show or hide the ribbon"),
        CommandDescriptor(canonicalName: "RIBBONCLOSE", aliases: [],               category: .view,    syntax: "", description: "Hide the ribbon"),
        CommandDescriptor(canonicalName: "RIBBONMODE",  aliases: [],               category: .view,    syntax: "[menu|labels|full]", description: "Switch the ribbon between the classic menu bar, labels, and icons + labels"),
        CommandDescriptor(canonicalName: "RIBBONRELOAD", aliases: [],              category: .settings, syntax: "", description: "Re-read the AutoLISP ribbon definition (lisp/ribbon.lsp)"),
        CommandDescriptor(canonicalName: "TABWINDOW",  aliases: ["TABW", "FLOAT"], category: .draw,    syntax: "", description: "Move the active drawing tab into its own window"),
        CommandDescriptor(canonicalName: "TABDOCK",    aliases: ["TABD", "DOCK"],  category: .draw,    syntax: "", description: "Dock the active floating tab back into the main window"),
        CommandDescriptor(canonicalName: "VPORTS",     aliases: [],                category: .view,    syntax: "2V|2H|SINGLE|JOIN|TOGGLE|?", description: "Split the main view into tiled panes showing different tabs"),
        CommandDescriptor(canonicalName: "VSPLIT",     aliases: [],                category: .view,    syntax: "", description: "Split the focused pane side-by-side (VPORTS 2 Vertical)"),
        CommandDescriptor(canonicalName: "HSPLIT",     aliases: [],                category: .view,    syntax: "", description: "Split the focused pane stacked (VPORTS 2 Horizontal)"),
        CommandDescriptor(canonicalName: "UNSPLIT",    aliases: ["CLOSESPLIT"],    category: .view,    syntax: "", description: "Remove all splits, keeping the focused pane (VPORTS SINGLE)"),
        CommandDescriptor(canonicalName: "CLOSEPANE",  aliases: [],                category: .view,    syntax: "", description: "Close the focused pane (VPORTS JOIN)"),
        CommandDescriptor(canonicalName: "VPMAX",      aliases: [],                category: .view,    syntax: "", description: "Maximize the focused pane"),
        CommandDescriptor(canonicalName: "VPMIN",      aliases: [],                category: .view,    syntax: "", description: "Restore the split arrangement saved by VPMAX"),
        CommandDescriptor(canonicalName: "VPEQUAL",    aliases: ["EQUALIZE"],      category: .view,    syntax: "", description: "Resize all split panes to equal sizes"),
        CommandDescriptor(canonicalName: "VPRESIZE",   aliases: [],                category: .view,    syntax: "[+|-]percent", description: "Grow (+) or shrink (-) the focused pane by a percentage of its parent split"),
        // --- Draw ---
        CommandDescriptor(canonicalName: "LINE",       aliases: ["L"],             category: .draw,    syntax: "", description: "Draw a line segment by picking two points"),
        CommandDescriptor(canonicalName: "PLINE",      aliases: ["POLYLINE", "PL"], category: .draw, syntax: "", description: "Draw a multi-segment polyline"),
        CommandDescriptor(canonicalName: "AREA",       aliases: ["AA"],            category: .draw,    syntax: "", description: "Calculate area and perimeter of closed regions"),
        CommandDescriptor(canonicalName: "DIST",       aliases: ["DI"],            category: .draw,    syntax: "", description: "Report distance, angles, and deltas between two points"),
        CommandDescriptor(canonicalName: "ID",         aliases: [],                category: .draw,    syntax: "", description: "Report the coordinates of a picked point"),
        CommandDescriptor(canonicalName: "LIST",       aliases: ["LI", "LS"],      category: .draw,    syntax: "", description: "List type, layer, and geometry of selected entities"),
        CommandDescriptor(canonicalName: "GRADIENT",   aliases: ["GD"],            category: .draw,    syntax: "", description: "Fill a closed boundary with a gradient"),
        CommandDescriptor(canonicalName: "CIRCLE",     aliases: ["C"],             category: .draw,    syntax: "[3P/2P/Ttr]", description: "Draw a circle by center and radius"),
        CommandDescriptor(canonicalName: "ARC",        aliases: ["A"],             category: .draw,    syntax: "", description: "Draw an arc by center, radius, and angles"),
        CommandDescriptor(canonicalName: "RECTANG",    aliases: ["RECTANGLE", "REC", "RECT"], category: .draw, syntax: "", description: "Draw a rectangle by two opposite corners"),
        CommandDescriptor(canonicalName: "ELLIPSE",    aliases: ["EL"],            category: .draw,    syntax: "", description: "Draw an ellipse by center and axes"),
        CommandDescriptor(canonicalName: "HATCH",      aliases: ["H", "BH"],       category: .draw,    syntax: "", description: "Fill a closed boundary with a hatch pattern"),
        CommandDescriptor(canonicalName: "HATCHEDIT",  aliases: ["HE"],            category: .draw,    syntax: "", description: "Edit the selected hatch"),
        CommandDescriptor(canonicalName: "-HATCH",     aliases: [],                category: .draw,    syntax: "[pattern] [scale] [angle]", description: "Fill a closed boundary from the command line"),
        CommandDescriptor(canonicalName: "-TEXT",      aliases: [],                category: .draw,    syntax: "", description: "Place single-line text from the command line"),
        CommandDescriptor(canonicalName: "SPLINE",     aliases: ["SPL"],           category: .draw,    syntax: "", description: "Draw a smooth spline curve through control points"),
        CommandDescriptor(canonicalName: "PENSTROKE",  aliases: ["PSTROKE"],      category: .draw,    syntax: "", description: "Draw with tablet pen capturing pressure and tilt per vertex"),
        CommandDescriptor(canonicalName: "RAY",        aliases: [],                category: .draw,    syntax: "", description: "Draw a ray from a start point in a direction"),
        CommandDescriptor(canonicalName: "XLINE",      aliases: ["XL"],            category: .draw,    syntax: "[Hor/Ver/Ang/Bisect/Offset]", description: "Draw an infinite construction line through a point"),
        CommandDescriptor(canonicalName: "POLYGON",    aliases: ["POL"],           category: .draw,    syntax: "[Inscribed/Circumscribed/Edge]", description: "Draw a regular polygon (sides, center, radius or edge)"),
        CommandDescriptor(canonicalName: "BOUNDARY",   aliases: ["BO"],            category: .draw,    syntax: "", description: "Create a closed region from an interior pick point"),
        CommandDescriptor(canonicalName: "-BOUNDARY",  aliases: [],                category: .draw,    syntax: "", description: "Create a closed region from an interior pick point (command line)"),
        CommandDescriptor(canonicalName: "REGION",     aliases: ["REG"],           category: .draw,    syntax: "", description: "Convert closed loops into region entities"),
        CommandDescriptor(canonicalName: "UNION",      aliases: ["UNI"],           category: .modify,  syntax: "", description: "Merge selected regions into one region"),
        CommandDescriptor(canonicalName: "SUBTRACT",   aliases: ["SU"],            category: .modify,  syntax: "", description: "Subtract cutting regions from target regions"),
        CommandDescriptor(canonicalName: "INTERSECT",  aliases: ["IN"],            category: .modify,  syntax: "", description: "Keep only the overlap common to selected regions"),
        CommandDescriptor(canonicalName: "MASSPROP",   aliases: [],              category: .draw,    syntax: "", description: "Report area, centroid, and moments of inertia of regions"),
        CommandDescriptor(canonicalName: "POINT",      aliases: ["PO"],            category: .draw,    syntax: "", description: "Place point entities (display follows PDMODE/PDSIZE)"),
        CommandDescriptor(canonicalName: "PTYPE",      aliases: ["DDPTYPE"],       category: .settings, syntax: "", description: "Set point display style (PDMODE) and size (PDSIZE)"),
        CommandDescriptor(canonicalName: "DONUT",      aliases: ["DO"],            category: .draw,    syntax: "", description: "Draw a filled ring (inside/outside diameters, FILLMODE honored)"),
        CommandDescriptor(canonicalName: "DRAW",       aliases: ["TOOLS"],         category: .draw,    syntax: "", description: "Open the draw tools palette"),
        CommandDescriptor(canonicalName: "MTEXT",      aliases: ["MT", "T"],       category: .draw,    syntax: "", description: "Place multiline text"),
        CommandDescriptor(canonicalName: "TEXT",       aliases: ["DTEXT", "DT"],   category: .draw,    syntax: "", description: "Place single-line text"),
        CommandDescriptor(canonicalName: "LEADER",     aliases: ["LEAD"], category: .draw, syntax: "", description: "Create a classic leader with text or block content"),
        CommandDescriptor(canonicalName: "QLEADER",    aliases: ["LE"], category: .draw, syntax: "", description: "Create a prompted quick leader"),
        CommandDescriptor(canonicalName: "MLEADER",    aliases: ["MLD"], category: .draw, syntax: "", description: "Create an associative multileader"),
        CommandDescriptor(canonicalName: "MEASURE",    aliases: ["ME"], category: .draw, syntax: "", description: "Place points or blocks at measured intervals along an object"),
        CommandDescriptor(canonicalName: "TABLE",      aliases: ["TB", "DATATABLE"], category: .draw, syntax: "", description: "Insert a data table"),
        CommandDescriptor(canonicalName: "SHEETLISTTABLE", aliases: [], category: .draw, syntax: "", description: "Insert the current sheet set's sheet list table"),
        CommandDescriptor(canonicalName: "CLIP",       aliases: [], category: .modify, syntax: "", description: "Clip blocks, raster images, and PDF underlays"),
        CommandDescriptor(canonicalName: "DIVIDE",     aliases: ["DIV"], category: .draw, syntax: "", description: "Place points or blocks at equal divisions along an object"),
        CommandDescriptor(canonicalName: "MEASUREGEOM", aliases: ["MEASUREGEOMETRY", "MEA", "MG"], category: .draw, syntax: "", description: "Measure geometry: quick measure, distance, area, and angle"),
        CommandDescriptor(canonicalName: "DIMLINEAR",  aliases: ["DLI", "DIMLIN"], category: .draw, syntax: "", description: "Horizontal or vertical dimension between two points"),
        CommandDescriptor(canonicalName: "DIMALIGNED", aliases: ["DAL", "DIMALI", "DIMALIGN"], category: .draw, syntax: "", description: "Dimension parallel to measured distance"),
        CommandDescriptor(canonicalName: "DIMRADIUS",  aliases: ["DRA", "DIMRAD"], category: .draw, syntax: "", description: "Radius dimension for arcs/circles"),
        CommandDescriptor(canonicalName: "DIMDIAMETER",aliases: ["DDI", "DIMDIA"], category: .draw, syntax: "", description: "Diameter dimension for arcs/circles"),
        CommandDescriptor(canonicalName: "DIMANGULAR", aliases: ["DAN", "DIMANG"], category: .draw, syntax: "", description: "Angle dimension between two lines or an arc"),
        CommandDescriptor(canonicalName: "DIMARC",     aliases: ["DAR", "DIMARCLENGTH"], category: .draw, syntax: "", description: "Arc length dimension along a curve"),
        CommandDescriptor(canonicalName: "DIMORDINATE",aliases: ["DOR", "DIMORD"], category: .draw, syntax: "", description: "X or Y ordinate dimension from origin"),
        CommandDescriptor(canonicalName: "DIMJOGGED",  aliases: ["DJO", "DIMJOG", "JOG"], category: .draw, syntax: "", description: "Jogged radius dimension for large radii"),
        CommandDescriptor(canonicalName: "DIMCONTINUE", aliases: ["DCO"], category: .draw, syntax: "", description: "Chain dimensions from the previous extension origin"),
        CommandDescriptor(canonicalName: "DIMBASELINE", aliases: ["DBA"], category: .draw, syntax: "", description: "Stack dimensions from a shared base origin"),
        CommandDescriptor(canonicalName: "DIM", aliases: [], category: .draw, syntax: "", description: "Dimension the selection with the matching type"),
        CommandDescriptor(canonicalName: "CENTERMARK", aliases: ["CM"], category: .draw, syntax: "", description: "Draw a center cross for a circle or arc"),
        CommandDescriptor(canonicalName: "DIMCENTER", aliases: ["DCE"], category: .draw, syntax: "", description: "Draw a center mark for a circle or arc"),
        CommandDescriptor(canonicalName: "-DIMSTYLE",  aliases: [], category: .settings, syntax: "Restore <name> | Save <name> | Apply <name>", description: "Set the current dimension style from the command line"),
        CommandDescriptor(canonicalName: "CENTERLINE", aliases: ["CL"], category: .draw, syntax: "", description: "Draw a centerline between two lines"),
        CommandDescriptor(canonicalName: "DIMREASSOCIATE", aliases: ["DRE"], category: .draw, syntax: "", description: "Re-point a dimension at new extension origins and re-measure"),
        CommandDescriptor(canonicalName: "DIMDISASSOCIATE", aliases: ["DDA"], category: .draw, syntax: "", description: "Drop associativity from dimensions (no-op: dimensions store snapshots)"),
        CommandDescriptor(canonicalName: "DIMEDIT", aliases: ["DED"], category: .draw, syntax: "[Home/New/Rotate/Oblique]", description: "Move, replace, rotate, or oblique dimension text"),
        CommandDescriptor(canonicalName: "DIMTEDIT", aliases: [], category: .draw, syntax: "[Home/New/Left/Right/Center/Angle]", description: "Move or rotate dimension text along the dimension line"),
        CommandDescriptor(canonicalName: "DIMBREAK", aliases: [], category: .draw, syntax: "[Manual/Auto/Remove]", description: "Break dimension lines around crossing geometry"),
        CommandDescriptor(canonicalName: "DIMSPACE", aliases: [], category: .draw, syntax: "", description: "Space dimension lines evenly or align them"),
        CommandDescriptor(canonicalName: "FIND", aliases: [], category: .modify, syntax: "", description: "Find and replace text across the drawing"),
        CommandDescriptor(canonicalName: "TEXTALIGN", aliases: ["TA"], category: .modify, syntax: "[Align/Distribute]", description: "Align or distribute text along a baseline"),
        CommandDescriptor(canonicalName: "TXT2MTXT", aliases: [], category: .modify, syntax: "", description: "Merge single-line texts into one mtext"),
        CommandDescriptor(canonicalName: "FIELD", aliases: [], category: .draw, syntax: "[Date/Filename/Tabname/Area/Length/Sheet]", description: "Insert a live-updating field value"),
        CommandDescriptor(canonicalName: "SELECTSIMILAR", aliases: [], category: .modify, syntax: "[Settings]", description: "Select objects matching a reference (SELECTSIMILARMODE)"),
        CommandDescriptor(canonicalName: "QSELECT", aliases: [], category: .modify, syntax: "", description: "Select objects by type, property, and operator"),
        CommandDescriptor(canonicalName: "FILTER", aliases: ["FI"], category: .modify, syntax: "", description: "Select objects by combined property criteria"),
        CommandDescriptor(canonicalName: "PURGE", aliases: ["PU"], category: .modify, syntax: "", description: "Remove unused definitions (confirms first)"),
        CommandDescriptor(canonicalName: "-PURGE", aliases: [], category: .modify, syntax: "", description: "Remove unused definitions without confirming"),
        CommandDescriptor(canonicalName: "OVERKILL", aliases: [], category: .modify, syntax: "[Yes/No/Settings]", description: "Delete duplicate objects, merge collinear segments (confirms first)"),
        CommandDescriptor(canonicalName: "-OVERKILL", aliases: [], category: .modify, syntax: "", description: "Delete duplicate objects without confirming"),
        CommandDescriptor(canonicalName: "SPELL", aliases: ["SP"], category: .modify, syntax: "", description: "Spell-check drawing text (unavailable: no platform checker reachable)"),
        // --- History ---
        CommandDescriptor(canonicalName: "UNDO",       aliases: ["U"],             category: .modify,  syntax: "[<count>]", description: "Undo the last drawing change (Cmd/Ctrl+Z)"),
        CommandDescriptor(canonicalName: "REDO",       aliases: [],                category: .modify,  syntax: "[<count>]", description: "Re-apply the last undone change (Cmd/Ctrl+Y)"),
        // --- Modify ---
        CommandDescriptor(canonicalName: "MOVE",       aliases: ["M"],             category: .modify,  syntax: "", description: "Move selected entities by picking two points"),
        CommandDescriptor(canonicalName: "ROTATE",     aliases: ["RO"],            category: .modify,  syntax: "", description: "Rotate selected entities around their collective center"),
        CommandDescriptor(canonicalName: "SCALE",      aliases: ["SC"],            category: .modify,  syntax: "", description: "Scale selected entities around their collective center"),
        CommandDescriptor(canonicalName: "STRETCH",    aliases: ["S"],             category: .modify,  syntax: "", description: "Stretch vertices inside a crossing window"),
        CommandDescriptor(canonicalName: "MIRROR",      aliases: ["MI"],            category: .modify,  syntax: "", description: "Mirror selected entities across a mirror line"),
        CommandDescriptor(canonicalName: "BREAK",       aliases: ["BR"],            category: .modify,  syntax: "", description: "Erase the span between two break points on an object"),
        CommandDescriptor(canonicalName: "BREAKATPOINT", aliases: [],               category: .modify,  syntax: "", description: "Split an object at one point with no gap"),
        CommandDescriptor(canonicalName: "ALIGN",      aliases: ["AL"],             category: .modify,  syntax: "", description: "Align objects by matching two pairs of points (move, rotate, optionally scale)"),
        CommandDescriptor(canonicalName: "ERASE",      aliases: ["E"],             category: .modify,  syntax: "", description: "Delete all currently selected entities"),
        CommandDescriptor(canonicalName: "COPY",       aliases: ["CO", "CP"],      category: .modify,  syntax: "", description: "Duplicate selected entities within the drawing"),
        CommandDescriptor(canonicalName: "COPYCLIP",   aliases: [],                category: .modify,  syntax: "", description: "Copy selected entities to clipboard (Ctrl+C)"),
        CommandDescriptor(canonicalName: "COPYBASE",   aliases: [],                category: .modify,  syntax: "", description: "Copy selected entities to clipboard with a base point (Ctrl+Shift+C)"),
        CommandDescriptor(canonicalName: "PASTECLIP",  aliases: [],                category: .modify,  syntax: "", description: "Paste clipboard entities at a picked insertion point (Ctrl+V)"),
        CommandDescriptor(canonicalName: "PASTEORIG",  aliases: [],                category: .modify,  syntax: "", description: "Paste clipboard entities at original coordinates"),
        CommandDescriptor(canonicalName: "PASTEBLOCK", aliases: [],                category: .modify,  syntax: "", description: "Paste clipboard entities as a new anonymous block (Ctrl+Shift+V)"),
        CommandDescriptor(canonicalName: "CLEANSPECKLES", aliases: ["CS", "SPECKLES"], category: .modify, syntax: "", description: "Remove tiny/speckle entities from the drawing"),
        CommandDescriptor(canonicalName: "TEXTEDIT",   aliases: ["DDEDIT", "ED", "TEDIT"], category: .modify, syntax: "", description: "Edit text, multiline text, and attribute values"),
        CommandDescriptor(canonicalName: "DRAWORDER",  aliases: ["DR"],            category: .modify,  syntax: "[Above/Under/Front/Back]", description: "Change the draw order of selected entities"),
        CommandDescriptor(canonicalName: "CHPROP",     aliases: [],                category: .modify,  syntax: "", description: "Change color, layer, linetype, or lineweight of selected entities"),
        CommandDescriptor(canonicalName: "CHANGE",     aliases: [],                category: .modify,  syntax: "", description: "Change properties of selected entities (legacy form)"),
        CommandDescriptor(canonicalName: "JOIN",       aliases: ["J"],             category: .modify,  syntax: "", description: "Join selected line entities into polylines"),
        CommandDescriptor(canonicalName: "TRIM",       aliases: ["TR"],            category: .modify,  syntax: "", description: "Trim lines at intersections — click the side to remove"),
        CommandDescriptor(canonicalName: "EXTEND",     aliases: ["EX"],            category: .modify,  syntax: "", description: "Extend open objects to boundary edges — click near the end to extend"),
        CommandDescriptor(canonicalName: "FILLET",     aliases: ["F"],            category: .modify,  syntax: "", description: "Round corners between objects using an exact tangent arc"),
        CommandDescriptor(canonicalName: "CHAMFER",    aliases: ["CHA", "BEVEL"], category: .modify,  syntax: "", description: "Bevel corners using distances or a distance and angle"),
        CommandDescriptor(canonicalName: "OFFSET",     aliases: ["O"],            category: .modify,  syntax: "", description: "Create a parallel copy at a distance or through a point"),
        CommandDescriptor(canonicalName: "OFFSETGAPTYPE", aliases: [],            category: .settings, syntax: "[0|1|2]", description: "Polyline offset corner style: 0 extend, 1 fillet, 2 chamfer"),
        CommandDescriptor(canonicalName: "ARRAY", aliases: ["AR"], category: .modify, syntax: "", description: "Create a rectangular, polar, or path array"),
        CommandDescriptor(canonicalName: "ARRAYRECT", aliases: ["ARRAYR"], category: .modify, syntax: "", description: "Create an associative rectangular array"),
        CommandDescriptor(canonicalName: "ARRAYPOLAR", aliases: ["ARRAYP"], category: .modify, syntax: "", description: "Create an associative polar array"),
        CommandDescriptor(canonicalName: "ARRAYPATH", aliases: ["ARRAYPA"], category: .modify, syntax: "", description: "Create an associative path array"),
        CommandDescriptor(canonicalName: "ARRAYEDIT", aliases: [], category: .modify, syntax: "", description: "Select and edit an associative array"),
        CommandDescriptor(canonicalName: "ARRAYCLOSE", aliases: [], category: .modify, syntax: "", description: "Close array editing or source-edit mode"),
        CommandDescriptor(canonicalName: "-ARRAYCLOSE", aliases: [], category: .modify, syntax: "[Yes|No]", description: "Close array source editing from the command line"),
        CommandDescriptor(canonicalName: "ARRAYCLASSIC", aliases: [], category: .modify, syntax: "", description: "Create a legacy non-associative rectangular or polar array"),
        CommandDescriptor(canonicalName: "-ARRAY", aliases: [], category: .modify, syntax: "", description: "Create a non-associative rectangular or polar array from prompts"),
        CommandDescriptor(canonicalName: "ARRAYASSOCIATIVITY", aliases: [], category: .settings, syntax: "[0|1]", description: "Set whether new arrays are associative"),
        CommandDescriptor(canonicalName: "ARRAYEDITSTATE", aliases: [], category: .settings, syntax: "", description: "Display whether array source editing is active"),
        CommandDescriptor(canonicalName: "ARRAYTYPE", aliases: [], category: .settings, syntax: "[0|1|2]", description: "Set the default array type: rectangular, path, or polar"),
        CommandDescriptor(canonicalName: "EXPLODE", aliases: ["X"], category: .modify, syntax: "", description: "Break a compound object into its component elements"),
        CommandDescriptor(canonicalName: "MATCHPROP",   aliases: ["MA", "MATCH"],  category: .modify,  syntax: "", description: "Copy properties from one entity to others"),
        CommandDescriptor(canonicalName: "TORIENT",    aliases: ["TOR", "TEXTO"], category: .modify, syntax: "", description: "Rotate text individually to an absolute or most-readable angle"),
        CommandDescriptor(canonicalName: "SPLINEDIT",  aliases: ["SPLINEEDIT", "SPE"], category: .modify, syntax: "", description: "Edit an existing spline (reverse, convert to polyline, etc.)"),
        CommandDescriptor(canonicalName: "PEDIT",  aliases: ["PE"], category: .modify, syntax: "", description: "Edit polylines: open/close, join, width, vertex, fit/spline, reverse, taper"),
        CommandDescriptor(canonicalName: "MLEADEREDIT", aliases: ["MLE"], category: .modify, syntax: "", description: "Add or remove leader branches and edit multileader content"),
        CommandDescriptor(canonicalName: "MLEADERALIGN", aliases: ["MLA"], category: .modify, syntax: "", description: "Align and distribute selected multileader content"),
        CommandDescriptor(canonicalName: "MLEADERCOLLECT", aliases: ["MLC"], category: .modify, syntax: "", description: "Collect selected block multileaders into one multileader"),
        // --- View ---
        CommandDescriptor(canonicalName: "SELECTALL",  aliases: ["SELALL"],        category: .view,    syntax: "", description: "Select all entities in the active layer"),
        CommandDescriptor(canonicalName: "ZOOM",        aliases: ["Z"],             category: .view,    syntax: "", description: "Zoom: All/Center/Dynamic/Extents/Left/Previous/Right/Scale/Object/Window"),
        CommandDescriptor(canonicalName: "ZOOMEXTENTS",aliases: ["ZOOME"],         category: .view,    syntax: "", description: "Zoom to fit all entities in the viewport"),
        CommandDescriptor(canonicalName: "VIEW",       aliases: ["V", "VIEWS"],     category: .view,    syntax: "[name|index]", description: "List, select, or cycle model and sheet views"),
        CommandDescriptor(canonicalName: "LAYOUT",     aliases: ["SHEET", "LO", "-LAYOUT"], category: .view, syntax: "[Copy/Delete/New/Template/Rename/SAveas/Set/?]", description: "Manage sheet layouts"),
        CommandDescriptor(canonicalName: "MODEL",      aliases: ["2DVIEW"],        category: .view,    syntax: "", description: "Switch to the DXF 2D model-space view"),
        CommandDescriptor(canonicalName: "NEXTVIEW",   aliases: ["VIEWNEXT"],      category: .view,    syntax: "", description: "Switch to the next model or sheet view"),
        CommandDescriptor(canonicalName: "PREVIOUSVIEW", aliases: ["PREVVIEW", "VIEWPREV"], category: .view, syntax: "", description: "Switch to the previous model or sheet view"),
        CommandDescriptor(canonicalName: "AALINES",    aliases: [],                category: .view,    syntax: "", description: "Toggle anti-aliased line rendering on/off"),
        CommandDescriptor(canonicalName: "REDRAW",     aliases: ["R"],             category: .view,    syntax: "", description: "Refresh the viewport display"),
        CommandDescriptor(canonicalName: "REGEN",      aliases: ["REA"],           category: .view,    syntax: "", description: "Regenerate the drawing from its database"),
        CommandDescriptor(canonicalName: "TOOLBAR",    aliases: ["TO"],            category: .view,    syntax: "", description: "Show or hide the toolbar (ribbon)"),
        CommandDescriptor(canonicalName: "PSPACE",     aliases: ["PS"],            category: .view,    syntax: "", description: "Switch to paper space"),
        CommandDescriptor(canonicalName: "MSPACE",     aliases: ["MS"],            category: .view,    syntax: "", description: "Switch to model space"),
        CommandDescriptor(canonicalName: "MVIEW",      aliases: ["MV"],            category: .view,    syntax: "[?|NEW|x1,y1 x2,y2|ON id|OFF id|S scale id|T degrees id|LOCK id|UNLOCK id|MOVE id x,y|DELETE id]", description: "List, create, or control paper-space floating viewports"),
        CommandDescriptor(canonicalName: "CHSPACE",    aliases: [],                 category: .modify,  syntax: "", description: "Move selected entities between paper and model space"),
        CommandDescriptor(canonicalName: "PROPERTIES", aliases: ["PROPS", "PR", "CH", "MO"], category: .view, syntax: "", description: "Show/hide the properties panel"),
        CommandDescriptor(canonicalName: "GROUP",      aliases: ["G"],             category: .modify,  syntax: "", description: "Create a lightweight named or unnamed object group"),
        CommandDescriptor(canonicalName: "UNGROUP",    aliases: [],                category: .modify,  syntax: "[Name|All]", description: "Disassociate objects from a group"),
        CommandDescriptor(canonicalName: "NAV",        aliases: ["RADIALNAV"],     category: .view,    syntax: "", description: "Show/hide the radial navigation tool"),
        CommandDescriptor(canonicalName: "PAN",        aliases: ["P"],             category: .view,    syntax: "", description: "Pan the view by clicking and dragging"),
        CommandDescriptor(canonicalName: "-PAN",       aliases: [],                category: .view,    syntax: "", description: "Pan the view by specifying a displacement vector"),
        CommandDescriptor(canonicalName: "UCS",        aliases: [],                category: .view,    syntax: "[World/3point/View/Z/Origin/Prev] <World>", description: "Define the planar user coordinate system"),
        CommandDescriptor(canonicalName: "PLAN",       aliases: [],                category: .view,    syntax: "[Current ucs/Ucs/World] <Current>", description: "Align the view to the current or World UCS XY plane and zoom to extents"),
        CommandDescriptor(canonicalName: "DVIEW",      aliases: ["DV"],            category: .view,    syntax: "", description: "Dynamic view: twist the 2D view angle"),
        CommandDescriptor(canonicalName: "VIEWCTR",    aliases: [],                category: .view,    syntax: "", description: "Display the center of the current viewport (read-only system variable)"),
        CommandDescriptor(canonicalName: "VIEWSIZE",   aliases: [],                category: .view,    syntax: "", description: "Display the height of the current viewport (read-only system variable)"),
        CommandDescriptor(canonicalName: "SNAPANG",    aliases: [],                category: .settings, syntax: "<degrees>", description: "Set the crosshair and ortho rotation angle"),
        // --- Layer ---
        CommandDescriptor(canonicalName: "LAYER",      aliases: ["LA"],            category: .layer,   syntax: "", description: "Show/hide the layer panel"),
        CommandDescriptor(canonicalName: "-LAYER",     aliases: ["-LA"],           category: .layer,   syntax: "?/Make/Set/New/Rename/Delete/On/Off/Color/Ltype/LWeight/Transparency/Plot/NoPlot/Description/Reconcile/Lock/Unlock/Freeze/Thaw/VPFreeze/VPThaw/State <args>", description: "Manage layers from the command line"),
        CommandDescriptor(canonicalName: "LAYERSORT", aliases: ["LASORT"], category: .layer, syntax: "[Name|On|Color|Linetype|Lineweight|Opacity|Plot|Used] [Asc|Desc]", description: "Sort layers in the Layers panel by property; repeat a key to toggle direction"),
        CommandDescriptor(canonicalName: "LAYERMOVE",    aliases: ["LM", "LAYMOVE"], category: .layer, syntax: "", description: "Move selected entities to a different layer (autocomplete prompt)"),
        CommandDescriptor(canonicalName: "LAYOFF",     aliases: [],                category: .layer,   syntax: "", description: "Turn off the layer of a selected object (pick-driven)"),
        CommandDescriptor(canonicalName: "LAYON",      aliases: [],                category: .layer,   syntax: "", description: "Turn on the layer of a selected object (pick-driven)"),
        CommandDescriptor(canonicalName: "LAYISO",     aliases: [],                category: .layer,   syntax: "[Settings]", description: "Isolate the layer of a selected object; others hidden or faded"),
        CommandDescriptor(canonicalName: "LAYUNISO",   aliases: [],                category: .layer,   syntax: "", description: "Restore layers hidden by the most recent LAYISO"),
        CommandDescriptor(canonicalName: "LAYMCUR",    aliases: ["AI_MOLC"],        category: .layer,   syntax: "", description: "Make the layer of a selected object current"),
        CommandDescriptor(canonicalName: "LAYMCH",     aliases: [],                category: .layer,   syntax: "", description: "Change selected entities to the layer of a picked destination object"),
        CommandDescriptor(canonicalName: "LAYERSTATE", aliases: ["-LAYERSTATE"],   category: .layer,   syntax: "Save <name> | Restore <name> | Delete <name> | Rename <old> <new> | List | Export <name> <path> | Import <path>", description: "Save, restore, and share named layer settings snapshots"),
        CommandDescriptor(canonicalName: "LAYERP",     aliases: [],                category: .layer,   syntax: "", description: "Restore the previous layer settings"),
        CommandDescriptor(canonicalName: "LAYFRZ",     aliases: ["LAYFREEZE"],     category: .layer,   syntax: "<name>", description: "Freeze a layer by name"),
        CommandDescriptor(canonicalName: "LAYTHW",     aliases: ["LAYTHAW"],       category: .layer,   syntax: "<name>", description: "Thaw a layer by name"),
        CommandDescriptor(canonicalName: "LAYLCK",     aliases: ["LAYLOCK"],       category: .layer,   syntax: "<name>", description: "Lock a layer by name"),
        CommandDescriptor(canonicalName: "LAYULK",     aliases: ["LAYUNLOCK"],     category: .layer,   syntax: "<name>", description: "Unlock a layer by name"),
        CommandDescriptor(canonicalName: "LAYDEL",     aliases: ["LAYDELETE"],     category: .layer,   syntax: "<name>", description: "Delete a layer and its entities by name"),
        CommandDescriptor(canonicalName: "LAYMRG",     aliases: ["LAYMERGE"],      category: .layer,   syntax: "<source,...> <target>", description: "Merge source layers into a target layer, then delete the sources"),
        CommandDescriptor(canonicalName: "LAYWALK",    aliases: [],                category: .layer,   syntax: "[<name>]", description: "List layers, or isolate one layer to inspect it"),
        CommandDescriptor(canonicalName: "COPYTOLAYER", aliases: [],               category: .layer,   syntax: "<name>", description: "Copy selected entities onto another layer"),
        CommandDescriptor(canonicalName: "VPLAYER",    aliases: [],                category: .layer,   syntax: "Freeze/Thaw/Reset/List <layer> <viewportId>", description: "Freeze or thaw layers in one paper-space viewport"),
        // --- Block ---
        CommandDescriptor(canonicalName: "BLOCK",      aliases: ["B", "BMAKE"],     category: .block,   syntax: "<name>", description: "Create a new block from selected entities"),
        CommandDescriptor(canonicalName: "WBLOCK",     aliases: ["W"],             category: .block,   syntax: "", description: "Write a block or entities to a drawing file"),
        CommandDescriptor(canonicalName: "BEDIT",      aliases: ["EDITBLOCK", "BE"], category: .block,  syntax: "", description: "Edit the selected block reference in-place"),
        CommandDescriptor(canonicalName: "BCLOSE",     aliases: [],                category: .block,   syntax: "", description: "Close the block editor and save changes"),
        CommandDescriptor(canonicalName: "BLOCKS",     aliases: ["BLOCKPANEL"],    category: .block,   syntax: "", description: "Show/hide the block panel"),
        CommandDescriptor(canonicalName: "BLOCKSPALETTE", aliases: [], category: .block, syntax: "", description: "Show the Blocks palette"),
        CommandDescriptor(canonicalName: "BLOCKSPALETTECLOSE", aliases: [], category: .block, syntax: "", description: "Hide the Blocks palette"),
        CommandDescriptor(canonicalName: "INSERT",     aliases: ["I", "-I", "-INSERT"], category: .block, syntax: "", description: "Insert a block or drawing file as a block reference"),
        CommandDescriptor(canonicalName: "XATTACH",    aliases: ["XA"],            category: .block,   syntax: "", description: "Attach a drawing as an external reference"),
        CommandDescriptor(canonicalName: "XREF",       aliases: ["XR", "ER", "EXTERNALREFERENCES"], category: .block, syntax: "", description: "Show/hide the External References palette"),
        CommandDescriptor(canonicalName: "ATTACH",     aliases: [],                category: .block,   syntax: "", description: "Attach a drawing, image, or PDF as a live reference"),
        CommandDescriptor(canonicalName: "IMAGEATTACH", aliases: ["IAT"],          category: .block,   syntax: "", description: "Attach a raster image as a live reference"),
        CommandDescriptor(canonicalName: "PDFATTACH",  aliases: [],                category: .block,   syntax: "", description: "Attach a PDF page as a live underlay reference"),
        CommandDescriptor(canonicalName: "-ATTACH",    aliases: [],                category: .block,   syntax: "", description: "Attach a reference file from the command line"),
        CommandDescriptor(canonicalName: "-XREF",      aliases: [],                category: .block,   syntax: "", description: "Manage external references from the command line"),
        CommandDescriptor(canonicalName: "XBIND",      aliases: ["XB"],           category: .block,   syntax: "", description: "Bind one xref-dependent layer, style, or linetype into the host"),
        CommandDescriptor(canonicalName: "REFEDIT",    aliases: [],                category: .block,   syntax: "", description: "Edit a block or xref in place"),
        CommandDescriptor(canonicalName: "REFCLOSE",   aliases: [],                category: .block,   syntax: "", description: "Save or discard in-place reference edits"),
        CommandDescriptor(canonicalName: "NCOPY",      aliases: [],                category: .modify,  syntax: "", description: "Copy nested geometry out of blocks and xrefs"),
        CommandDescriptor(canonicalName: "MLINE",      aliases: ["ML"],           category: .draw,    syntax: "", description: "Draw multilines with justification/scale/style options"),
        CommandDescriptor(canonicalName: "MLSTYLE",    aliases: [],                category: .draw,    syntax: "", description: "Manage multiline styles (offsets, current style)"),
        CommandDescriptor(canonicalName: "ALIASEDIT",  aliases: [],                category: .settings, syntax: "", description: "Edit and reload user command aliases"),
        // --- Settings ---
        CommandDescriptor(canonicalName: "STYLE",      aliases: ["ST"], category: .settings, syntax: "", description: "Create and edit text styles"),
        CommandDescriptor(canonicalName: "PAGESETUP",  aliases: [], category: .settings, syntax: "", description: "Manage page setups for the active layout"),
        CommandDescriptor(canonicalName: "PLOT",      aliases: ["PRINT"], category: .draw, syntax: "", description: "Plot the active layout to PDF (page setup)"),
        CommandDescriptor(canonicalName: "PREVIEW",   aliases: [], category: .view, syntax: "", description: "Preview the active layout as plotted"),
        CommandDescriptor(canonicalName: "PUBLISH",   aliases: [], category: .draw, syntax: "", description: "Batch-publish drawing sheets to PDF"),
        CommandDescriptor(canonicalName: "+PUBLISH",  aliases: [], category: .draw, syntax: "[file.dsd]", description: "Batch-publish, preloading a sheet list file"),
        CommandDescriptor(canonicalName: "-PUBLISH",  aliases: [], category: .draw, syntax: "[file.dsd]", description: "Publish a sheet list file from the command line (foreground, CSV log)"),
        CommandDescriptor(canonicalName: "NEWSHEETSET", aliases: [], category: .draw, syntax: "<name> [file.dst]", description: "Create a new sheet set data file"),
        CommandDescriptor(canonicalName: "OPENSHEETSET", aliases: [], category: .draw, syntax: "[file.dst]", description: "Open a sheet set data file with zero DWG opens"),
        CommandDescriptor(canonicalName: "SHEETSET",  aliases: ["SSM"], category: .draw, syntax: "", description: "Show the Sheet Set Manager (command-line tree until the palette lands)"),
        CommandDescriptor(canonicalName: "SHEETSETHIDE", aliases: [], category: .draw, syntax: "", description: "Hide the Sheet Set Manager"),
        CommandDescriptor(canonicalName: "-PUBLISHSET", aliases: [], category: .draw, syntax: "<file.dst> [setup] [override]", description: "Publish a sheet set to PDF from the command line (foreground, CSV log)"),
        CommandDescriptor(canonicalName: "-TRANSMITSET", aliases: [], category: .draw, syntax: "<file.dst> <folder> [scope]", description: "Archive a sheet set and its drawings to a folder (foreground)"),
        CommandDescriptor(canonicalName: "PLACEVIEW", aliases: [], category: .draw, syntax: "\"<model.dxf>\" <view> <scale> [paperX paperY]", description: "Place a named model view on the active sheet at an exact scale"),
        CommandDescriptor(canonicalName: "PLACECALLOUT", aliases: [], category: .draw, syntax: "\"<model.dxf>\" <view> <block> [paperX paperY] [TAG=value ...]", description: "Place a callout block for a named model view with sheet and view attributes"),
        CommandDescriptor(canonicalName: "-PAGESETUP", aliases: [], category: .settings, syntax: "", description: "Assign a page setup from the command line"),
        CommandDescriptor(canonicalName: "-PLOT",      aliases: [], category: .draw, syntax: "", description: "Configure and run a plot from the command line"),
        CommandDescriptor(canonicalName: "PSETUPIN",   aliases: [], category: .settings, syntax: "[file]", description: "Import page setups from another drawing"),
        CommandDescriptor(canonicalName: "-PSETUPIN",  aliases: [], category: .settings, syntax: "", description: "Import page setups from the command line"),
        CommandDescriptor(canonicalName: "SCALELISTEDIT", aliases: [], category: .settings, syntax: "[List|Add <factor>|Delete <n>|Reset]", description: "Edit the drawing custom scale list"),
        CommandDescriptor(canonicalName: "-SCALELISTEDIT", aliases: [], category: .settings, syntax: "[List|Add <factor>|Delete <n>|Reset]", description: "Edit the drawing custom scale list (command line)"),
        CommandDescriptor(canonicalName: "STYLESMANAGER", aliases: [], category: .settings, syntax: "", description: "Open the plot styles folder"),
        CommandDescriptor(canonicalName: "PLOTTERMANAGER", aliases: [], category: .settings, syntax: "", description: "Open the plotters folder"),
        CommandDescriptor(canonicalName: "MLEADERSTYLE", aliases: ["MLS"], category: .settings, syntax: "", description: "Create and edit multileader styles"),
        CommandDescriptor(canonicalName: "THEME",      aliases: [], category: .settings, syntax: "[Dark/Light/Latte/Frappe/Macchiato/Mocha/Candy/Galaxy/Next/?]", description: "Choose the UI theme at a sub-prompt (bare THEME opens it; DARKMODE/LIGHTMODE are direct)"),
        CommandDescriptor(canonicalName: "DARKMODE",   aliases: [], category: .settings, syntax: "", description: "Switch to the dark UI theme"),
        CommandDescriptor(canonicalName: "LIGHTMODE",  aliases: [], category: .settings, syntax: "", description: "Switch to the light UI theme"),
        CommandDescriptor(canonicalName: "SETUP",      aliases: [], category: .settings, syntax: "", description: "Re-open the Welcome to Zephyr setup (theme, workspace layout, DWG)"),
        CommandDescriptor(canonicalName: "FPS",        aliases: [],                        category: .settings, syntax: "", description: "Toggle FPS counter in the title bar"),
        CommandDescriptor(canonicalName: "AUTOCONTRAST", aliases: ["CONTRAST", "TRUECOLORCONTRAST"], category: .settings, syntax: "[ON|OFF]", description: "Toggle auto-contrast clamping for 24-bit TrueColors and gradients"),
        CommandDescriptor(canonicalName: "DWGBACKEND", aliases: ["DWGIO"], category: .settings, syntax: "[ODA|Native]", description: "Switch DWG I/O between ODA FileConverter and the built-in codec (reloads the active DWG)"),
        CommandDescriptor(canonicalName: "SET-BACKGROUND", aliases: ["SETBG", "BACKGROUND"], category: .settings, syntax: "<index|hex>", description: "Set viewport background color (ACI index 1-255 or hex RRGGBB)"),
        CommandDescriptor(canonicalName: "GRID",            aliases: [],                category: .settings, syntax: "", description: "Toggle the background grid on/off"),
        CommandDescriptor(canonicalName: "STARFIELD",     aliases: ["STARS"],       category: .settings, syntax: "[ON|OFF]", description: "Toggle the Galactic Purple starfield panorama (blinking stars that drift like a panorama)"),
        CommandDescriptor(canonicalName: "SNAP",            aliases: ["GRIDSNAP", "SNAPUNIT"], category: .settings, syntax: "[ON|OFF|Aspect|<spacing>]", description: "Toggle grid snap; set the exact snap spacing (F9)"),
        CommandDescriptor(canonicalName: "GRIDSPACING",     aliases: ["GRIDUNIT"],    category: .settings, syntax: "[Aspect|Snap|<value>|<n>X]", description: "Set the display grid spacing; Aspect sets X/Y separately"),
        CommandDescriptor(canonicalName: "GRIDMAJOR",        aliases: [],                category: .settings, syntax: "<n>", description: "Major grid line every N lines"),
        CommandDescriptor(canonicalName: "GRIDORIGIN",      aliases: [],                category: .settings, syntax: "<x> <y>", description: "Set the grid origin in world coordinates (two prompted numbers)"),
        CommandDescriptor(canonicalName: "SPLINETESS",  aliases: ["SPLINESEGS"],   category: .settings, syntax: "[value]", description: "Set or show the legacy spline fallback density divisor (higher = smoother, default 5000); interactive curves use automatic screen-space tessellation"),
        CommandDescriptor(canonicalName: "SIMPLIFY",        aliases: ["SIMP", "COMPLEX", "COMPLEXBLOCKS"], category: .settings, syntax: "[ON|OFF]", description: "Toggle or set the simplification of complex block references to bounding boxes on/off"),
        CommandDescriptor(canonicalName: "SIMPLIFYPOLY",    aliases: ["SIMPPOLY", "COMPLEXPOLY", "SIMPLIFYPOLYLINES"], category: .settings, syntax: "[ON|OFF]", description: "Toggle or set the simplification of dense polylines on/off"),
        CommandDescriptor(canonicalName: "BLOCKLOD",        aliases: [],                category: .settings, syntax: "[ON|OFF]", description: "Toggle or set automatic zoom-gated collapsing of small block inserts to triangle boxes on/off"),
        // --- Snap Toggles ---
        CommandDescriptor(canonicalName: "POLAR",           aliases: [],                category: .settings, syntax: "", description: "Toggle polar tracking on/off"),
        CommandDescriptor(canonicalName: "POLARANG",        aliases: [],                category: .settings, syntax: "<degrees>", description: "Set polar angle increment (e.g. 15, 30, 45, 90)"),
        CommandDescriptor(canonicalName: "OTRACK",          aliases: [],                category: .settings, syntax: "", description: "Toggle object snap tracking on/off"),
        CommandDescriptor(canonicalName: "OSNAP",           aliases: [],                category: .settings, syntax: "", description: "Toggle running object snaps on/off (F3)"),
        CommandDescriptor(canonicalName: "COMMANDLINE",     aliases: ["CLI"],           category: .view,     syntax: "", description: "Show or hide the command line"),
        CommandDescriptor(canonicalName: "CLEANSCREENON",   aliases: [],                category: .view,     syntax: "", description: "Hide ribbon and panels to maximize the canvas"),
        CommandDescriptor(canonicalName: "CLEANSCREENOFF",  aliases: [],                category: .view,     syntax: "", description: "Restore ribbon and panels hidden by CLEANSCREENON"),
        CommandDescriptor(canonicalName: "EXTENSION",       aliases: ["EXT"],           category: .settings, syntax: "", description: "Toggle extension snapping on/off"),
        CommandDescriptor(canonicalName: "ORTHO",          aliases: [],                category: .settings, syntax: "", description: "Toggle ortho mode (F8) — constrain cursor to cardinal axes"),
        CommandDescriptor(canonicalName: "DYNMODE",        aliases: [],                category: .settings, syntax: "[-3..3]", description: "Dynamic Input mode: 0 off, 1 pointer, 2 dimensional, 3 both; negative stores off (F12 toggles sign)"),
        CommandDescriptor(canonicalName: "DYNPROMPT",      aliases: [],                category: .settings, syntax: "[0|1]", description: "Dynamic prompts at cursor: 1 shows Down-arrow option list, 0 hides it"),
        CommandDescriptor(canonicalName: "PLINEWID",       aliases: [],                category: .settings, syntax: "<width>", description: "Default polyline width for new PLINE segments (Width/Halfwidth update it)"),
        CommandDescriptor(canonicalName: "LASSO",          aliases: ["PICKDRAG"],      category: .settings, syntax: "[ON|OFF]", description: "Toggle press-and-drag lasso selection on/off (AutoCAD Options > Selection)"),
        CommandDescriptor(canonicalName: "UNITS",          aliases: ["UN", "UNIT", "DDUNITS"], category: .settings, syntax: "[mm|cm|m|in|ft|yd]", description: "Set or display the drawing base unit"),
        CommandDescriptor(canonicalName: "DIMSTYLE",       aliases: ["D", "DST"], category: .settings, syntax: "", description: "Manage dimension styles"),
        CommandDescriptor(canonicalName: "SETUISCALE",     aliases: ["ZOOMUI", "UISCALE"], category: .settings, syntax: "[scale|AUTO]", description: "Override UI zoom (1.0=100%, 1.5=150%, AUTO=system DPI)"),
        CommandDescriptor(canonicalName: "LANGUAGE",       aliases: ["LANG", "UILANGUAGE", "FONTLANG"], category: .settings, syntax: "<profile>", description: "Set the UI font glyph profile without translating UI text"),

        // --- System ---
        CommandDescriptor(canonicalName: "INSTALLODA",  aliases: ["ODAINSTALL"],   category: .settings, syntax: "", description: "Download and install ODA FileConverter for DWG support"),
        CommandDescriptor(canonicalName: "CHECKUPDATE", aliases: ["CHECKFORUPDATES", "UPDATECHECK"], category: .settings, syntax: "", description: "Check GitHub Releases for a newer Zephyr build"),
        CommandDescriptor(canonicalName: "-CHECKUPDATE", aliases: [], category: .settings, syntax: "", description: "Check for updates and report to the command line only"),
    ]
}

// =========================================================================
// MARK: - CADCommandProcessor
// =========================================================================

/// Encapsulates the CAD command-line entry system: command state, execution,
/// and click/motion handling during active two-point commands (MOVE, ROTATE, SCALE).
///
/// Held by `PhrostEngine` as a single `commandProcessor` property.
/// All command state and logic lives here; the engine only retains direct-action
/// methods (`deleteSelected`, `selectAll`, `zoomExtents`) that are also called
/// from keyboard shortcuts.
@MainActor
public final class CADCommandProcessor {
    // MARK: Command State

    /// Active command name, e.g. "MOVE", "ROTATE", nil when idle.
    public internal(set) var activeCommand: String? = nil
    /// Prompt text to display during command execution.
    public internal(set) var commandPrompt: String? = nil
    /// Whether the command line input is open for typing.
    public var commandLineActive: Bool = false
    /// Current command text buffer.
    public var commandBuffer: String = ""
    /// Stored reference point for two-point commands (MOVE, etc.).
    public internal(set) var commandRefPoint: (Double, Double)? = nil
    /// True when an active command (e.g. MOVE, ROTATE, SCALE, COPY) was
    /// invoked without a pre-existing selection and is currently waiting
    /// for the user to select objects before proceeding.
    public internal(set) var isSelectingObjects: Bool = false
    /// Autocomplete selection index into the current match list (0-based).
    public var commandSelectionIndex: Int = 0
    /// Last text for which matches were computed (avoids recalc every frame).
    private let commandMatcher = CADCommandMatcher()
    internal var _lastMatchInput: String {
        get { commandMatcher.lastInput }
        set { commandMatcher.lastInput = newValue }
    }
    /// Cached autocomplete matches.
    internal var _cachedMatches: [(descriptor: CommandDescriptor, matchingAlias: String)] {
        get { commandMatcher.cachedMatches }
        set { commandMatcher.cachedMatches = newValue }
    }

    /// Last executed command text, used by Spacebar repeat-last-command (AutoCAD style).
    /// Stores the canonical command name only (never same-line arguments):
    /// repeat re-enters at the first prompt, matching AutoCAD.
    public var lastExecutedCommand: String?

    /// Input kind of the currently open command-line prompt. `.token`
    /// submits on Space or Enter; `.line` keeps Space literal for values
    /// that may contain blanks (names, paths, text). Reset by
    /// `clearCommand()`; prompts set it when they open.
    public var promptInputKind: CommandPromptInputKind = .token

    /// Canonical name of the one-shot command awaiting prompted arguments,
    /// if a pending session is open (see CADPromptedSessions.swift).
    public var pendingPromptCommand: String? = nil
    /// Arguments collected so far by the open pending session.
    public var pendingPromptCollected: [String] = []
    /// Index of the pending phase currently shown.
    public var pendingPromptPhaseIndex: Int = 0

    // MARK: - Dynamic Input (DYNMODE / DYNPROMPT + Down-arrow menu)

    /// App-level DYNMODE memory (-3…3, default 3). Sysvar-synced when engine is attached.
    public var _dynModeMemory: Int = 3
    /// App-level DYNPROMPT memory (0/1, default 1). Sysvar-synced when engine is attached.
    public var _dynPromptMemory: Int = 1
    /// Open Down-arrow option menu at the cursor, if any.
    public var dynamicPromptMenu: DynamicPromptMenuState? = nil
    /// App-level PLINEWID memory (default 0.0). Sysvar-synced when engine is attached.
    public var _plineWidthMemory: Double = 0
    /// Option text typed while the Down-arrow menu is open. Typing filters
    /// the highlight; Enter/Space/click confirms (never executes on keypress).
    public var dynamicPromptFilter: String = ""

    /// Re-entrancy guard for `executeCommand` token replay.
    var _isReplaying: Bool = false
    /// True while a pending completion runs its reconstructed full line, so
    /// bare-form cases run their legacy behaviour instead of re-prompting.
    var _inPendingCompletion: Bool = false

    /// Internal clipboard for CAD entity copy/paste (COPYCLIP, COPYBASE, PASTECLIP, etc.).
    public var clipboard = CADClipboard()

    // MARK: Move Ghost Preview State
    /// World-space mouse position during MOVE command (for ghost preview).
    public internal(set) var _moveGhostWorldX: Double = 0
    public internal(set) var _moveGhostWorldY: Double = 0
    private var _moveCursorWorldX: Double = 0
    private var _moveCursorWorldY: Double = 0

    // MARK: Direct Distance Entry State
    /// Buffer accumulating digit keystrokes during MOVE for direct distance entry.
    /// When non-empty, the renderer displays the value near the cursor and
    /// Enter applies the distance without opening the command line.
    public var pendingDistanceBuffer: String = "" {
        didSet {
            if activeCommand == "MOVE", commandRefPoint != nil {
                updateMoveGhostPreview()
            }
        }
    }

    // MARK: Feature Command State

    /// Currently active feature command (class-bound protocol reference).
    /// When non-nil, all mouse/key events are routed to it instead of the
    /// built-in tool handlers.
    public internal(set) var activeFeatureCommand: (any FeatureCommand)? = nil

    /// Active modal `-PLOT` / `-PAGESETUP` / `-PSETUPIN` CLI session, if any.
    public var plotCliSession: PlotCliSession? = nil
    public var publishCliSession: PublishCliSession? = nil

    /// Open sheet sets + current set + SSLOCATE MRU (see SheetSetStore).
    public var sheetSetStore = SheetSetStore()

    /// Registry of feature command factories, keyed by canonical name and aliases.
    public typealias FeatureCommandFactory = () -> any FeatureCommand
    private var featureCommandRegistry: [String: FeatureCommandFactory] = [:]
    /// Canonical command owning each registry key. Two different canonicals
    /// must never share one key (the `R` → ROTATE-vs-RAY class of bug);
    /// registration asserts in debug and the parity tests pin the table.
    private var featureCommandCanonicalByKey: [String: String] = [:]

    /// Key → canonical-name map of the feature registry (parity-test seam).
    public var featureCommandKeys: [String: String] {
        featureCommandCanonicalByKey
    }

    /// User aliases from the PGP file (alias → canonical). Applied at
    /// execution before anything else; the user always wins.
    private var userAliases: [String: String] = [:]

    /// Resolves one input token through user aliases (identity when none).
    public func resolveUserAlias(_ token: String) -> String {
        let key = token.uppercased().trimmingCharacters(in: .whitespaces)
        return userAliases[key] ?? token
    }

    /// Registers a user alias. Returns nil on success, else a warning
    /// (unknown command, self-alias). Overriding a built-in key succeeds
    /// with a collision warning — the user wins, never silently.
    @discardableResult
    public func registerUserAlias(_ alias: String, for command: String) -> String? {
        let key = alias.uppercased().trimmingCharacters(in: .whitespaces)
        let target = command.uppercased().trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty, !target.isEmpty else { return "ignoring empty alias" }
        // Space submits: an alias is one token, so blanks are rejected.
        guard !key.contains(where: { $0.isWhitespace }) else {
            return "ignoring alias '\(alias)': aliases cannot contain spaces"
        }
        guard key != target else { return "ignoring self-alias '\(alias)'" }
        var known = Set(CommandDescriptor.allCommands.map { $0.canonicalName.uppercased() })
        known.formUnion(featureCommandRegistry.keys.map { $0.uppercased() })
        guard known.contains(target) else {
            return "unknown command '\(command)' for alias '\(alias)'"
        }
        var warning: String?
        if let owner = featureCommandCanonicalByKey[key], owner != target {
            warning = "user alias '\(alias)' overrides \(owner)"
        } else if CommandDescriptor.allCommands.contains(where: {
            $0.canonicalName.uppercased() == key
                || $0.aliases.map({ $0.uppercased() }).contains(key)
        }) {
            warning = "user alias '\(alias)' overrides a built-in"
        }
        userAliases[key] = target
        return warning
    }

    /// Backing store for `lispInvocationDepth` (see LispInvocationContext.swift).
    var _lispInvocationDepth: Int = 0

    /// Returns true when an AutoLISP routine is actively executing off-thread
    /// and not suspended waiting on user prompt input.
    public var isLispActivelyEvaluating: Bool {
        if _lispInvocationDepth > 0, let lispCmd = activeFeatureCommand as? LispCommand {
            return lispCmd.isActivelyEvaluating
        }
        return false
    }

    /// Persistent AutoLISP session: defuns and setq globals survive across
    /// LOAD/EVAL/c: runs (one session per app; AutoCAD scopes per-document).
    /// Each run checks a copy in/out; the depth guard keeps runs single-flight.
    public var lispSession = LispEnvironment()

    /// App-wide system-variable store, shared by every `LispCADHost` this
    /// processor creates (LOAD/EVAL/c: runs and the ribbon definition load).
    /// One store per app matches AutoCAD: memory sysvars set by one routine
    /// are visible to the next, and the ribbon can read them per frame.
    var lispVars = LispVarStore()

    public var arrayAssociativity: Bool =
        UserDefaults.standard.object(forKey: "Zephyr.ArrayAssociativity") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(arrayAssociativity, forKey: "Zephyr.ArrayAssociativity")
        }
    }
    public var arrayDefaultType: CADArrayKind = {
        let raw = UserDefaults.standard.integer(forKey: "Zephyr.ArrayType")
        switch raw {
        case 1: return .path
        case 2: return .polar
        default: return .rectangular
        }
    }() {
        didSet {
            let raw: Int
            switch arrayDefaultType {
            case .rectangular: raw = 0
            case .path: raw = 1
            case .polar: raw = 2
            }
            UserDefaults.standard.set(raw, forKey: "Zephyr.ArrayType")
        }
    }

    // MARK: Engine Reference

    /// Weak reference to the owning engine, used to access document, selection, and drag state.
    /// Set via `configure(engine:)` during `PhrostEngine.init?` after all stored properties are initialized.
    weak var engine: PhrostEngine?

    // MARK: Initialization

    public init() {
        registerFeatureCommand(
            name: "LAYOUT",
            aliases: ["SHEET", "LO", "-LAYOUT"],
            factory: { LayoutCommand() }
        )
    }

    // MARK: - Chrome support (ribbon)

    /// Best-effort canonical name of the running command, for UI predicates
    /// such as the ribbon's `(zr-cmd "TRIM")`.
    ///
    /// Legacy interactive commands set `activeCommand`; feature commands do
    /// not carry a name, so the type name minus the `Command` suffix is the
    /// best available answer (`TrimCommand` -> `TRIM`).
    public var activeCommandDisplayName: String? {
        if let activeCommand { return activeCommand }
        guard let feature = activeFeatureCommand else { return nil }
        let typeName = String(describing: type(of: feature)).uppercased()
        return typeName.hasSuffix("COMMAND")
            ? String(typeName.dropLast("COMMAND".count))
            : typeName
    }

    /// Keeps a toggle sysvar in step with the state a command just changed,
    /// so `(zr-check (zr-var "GRIDMODE" 1))` follows the actual grid state.
    func syncToggleSysvar(
        _ name: String, on: Bool, engine: PhrostEngine
    ) {
        _ = lispVars.set(
            name, .int(on ? 1 : 0), document: engine.document)
    }

    /// Publishes the engine's current toggle states into the sysvar store,
    /// so chrome that reads them (ribbon `check` predicates) agrees with the
    /// viewport from the first frame. Called once at startup.
    public func synchronizeToggleSysvars(engine: PhrostEngine) {
        syncToggleSysvar("GRIDMODE", on: engine.snap.gridVisible, engine: engine)
        syncToggleSysvar("SNAPMODE", on: engine.snap.gridSnapEnabled, engine: engine)
        syncToggleSysvar(
            "ORTHOMODE", on: engine.snap.orthoEnabled, engine: engine)
        syncToggleSysvar(
            "POLARMODE", on: engine.snap.polarTrackingEnabled, engine: engine)
        syncGridSysvars(engine: engine)
        // Seed DYN memories from the store (persisted app-level), then echo back.
        refreshDynamicInputFromSysvars()
        _ = lispVars.set("DYNMODE", .int(_dynModeMemory), document: engine.document)
        _ = lispVars.set("DYNPROMPT", .int(_dynPromptMemory), document: engine.document)
        _ = lispVars.set("PLINEWID", .real(max(0, _plineWidthMemory)), document: engine.document)
    }

    /// Every command a ribbon entry may reference: descriptor names and
    /// aliases (the legacy dispatch surface plus documented commands), the
    /// registered feature commands, and the loaded AutoLISP `c:` routines.
    ///
    /// Descriptors alone are not enough: several feature commands register
    /// without one (`PENSTROKE`, `REVCLOUD`, `TABLE`, …), so the registry is
    /// consulted too — otherwise the definition would silently drop them.
    public var ribbonCommandCatalog: RibbonCommandCatalog {
        var known = Set<String>()
        for descriptor in CommandDescriptor.allCommands {
            known.insert(descriptor.canonicalName.uppercased())
            for alias in descriptor.aliases {
                known.insert(alias.uppercased())
            }
        }
        for name in featureCommandRegistry.keys {
            known.insert(name.uppercased())
        }
        for name in lispSession.functions.keys where name.hasPrefix("C:") {
            known.insert(String(name.dropFirst(2)).uppercased())
        }
        return RibbonCommandCatalog(known: known)
    }

    /// Read-only sysvar access for UI chrome (`%CLAYER%` labels and
    /// `(zr-var …)` predicates). Reads the same app-wide store AutoLISP uses,
    /// so a `(setvar …)` from a routine is reflected immediately.
    public func systemVariable(_ name: String) -> LispValue? {
        guard let engine else { return nil }
        return lispVars.get(
            name.uppercased(),
            document: engine.document,
            activeCommand: activeCommand,
            space: engine.tabManager.spaceState)
    }

    /// Called by `PhrostEngine.init?` to provide the engine reference after self is available.
    internal func configure(engine: PhrostEngine) {
        self.engine = engine
    }

    /// Snapshot the registry plot sysvars for `UserSettings` persistence.
    /// Order: PLOTOFFSET, PAPERUPDATE, PLOTROTMODE, PLOTTRANSPARENCYOVERRIDE.
    /// Cross-module (Zephyr UI) accessor over the internal var store.
    public func plotRegistrySnapshot() -> (Int, Int, Int, Int) {
        lispVars.plotRegistrySnapshot()
    }

    /// Seed the registry plot sysvars from persisted `UserSettings`.
    public func applyPlotRegistry(offset: Int, update: Int, rotMode: Int, transparency: Int) {
        lispVars.applyPlotRegistry(offset: offset, update: update,
                                    rotMode: rotMode, transparency: transparency)
    }

    // MARK: - Grid / Snap option application (SNAP, GRIDSPACING, GRIDMAJOR)

    /// Keeps GRIDUNIT / SNAPUNIT / GRIDMAJOR sysvars in step with snap state.
    func syncGridSysvars(engine: PhrostEngine) {
        _ = lispVars.set(
            "GRIDUNIT",
            LispEntityAdapter.lispList([.real(engine.snap.gridSpacingX), .real(engine.snap.gridSpacingY)]),
            document: engine.document)
        _ = lispVars.set(
            "SNAPUNIT",
            LispEntityAdapter.lispList([.real(engine.snap.snapSpacingX), .real(engine.snap.snapSpacingY)]),
            document: engine.document)
        _ = lispVars.set("GRIDMAJOR", .int(engine.snap.gridMajor), document: engine.document)
    }

    func snapSpacingStatus(engine: PhrostEngine) -> String {
        "(\(engine.snap.snapSpacingX) x \(engine.snap.snapSpacingY))"
    }

    func gridSpacingStatus(engine: PhrostEngine) -> String {
        "(\(engine.snap.gridSpacingX) x \(engine.snap.gridSpacingY))"
    }

    /// Tokenized SNAP args (AutoCAD SNAP prompts). Empty toggles; ON/OFF set
    /// the mode; a number sets both axes and turns snap on; ASPECT x y sets
    /// X/Y separately. Script and paste forms arrive here from prefix cases.
    func applySnapTokens(_ args: [String], engine: PhrostEngine) {
        let upper = args.map { $0.uppercased() }
        func positive(_ s: String) -> Double? {
            guard let v = Double(s), v > 0, v.isFinite else { return nil }
            return v
        }
        func report() {
            print("[CAD] Snap: \(engine.snap.gridSnapEnabled ? "ON" : "OFF") \(snapSpacingStatus(engine: engine))")
            clearCommand()
        }
        switch upper.count {
        case 0:
            engine.snap.gridSnapEnabled.toggle()
            syncToggleSysvar("SNAPMODE", on: engine.snap.gridSnapEnabled, engine: engine)
            report()
        case 1 where upper[0] == "ON":
            engine.snap.gridSnapEnabled = true
            syncToggleSysvar("SNAPMODE", on: true, engine: engine)
            report()
        case 1 where upper[0] == "OFF":
            engine.snap.gridSnapEnabled = false
            syncToggleSysvar("SNAPMODE", on: false, engine: engine)
            report()
        case 1:
            guard let v = positive(args[0]) else {
                print("[CAD] Usage: SNAP [ON|OFF|Aspect|<spacing>] (e.g. SNAP 5)")
                clearCommand()
                return
            }
            engine.snap.snapSpacingX = v
            engine.snap.snapSpacingY = v
            engine.snap.gridSnapEnabled = true
            syncToggleSysvar("SNAPMODE", on: true, engine: engine)
            syncGridSysvars(engine: engine)
            print("[CAD] Snap spacing set to \(v); Snap: ON")
            clearCommand()
        case 3 where upper[0] == "ASPECT":
            guard let x = positive(args[1]), let y = positive(args[2]) else {
                print("[CAD] Usage: SNAP Aspect <x> <y> (two positive numbers)")
                clearCommand()
                return
            }
            engine.snap.snapSpacingX = x
            engine.snap.snapSpacingY = y
            engine.snap.gridSnapEnabled = true
            syncToggleSysvar("SNAPMODE", on: true, engine: engine)
            syncGridSysvars(engine: engine)
            print("[CAD] Snap spacing set to (\(x) x \(y)); Snap: ON")
            clearCommand()
        default:
            print("[CAD] Usage: SNAP [ON|OFF|Aspect|<spacing>] (e.g. SNAP 5, SNAP Aspect 2 5)")
            clearCommand()
        }
    }

    /// Tokenized GRIDSPACING args (AutoCAD GRID prompts). Empty reports;
    /// SNAP copies the snap pair; a number sets both axes; nX sets a multiple
    /// of the snap pair; ASPECT x y sets X/Y separately.
    func applyGridSpacingTokens(_ args: [String], engine: PhrostEngine) {
        let upper = args.map { $0.uppercased() }
        func positive(_ s: String) -> Double? {
            guard let v = Double(s), v > 0, v.isFinite else { return nil }
            return v
        }
        func report() {
            print("[CAD] Grid spacing: \(gridSpacingStatus(engine: engine))")
            print("[CAD] Usage: GRIDSPACING [Aspect|Snap|<value>|<n>X]")
            clearCommand()
        }
        switch upper.count {
        case 0:
            report()
        case 1 where upper[0] == "SNAP":
            engine.snap.gridSpacingX = engine.snap.snapSpacingX
            engine.snap.gridSpacingY = engine.snap.snapSpacingY
            syncGridSysvars(engine: engine)
            print("[CAD] Grid spacing set to snap spacing \(gridSpacingStatus(engine: engine))")
            clearCommand()
        case 1 where upper[0] == "ASPECT":
            print("[CAD] Usage: GRIDSPACING Aspect <x> <y> (two positive numbers)")
            clearCommand()
        case 1:
            if upper[0].hasSuffix("X"), upper[0].count > 1,
               let mult = positive(String(upper[0].dropLast())) {
                let x = engine.snap.snapSpacingX * mult
                let y = engine.snap.snapSpacingY * mult
                engine.snap.gridSpacingX = x
                engine.snap.gridSpacingY = y
                syncGridSysvars(engine: engine)
                print("[CAD] Grid spacing set to (\(x) x \(y))")
                clearCommand()
                return
            }
            guard let v = positive(args[0]) else { report(); return }
            engine.snap.gridSpacingX = v
            engine.snap.gridSpacingY = v
            syncGridSysvars(engine: engine)
            print("[CAD] Grid spacing set to \(v)")
            clearCommand()
        case 3 where upper[0] == "ASPECT":
            guard let x = positive(args[1]), let y = positive(args[2]) else {
                print("[CAD] Usage: GRIDSPACING Aspect <x> <y> (two positive numbers)")
                clearCommand()
                return
            }
            engine.snap.gridSpacingX = x
            engine.snap.gridSpacingY = y
            syncGridSysvars(engine: engine)
            print("[CAD] Grid spacing set to (\(x) x \(y))")
            clearCommand()
        default:
            report()
        }
    }

    /// Tokenized GRIDMAJOR args (AutoCAD GRID Major). Empty reports; n sets
    /// the major-line frequency (1-100).
    func applyGridMajorTokens(_ args: [String], engine: PhrostEngine) {
        switch args.count {
        case 0:
            print("[CAD] Major grid line every \(engine.snap.gridMajor) line(s)")
            print("[CAD] Usage: GRIDMAJOR <n> (1-100)")
            clearCommand()
        case 1:
            guard let n = Int(args[0]), (1...100).contains(n) else {
                print("[CAD] GRIDMAJOR requires an integer 1-100")
                clearCommand()
                return
            }
            engine.snap.gridMajor = n
            syncGridSysvars(engine: engine)
            print("[CAD] Major grid line every \(n) line(s)")
            clearCommand()
        default:
            print("[CAD] Usage: GRIDMAJOR <n> (1-100)")
            clearCommand()
        }
    }
    // MARK: - Feature Command Registry

    /// Register a feature command factory under a canonical name and optional aliases.
    /// The factory is called each time the command is invoked, giving it a clean slate.
    /// If an optional descriptor is provided, it is added to the autocomplete registry.
    public func registerFeatureCommand(
        name: String, aliases: [String] = [],
        descriptor: CommandDescriptor? = nil,
        factory: @escaping FeatureCommandFactory
    ) {
        let canonical = name.uppercased()
        featureCommandRegistry[canonical] = factory
        assert(
            featureCommandCanonicalByKey[canonical] == nil
                || featureCommandCanonicalByKey[canonical] == canonical,
            "Feature command key '\(canonical)' claimed by two canonicals")
        featureCommandCanonicalByKey[canonical] = canonical
        for alias in aliases {
            let key = alias.uppercased()
            assert(
                featureCommandCanonicalByKey[key] == nil
                    || featureCommandCanonicalByKey[key] == canonical,
                "Feature command alias '\(key)' claimed by "
                    + "'\(featureCommandCanonicalByKey[key] ?? "?")' and '\(canonical)'")
            featureCommandRegistry[key] = factory
            featureCommandCanonicalByKey[key] = canonical
        }
        // Register in the autocomplete descriptor list if not already present.
        // When no explicit descriptor is passed, synthesize one from the
        // canonical alias table so executable commands stay discoverable
        // (TABLE, MEASURE, and CLIP were invisible to autocomplete).
        let desc = descriptor ?? CADCommandAliasTable.entry(canonicalName: canonical)?.descriptor
        if let desc {
            if !CommandDescriptor.allCommands.contains(where: { $0.canonicalName == desc.canonicalName }) {
                CommandDescriptor.allCommands.append(desc)
            }
        }
    }

    /// Activate a specific feature-command instance (used by panels that
    /// start a command with pre-seeded state, e.g. Insert-with-block).
    public func activateFeatureCommand(_ command: any FeatureCommand) {
        guard let engine else { return }
        activeFeatureCommand = command
        command.start(engine: engine, processor: self)
    }

    /// Clean up the active feature command (calls `cancel()`, nils the reference,
    /// and resets the prompt).
    internal func finishFeatureCommand(engine: PhrostEngine) {
        guard let cmd = activeFeatureCommand else { return }
        cmd.cancel(engine: engine, processor: self)
        activeFeatureCommand = nil
        commandPrompt = nil
        dynamicPromptMenu = nil
    }

    /// Run a loaded AutoLISP `c:` function by bare command name (already
    /// uppercased). Returns false when no such function is defined — the
    /// caller treats the input as an unknown command.
    internal func startLispCall(_ name: String, engine: PhrostEngine) -> Bool {
        guard activeFeatureCommand == nil,
              lispSession.functions["C:\(name)"] != nil
        else { return false }
        print("[Lisp] c: dispatch \(name)")
        let cmd = LispCommand(mode: .call, source: "(C:\(name))")
        activeFeatureCommand = cmd
        cmd.start(engine: engine, processor: self)
        return true
    }

    @discardableResult
    public func submitTextToActiveFeatureCommand(
        _ text: String,
        engine: PhrostEngine
    ) -> Bool {
        guard let command = activeFeatureCommand else { return false }
        let result = command.handleCommandText(text, engine: engine, processor: self)
        if result == .finished, activeFeatureCommand != nil {
            finishFeatureCommand(engine: engine)
        }
        return true
    }

    // MARK: - Command Execution

    /// Execute a command string (e.g. "MOVE", "M", "ERASE").
    ///
    /// Space == Enter: at a `.token` prompt the buffer can never hold a
    /// space, so multi-token input only arrives here from paste or
    /// programmatic callers. It replays token by token through
    /// `executeSingleSubmit`, in order, so `"UCS Z 45"` lands as the
    /// keystroke sequence `UCS` Space `Z` Space `45` Space. At a `.line`
    /// prompt the whole line is one submit (spaces are data).
    public func executeCommand(_ text: String) {
        // A loading placeholder owns no real content: new commands would edit
        // an empty document whose views are about to be replaced (silently
        // losing the edits), or read a half-open state. Tab/file management
        // and view navigation stay available so the user can keep working
        // elsewhere while the load finishes.
        if let eng = engine, eng.tabManager.isActiveTabLoading,
           !Self.isSafeWhileLoading(text) {
            print("[CAD] Document is still loading — command deferred until the load finishes.")
            return
        }
        if promptInputKind == .line
            && (pendingPromptCommand != nil || activeFeatureCommand != nil
                || plotCliSession != nil || publishCliSession != nil) {
            executeSingleSubmit(text)
            return
        }
        let tokens = Self.splitSheetSetArgs(text)
        guard tokens.count > 1 else {
            executeSingleSubmit(text)
            return
        }
        if _isReplaying {
            executeSingleSubmit(text)
            return
        }
        _isReplaying = true
        defer { _isReplaying = false }
        for token in tokens {
            executeSingleSubmit(token)
        }
    }

    /// One single submit: exactly one token (or one literal line). Routes an
    /// open pending session first, then runs the full dispatch.
    public func executeSingleSubmit(_ text: String) {
        if pendingPromptCommand != nil {
            handlePendingSubmit(text, engine: engine)
            return
        }
        let bare = text.uppercased().trimmingCharacters(in: .whitespaces)
        // VIEW/MVIEW take prompted options; bare entry opens the prompt
        // instead of running the no-arg behaviour (list/cycle).
        if bare == "VIEW" || bare == "V" || bare == "VIEWS" {
            startPendingPrompt(command: "VIEW", engine: engine)
            return
        }
        if bare == "MVIEW" || bare == "MV" {
            startPendingPrompt(command: "MVIEW", engine: engine)
            return
        }
        executeFullLine(text)
    }

    /// Commands that stay available while the active tab is still loading:
    /// tab/file management and view navigation. Everything else would edit
    /// or read the placeholder document and is deferred until commit.
    private static func isSafeWhileLoading(_ text: String) -> Bool {
        let first = text.uppercased().trimmingCharacters(in: .whitespaces)
            .split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
        if first.isEmpty { return true }  // bare Enter is a no-op downstream
        switch first {
        case "CLOSE", "CLOSEALL", "CLOSEALLOTHERS",
             "OPEN", "NEW",
             "TABL", "TABLEFT", "TABR", "TABRIGHT", "FILETAB", "FILETABCLOSE",
             "MODEL", "2DVIEW", "MSPACE", "MS", "PSPACE", "PS",
             "NEXTVIEW", "VIEWNEXT", "PREVIOUSVIEW", "PREVVIEW", "VIEWPREV",
             "VIEW", "V", "VIEWS", "MVIEW", "MV", "CHSPACE":
            return true
        default:
            return false
        }
    }

    /// Full-line dispatch: the pre-existing command switch. Multi-token
    /// lines only reach here from pending completions (reconstructed from
    /// stepwise-prompts); the interactive path submits one token at a time.
    public func executeFullLine(_ text: String) {
        // A typed command dismisses any open Selection list or hover cycle.
        engine?.interaction.clearSelectionCyclingTransient()
        // Reject-nested-interactive gate: while a Lisp routine runs, no
        // other command may start. Must precede lastExecutedCommand so a
        // rejected command never poisons spacebar repeat.
        if rejectCommandIfLispActive(text) { return }
        // AutoCAD-style LAYOUT prompts stay modal: while LayoutCommand is
        // awaiting an option/name, every line (including bare Enter)
        // is consumed as the prompt response.
        if activeFeatureCommand is LayoutCommand, let eng = engine {
            _ = submitTextToActiveFeatureCommand(text, engine: eng)
            return
        }
        // GROUP/UNGROUP prompts stay modal for the same reason: their
        // keywords (ALL, N/Next, group names) must reach the active
        // command, not the global switch below — "N" there would open
        // a new drawing mid-command.
        if activeFeatureCommand is GroupCommand, let eng = engine {
            _ = submitTextToActiveFeatureCommand(text, engine: eng)
            return
        }
        // Modal plot/publish CLI sessions consume
        // (plot: -PAGESETUP/-PLOT/-PSETUPIN; publish: -PUBLISH) every line.
        if plotCliSession != nil, let eng = engine {
            plotCliSession?.handle(text, ctx: makePlotCliContext(engine: eng))
            return
        }
        if publishCliSession != nil, let eng = engine {
            publishCliSession?.handle(text, ctx: makePublishCliContext(engine: eng))
            return
        }
        var upper = text.uppercased().trimmingCharacters(in: .whitespaces)
        // User PGP aliases resolve before everything (user wins).
        upper = userAliases[upper] ?? upper
        if upper.isEmpty {
            // Bare Enter while UCS/PLAN awaits input accepts the prompt
            // default instead of dying in the empty-text early return below.
            if activeFeatureCommand is UCSCommand, let eng = engine {
                _ = submitTextToActiveFeatureCommand(text, engine: eng)
                return
            }
            if activeFeatureCommand is PlanCommand, let eng = engine {
                _ = submitTextToActiveFeatureCommand(text, engine: eng)
                return
            }
            if activeFeatureCommand is CircleCommand, let eng = engine {
                _ = submitTextToActiveFeatureCommand(text, engine: eng)
                return
            }
            if isSelectingObjects {
                confirmObjectSelection()
            }
            return
        }
        // Repeat-last stores the command name only: repeat re-enters at the
        // first prompt (pending/feature sessions consume their own submits
        // before this line, so only fresh command names land here).
        lastExecutedCommand = upper.split(
            whereSeparator: { $0.isWhitespace }
        ).first.map(String.init) ?? upper

        if activeFeatureCommand is UCSCommand, let eng = engine {
            _ = submitTextToActiveFeatureCommand(text, engine: eng)
            return
        }
        // Interactive PLAN prompts own their follow-up lines exactly like
        // UCS (bare PLAN -> "W" must reach the active PlanCommand).
        if activeFeatureCommand is PlanCommand, let eng = engine {
            _ = submitTextToActiveFeatureCommand(text, engine: eng)
            return
        }
        if activeFeatureCommand is CircleCommand, let eng = engine {
            _ = submitTextToActiveFeatureCommand(text, engine: eng)
            return
        }
        if handleDrawingViewCommand(text) {
            clearCommand()
            return
        }

        // Direct distance entry: during MOVE (after base point), a number = distance along current direction.
        if let engine = engine,
           activeCommand == "MOVE",
           commandRefPoint != nil,
           let distance = Double(upper),
           distance != 0 {
            updateMoveGhostPreview(directDistanceOverride: distance)
            let (refX, refY) = commandRefPoint!
            let offsetX = _moveGhostWorldX - refX
            let offsetY = _moveGhostWorldY - refY
            let dist = sqrt(offsetX * offsetX + offsetY * offsetY)
            let ux = dist > 1e-9 ? offsetX / dist : 1.0
            let uy = dist > 1e-9 ? offsetY / dist : 0.0
            print("[CAD] MOVE direct distance: \(distance) units along (\(String(format: "%.4f", ux)), \(String(format: "%.4f", uy)))")
            engine.cadBridge.movePrimitivesDirect(
                handles: engine.document.centerLinkedHandles(
                    following: engine.cadSelection.selectedHandles),
                by: (offsetX, offsetY), in: engine.geometryManager,
                spriteManager: engine.spriteManager)
            engine.cadSelection.moveAllSelected(by: Vector3(x: offsetX, y: offsetY, z: 0), document: engine.document)
            engine.interaction.cachedGripGeneration = -1
            clearCommand()
            return
        }

        // If a command is active waiting for additional input, handle it here.
        if let cmd = activeCommand {
            switch cmd {
            case "COPYBASE" where !isSelectingObjects:
                guard let engine = engine,
                      engine.cadSelection.hasSelection
                else {
                    clearCommand()
                    return
                }
                guard let point = InsertCommand.parsePoint(
                    text.trimmingCharacters(in: .whitespacesAndNewlines))
                else {
                    commandPrompt =
                        "Point or option keyword required. Specify base point:"
                    return
                }
                let copied = captureSelectionToClipboard(
                    engine: engine, basePoint: point)
                print("[CAD] Copied \(copied) entities to clipboard with base point.")
                clearCommand()
                return
            case "BLOCK":
                if let engine = engine, !upper.isEmpty {
                    let block = engine.document.createBlockFromEntities(
                        handles: engine.cadSelection.selectedHandles, name: text.trimmingCharacters(in: .whitespaces))
                    if block != nil {
                        print("[CAD] Block '\(text.trimmingCharacters(in: .whitespaces))' created.")
                        engine.cadSelection.clearSelection()
                    } else {
                        print("[CAD] Failed to create block.")
                    }
                }
                clearCommand()
                return
            default:
                break
            }
        }

        switch upper {
        // --- History (UNDO / REDO) ---
        // Registered so the shortcuts are discoverable: typing the name works
        // exactly like Cmd/Ctrl+Z and Cmd/Ctrl+Y (see EngineInputHandler).
        // An optional count undoes/redoes several steps in one command.
        case _ where upper.hasPrefix("UNDO ") || upper.hasPrefix("U "):
            guard let engine = engine else { clearCommand(); return }
            let prefixLength = upper.hasPrefix("UNDO ") ? 5 : 2
            let argument = String(upper.dropFirst(prefixLength))
                .trimmingCharacters(in: .whitespaces)
            guard let steps = Int(argument), steps > 0 else {
                print("[CAD] Invalid step count '\(argument)'. Usage: UNDO [<count>]")
                clearCommand()
                return
            }
            performUndo(engine: engine, steps: steps)
            clearCommand()
        case _ where upper.hasPrefix("REDO "):
            guard let engine = engine else { clearCommand(); return }
            let argument = String(upper.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            guard let steps = Int(argument), steps > 0 else {
                print("[CAD] Invalid step count '\(argument)'. Usage: REDO [<count>]")
                clearCommand()
                return
            }
            performRedo(engine: engine, steps: steps)
            clearCommand()
        case "UNDO", "U":
            if !_inPendingCompletion {
                startPendingPrompt(command: "UNDO", engine: engine)
                return
            }
            guard let engine = engine else { clearCommand(); return }
            performUndo(engine: engine, steps: 1)
            clearCommand()
        case "REDO":
            if !_inPendingCompletion {
                startPendingPrompt(command: "REDO", engine: engine)
                return
            }
            guard let engine = engine else { clearCommand(); return }
            performRedo(engine: engine, steps: 1)
            clearCommand()
        case "REDRAW", "R":
            engine?.document.markEdited(regenerate: false)
            print("[CAD] View redrawn.")
            clearCommand()
        case "REGEN", "REGENALL":
            engine?.document.markEdited(regenerate: true)
            print("[CAD] Drawing regenerated.")
            clearCommand()
        case "HATCHEDIT", "HE":
            guard let engine = engine else { clearCommand(); return }
            guard let handle = engine.cadSelection.lastSelectedHandle,
                  let entity = engine.document.entity(for: handle),
                  let geometry = engine.document.resolvedGeometry(for: entity),
                  geometry.contains(where: { prim in
                      switch prim {
                      case .hatch, .hatchPath, .fillPolygon, .fillComplexPolygon, .gradient:
                          return true
                      default:
                          return false
                      }
                  }) else {
                print("[CAD] HATCHEDIT requires a single selected hatch.")
                clearCommand()
                return
            }
            // HatchCommand.start() picks up the selected hatch (pattern,
            // scale, angle) via initFromEntity, so editing starts in place.
            let hatchCmd = HatchCommand()
            activeFeatureCommand = hatchCmd
            hatchCmd.start(engine: engine, processor: self)
        case "PAGESETUP":
            // CMDDIA == 0 falls back to the command-line flow.
            guard let engine = engine else { clearCommand(); return }
            if cmdiaValue() == 0 {
                startPlotCliSession(.pageSetup, engine: engine)
            } else if let factory = featureCommandRegistry["PAGESETUP"] {
                let cmd = factory()
                activeFeatureCommand = cmd
                cmd.start(engine: engine, processor: self)
            } else {
                clearCommand()
            }
        case "-PAGESETUP":
            guard let engine = engine else { clearCommand(); return }
            startPlotCliSession(.pageSetup, engine: engine)
        case "PLOT", "PRINT":
            // CMDDIA == 0 falls back to the command-line flow.
            guard let engine = engine else { clearCommand(); return }
            if cmdiaValue() == 0 {
                startPlotCliSession(.plot, engine: engine)
            } else if let factory = featureCommandRegistry["PLOT"] {
                let cmd = factory()
                activeFeatureCommand = cmd
                cmd.start(engine: engine, processor: self)
            } else {
                clearCommand()
            }
        case "-PLOT":
            guard let engine = engine else { clearCommand(); return }
            startPlotCliSession(.plot, engine: engine)
        case "PSETUPIN":
            // FILEDIA == 0 falls back to the command-line flow.
            guard let engine = engine else { clearCommand(); return }
            if filediaValue() == 0 {
                startPlotCliSession(.psetupin, engine: engine)
            } else {
                engine.ui.pageSetupAutoImport = true
                engine.ui.pageSetupManagerActive = true
                clearCommand()
            }
        case "-PSETUPIN":
            guard let engine = engine else { clearCommand(); return }
            startPlotCliSession(.psetupin, engine: engine)
        case _ where upper == "+PUBLISH" || upper.hasPrefix("+PUBLISH "):
            if upper == "+PUBLISH" && !_inPendingCompletion {
                startPendingPrompt(command: "+PUBLISH", engine: engine)
                return
            }
            guard let engine = engine else { clearCommand(); return }
            let plusArg = String(text.dropFirst(8))
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !plusArg.isEmpty {
                PublishDialogPreload.pendingDSDPath = plusArg
            }
            if let factory = featureCommandRegistry["PUBLISH"] {
                let cmd = factory()
                activeFeatureCommand = cmd
                cmd.start(engine: engine, processor: self)
            } else {
                clearCommand()
            }
        case _ where upper == "-PUBLISH" || upper.hasPrefix("-PUBLISH "):
            guard let engine = engine else { clearCommand(); return }
            let dashArg = String(text.dropFirst(8))
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            startPublishCliSession(engine: engine, initialInput: dashArg.isEmpty ? nil : dashArg)
        case "PUBLISH":
            // Dialog flow (see also -PUBLISH for scripts, +PUBLISH for preload).
            // Sheet picking, Master setup assignment, and `.dsd` I/O live here.
            guard let engine = engine else { clearCommand(); return }
            if let factory = featureCommandRegistry["PUBLISH"] {
                let cmd = factory()
                activeFeatureCommand = cmd
                cmd.start(engine: engine, processor: self)
            } else {
                clearCommand()
            }
        case "NEWSHEETSET", "OPENSHEETSET", "SHEETSET", "SHEETSETHIDE", "-PUBLISHSET", "-TRANSMITSET":
            runSheetSetCommand(text: text, upper: upper, engine: engine)
        case _ where upper.hasPrefix("NEWSHEETSET ") || upper.hasPrefix("OPENSHEETSET ") || upper.hasPrefix("-PUBLISHSET ") || upper.hasPrefix("-TRANSMITSET "):
            runSheetSetCommand(text: text, upper: upper, engine: engine)
        case "SCALELISTEDIT", "-SCALELISTEDIT":
            if !upper.contains(where: { $0.isWhitespace }) && !_inPendingCompletion {
                // Both spellings share one pending flow; completion rebuilds
                // the canonical form (both cases run the same function).
                startPendingPrompt(command: "SCALELISTEDIT", engine: engine)
                return
            }
            guard let engine = engine else { clearCommand(); return }
            runScaleListEdit(text: text, upper: upper, engine: engine)
        case "STYLESMANAGER":
            openSupportFolder(named: "Plot Styles")
            clearCommand()
        case "PLOTTERMANAGER":
            openSupportFolder(named: "Plotters", createIfMissing: true)
            clearCommand()
        case "-HATCH":
            if !_inPendingCompletion {
                startPendingPrompt(command: "-HATCH", engine: engine)
                return
            }
            guard let engine = engine else { clearCommand(); return }
            startDashHatchCommand(text: text, upper: upper, engine: engine)
        case _ where upper.hasPrefix("-HATCH "):
            guard let engine = engine else { clearCommand(); return }
            startDashHatchCommand(text: text, upper: upper, engine: engine)
        // --- File Commands ---
        case "N", "NEW":
            _ = engine?.tabManager.newTab()
            engine?.zoomExtents()
            clearCommand()
        case "OPEN":
            guard let eng = engine else { clearCommand(); return }
            clearCommand()
            NativeFileDialog.showOpenDialog(
                window: eng.dialogParentWindow,
                filters: [
                    NativeFileDialog.Filter(label: "Drawings", extensions: ["dxf", "dwg", "eab"])
                ],
                allowMultiple: true
            ) { [weak eng] urls in
                guard let eng else { return }
                // Background loads: tabs frame themselves on commit via
                // `onDocumentLoadCommitted`.
                for url in urls {
                    _ = eng.tabManager.startLoad(url: url)
                }
            }
        case "PDFI", "PDFIMPORT", "PDF":
            guard let eng = engine else { clearCommand(); return }
            clearCommand()
            NativeFileDialog.showOpenDialog(
                window: eng.dialogParentWindow,
                filters: [
                    NativeFileDialog.Filter(label: "PDF Documents", extensions: ["pdf"])
                ]
            ) { [weak eng] urls in
                guard let eng, let url = urls.first else { return }
                // Re-use the existing PDFImportCommand flow by executing it as
                // a feature command and immediately feeding it the selected URL.
                let cmd = PDFImportCommand()
                eng.commandProcessor.activeFeatureCommand = cmd
                cmd.start(engine: eng, processor: eng.commandProcessor)
                cmd.handlePDFSelected(url: url, engine: eng, processor: eng.commandProcessor)
            }
        case "CLOSE":
            _ = engine?.tabManager.requestCloseActiveTab()
            clearCommand()
        case "TABL", "TABLEFT":
            _ = engine?.tabManager.moveActiveTabLeft()
            clearCommand()
        case "TABR", "TABRIGHT":
            _ = engine?.tabManager.moveActiveTabRight()
            clearCommand()
        case "FILETAB":
            engine?.ui.fileTabsVisible = true
            clearCommand()
        case "FILETABCLOSE":
            engine?.ui.fileTabsVisible = false
            clearCommand()
        // --- Ribbon (defined in AutoLISP: lisp/ribbon.lsp) ---
        case "RIBBON", "TOOLBAR", "TO":
            guard let eng = engine else { clearCommand(); return }
            eng.ui.ribbonVisible.toggle()
            clearCommand()
        case "RIBBONCLOSE":
            engine?.ui.ribbonVisible = false
            clearCommand()
        case "RIBBONRELOAD":
            guard let eng = engine else { clearCommand(); return }
            if eng.ribbonLoader == nil {
                print("[CAD] Ribbon support is not available in this build.")
            } else {
                eng.ribbonLoader?.reload()
            }
            clearCommand()
        case _ where upper.hasPrefix("RIBBONMODE "):
            guard let eng = engine else { clearCommand(); return }
            let argument = String(upper.dropFirst("RIBBONMODE ".count))
                .trimmingCharacters(in: .whitespaces)
            switch argument {
            case "MENU", "MENUBAR", "M":
                eng.ui.ribbonMode = .menu
            case "LABELS", "LABEL", "TEXT", "L":
                eng.ui.ribbonMode = .labels
            case "FULL", "ICONS", "F":
                eng.ui.ribbonMode = .full
            default:
                print("[CAD] RIBBONMODE expects menu, labels or full (got '\(argument)').")
            }
            clearCommand()
        case "RIBBONMODE":
            if !_inPendingCompletion {
                startPendingPrompt(command: "RIBBONMODE", engine: engine)
                return
            }
            if let eng = engine {
                print("[CAD] Ribbon mode is '\(eng.ui.ribbonMode.rawValue)'. "
                    + "Usage: RIBBONMODE [menu|labels|full]")
            }
            clearCommand()
        case "TABW", "TABWINDOW", "FLOAT":
            if let id = engine?.tabManager.activeTab?.id {
                _ = engine?.floatTab(id: id)
            }
            clearCommand()
        case "TABD", "TABDOCK", "DOCK":
            if let id = engine?.tabManager.activeTab?.id {
                if engine?.dockTab(id: id) == false {
                    print("[CAD] Active tab is not floated.")
                }
            }
            clearCommand()
        case "VSPLIT":
            engine?.splitMainPane(axis: .sideBySide)
            clearCommand()
        case "HSPLIT":
            engine?.splitMainPane(axis: .stacked)
            clearCommand()
        case "UNSPLIT", "CLOSESPLIT":
            if engine?.unsplitMainPane() == false {
                print("[CAD] The main view is not split.")
            }
            clearCommand()
        case "CLOSEPANE":
            if engine?.joinMainPane() == false {
                print("[CAD] The main view is not split.")
            }
            clearCommand()
        case "VPMAX":
            if engine?.unsplitMainPane() == false {
                print("[CAD] The main view is not split.")
            }
            clearCommand()
        case "VPMIN":
            if engine?.vpMinRestore() == false {
                print("[CAD] No saved split arrangement to restore.")
            }
            clearCommand()
        case "VPEQUAL", "EQUALIZE":
            if engine?.equalizeMainPanes() == false {
                print("[CAD] The main view is not split.")
            }
            clearCommand()
        case _ where upper == "VPRESIZE" || upper.hasPrefix("VPRESIZE "):
            if upper == "VPRESIZE" && !_inPendingCompletion {
                startPendingPrompt(command: "VPRESIZE", engine: engine)
                return
            }
            let argument = String(upper.dropFirst("VPRESIZE".count))
                .trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: "%", with: "")
            if argument.isEmpty {
                print("[CAD] Usage: VPRESIZE <+N|-N>  (percent of the focused pane's parent split, e.g. VPRESIZE +10)")
            } else if let percent = Float(argument.hasPrefix("+") ? String(argument.dropFirst()) : argument) {
                if engine?.resizeFocusedPane(by: percent / 100) == false {
                    print("[CAD] The main view is not split.")
                }
            } else {
                print("[CAD] VPRESIZE expects a signed percentage (got '\(argument)').")
            }
            clearCommand()
        case _ where upper == "VPORTS" || upper.hasPrefix("VPORTS "):
            if upper == "VPORTS" && !_inPendingCompletion {
                startPendingPrompt(command: "VPORTS", engine: engine)
                return
            }
            if let engine {
                let arg = String(upper.dropFirst("VPORTS".count))
                    .trimmingCharacters(in: .whitespaces)
                    .replacingOccurrences(of: " ", with: "")
                handleVPortsCommand(engine: engine, arg: arg)
            }
            clearCommand()
        case "CLOSEALL":
            guard let engine = engine else { clearCommand(); return }
            // Create a fresh blank tab first, then close all others.
            // This avoids the "can't close last tab" restriction.
            _ = engine.tabManager.newTab()
            engine.zoomExtents()
            let keepIndex = engine.tabManager.activeIndex
            var idx = engine.tabManager.tabs.count - 1
            while idx >= 0 {
                if idx != keepIndex {
                    _ = engine.tabManager.requestCloseTab(at: idx)
                }
                idx -= 1
            }
            clearCommand()
        case "CLOSEALLOTHERS":
            guard let engine = engine else { clearCommand(); return }
            let activeIdx = engine.tabManager.activeIndex
            // Close all tabs except the active one (iterate from end to avoid index shifts)
            var idx = engine.tabManager.tabs.count - 1
            while idx >= 0 {
                if idx != activeIdx {
                    _ = engine.tabManager.requestCloseTab(at: idx)
                }
                idx -= 1
            }
            clearCommand()
        case "SAVE", "QSAVE": 
            guard let eng = engine else { clearCommand(); return }
            clearCommand()
            do {
                try eng.tabManager.saveActiveTab()
            } catch TabManager.TabError.noFileURL {
                showNativeSaveDialog(engine: eng)
            } catch {
                print("Save failed: \(error)")
            }
        case "SAVEAS":
            guard let eng = engine else { clearCommand(); return }
            clearCommand()
            showNativeSaveDialog(engine: eng)
        case "DXFVERSION", "DXFVER":
            if !_inPendingCompletion {
                startPendingPrompt(command: "DXFVERSION", engine: engine)
                return
            }
            guard let eng = engine else { clearCommand(); return }
            let version = eng.tabManager.activeTab?.dxfVersion ?? .preferredExport
            print("[CAD] DXF export version: \(version.displayName) (\(version.rawValue))")
            print("[CAD] Usage: DXFVERSION <2018|2013|2010|2007|2004|2000|R14|R13|R12|R10>")
            clearCommand()
        case _ where upper.hasPrefix("DXFVERSION ") || upper.hasPrefix("DXFVER "):
            guard let eng = engine else { clearCommand(); return }
            let prefixLength = upper.hasPrefix("DXFVERSION ") ? 11 : 7
            let argument = String(upper.dropFirst(prefixLength))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard let version = DXFVersion.parseExportArgument(argument) else {
                print("[CAD] Unknown DXF version '\(argument)'.")
                print("[CAD] Available: 2018, 2013, 2010, 2007, 2004, 2000, R14, R13, R12, R10")
                clearCommand()
                return
            }
            _ = eng.tabManager.setActiveDXFVersion(version)
            print("[CAD] DXF export version set to \(version.displayName) (\(version.rawValue)).")
            print("[CAD] Save and Save As will use this version for DXF and DWG output.")
            clearCommand()
        case "EXPORTPDF", "PDFEXPORT", "EPDF":
            guard let eng = engine else { clearCommand(); return }
            clearCommand()
            // Options popup first; the popup's Export button opens the
            // system save window, then exports without touching the tab's
            // file association.
            eng.ui.exportPDFDialogActive = true
            // No commandPrompt: the dialog is not a modal command, and a lingering prompt renders as stuck active.
        case "-EXPORTPDF":
            if !_inPendingCompletion {
                startPendingPrompt(command: "-EXPORTPDF", engine: engine)
                return
            }
            guard let eng = engine else { clearCommand(); return }
            runDashExportPDF(text: text, engine: eng)
        case _ where upper.hasPrefix("-EXPORTPDF "):
            guard let eng = engine else { clearCommand(); return }
            runDashExportPDF(text: text, engine: eng)
        // --- Existing commands ---
        case "M", "MOVE":
            guard let engine = engine else { clearCommand(); return }
            if !engine.cadSelection.hasSelection {
                startCommand("MOVE", prompt: "Select objects to move, then press Enter", selectingObjects: true)
                return
            }
            startCommand("MOVE", prompt: "Select base point")
        case "ROTATE", "RO":
            guard let engine = engine else { clearCommand(); return }
            if !engine.cadSelection.hasSelection {
                startCommand("ROTATE", prompt: "Select objects to rotate, then press Enter", selectingObjects: true)
                return
            }
            startCommand("ROTATE", prompt: "Pick rotation angle or drag")
        case "SCALE", "SC":
            guard let engine = engine else { clearCommand(); return }
            if !engine.cadSelection.hasSelection {
                startCommand("SCALE", prompt: "Select objects to scale, then press Enter", selectingObjects: true)
                return
            }
            startCommand("SCALE", prompt: "Pick scale factor or drag")
        case "AL", "ALIGN":
            guard let engine = engine else { clearCommand(); return }
            let cmd = AlignCommand()
            activeFeatureCommand = cmd
            cmd.start(engine: engine, processor: self)
        case "E", "ERASE":
            guard let engine = engine else { clearCommand(); return }
            if !engine.cadSelection.hasSelection {
                startCommand("ERASE", prompt: "Select objects to erase, then press Enter", selectingObjects: true)
                return
            }
            engine.deleteSelected()

        // --- Copy / Paste (Modify) ---
        case "COPYCLIP":
            guard let engine = engine else { clearCommand(); return }
            if !engine.cadSelection.hasSelection {
                startCommand("COPYCLIP", prompt: "Select objects to copy to clipboard, then press Enter", selectingObjects: true)
                return
            }
            let copied = captureSelectionToClipboard(engine: engine)
            print("[CAD] Copied \(copied) entities to clipboard.")
            clearCommand()

        case "COPYBASE":
            guard let engine = engine else { clearCommand(); return }
            if !engine.cadSelection.hasSelection {
                startCommand("COPYBASE", prompt: "Select objects to copy with base point, then press Enter", selectingObjects: true)
                return
            }
            startCommand("COPYBASE", prompt: "Specify base point")

        case "COPY", "CO", "CP":
            guard let engine = engine else { clearCommand(); return }
            if !engine.cadSelection.hasSelection {
                startCommand("COPY", prompt: "Select objects to copy, then press Enter", selectingObjects: true)
                return
            }
            // Duplicate selected entities in-place
            let result = engine.document.duplicateEntities(
                handles: engine.cadSelection.selectedHandles)
            // Add cloned anonymous blocks (named blocks are shared in place)
            for newBlock in result.clonedBlocks {
                engine.document.addBlock(newBlock)
            }
            // Add new entities
            var newHandles = Set<UUID>()
            for entity in result.entities {
                engine.document.addEntity(entity)
                newHandles.insert(entity.handle)
            }
            // Select the new entities and start MOVE to reposition them
            engine.cadSelection.clearSelection()
            for h in newHandles {
                engine.cadSelection.addToSelection(h)
            }
            startCommand("MOVE", prompt: "Select base point")
            print("[CAD] Copied \(newHandles.count) entities. Specify destination.")

        case "PASTECLIP":
            guard engine != nil else { clearCommand(); return }
            guard clipboard.entry != nil else {
                print("[CAD] Clipboard is empty. Use COPYCLIP or COPYBASE first.")
                clearCommand()
                break
            }
            clearCommand()
            activateFeatureCommand(PasteCommand(mode: .clip))

        case "PASTEORIG":
            guard let engine = engine else { clearCommand(); return }
            guard let entry = clipboard.entry else {
                print("[CAD] Clipboard is empty. Use COPYCLIP or COPYBASE first.")
                clearCommand()
                break
            }
            let pasted = engine.document.importClipboardEntry(entry, mode: .original)
            engine.cadSelection.clearSelection()
            for handle in pasted.handles {
                engine.cadSelection.addToSelection(handle)
            }
            print("[CAD] Pasted \(pasted.handles.count) entities at original coordinates.")
            clearCommand()

        case "PASTEBLOCK":
            guard engine != nil else { clearCommand(); return }
            guard clipboard.entry != nil else {
                print("[CAD] Clipboard is empty. Use COPYCLIP or COPYBASE first.")
                clearCommand()
                break
            }
            clearCommand()
            activateFeatureCommand(PasteCommand(mode: .block))

        case "SELALL", "SELECTALL":
            engine?.selectAll()
        case "PAN", "P":
            guard let engine = engine else { clearCommand(); return }
            // A keyboard-driven command never inherits a centered cursor:
            // drop any stray relative capture (missed mouse-up elsewhere).
            RadialNavCapture.releaseAllRelativeMouseModes(windows: engine.windowManager.windows)
            let cmd = PanCommand()
            activeFeatureCommand = cmd
            cmd.start(engine: engine, processor: self)

        case "-PAN":
            guard engine != nil else { clearCommand(); return }
            startCommand("-PAN", prompt: "Specify base point")

        case "UCS":
            // No same-line tail: options arrive as their own submits and
            // route through the active-UCS branch above.
            startUCSFeatureCommand(text: upper, engine: engine, processor: self)
        case "PLAN":
            // Bare PLAN opens the options prompt like UCS (AutoCAD flow:
            // PLAN -> Enter -> Enter accepts <Current>); follow-up submits
            // route through the active-PLAN branch above.
            startPlanFeatureCommand(text: upper, engine: engine, processor: self)

        case "DVIEW", "DV":
            guard let engine = engine else { clearCommand(); return }
            let cmd = DViewCommand()
            activeFeatureCommand = cmd
            cmd.start(engine: engine, processor: self)

        case _ where upper.hasPrefix("SNAPANG "):
            guard let engine = engine else { clearCommand(); return }
            let arg = String(text.dropFirst(8)).trimmingCharacters(in: .whitespaces)
            guard let val = Double(arg) else {
                print("[CAD] SNAPANG requires an angle in degrees (e.g. SNAPANG 45)")
                clearCommand()
                break
            }
            var normalizedAngle = val.truncatingRemainder(dividingBy: 360.0)
            if normalizedAngle < 0 { normalizedAngle += 360.0 }
            engine.snap.snapAngle = normalizedAngle
            engine.snap.orthoLastWasHorizontal = false
            engine.snap.orthoLastWasVertical = false
            print("[CAD] Snap angle set to \(engine.snap.snapAngle)°")
            clearCommand()

        case "SNAPANG":
            if !_inPendingCompletion {
                startPendingPrompt(command: "SNAPANG", engine: engine)
                return
            }
            guard let engine = engine else { clearCommand(); return }
            print("[CAD] Current snap angle: \(engine.snap.snapAngle)°")
            print("[CAD] Usage: SNAPANG <degrees>")
            clearCommand()

        case "ZOOME", "ZOOMEXTENTS":
            engine?.zoomExtents(animated: true)
        case "AALINES":
            if let engine = engine {
                engine.renderer.antiAliasLines.toggle()
                print("[CAD] Anti-aliased lines: \(engine.renderer.antiAliasLines ? "ON" : "OFF")")
            }
            clearCommand()
        case "PROPERTIES", "PROPS", "PR", "CH", "MO":
            // Like BLOCKS/LAYER, toggles regardless of selection: an open
            // panel with nothing selected shows its empty state.
            if let engine = engine {
                engine.togglePanel(\.showPropertiesPanel)
            }
            clearCommand()
        case "NAV", "RADIALNAV":
            if let engine = engine {
                engine.ui.radialNavVisible.toggle()
            }
            clearCommand()
        case "FPS":
            if let engine = engine {
                engine.ui.showFPS.toggle()
            }
            clearCommand()
        case "BEDIT", "EDITBLOCK", "BE":
            if let engine = engine {
                // Find a block reference to edit: prefer lastSelectedHandle if it has a blockID,
                // otherwise check the single selected handle.
                let editHandle: UUID?
                if let last = engine.cadSelection.lastSelectedHandle,
                   let entity = engine.document.entity(for: last),
                   entity.blockID != nil {
                    editHandle = last
                } else if engine.cadSelection.selectedHandles.count == 1,
                   let handle = engine.cadSelection.selectedHandles.first,
                   let entity = engine.document.entity(for: handle),
                   entity.blockID != nil {
                    editHandle = handle
                } else {
                    editHandle = nil
                }
                if let handle = editHandle,
                   let entity = engine.document.entity(for: handle),
                   let blockID = entity.blockID {
                    engine.tabManager.enterBlockEditor(blockID: blockID)
                    engine.cadSelection.clearSelection()
                } else {
                    print("[CAD] BEDIT requires a block reference entity to be selected.")
                }
            }
            clearCommand()
        case "BCLOSE":
            if let engine = engine {
                if engine.tabManager.activeTab?.editingBlockID != nil {
                    engine.ui.blockClosePending = true
                }
            }
            clearCommand()
        case "BLOCK", "B", "BMAKE":
            guard let engine = engine else {
                clearCommand()
                break
            }
            guard engine.cadSelection.hasSelection else {
                print("[CAD] BLOCK requires entities to be selected.")
                clearCommand()
                break
            }
            startCommand("BLOCK", prompt: "Enter block name")
            // Block names may contain blanks: Space stays literal here.
            promptInputKind = .line

        // No `BLOCK <name>` same-line form: the name arrives as its own
        // submit through the active-BLOCK branch above (Space == Enter).
        case "BLOCKS", "BLOCKPANEL":
            if let engine = engine {
                engine.togglePanel(\.blockPanelVisible)
            }
            clearCommand()
        case "BLOCKSPALETTE":
            if let engine = engine {
                engine.setPanel(\.blockPanelVisible, to: true)
            }
            clearCommand()
        case "BLOCKSPALETTECLOSE":
            if let engine = engine {
                engine.setPanel(\.blockPanelVisible, to: false)
            }
            clearCommand()
        case "XREF", "XR", "ER", "EXTERNALREFERENCES":
            if let engine = engine {
                engine.togglePanel(\.xrefPanelVisible)
            }
            clearCommand()
        // --- Layer commands ---
        // --- Theme ---
        // Bare THEME opens the prompted sub-command (theme/Next/?); the
        // choice arrives as its own submit. DARKMODE/LIGHTMODE stay direct.
        case "THEME":
            guard let engine = engine else { clearCommand(); return }
            // A keyboard-driven command never inherits a centered cursor.
            RadialNavCapture.releaseAllRelativeMouseModes(windows: engine.windowManager.windows)
            let cmd = ThemeCommand()
            activeFeatureCommand = cmd
            cmd.start(engine: engine, processor: self)
        case "DARKMODE":
            engine?.ui.setTheme(AppTheme.dark)
            clearCommand()
        case "LIGHTMODE":
            engine?.ui.setTheme(AppTheme.light)
            clearCommand()
        // Re-open the first-run setup popup (theme, workspace layout,
        // DWG intro). Clears both the persisted completion flag and the
        // session dismissal so the popup shows on the next frame; the
        // layout picker re-syncs to the current preset when it opens.
        case "SETUP":
            guard let eng = engine else { clearCommand(); return }
            eng.ui.hasCompletedSetup = false
            eng.ui.setupDismissedThisSession = false
            clearCommand()
        // Manual update check — forwards to the Zephyr-target UpdateStore
        // via a notification so ZephyrCore stays UI-agnostic. The store is
        // nil in tests/headless contexts, where the command is a no-op.
        case "CHECKUPDATE", "CHECKFORUPDATES", "UPDATECHECK":
            guard let _ = engine else { clearCommand(); return }
            NotificationCenter.default.post(name: Notification.Name("Zephyr.CheckUpdate.Manual"), object: nil)
            print("[CAD] Checking GitHub Releases for updates…")
            clearCommand()
        case "-CHECKUPDATE":
            guard let _ = engine else { clearCommand(); return }
            NotificationCenter.default.post(name: Notification.Name("Zephyr.CheckUpdate.Console"), object: nil)
            clearCommand()
        case "LANGUAGE", "LANG", "UILANGUAGE", "FONTLANG":
            if !_inPendingCompletion {
                startPendingPrompt(command: "LANGUAGE", engine: engine)
                return
            }
            if let engine = engine {
                let profiles = UIFontLanguageProfile.allCases.map(\.rawValue).joined(separator: ", ")
                print("[CAD] UI font language profile: \(engine.uiFontLanguageProfile.rawValue)")
                print("[CAD] Available profiles: \(profiles)")
            }
            clearCommand()
        case _ where upper.hasPrefix("LANGUAGE ")
            || upper.hasPrefix("LANG ")
            || upper.hasPrefix("UILANGUAGE ")
            || upper.hasPrefix("FONTLANG "):
            guard let engine = engine else { clearCommand(); return }
            let argument = upper.split(separator: " ", maxSplits: 1).dropFirst().first.map(String.init) ?? ""
            guard let profile = UIFontLanguageProfile.parse(argument) else {
                let profiles = UIFontLanguageProfile.allCases.map(\.rawValue).joined(separator: "|")
                print("[CAD] Usage: LANGUAGE <\(profiles)>")
                clearCommand()
                return
            }

            if engine.applyUIFontLanguageProfile(profile) {
                print("[CAD] UI font language profile changed to \(profile.rawValue).")
            } else {
                print("[CAD] UI font language profile is already \(profile.rawValue).")
            }
            clearCommand()
        case "LA", "LAYER":
            if let engine = engine {
                engine.togglePanel(\.layersPanelVisible)
            }
            clearCommand()
        case "LAYERSORT", "LASORT":
            // Keys and directions arrive as their own submits through the
            // pending session (Space == Enter); validation lives there.
            // A reconstructed same-line form cannot reach this switch: the
            // public entry replays multi-token input stepwise.
            startPendingPrompt(command: "LAYERSORT", engine: engine)
        // Spaced command names are retired (Space submits): `-LAYER ?`
        // lists layers stepwise, and layer creation folds into `-LAYER New`.
        case "-LAYER", "-LA":
            if !_inPendingCompletion {
                startPendingPrompt(command: "-LAYER", engine: engine)
                return
            }
            print("[CAD] -LAYER ?/Make/Set/New/Rename/Delete/On/Off/Color/Ltype/LWeight/Transparency/Plot/NoPlot/Description/Reconcile/Lock/Unlock/Freeze/Thaw/VPFreeze/VPThaw/State <args>")
            clearCommand()
        case "LAYERSTATE", "-LAYERSTATE":
            if !_inPendingCompletion {
                startPendingPrompt(command: "LAYERSTATE", engine: engine)
                return
            }
            print("[CAD] LAYERSTATE Save <name> | Restore <name> | Delete <name> | Rename <old> <new> | List | Export <name> <path> | Import <path>")
            clearCommand()
        case _ where upper.hasPrefix("LAYERSTATE ") || upper.hasPrefix("-LAYERSTATE "):
            guard let engine = engine else { clearCommand(); return }
            runLayerStateCommand(text: text, upper: upper, engine: engine)
        case "LAYERP":
            guard let engine = engine else { clearCommand(); return }
            if LayerTransactionService().restoreLayerPrevious(in: engine.document) {
                print("[CAD] Restored previous layer settings.")
            } else {
                print("[CAD] No previous layer settings to restore.")
            }
            clearCommand()
        case _ where upper.hasPrefix("-LAYER ") || upper.hasPrefix("-LA "):
            guard let engine = engine else { clearCommand(); return }
            runDashLayerCommand(text: text, upper: upper, engine: engine)
        case "-DIMSTYLE":
            if !_inPendingCompletion {
                startPendingPrompt(command: "-DIMSTYLE", engine: engine)
                return
            }
            print("[CAD] -DIMSTYLE Restore <name> | Save <name> | Apply <name>")
            clearCommand()
        case _ where upper.hasPrefix("-DIMSTYLE "):
            guard let engine = engine else { clearCommand(); return }
            runDashDimStyleCommand(text: text, upper: upper, engine: engine)
        // Spaced `LAYER DELETE` / `LAYER RENAME` are retired (Space
        // submits): use `-LAYER Delete <name>` / `-LAYER Rename <old>
        // <new>` stepwise instead.
        case _ where upper == "LAYFRZ" || upper.hasPrefix("LAYFRZ ") || upper == "LAYFREEZE" || upper.hasPrefix("LAYFREEZE ")
            || upper == "LAYTHW" || upper.hasPrefix("LAYTHW ") || upper == "LAYTHAW" || upper.hasPrefix("LAYTHAW ")
            || upper == "LAYLCK" || upper.hasPrefix("LAYLCK ") || upper == "LAYLOCK" || upper.hasPrefix("LAYLOCK ")
            || upper == "LAYULK" || upper.hasPrefix("LAYULK ") || upper == "LAYUNLOCK" || upper.hasPrefix("LAYUNLOCK "):
            if !upper.contains(where: { $0.isWhitespace }) && !_inPendingCompletion {
                startPendingPrompt(command: "LAYFRZ", engine: engine)
                return
            }
            guard let engine = engine else { clearCommand(); return }
            let words = text.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true).map(String.init)
            let cmd = words[0].uppercased()
            guard words.count == 2, !words[1].trimmingCharacters(in: .whitespaces).isEmpty else {
                print("[CAD] Usage: \(cmd) <layer>")
                clearCommand()
                return
            }
            let flagName = words[1].trimmingCharacters(in: .whitespaces)
            let flagService = LayerTransactionService()
            let flagResult: Result<LayerTransactionService.Outcome, LayerEditError>
            switch cmd {
            case "LAYFRZ", "LAYFREEZE":
                flagResult = flagService.setFrozen(in: engine.document, named: flagName, frozen: true)
            case "LAYTHW", "LAYTHAW":
                flagResult = flagService.setFrozen(in: engine.document, named: flagName, frozen: false)
            case "LAYLCK", "LAYLOCK":
                flagResult = flagService.setLocked(in: engine.document, named: flagName, locked: true)
            default:
                flagResult = flagService.setLocked(in: engine.document, named: flagName, locked: false)
            }
            switch flagResult {
            case .success(let outcome):
                print("[CAD] Layer '\(outcome.layer.name)' updated.")
            case .failure(let error):
                print("[CAD] \(error.description)")
            }
            clearCommand()
        case _ where upper == "LAYDEL" || upper.hasPrefix("LAYDEL ") || upper == "LAYDELETE" || upper.hasPrefix("LAYDELETE "):
            if !upper.contains(where: { $0.isWhitespace }) && !_inPendingCompletion {
                startPendingPrompt(command: "LAYDEL", engine: engine)
                return
            }
            guard let engine = engine else { clearCommand(); return }
            let words = text.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true).map(String.init)
            guard words.count == 2, !words[1].trimmingCharacters(in: .whitespaces).isEmpty else {
                print("[CAD] Usage: LAYDEL <layer>")
                clearCommand()
                return
            }
            let delName = words[1].trimmingCharacters(in: .whitespaces)
            switch LayerTransactionService().deleteLayerAndEntities(in: engine.document, named: delName) {
            case .success(let count):
                print("[CAD] Layer '\(delName)' and \(count) entit\(count == 1 ? "y" : "ies") deleted.")
            case .failure(let error):
                print("[CAD] \(error.description)")
            }
            clearCommand()
        case _ where upper == "LAYMRG" || upper.hasPrefix("LAYMRG ") || upper == "LAYMERGE" || upper.hasPrefix("LAYMERGE "):
            if !upper.contains(where: { $0.isWhitespace }) && !_inPendingCompletion {
                startPendingPrompt(command: "LAYMRG", engine: engine)
                return
            }
            guard let engine = engine else { clearCommand(); return }
            let words = text.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard words.count >= 3 else {
                print("[CAD] Usage: LAYMRG <source,...> <target>")
                clearCommand()
                return
            }
            let mrgTarget = words.last!
            let mrgSources = words.dropFirst().dropLast().flatMap { $0.split(separator: ",").map(String.init) }
            switch LayerTransactionService().mergeLayers(in: engine.document, from: mrgSources, into: mrgTarget) {
            case .success(let outcome):
                print("[CAD] Merged \(outcome.deleted) layer(s) into '\(outcome.target.name)'; \(outcome.moved) entit\(outcome.moved == 1 ? "y" : "ies") moved.")
            case .failure(let error):
                print("[CAD] \(error.description)")
            }
            clearCommand()
        case _ where upper == "LAYWALK" || upper.hasPrefix("LAYWALK "):
            if upper == "LAYWALK" && !_inPendingCompletion {
                startPendingPrompt(command: "LAYWALK", engine: engine)
                return
            }
            guard let engine = engine else { clearCommand(); return }
            let tail = String(text.dropFirst(7)).trimmingCharacters(in: .whitespaces)
            if tail.isEmpty {
                let counts = LayerSortPolicy.entityCounts(in: engine.document)
                print("[CAD] Layers (alphabetical):")
                for layer in engine.document.allLayers.sorted(by: { $0.name < $1.name }) {
                    let state = layer.isVisible ? "On" : "Off"
                    let current = engine.document.activeLayerID == layer.handle ? " (current)" : ""
                    print("[CAD]   \(layer.name)\(current) — \(state), color \(DXFColorTable.rgbaToACI(layer.color)), lt \(layer.lineType), \(counts[layer.handle] ?? 0) ent")
                }
            } else {
                guard let layer = engine.document.findLayer(named: tail) else {
                    print("[CAD] Layer '\(tail)' not found.")
                    clearCommand()
                    return
                }
                engine.document.isolateLayers(keeping: [layer.handle])
                print("[CAD] Walking layer '\(layer.name)'; LAYUNISO restores.")
            }
            clearCommand()
        case _ where upper == "COPYTOLAYER" || upper.hasPrefix("COPYTOLAYER "):
            if upper == "COPYTOLAYER" && !_inPendingCompletion {
                startPendingPrompt(command: "COPYTOLAYER", engine: engine)
                return
            }
            guard let engine = engine else { clearCommand(); return }
            let words = text.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true).map(String.init)
            guard words.count == 2, !words[1].trimmingCharacters(in: .whitespaces).isEmpty else {
                print("[CAD] Usage: COPYTOLAYER <layer> (copies the current selection)")
                clearCommand()
                return
            }
            guard !engine.cadSelection.selectedHandles.isEmpty else {
                print("[CAD] COPYTOLAYER needs selected entities first.")
                clearCommand()
                return
            }
            let copyTarget = words[1].trimmingCharacters(in: .whitespaces)
            switch LayerTransactionService().copyEntitiesToLayer(
                in: engine.document, handles: engine.cadSelection.selectedHandles, target: copyTarget) {
            case .success(let count):
                print("[CAD] Copied \(count) entit\(count == 1 ? "y" : "ies") to layer '\(copyTarget)'.")
            case .failure(let error):
                print("[CAD] \(error.description)")
            }
            clearCommand()
        case _ where upper == "VPLAYER" || upper.hasPrefix("VPLAYER "):
            if upper == "VPLAYER" && !_inPendingCompletion {
                startPendingPrompt(command: "VPLAYER", engine: engine)
                return
            }
            guard let engine = engine else { clearCommand(); return }
            runVPlayerCommand(text: text, upper: upper, engine: engine)
        // --- Background color ---
        case "SET-BACKGROUND", "SETBG", "BACKGROUND":
            if !_inPendingCompletion {
                startPendingPrompt(command: "SET-BACKGROUND", engine: engine)
                return
            }
            print("[CAD] Usage: SET-BACKGROUND <index|hex>")
            print("[CAD]   ACI index (0-255) or hex RRGGBB (e.g. BD20FF)")
            clearCommand()
        case _ where upper.hasPrefix("SET-BACKGROUND ") || upper.hasPrefix("SETBG ") || upper.hasPrefix("BACKGROUND "):
            guard let engine = engine else { clearCommand(); return }
            let prefixLen: Int
            if upper.hasPrefix("SET-BACKGROUND ") { prefixLen = 15 }
            else if upper.hasPrefix("SETBG ") { prefixLen = 6 }
            else { prefixLen = 11 }  // "BACKGROUND "
            let arg = String(text.dropFirst(prefixLen)).trimmingCharacters(in: .whitespaces)
            guard !arg.isEmpty else {
                print("[CAD] Usage: SET-BACKGROUND <index|hex>")
                print("[CAD]   ACI index (0-255) or hex RRGGBB (e.g. BD20FF)")
                clearCommand()
                return
            }
            // Try parsing as hex (exactly 6 hex chars)
            if arg.count == 6, let hexVal = UInt32(arg, radix: 16) {
                let r = Float((hexVal >> 16) & 0xFF) / 255.0
                let g = Float((hexVal >> 8) & 0xFF) / 255.0
                let b = Float(hexVal & 0xFF) / 255.0
                engine.ui.backgroundColor = SDL_FColor(r: r, g: g, b: b, a: 1.0)
                print("[CAD] Background set to #\(arg.uppercased()) (RGB \(Int(r*255)),\(Int(g*255)),\(Int(b*255)))")
            }
            // Try parsing as ACI index (0-255)
            else if let aci = Int32(arg), aci >= 0, aci <= 255 {
                let r: Float
                let g: Float
                let b: Float
                if aci == 0 {
                    // ACI 0 = BYBLOCK, but for background purposes use pure black
                    r = 0; g = 0; b = 0
                } else {
                    let rgba = DXFColorTable.aciToRGBA(aci, color24: -1)
                    r = Float(rgba.r) / 255.0
                    g = Float(rgba.g) / 255.0
                    b = Float(rgba.b) / 255.0
                }
                engine.ui.backgroundColor = SDL_FColor(r: r, g: g, b: b, a: 1.0)
                print("[CAD] Background set to ACI \(aci) (RGB \(Int(r*255)),\(Int(g*255)),\(Int(b*255)))")
            } else {
                print("[CAD] Invalid color: '\(arg)'. Use ACI index (0-255) or hex RRGGBB (e.g. BD20FF).")
            }
            clearCommand()
        // --- Auto-Contrast ---
        case "AUTOCONTRAST", "TRUECOLORCONTRAST", "CONTRAST":
            if !_inPendingCompletion {
                startPendingPrompt(command: "AUTOCONTRAST", engine: engine)
                return
            }
            guard let engine = engine else { clearCommand(); return }
            let doc = engine.tabManager.activeDocument
            doc.autoContrastTrueColor.toggle()
            doc.markNeedsRegeneration()
            print("[CAD] TrueColor auto-contrast: \(doc.autoContrastTrueColor ? "ON" : "OFF")")
            clearCommand()
        case _ where upper.hasPrefix("AUTOCONTRAST ") || upper.hasPrefix("TRUECOLORCONTRAST ") || upper.hasPrefix("CONTRAST "):
            guard let engine = engine else { clearCommand(); return }
            let prefixLen: Int
            if upper.hasPrefix("AUTOCONTRAST ") { prefixLen = 13 }
            else if upper.hasPrefix("TRUECOLORCONTRAST ") { prefixLen = 18 }
            else { prefixLen = 9 } // "CONTRAST "
            let arg = String(upper.dropFirst(prefixLen)).trimmingCharacters(in: .whitespaces)
            let doc = engine.tabManager.activeDocument
            switch arg {
            case "ON", "1", "TRUE":
                doc.autoContrastTrueColor = true
                doc.markNeedsRegeneration()
                print("[CAD] TrueColor auto-contrast: ON")
            case "OFF", "0", "FALSE":
                doc.autoContrastTrueColor = false
                doc.markNeedsRegeneration()
                print("[CAD] TrueColor auto-contrast: OFF")
            case "TOGGLE":
                doc.autoContrastTrueColor.toggle()
                doc.markNeedsRegeneration()
                print("[CAD] TrueColor auto-contrast: \(doc.autoContrastTrueColor ? "ON" : "OFF")")
            default:
                print("[CAD] Usage: AUTOCONTRAST [ON|OFF]")
            }
            clearCommand()
        // --- DWG Backend ---
        case "DWGBACKEND", "DWGIO":
            if !_inPendingCompletion {
                startPendingPrompt(command: "DWGBACKEND", engine: engine)
                return
            }
            guard let engine = engine else { clearCommand(); return }
            DWGBackendCommand.apply(DWGBackendCommand.toggled(), engine: engine)
            clearCommand()
        case _ where upper.hasPrefix("DWGBACKEND ") || upper.hasPrefix("DWGIO "):
            guard let engine = engine else { clearCommand(); return }
            let prefixLen = upper.hasPrefix("DWGBACKEND ") ? 11 : 6
            let arg = String(upper.dropFirst(prefixLen)).trimmingCharacters(in: .whitespaces)
            switch arg {
            case "ODA":
                DWGBackendCommand.apply(.oda, engine: engine)
            case "NATIVE":
                DWGBackendCommand.apply(.native, engine: engine)
            case "TOGGLE":
                DWGBackendCommand.apply(DWGBackendCommand.toggled(), engine: engine)
            case "?", "STATUS":
                print("[CAD] DWG backend: \(DWGBackend.current.displayName)")
            default:
                print("[CAD] Usage: DWGBACKEND [ODA|NATIVE|TOGGLE]")
            }
            clearCommand()
        // --- Simplify Complex Blocks ---
        case "SIMPLIFY", "SIMP", "COMPLEX", "COMPLEXBLOCKS":
            if !_inPendingCompletion {
                startPendingPrompt(command: "SIMPLIFY", engine: engine)
                return
            }
            guard let engine = engine else { clearCommand(); return }
            engine.toggleSimplifyComplexBlocks()
            clearCommand()
        case _ where upper.hasPrefix("SIMPLIFY ") || upper.hasPrefix("SIMP ") || upper.hasPrefix("COMPLEX ") || upper.hasPrefix("COMPLEXBLOCKS "):
            guard let engine = engine else { clearCommand(); return }
            let prefixLen: Int
            if upper.hasPrefix("SIMPLIFY ") { prefixLen = 9 }
            else if upper.hasPrefix("SIMP ") { prefixLen = 5 }
            else if upper.hasPrefix("COMPLEX ") { prefixLen = 8 }
            else { prefixLen = 14 } // "COMPLEXBLOCKS "
            let arg = String(upper.dropFirst(prefixLen)).trimmingCharacters(in: .whitespaces)
            switch arg {
            case "ON", "1", "TRUE":
                if !engine.simplifyComplexBlocks { engine.toggleSimplifyComplexBlocks() }
            case "OFF", "0", "FALSE":
                if engine.simplifyComplexBlocks { engine.toggleSimplifyComplexBlocks() }
            default:
                print("[CAD] Usage: SIMPLIFY ON|OFF")
            }
            clearCommand()
        // --- Simplify Dense Polylines ---
        case "SIMPLIFYPOLY", "SIMPPOLY", "COMPLEXPOLY", "SIMPLIFYPOLYLINES":
            if !_inPendingCompletion {
                startPendingPrompt(command: "SIMPLIFYPOLY", engine: engine)
                return
            }
            guard let engine = engine else { clearCommand(); return }
            engine.toggleSimplifyPolylines()
            clearCommand()
        case _ where upper.hasPrefix("SIMPLIFYPOLY ") || upper.hasPrefix("SIMPPOLY ") || upper.hasPrefix("COMPLEXPOLY ") || upper.hasPrefix("SIMPLIFYPOLYLINES "):
            guard let engine = engine else { clearCommand(); return }
            let prefixLen: Int
            if upper.hasPrefix("SIMPLIFYPOLY ") { prefixLen = 13 }
            else if upper.hasPrefix("SIMPPOLY ") { prefixLen = 9 }
            else if upper.hasPrefix("COMPLEXPOLY ") { prefixLen = 12 }
            else { prefixLen = 18 } // "SIMPLIFYPOLYLINES "
            let arg = String(upper.dropFirst(prefixLen)).trimmingCharacters(in: .whitespaces)
            switch arg {
            case "ON", "1", "TRUE":
                if !engine.simplifyPolylines { engine.toggleSimplifyPolylines() }
            case "OFF", "0", "FALSE":
                if engine.simplifyPolylines { engine.toggleSimplifyPolylines() }
            default:
                print("[CAD] Usage: SIMPLIFYPOLY ON|OFF")
            }
            clearCommand()
        // --- Block Auto-LOD ---
        case "BLOCKLOD":
            if !_inPendingCompletion {
                startPendingPrompt(command: "BLOCKLOD", engine: engine)
                return
            }
            guard let engine = engine else { clearCommand(); return }
            engine.toggleAutoCollapseSmallBlocks()
            clearCommand()
        case _ where upper.hasPrefix("BLOCKLOD ") :
            guard let engine = engine else { clearCommand(); return }
            let arg = String(upper.dropFirst(9)).trimmingCharacters(in: .whitespaces)
            switch arg {
            case "ON", "1", "TRUE":
                if !engine.autoCollapseSmallBlocks { engine.toggleAutoCollapseSmallBlocks() }
            case "OFF", "0", "FALSE":
                if engine.autoCollapseSmallBlocks { engine.toggleAutoCollapseSmallBlocks() }
            default:
                print("[CAD] Usage: BLOCKLOD ON|OFF")
            }
            clearCommand()
        // --- Grip Settings ---
        case "SETTINGSGRIPOBJECTMAX", "GRIPOBJECTMAX", "GRIPOBJLIMIT":
            if !_inPendingCompletion {
                startPendingPrompt(command: "SETTINGSGRIPOBJECTMAX", engine: engine)
                return
            }
            guard let engine = engine else { clearCommand(); return }
            print("[CAD] Grip object max: \(engine.gripObjectMax) (entities)")
            clearCommand()
        case _ where upper.hasPrefix("SETTINGSGRIPOBJECTMAX ") || upper.hasPrefix("GRIPOBJECTMAX ") || upper.hasPrefix("GRIPOBJLIMIT "):
            guard let engine = engine else { clearCommand(); return }
            let prefixLen: Int
            if upper.hasPrefix("SETTINGSGRIPOBJECTMAX ") { prefixLen = 22 }
            else if upper.hasPrefix("GRIPOBJECTMAX ") { prefixLen = 14 }
            else { prefixLen = 13 } // "GRIPOBJLIMIT "
            let arg = String(text.dropFirst(prefixLen)).trimmingCharacters(in: .whitespaces)
            guard let val = Int(arg), val >= 1 else {
                print("[CAD] SETTINGSGRIPOBJECTMAX requires a positive integer.")
                clearCommand()
                return
            }
            engine.gripObjectMax = val
            print("[CAD] Grip object max set to \(val) (grips suppressed when selection exceeds \(val))")
            // Invalidate cached grips so the new limit takes effect immediately.
            engine.interaction.cachedGripGeneration = -1
            clearCommand()
        case "SETTINGSGRIPMAX", "GRIPMAX":
            if !_inPendingCompletion {
                startPendingPrompt(command: "SETTINGSGRIPMAX", engine: engine)
                return
            }
            guard let engine = engine else { clearCommand(); return }
            print("[CAD] Grip max: \(engine.gripMax) (total grip squares drawn)")
            clearCommand()
        case _ where upper.hasPrefix("SETTINGSGRIPMAX ") || upper.hasPrefix("GRIPMAX "):
            guard let engine = engine else { clearCommand(); return }
            let prefixLen = upper.hasPrefix("SETTINGSGRIPMAX ") ? 16 : 8
            let arg = String(text.dropFirst(prefixLen)).trimmingCharacters(in: .whitespaces)
            guard let val = Int(arg), val >= 1 else {
                print("[CAD] SETTINGSGRIPMAX requires a positive integer.")
                clearCommand()
                return
            }
            engine.gripMax = val
            print("[CAD] Grip max set to \(val) (total grip squares drawn)")
            engine.interaction.cachedGripGeneration = -1
            clearCommand()
        case "SELECTIONPREVIEWLIMIT":
            if !_inPendingCompletion {
                startPendingPrompt(command: "SELECTIONPREVIEWLIMIT", engine: engine)
                return
            }
            guard let engine = engine else { clearCommand(); return }
            print("[CAD] Selection preview limit: \(engine.selectionPreviewLimit) (entities)")
            clearCommand()
        case _ where upper.hasPrefix("SELECTIONPREVIEWLIMIT "):
            guard let engine = engine else { clearCommand(); return }
            let arg = String(text.dropFirst(22)).trimmingCharacters(in: .whitespaces) // "SELECTIONPREVIEWLIMIT "
            guard let val = Int(arg), val >= 1 else {
                print("[CAD] SELECTIONPREVIEWLIMIT requires a positive integer.")
                clearCommand()
                return
            }
            engine.selectionPreviewLimit = val
            print("[CAD] Selection preview limit set to \(val) (preview highlight disabled when a drag preview exceeds \(val))")
            clearCommand()
        // --- Spline Tessellation ---
        case "SPLINETESS", "SPLINESEGS":
            if !_inPendingCompletion {
                startPendingPrompt(command: "SPLINETESS", engine: engine)
                return
            }
            guard let engine = engine else { clearCommand(); return }
            print("[CAD] Legacy spline fallback divisor: \(engine.splineTessellationDivisor) (higher = smoother, default 5000); interactive curves use automatic screen-space tessellation")
            clearCommand()
        case _ where upper.hasPrefix("SPLINETESS ") || upper.hasPrefix("SPLINESEGS "):
            guard let engine = engine else { clearCommand(); return }
            let prefixLen = upper.hasPrefix("SPLINETESS ") ? 12 : 11  // "SPLINESEGS "
            let arg = String(text.dropFirst(prefixLen)).trimmingCharacters(in: .whitespaces)
            guard let val = Double(arg), val >= 10 else {
                print("[CAD] SPLINETESS requires a positive number >= 10 (e.g. SPLINETESS 5000)")
                clearCommand()
                return
            }
            engine.splineTessellationDivisor = val
            engine.renderer.bumpAllContextGenerations()
            print("[CAD] Spline tessellation divisor set to \(val)")
            clearCommand()
        // --- Grid ---
        case "GRID":
            guard let engine = engine else { clearCommand(); return }
            engine.snap.gridVisible.toggle()
            syncToggleSysvar(
                "GRIDMODE", on: engine.snap.gridVisible, engine: engine)
            print("[CAD] Grid: \(engine.snap.gridVisible ? "ON" : "OFF")")
            clearCommand()
        case "STARFIELD", "STARS":
            guard let engine = engine else { clearCommand(); return }
            engine.ui.starfieldPanoramaEnabled.toggle()
            print("[CAD] Starfield: \(engine.ui.starfieldPanoramaEnabled ? "ON" : "OFF")\(engine.ui.currentTheme.id == AppTheme.galacticPurple.id ? "" : " (visible in Galactic Purple)")")
            clearCommand()
        case _ where upper.hasPrefix("STARFIELD ") || upper.hasPrefix("STARS "):
            guard let engine = engine else { clearCommand(); return }
            let arg = String(upper.split(separator: " ").last ?? "").trimmingCharacters(in: .whitespaces)
            switch arg {
            case "ON", "1", "TRUE":
                engine.ui.starfieldPanoramaEnabled = true
                print("[CAD] Starfield: ON")
            case "OFF", "0", "FALSE":
                engine.ui.starfieldPanoramaEnabled = false
                print("[CAD] Starfield: OFF")
            default:
                print("[CAD] Usage: STARFIELD [ON|OFF]")
            }
            clearCommand()
        case "SNAP", "GRIDSNAP", "SNAPUNIT":
            // Bare SNAP opens the prompted option flow (Space == Enter):
            // reconstructed same-line forms arrive under _inPendingCompletion.
            if !_inPendingCompletion {
                startPendingPrompt(command: "SNAP", engine: engine)
                return
            }
            guard let engine = engine else { clearCommand(); return }
            applySnapTokens([], engine: engine)
        case _ where upper.hasPrefix("SNAP ") || upper.hasPrefix("GRIDSNAP ") || upper.hasPrefix("SNAPUNIT "):
            guard let engine = engine else { clearCommand(); return }
            let parts = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            applySnapTokens(Array(parts.dropFirst()), engine: engine)
        case "OSNAP":
            guard let engine = engine else { clearCommand(); return }
            // Master running-osnap switch (F3). OSMODE is untouched: it
            // selects which modes run; this selects whether any run.
            engine.snap.objectSnapEnabled.toggle()
            if !engine.snap.objectSnapEnabled {
                engine.snap.lockedSnap = nil
                engine.snap.currentSnapResult = nil
            }
            print("[CAD] Object Snap: \(engine.snap.objectSnapEnabled ? "ON" : "OFF")")
            clearCommand()
        case "COMMANDLINE", "CLI":
            guard let engine = engine else { clearCommand(); return }
            // clearCommand() closes the command line, so set visibility after.
            if engine.commandProcessor.commandLineActive {
                clearCommand()
                print("[CAD] Command line hidden.")
            } else {
                clearCommand()
                engine.commandProcessor.commandLineActive = true
                print("[CAD] Type a command.")
            }
        case "CLEANSCREENON":
            guard let engine = engine else { clearCommand(); return }
            engine.ui.enterCleanScreen()
            print("[CAD] Clean screen on (Ctrl+0 toggles).")
            clearCommand()
        case "CLEANSCREENOFF":
            guard let engine = engine else { clearCommand(); return }
            engine.ui.exitCleanScreen()
            print("[CAD] Clean screen off.")
            clearCommand()
        // Spaced `GRID ...` names are retired (Space submits): single-token
        // GRIDSPACING / GRIDORIGIN take prompted input instead.
        case "GRIDSPACING", "GRIDUNIT":
            if !_inPendingCompletion {
                startPendingPrompt(command: "GRIDSPACING", engine: engine)
                return
            }
            guard let engine = engine else { clearCommand(); return }
            applyGridSpacingTokens([], engine: engine)
        case _ where upper.hasPrefix("GRIDSPACING ") || upper.hasPrefix("GRIDUNIT "):
            guard let engine = engine else { clearCommand(); return }
            let parts = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            applyGridSpacingTokens(Array(parts.dropFirst()), engine: engine)
        case "GRIDMAJOR":
            if !_inPendingCompletion {
                startPendingPrompt(command: "GRIDMAJOR", engine: engine)
                return
            }
            guard let engine = engine else { clearCommand(); return }
            applyGridMajorTokens([], engine: engine)
        case _ where upper.hasPrefix("GRIDMAJOR "):
            guard let engine = engine else { clearCommand(); return }
            let parts = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            applyGridMajorTokens(Array(parts.dropFirst()), engine: engine)
        case "GRIDORIGIN":
            if !_inPendingCompletion {
                startPendingPrompt(command: "GRIDORIGIN", engine: engine)
                return
            }
            guard let engine = engine else { clearCommand(); return }
            print("[CAD] Grid origin: (\(engine.snap.gridOriginX), \(engine.snap.gridOriginY))")
            clearCommand()
        // --- Snap Toggles ---
        case "POLAR":
            guard let engine = engine else { clearCommand(); return }
            engine.snap.polarTrackingEnabled.toggle()
            syncToggleSysvar(
                "POLARMODE", on: engine.snap.polarTrackingEnabled,
                engine: engine)
            print("[CAD] Polar Tracking: \(engine.snap.polarTrackingEnabled ? "ON" : "OFF")")
            clearCommand()
        case "POLARANG":
            if !_inPendingCompletion {
                startPendingPrompt(command: "POLARANG", engine: engine)
                return
            }
            guard let engine = engine else { clearCommand(); return }
            print("[CAD] Polar angle increment: \(engine.snap.polarAngleIncrement)°")
            print("[CAD] Usage: POLARANG <degrees>")
            clearCommand()
        case _ where upper.hasPrefix("POLARANG "):
            guard let engine = engine else { clearCommand(); return }
            let arg = String(text.dropFirst(9)).trimmingCharacters(in: .whitespaces)
            guard let val = Double(arg), val > 0, val <= 360 else {
                print("[CAD] POLARANG requires a positive angle in degrees (e.g. 15, 30, 45, 90)")
                clearCommand()
                return
            }
            engine.snap.polarAngleIncrement = val
            print("[CAD] Polar angle increment set to \(val)°")
            clearCommand()
        case "OTRACK":
            guard let engine = engine else { clearCommand(); return }
            engine.snap.objectSnapTrackingEnabled.toggle()
            if !engine.snap.objectSnapTrackingEnabled {
                engine.snap.snapTrackingEngine.clear()
            }
            print("[CAD] Object Snap Tracking: \(engine.snap.objectSnapTrackingEnabled ? "ON" : "OFF")")
            clearCommand()
        case "EXTENSION", "EXT":
            guard let engine = engine else { clearCommand(); return }
            engine.snap.extensionSnapEnabled.toggle()
            print("[CAD] Extension Snap: \(engine.snap.extensionSnapEnabled ? "ON" : "OFF")")
            clearCommand()
        case "ORTHO":
            guard let engine = engine else { clearCommand(); return }
            engine.snap.orthoEnabled.toggle()
            syncToggleSysvar(
                "ORTHOMODE", on: engine.snap.orthoEnabled, engine: engine)
            print("[CAD] Ortho: \(engine.snap.orthoEnabled ? "ON" : "OFF")")
            clearCommand()
        case "DYNMODE":
            guard engine != nil else { clearCommand(); return }
            refreshDynamicInputFromSysvars()
            print("[CAD] DYNMODE = \(dynMode) (0 off, 1 pointer, 2 dimensional, 3 both; negative stores off)")
            print("[CAD] Usage: DYNMODE <-3..3> — e.g. DYNMODE 0, DYNMODE 3; F12 toggles sign")
            clearCommand()
        case _ where upper.hasPrefix("DYNMODE "):
            guard engine != nil else { clearCommand(); return }
            let arg = String(upper.dropFirst(8)).trimmingCharacters(in: .whitespaces)
            guard let val = Int(arg), (-3...3).contains(val) else {
                print("[CAD] DYNMODE requires an integer -3..3")
                clearCommand()
                return
            }
            dynMode = val
            refreshDynamicInputFromSysvars()
            print("[CAD] DYNMODE = \(dynMode)\(isDynamicPromptsEffective() ? "" : " (dynamic prompts off)")")
            clearCommand()
        case "DYNPROMPT":
            guard engine != nil else { clearCommand(); return }
            refreshDynamicInputFromSysvars()
            print("[CAD] DYNPROMPT = \(dynPrompt) (1 shows Down-arrow list at cursor, 0 hides it)")
            print("[CAD] Usage: DYNPROMPT <0|1>")
            clearCommand()
        case _ where upper.hasPrefix("DYNPROMPT "):
            guard engine != nil else { clearCommand(); return }
            let arg = String(upper.dropFirst(10)).trimmingCharacters(in: .whitespaces)
            guard arg == "0" || arg == "1" else {
                print("[CAD] DYNPROMPT requires 0 or 1")
                clearCommand()
                return
            }
            dynPrompt = (arg == "1") ? 1 : 0
            refreshDynamicInputFromSysvars()
            print("[CAD] DYNPROMPT = \(dynPrompt)")
            clearCommand()
        case "PLINEWID":
            guard engine != nil else { clearCommand(); return }
            print("[CAD] PLINEWID = \(String(format: "%.4f", plineWidth)) (default polyline width)")
            print("[CAD] Usage: PLINEWID <width> — e.g. PLINEWID 0.5")
            clearCommand()
        case _ where upper.hasPrefix("PLINEWID "):
            guard engine != nil else { clearCommand(); return }
            let arg = String(upper.dropFirst(9)).trimmingCharacters(in: .whitespaces)
            guard let val = Double(arg), val >= 0, val.isFinite else {
                print("[CAD] PLINEWID requires a non-negative width")
                clearCommand()
                return
            }
            plineWidth = val
            print("[CAD] PLINEWID = \(String(format: "%.4f", plineWidth))")
            clearCommand()
        case "LASSO", "PICKDRAG":
            if !_inPendingCompletion {
                startPendingPrompt(command: "LASSO", engine: engine)
                return
            }
            guard let engine = engine else { clearCommand(); return }
            engine.interaction.allowPressAndDragLasso.toggle()
            print("[CAD] Press-and-drag Lasso: \(engine.interaction.allowPressAndDragLasso ? "ON" : "OFF")")
            clearCommand()
        case _ where upper.hasPrefix("LASSO ") || upper.hasPrefix("PICKDRAG "):
            guard let engine = engine else { clearCommand(); return }
            let arg = upper.hasPrefix("PICKDRAG")
                ? String(upper.dropFirst(8)).trimmingCharacters(in: .whitespaces)
                : String(upper.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            if arg == "ON" {
                engine.interaction.allowPressAndDragLasso = true
            } else if arg == "OFF" {
                engine.interaction.allowPressAndDragLasso = false
            } else {
                print("[CAD] Usage: LASSO [ON|OFF]")
                clearCommand()
                return
            }
            print("[CAD] Press-and-drag Lasso: \(engine.interaction.allowPressAndDragLasso ? "ON" : "OFF")")
            clearCommand()
        // --- Drawing Units ---
        case "UNITS", "UN", "UNIT", "DDUNITS":
            if !_inPendingCompletion {
                startPendingPrompt(command: "UNITS", engine: engine)
                return
            }
            guard let engine = engine else { clearCommand(); return }
            let unitLabel = switch engine.document.unit {
            case .millimeter: "millimeters"
            case .centimeter: "centimeters"
            case .meter: "meters"
            case .inch: "inches"
            case .foot: "feet"
            case .yard: "yards"
            }
            print("[CAD] Current drawing unit: \(engine.document.unit.description) (\(unitLabel))")
            print("[CAD] Available units: mm, cm, m, in, ft, yd")
            print("[CAD] Usage: UNITS <unit>")
            clearCommand()
        // --- UI Scale ---
        case "SETUISCALE", "ZOOMUI", "UISCALE":
            if !_inPendingCompletion {
                startPendingPrompt(command: "SETUISCALE", engine: engine)
                return
            }
            guard let engine = engine else { clearCommand(); return }
            if let override = engine.uiScaleOverride {
                print("[CAD] Current UI scale: \(String(format: "%.1f", override))x (override)")
            } else {
                print("[CAD] Current UI scale: \(String(format: "%.1f", engine.currentUiScale))x (auto — system DPI)")
            }
            print("[CAD] Usage: SETUISCALE <scale|AUTO> — e.g. SETUISCALE 1.5, SETUISCALE AUTO")
            clearCommand()
        case _ where upper.hasPrefix("SETUISCALE ") || upper.hasPrefix("ZOOMUI ") || upper.hasPrefix("UISCALE "):
            guard let engine = engine else { clearCommand(); return }
            let prefixLen: Int
            if upper.hasPrefix("SETUISCALE ") { prefixLen = 11 }
            else if upper.hasPrefix("ZOOMUI ") { prefixLen = 7 }
            else { prefixLen = 8 }  // "UISCALE "
            let arg = String(upper.dropFirst(prefixLen)).trimmingCharacters(in: .whitespaces)
            if arg == "AUTO" || arg == "0" || arg == "RESET" {
                engine.applyUiScaleOverride(nil)
                print("[CAD] UI scale reset to auto (system DPI): \(String(format: "%.1f", engine.currentUiScale))x")
            } else if let scale = Float(arg), scale >= 0.5, scale <= 4.0 {
                engine.applyUiScaleOverride(scale)
                print("[CAD] UI scale set to \(String(format: "%.1f", scale))x (override)")
            } else {
                print("[CAD] Invalid scale '\(arg)'. Use a number from 0.5 to 4.0, or AUTO to reset.")
            }
            clearCommand()
        case _ where upper.hasPrefix("UNITS ") || upper.hasPrefix("UNIT ") || upper.hasPrefix("DDUNITS "):
            guard let engine = engine else { clearCommand(); return }
            let prefixLen: Int
            if upper.hasPrefix("UNITS ") { prefixLen = 6 }
            else if upper.hasPrefix("DDUNITS ") { prefixLen = 8 }
            else { prefixLen = 5 }  // "UNIT "
            let arg = String(upper.dropFirst(prefixLen)).trimmingCharacters(in: .whitespaces)
            guard let unit = parseUnit(arg) else {
                print("[CAD] Unknown unit '\(arg)'. Available: mm, cm, m, in, ft, yd")
                clearCommand()
                break
            }
            if engine.document.unit != unit {
                engine.document.unit = unit
                engine.document.markEdited(regenerate: false)
                print("[CAD] Drawing unit set to \(unit.description) (\(arg))")
            } else {
                print("[CAD] Drawing unit is already \(unit.description)")
            }
            clearCommand()
        case "LM", "LAYMOVE", "LAYERMOVE":
            // Layer Move: reassign selected entities with autocomplete popup
            guard let engine = engine else { clearCommand(); return }
            if engine.cadSelection.hasSelection {
                engine.ui.layerMoveActive = true
                engine.ui.layerMoveBuffer = ""
                engine.ui.layerMoveSelectionIndex = 0
                engine.ui.layerMoveMatches = engine.document.allLayers.sorted { $0.name < $1.name }
                commandLineActive = false
            } else {
                print("[CAD] LM requires entities to be selected.")
            }
            clearCommand()
        case "LAYMCH":
            // Same destination popup as LAYERMOVE: requires a selection,
            // then Enter applies the highlighted layer to it.
            guard let engine = engine else { clearCommand(); return }
            if engine.cadSelection.hasSelection {
                engine.ui.layerMoveActive = true
                engine.ui.layerMoveBuffer = ""
                engine.ui.layerMoveSelectionIndex = 0
                engine.ui.layerMoveMatches = engine.document.allLayers.sorted { $0.name < $1.name }
                commandLineActive = false
            } else {
                print("[CAD] LAYMCH requires entities to be selected.")
            }
            clearCommand()
        default:
            // If a feature command is active, give it a chance to consume the text
            // (e.g. ZoomCommand receiving scale factor input).
            if let featureCmd = activeFeatureCommand, let eng = engine {
                let result = featureCmd.handleCommandText(text, engine: eng, processor: self)
                if result == .finished {
                    finishFeatureCommand(engine: eng)
                }
            }
            // Try feature command registry before giving up.
            else if let eng = engine {
                let parts = upper.split(maxSplits: 1, whereSeparator: \.isWhitespace)
                let commandName = parts.first.map(String.init) ?? upper
                // Bare read-only view sysvars echo the live camera
                // (AutoCAD parity); anything with arguments stays unknown.
                if parts.count == 1 {
                    let readout = eng.liveViewCenterAndHeight()
                    if let echo = Self.liveSysvarEcho(
                        name: commandName,
                        center: readout.center,
                        height: readout.height) {
                        print(echo)
                        clearCommand()
                        return
                    }
                }
                guard let factory = featureCommandRegistry[commandName] else {
                    // Reserved LT names land here until their phase ships:
                    // report honestly instead of "unknown command".
                    if parts.count == 1,
                       let stub = CADCommandAliasTable.stubMessage(for: commandName) {
                        print(stub)
                        clearCommand()
                        return
                    }
                    // AutoLISP c: dispatch: a bare name matching a loaded
                    // (defun c:NAME ...) runs it. Built-ins and feature
                    // commands win; anything with arguments stays unknown.
                    if parts.count == 1, startLispCall(commandName, engine: eng) {
                        return
                    }
                    clearCommand()
                    return
                }
                let cmd = factory()
                activeFeatureCommand = cmd
                cmd.start(engine: eng, processor: self)
                // No same-line tail forwarding: arguments arrive as their own
                // submits (Space == Enter) and route through the
                // active-feature branch above.
            } else {
                clearCommand()
            }
        }
    }

    /// Bare read-only view sysvars echo the live camera (AutoCAD prints the
    /// value when the name is typed). Returns nil for anything else so the
    /// normal unknown-command flow applies. `SETVAR`-style assignment is
    /// unsupported: anything with arguments falls through as unknown.
    /// Pure over explicit values so the mapping is unit-testable; the
    /// engine call site supplies the live readout.
    static func liveSysvarEcho(name: String, center: Vector3, height: Double) -> String? {
        switch name {
        case "VIEWCTR":
            return String(
                format: "VIEWCTR = %.6f,%.6f,%.6f (read-only)",
                center.x, center.y, center.z)
        case "VIEWSIZE":
            return String(format: "VIEWSIZE = %.6f (read-only)", height)
        default:
            return nil
        }
    }

    /// Single-shot `VPORTS` options (AutoCAD-aligned names; Zephyr panes show
    /// different tabs instead of multiple views of one drawing).
    private func handleVPortsCommand(engine: PhrostEngine, arg: String) {
        switch arg {
        case "2V":
            engine.splitMainPane(axis: .sideBySide)
        case "2H":
            engine.splitMainPane(axis: .stacked)
        case "SINGLE":
            if !engine.unsplitMainPane() {
                print("[CAD] The main view is not split.")
            }
        case "JOIN":
            if !engine.joinMainPane() {
                print("[CAD] The main view is not split.")
            }
        case "TOGGLE":
            if !engine.toggleMainPanes() {
                print("[CAD] Nothing to toggle: single view with no saved arrangement.")
            }
        case "?":
            printVPortsConfig(engine: engine)
        case "3", "3V", "3H", "4", "SAVE", "RESTORE", "DELETE":
            print("[CAD] VPORTS \(arg) is not supported yet (2V/2H/SINGLE/JOIN/TOGGLE only).")
        default:
            print("[CAD] VPORTS options: 2V  2H  SINGLE  JOIN  TOGGLE  ?")
            printVPortsConfig(engine: engine)
        }
    }

    private func printVPortsConfig(engine: PhrostEngine) {
        let leaves = engine.mainPanes.leaves()
        if !engine.mainPanes.isSplit {
            print("[CAD] Single viewport.")
            return
        }
        print("[CAD] \(leaves.count) viewports:")
        for (i, leaf) in leaves.enumerated() {
            guard case .leaf(let id, let tabID) = leaf else { continue }
            let name = tabID.flatMap { engine.tabManager.tab(for: $0)?.displayName } ?? "(empty)"
            let mark = id == engine.mainPanes.focusedLeafID ? "*" : " "
            print("[CAD]  [\(i + 1)]\(mark) \(name)")
        }
    }

    private func handleDrawingViewCommand(_ text: String) -> Bool {
        guard let engine else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        guard let command = parts.first?.uppercased() else { return false }
        let argument = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : ""

        switch command {
        case "MODEL", "2DVIEW":
            if engine.tabManager.switchToModelSpace() {
                engine.zoomExtents(animated: true)
                print("[CAD] View: \(engine.tabManager.activeViewName ?? "Model")")
            }
            return true
        case "MSPACE", "MS":
            // Floating model space inside the active sheet viewport, like
            // AutoCAD; falls back to the Model tab when already in Model.
            if engine.tabManager.isPaperSpace {
                if let id = engine.tabManager.enterFloatingModelSpace() {
                    print("[CAD] MSPACE: floating model space in viewport \(id).")
                } else {
                    print("[CAD] MSPACE needs a usable viewport on this sheet.")
                }
            } else if engine.tabManager.switchToModelSpace() {
                engine.zoomExtents(animated: true)
                print("[CAD] View: \(engine.tabManager.activeViewName ?? "Model")")
            }
            return true
        case "PSPACE", "PS":
            if engine.tabManager.switchToPaperSpace() {
                engine.zoomExtents(animated: true)
                print("[CAD] Sheet: \(engine.tabManager.activeViewName ?? "")")
            } else {
                print("[CAD] This drawing has no sheet layouts.")
            }
            return true
        case "NEXTVIEW", "VIEWNEXT":
            if engine.tabManager.cycleView(direction: 1) {
                engine.zoomExtents(animated: true)
                print("[CAD] View: \(engine.tabManager.activeViewName ?? "")")
            }
            return true
        case "PREVIOUSVIEW", "PREVVIEW", "VIEWPREV":
            if engine.tabManager.cycleView(direction: -1) {
                engine.zoomExtents(animated: true)
                print("[CAD] View: \(engine.tabManager.activeViewName ?? "")")
            }
            return true
        case "VIEW", "V", "VIEWS":
            if argument.isEmpty {
                printAvailableViews(engine.tabManager)
                if engine.tabManager.cycleView(direction: 1) {
                    engine.zoomExtents(animated: true)
                    print("[CAD] View: \(engine.tabManager.activeViewName ?? "")")
                }
            } else if engine.tabManager.switchToView(named: argument) {
                engine.zoomExtents(animated: true)
                print("[CAD] View: \(engine.tabManager.activeViewName ?? argument)")
            } else {
                print("[CAD] Unknown view '\(argument)'.")
                printAvailableViews(engine.tabManager)
            }
            return true
        case "MVIEW", "MV":
            handleMViewCommand(argument, engine: engine)
            return true
        case "CHSPACE":
            handleChspaceCommand(engine: engine)
            return true
        default:
            return false
        }
    }

    private func handleMViewCommand(_ argument: String, engine: PhrostEngine) {
        let manager = engine.tabManager
        guard manager.isPaperSpace else {
            print("[CAD] MVIEW needs an active sheet view. Use PSPACE first.")
            return
        }
        let args = argument.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let first = args.first?.uppercased() else {
            printMViewUsage()
            printViewportList(manager)
            return
        }
        switch first {
        case "?", "LIST", "L":
            printViewportList(manager)
        case "ON":
            guard args.count >= 2, let id = Int(args[1]) else {
                print("[CAD] Usage: MVIEW ON <id>")
                return
            }
            if manager.updateActiveSheetViewport(id: id, status: max(2, id)) {
                engine.zoomExtents(animated: true)
                print("[CAD] Viewport \(id) on.")
            } else {
                print("[CAD] Unknown viewport id \(id).")
            }
        case "OFF":
            guard args.count >= 2, let id = Int(args[1]) else {
                print("[CAD] Usage: MVIEW OFF <id>")
                return
            }
            if manager.updateActiveSheetViewport(id: id, status: 0) {
                engine.zoomExtents(animated: true)
                print("[CAD] Viewport \(id) off.")
            } else {
                print("[CAD] Unknown viewport id \(id).")
            }
        case "S", "SCALE":
            guard args.count >= 3, let scale = Double(args[1]), scale > 1e-9,
                  let id = Int(args[2]) else {
                print("[CAD] Usage: MVIEW S <scale> <id>  (e.g. MVIEW S 2 2)")
                return
            }
            if manager.updateActiveSheetViewport(id: id, scale: scale) {
                engine.zoomExtents(animated: true)
                print("[CAD] Viewport \(id) scale 1:\(scale).")
            } else {
                print("[CAD] Unknown viewport id \(id).")
            }
        case "T", "TWIST":
            guard args.count >= 3, let degrees = Double(args[1]),
                  let id = Int(args[2]) else {
                print("[CAD] Usage: MVIEW T <degrees> <id>")
                return
            }
            if manager.updateActiveSheetViewport(id: id, twistDegrees: degrees) {
                engine.zoomExtents(animated: true)
                print("[CAD] Viewport \(id) twist \(degrees) deg.")
            } else {
                print("[CAD] Unknown viewport id \(id).")
            }
        case "SELECT", "SEL":
            guard args.count >= 2 else {
                print("[CAD] Usage: MVIEW SELECT <x,y>  (paper coordinates)")
                return
            }
            guard let point = parsePaperPoint(args[1]) else {
                print("[CAD] Usage: MVIEW SELECT <x,y>  (paper coordinates)")
                return
            }
            if let picked = manager.selectViewport(atPaperPoint: point.x, point.y) {
                printViewportDetail(picked)
            } else {
                print("[CAD] No floating viewport at (\(point.x), \(point.y)).")
            }
        case "FREEZE", "FROST", "VPFREEZE":
            guard args.count >= 3, let id = Int(args[2]) else {
                print("[CAD] Usage: MVIEW FREEZE <layer> <id>")
                return
            }
            if manager.setViewportLayerFrozen(viewportID: id, layerNamed: args[1], frozen: true) {
                engine.zoomExtents(animated: true)
                print("[CAD] Layer '\(args[1])' frozen in viewport \(id).")
            } else {
                print("[CAD] Unknown viewport id \(id) or layer '\(args[1])'.")
            }
        case "THAW", "VPTAW":
            guard args.count >= 3, let id = Int(args[2]) else {
                print("[CAD] Usage: MVIEW THAW <layer> <id>")
                return
            }
            if manager.setViewportLayerFrozen(viewportID: id, layerNamed: args[1], frozen: false) {
                engine.zoomExtents(animated: true)
                print("[CAD] Layer '\(args[1])' thawed in viewport \(id).")
            } else {
                print("[CAD] Unknown viewport id \(id) or layer '\(args[1])'.")
            }
        case "LOCK", "GELOCK", "DISPLOCK":
            guard args.count >= 2, let id = Int(args[1]) else {
                print("[CAD] Usage: MVIEW LOCK <id>")
                return
            }
            if manager.setViewportLocked(id: id, locked: true) {
                print("[CAD] Viewport \(id) locked.")
            } else {
                print("[CAD] Unknown viewport id \(id).")
            }
        case "UNLOCK", "GEUNLOCK":
            guard args.count >= 2, let id = Int(args[1]) else {
                print("[CAD] Usage: MVIEW UNLOCK <id>")
                return
            }
            if manager.setViewportLocked(id: id, locked: false) {
                print("[CAD] Viewport \(id) unlocked.")
            } else {
                print("[CAD] Unknown viewport id \(id).")
            }
        case "DEL", "DELETE":
            guard args.count >= 2, let id = Int(args[1]) else {
                print("[CAD] Usage: MVIEW DELETE <id>")
                return
            }
            if manager.deleteActiveSheetViewport(id: id) {
                engine.zoomExtents(animated: true)
                print("[CAD] Viewport \(id) deleted.")
                printViewportList(manager)
            } else {
                print("[CAD] Unknown viewport id \(id).")
            }
        case "MOVE":
            guard args.count >= 3, let id = Int(args[1]),
                  let center = parsePaperPoint(args[2]) else {
                print("[CAD] Usage: MVIEW MOVE <id> <x,y>")
                return
            }
            if manager.moveActiveSheetViewport(id: id, toPaperCenter: center) {
                engine.zoomExtents(animated: true)
                print("[CAD] Viewport \(id) moved.")
            } else {
                print("[CAD] Unknown viewport id \(id).")
            }
        case "NEW":
            activateFeatureCommand(MViewCreateCommand())
        default:
            // Create: two paper corners "x1,y1 x2,y2".
            guard args.count >= 2,
                  let first = parsePaperPoint(args[0]),
                  let second = parsePaperPoint(args[1]) else {
                printMViewUsage()
                return
            }
            if let id = manager.createSheetViewport(
                paperX1: first.x, paperY1: first.y,
                paperX2: second.x, paperY2: second.y) {
                engine.zoomExtents(animated: true)
                print("[CAD] Viewport \(id) created.")
                printViewportList(manager)
            } else {
                print("[CAD] MVIEW needs a non-degenerate paper rectangle on a sheet.")
            }
        }
    }

    private func printMViewUsage() {
        print("[CAD] MVIEW [<x1,y1> <x2,y2> | NEW | ? | ON <id> | OFF <id> | S <scale> <id> | T <deg> <id> | SELECT <x,y> | FREEZE <layer> <id> | THAW <layer> <id> | LOCK <id> | UNLOCK <id> | MOVE <id> <x,y> | DELETE <id>]")
    }

    private func printViewportList(_ manager: TabManager) {
        let viewports = manager.activeSheetViewports()
        guard !viewports.isEmpty else {
            print("[CAD] No floating viewports on this sheet.")
            return
        }
        for viewport in viewports {
            let state = viewport.isUsable ? "on" : "off"
            let lockBit = viewport.isLocked ? " locked" : ""
            print("[CAD] id=\(viewport.id) \(state)\(lockBit) scale=1:\(String(format: "%.4g", viewport.scale)) twist=\(String(format: "%.4g", viewport.twistAngle * 180.0 / .pi))deg")
        }
    }

    private func printViewportDetail(_ viewport: DXFImporter.SheetViewport) {
        print("[CAD] \(viewport.detailDescription)")
    }

    private func parsePaperPoint(_ text: String) -> (x: Double, y: Double)? {
        let cleaned = text.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "(", with: "")
            .replacingOccurrences(of: ")", with: "")
        let parts = cleaned.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, let x = Double(parts[0]), let y = Double(parts[1]) else { return nil }
        return (x, y)
    }

    private func handleChspaceCommand(engine: PhrostEngine) {
        let manager = engine.tabManager
        let selection = engine.cadSelection.selectedHandles
        guard !selection.isEmpty else {
            print("[CAD] CHSPACE needs a selection first.")
            return
        }
        let moved = manager.chspace(handles: selection)
        if moved > 0 {
            engine.cadSelection.clearSelection()
            engine.zoomExtents(animated: true)
            print("[CAD] Moved \(moved) entit\(moved == 1 ? "y" : "ies") across spaces.")
        } else if manager.isPaperSpace {
            print("[CAD] CHSPACE moved nothing: select paper geometry (projected model copies cannot move).")
        } else {
            print("[CAD] CHSPACE moved nothing: no usable viewport on the target sheet.")
        }
    }

    /// Parse a unit string (case-insensitive) to a CADUnit, or nil if unrecognized.
    private func parseUnit(_ raw: String) -> CADUnit? {
        switch raw {
        case "MM", "MILLIMETER", "MILLIMETERS", "MILLIMETRE", "MILLIMETRES":
            return .millimeter
        case "CM", "CENTIMETER", "CENTIMETERS", "CENTIMETRE", "CENTIMETRES":
            return .centimeter
        case "M", "METER", "METERS", "METRE", "METRES":
            return .meter
        case "IN", "INCH", "INCHES":
            return .inch
        case "FT", "FOOT", "FEET":
            return .foot
        case "YD", "YARD", "YARDS":
            return .yard
        default:
            return nil
        }
    }

    private func printAvailableViews(_ tabManager: TabManager) {
        let descriptions = tabManager.availableViews.enumerated().map { index, view in
            "\(index + 1): \(view.name)\(view.kind == .model ? " (2D)" : " (sheet)")"
        }
        print("[CAD] Views: \(descriptions.joined(separator: ", "))")
    }

    /// Repeat the last executed command (AutoCAD-style Space/Enter repeat).
    /// Cancels any active command or feature command first.
    public func repeatLastCommand(engine: PhrostEngine) {
        guard let lastCmd = lastExecutedCommand else { return }
        if activeFeatureCommand != nil {
            finishFeatureCommand(engine: engine)
        }
        if activeCommand != nil {
            clearCommand()
        }
        executeCommand(lastCmd)
    }

    /// Cancel any active command.
    internal func clearCommand() {
        engine?.interaction.clearSelectionCyclingTransient()
        dynamicPromptMenu = nil
        activeCommand = nil
        plotCliSession = nil
        publishCliSession = nil
        commandPrompt = nil
        commandRefPoint = nil
        isSelectingObjects = false
        commandLineActive = false
        commandBuffer = ""
        promptInputKind = .token
        pendingPromptCommand = nil
        pendingPromptCollected = []
        pendingPromptPhaseIndex = 0
        pendingDistanceBuffer = ""
        commandSelectionIndex = 0
        _lastMatchInput = ""
        _cachedMatches = []
        _moveGhostWorldX = 0
        _moveGhostWorldY = 0
        _moveCursorWorldX = 0
        _moveCursorWorldY = 0
    }

    // MARK: - Dash-command helpers (-HATCH / -LAYER)

    /// Interactive `-HATCH [pattern] [scale] [angle]`: bare starts the
    /// hatch picker; with args the values are validated, preset on a fresh
    /// `HatchCommand`, and the same pick flow starts.
    private func startDashHatchCommand(text: String, upper: String, engine: PhrostEngine) {
        let tokens = text.split(whereSeparator: \.isWhitespace).map(String.init)
        var pattern: String? = nil
        var scale: Float? = nil
        var angle: Float? = nil
        if tokens.count > 1 {
            pattern = tokens[1]
            let key = pattern!.uppercased()
            let known = key == "SOLID"
                || DXFHatchGenerator.patternDefinition(for: key) != nil
            guard known else {
                print("[CAD] Unknown hatch pattern '\(tokens[1])'.")
                clearCommand()
                return
            }
        }
        if tokens.count > 2 {
            guard let s = Float(tokens[2]), s > 0 else {
                print("[CAD] -HATCH scale must be a positive number.")
                clearCommand()
                return
            }
            scale = s
        }
        if tokens.count > 3 {
            guard let a = Float(tokens[3]) else {
                print("[CAD] -HATCH angle must be a number.")
                clearCommand()
                return
            }
            angle = a
        }
        if tokens.count > 4 {
            print("[CAD] Usage: -HATCH [pattern] [scale] [angle]")
            clearCommand()
            return
        }
        let cmd = HatchCommand()
        cmd.preset(pattern: pattern, scale: scale, angle: angle)
        activeFeatureCommand = cmd
        cmd.start(engine: engine, processor: self)
    }

    /// `-DIMSTYLE` Restore/Save/Apply over the document dimension-style
    /// table (Phase 2.1). Restore makes the named style current; Save
    /// snapshots the current row under a new name; Apply re-points the
    /// current selection's dimensions at the named style.
    private func runDashDimStyleCommand(text: String, upper: String, engine: PhrostEngine) {
        let args = String(text.dropFirst(10)).trimmingCharacters(in: .whitespaces)
        let tokens = args.split(whereSeparator: \.isWhitespace).map(String.init)
        let usage = "-DIMSTYLE Restore <name> | Save <name> | Apply <name>"
        guard let verb = tokens.first?.uppercased() else {
            print("[CAD] \(usage)")
            clearCommand()
            return
        }
        let name = tokens.dropFirst().joined(separator: " ").trimmingCharacters(in: .whitespaces)
        let doc = engine.document
        switch verb {
        case "RESTORE":
            guard !name.isEmpty else {
                print("[CAD] -DIMSTYLE Restore requires a style name. \(usage)")
                clearCommand()
                return
            }
            if doc.setCurrentDimensionStyle(named: name) {
                print("[CAD] Current dimension style: \(doc.currentDimensionStyleName).")
            } else {
                let known = doc.dimensionStyles.keys.sorted().joined(separator: ", ")
                print("[CAD] Dimension style '\(name)' not found. Styles: \(known).")
            }
            clearCommand()
        case "SAVE":
            guard !name.isEmpty else {
                print("[CAD] -DIMSTYLE Save requires a new style name. \(usage)")
                clearCommand()
                return
            }
            let exists = doc.dimensionStyles.keys.contains(where: {
                $0.caseInsensitiveCompare(name) == .orderedSame
            })
            if exists {
                print("[CAD] Dimension style '\(name)' already exists.")
                clearCommand()
                return
            }
            var snapshot = doc.dimensionStyle(named: doc.currentDimensionStyleName)
            snapshot.name = name
            if doc.applyDimensionStyle(snapshot) {
                print("[CAD] Dimension style '\(name)' saved from current settings.")
            } else {
                print("[CAD] Could not save dimension style '\(name)'.")
            }
            clearCommand()
        case "APPLY":
            guard !name.isEmpty else {
                print("[CAD] -DIMSTYLE Apply requires a style name. \(usage)")
                clearCommand()
                return
            }
            let handles = engine.cadSelection.selectedHandles
            guard !handles.isEmpty else {
                print("[CAD] -DIMSTYLE Apply needs selected dimensions first.")
                clearCommand()
                return
            }
            if let count = doc.applyDimensionStyleToEntities(named: name, handles: handles) {
                print("[CAD] Applied '\(name)' to \(count) dimension(s); overrides cleared.")
            } else {
                print("[CAD] Dimension style '\(name)' not found.")
            }
            clearCommand()
        default:
            print("[CAD] Unknown -DIMSTYLE option '\(verb)'. \(usage)")
            clearCommand()
        }
    }

    /// Interactive `-LAYER` sub-keywords over the document layer APIs.
    /// Lock/Freeze/Thaw/Unlock wait for the 1C layer model (reported, not silent).
    private func runLayerStateCommand(text: String, upper: String, engine: PhrostEngine) {
        let prefixLen = upper.hasPrefix("LAYERSTATE ") ? 11 : 12
        let args = String(text.dropFirst(prefixLen)).trimmingCharacters(in: .whitespaces)
        let tokens = args.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let service = LayerTransactionService()
        let doc = engine.document
        let usageLine = "[CAD] LAYERSTATE Save <name> | Restore <name> | Delete <name> | Rename <old> <new> | List | Export <name> <path> | Import <path>"
        guard let verb = tokens.first?.uppercased() else {
            print(usageLine)
            clearCommand()
            return
        }
        switch verb {
        case "SAVE", "S":
            guard tokens.count >= 2 else {
                print("[CAD] LAYERSTATE Save <name>")
                clearCommand()
                return
            }
            switch service.saveLayerState(in: doc, name: tokens[1]) {
            case .success(let state):
                print("[CAD] Layer state " + state.name + " saved (" + String(state.entries.count) + " layers).")
            case .failure(let error):
                print("[CAD] " + error.description)
            }
            clearCommand()
        case "RESTORE", "R":
            guard tokens.count >= 2 else {
                print("[CAD] LAYERSTATE Restore <name>")
                clearCommand()
                return
            }
            switch service.restoreLayerState(in: doc, named: tokens[1]) {
            case .success(let report):
                print("[CAD] Layer state " + tokens[1] + " restored (" + String(report.applied) + " applied, " + String(report.missing) + " missing).")
            case .failure(let error):
                print("[CAD] " + error.description)
            }
            clearCommand()
        case "DELETE", "D":
            guard tokens.count >= 2 else {
                print("[CAD] LAYERSTATE Delete <name>")
                clearCommand()
                return
            }
            switch service.deleteLayerState(in: doc, named: tokens[1]) {
            case .success:
                print("[CAD] Layer state " + tokens[1] + " deleted.")
            case .failure(let error):
                print("[CAD] " + error.description)
            }
            clearCommand()
        case "RENAME":
            guard tokens.count >= 3 else {
                print("[CAD] LAYERSTATE Rename <oldName> <newName>")
                clearCommand()
                return
            }
            switch service.renameLayerState(in: doc, from: tokens[1], to: tokens[2]) {
            case .success(let state):
                print("[CAD] Layer state renamed to " + state.name + ".")
            case .failure(let error):
                print("[CAD] " + error.description)
            }
            clearCommand()
        case "LIST", "LS":
            let names = service.layerStateNames(in: doc)
            if names.isEmpty {
                print("[CAD] No layer states.")
            } else {
                print("[CAD] Layer states: " + names.joined(separator: ", ") + ".")
            }
            clearCommand()
        case "EXPORT", "E":
            guard tokens.count >= 3 else {
                print("[CAD] LAYERSTATE Export <name> <path>")
                clearCommand()
                return
            }
            switch service.exportLayerState(in: doc, named: tokens[1]) {
            case .success(let text):
                do {
                    try text.write(toFile: tokens[2], atomically: true, encoding: .utf8)
                    print("[CAD] Layer state " + tokens[1] + " exported to " + tokens[2] + ".")
                } catch {
                    print("[CAD] Export failed: " + error.localizedDescription)
                }
            case .failure(let error):
                print("[CAD] " + error.description)
            }
            clearCommand()
        case "IMPORT", "I":
            guard tokens.count >= 2 else {
                print("[CAD] LAYERSTATE Import <path> [Overwrite]")
                clearCommand()
                return
            }
            do {
                let text = try String(contentsOfFile: tokens[1], encoding: .utf8)
                let overwrite = tokens.count >= 3 && tokens[2].uppercased() == "OVERWRITE"
                switch service.importLayerState(in: doc, from: text, overwrite: overwrite) {
                case .success(let state):
                    print("[CAD] Layer state " + state.name + " imported (" + String(state.entries.count) + " layers).")
                case .failure(let error):
                    print("[CAD] " + error.description)
                }
            } catch {
                print("[CAD] Import failed: " + error.localizedDescription)
            }
            clearCommand()
        default:
            print(usageLine)
            clearCommand()
        }
    }

    /// `VPLAYER` over the active sheet's floating viewports (Phase 5).
    /// Freeze/Thaw store a per-viewport delta via the tab manager; Reset
    /// drops every delta for one viewport; List reports frozen layers per
    /// viewport. Anything outside paper space is refused, never silent.
    private func runVPlayerCommand(text: String, upper: String, engine: PhrostEngine) {
        let manager = engine.tabManager
        let words = text.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        let usage = "[CAD] VPLAYER Freeze <layer> <viewportId> | Thaw <layer> <viewportId> | Reset <viewportId> | List [viewportId]"
        guard words.count >= 2 else {
            print(usage)
            if let report = manager.viewportFrozenLayerReport() {
                printVPlayerReport(report, only: nil)
            } else {
                print("[CAD] VPLAYER needs an active sheet view. Use PSPACE first.")
            }
            clearCommand()
            return
        }
        switch words[1].uppercased() {
        case "FREEZE", "FROST", "THAW":
            guard words.count == 4, let id = Int(words[3]) else {
                print("[CAD] Usage: VPLAYER \(words[1].uppercased()) <layer> <viewportId>")
                clearCommand()
                return
            }
            let frozen = words[1].uppercased() != "THAW"
            if manager.setViewportLayerFrozen(viewportID: id, layerNamed: words[2], frozen: frozen) {
                print("[CAD] Layer '\(words[2])' \(frozen ? "frozen" : "thawed") in viewport \(id).")
            } else {
                print("[CAD] Unknown viewport id \(id) or layer '\(words[2])'. Use paper space.")
            }
            clearCommand()
        case "RESET":
            guard words.count == 3, let id = Int(words[2]) else {
                print("[CAD] Usage: VPLAYER Reset <viewportId>")
                clearCommand()
                return
            }
            if manager.resetViewportLayers(viewportID: id) {
                print("[CAD] Viewport \(id) layer overrides cleared.")
            } else {
                print("[CAD] Unknown viewport id \(id). Use paper space.")
            }
            clearCommand()
        case "LIST", "L", "?":
            guard let report = manager.viewportFrozenLayerReport() else {
                print("[CAD] VPLAYER needs an active sheet view. Use PSPACE first.")
                clearCommand()
                return
            }
            let only: Int? = words.count >= 3 ? Int(words[2]) : nil
            printVPlayerReport(report, only: only)
            clearCommand()
        default:
            print(usage)
            clearCommand()
        }
    }

    private func printVPlayerReport(_ report: [(id: Int, frozenLayers: [String])], only: Int?) {
        let rows = only.map { id in report.filter { $0.id == id } } ?? report
        if rows.isEmpty {
            print("[CAD] No floating viewports\(only.map { " with id \($0)" } ?? "").")
            return
        }
        for row in rows {
            if row.frozenLayers.isEmpty {
                print("[CAD] Viewport \(row.id): nothing frozen.")
            } else {
                print("[CAD] Viewport \(row.id) frozen: \(row.frozenLayers.joined(separator: ", ")).")
            }
        }
    }

    private func runDashLayerCommand(text: String, upper: String, engine: PhrostEngine) {
        let args = String(text.dropFirst(upper.hasPrefix("-LAYER ") ? 7 : 4))
            .trimmingCharacters(in: .whitespaces)
        let tokens = args.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let verb = tokens.first?.uppercased() else {
            print("[CAD] -LAYER ?/Make/Set/New/Rename/Delete/On/Off/Color/Ltype/LWeight/Transparency/Plot/NoPlot/Description/Reconcile/Lock/Unlock/Freeze/Thaw/VPFreeze/VPThaw/State <args>")
            clearCommand()
            return
        }
        let doc = engine.document
        // Single-name verbs rejoin the tail so layer names with blanks
        // (typed at a `.line` prompt) survive the whitespace split.
        func needName(_ i: Int) -> String? {
            guard tokens.count > i, !tokens[i].isEmpty else {
                print("[CAD] -LAYER \(verb) requires a layer name.")
                clearCommand()
                return nil
            }
            return tokens[i...].joined(separator: " ")
        }
        switch verb {
        case "M", "MAKE":
            guard let name = needName(1) else { return }
            guard doc.findLayer(named: name) == nil else {
                print("[CAD] A layer named '\(name)' already exists.")
                clearCommand()
                return
            }
            let layer = Layer(name: name)
            doc.addLayer(layer)
            doc.activeLayerID = layer.handle
            print("[CAD] Layer '\(name)' created and set current.")
            clearCommand()
        case "S", "SET":
            guard let name = needName(1) else { return }
            guard let layer = doc.findLayer(named: name) else {
                print("[CAD] Layer '\(name)' not found.")
                clearCommand()
                return
            }
            doc.activeLayerID = layer.handle
            print("[CAD] Current layer set to '\(layer.name)'.")
            clearCommand()
        case "N", "NEW":
            guard let name = needName(1) else { return }
            guard doc.findLayer(named: name) == nil else {
                print("[CAD] A layer named '\(name)' already exists.")
                clearCommand()
                return
            }
            doc.addLayer(Layer(name: name))
            print("[CAD] Layer '\(name)' created.")
            clearCommand()
        case "ON":
            guard let name = needName(1) else { return }
            guard let layer = doc.findLayer(named: name) else {
                print("[CAD] Layer '\(name)' not found.")
                clearCommand()
                return
            }
            doc.setLayerVisible(layer.handle, visible: true)
            print("[CAD] Layer '\(layer.name)' turned on.")
            clearCommand()
        case "OFF":
            guard let name = needName(1) else { return }
            guard let layer = doc.findLayer(named: name) else {
                print("[CAD] Layer '\(name)' not found.")
                clearCommand()
                return
            }
            doc.setLayerVisible(layer.handle, visible: false)
            print("[CAD] Layer '\(layer.name)' turned off.")
            clearCommand()
        case "C", "COLOR":
            guard tokens.count >= 3 else {
                print("[CAD] -LAYER Color <aci|r,g,b> <name>")
                clearCommand()
                return
            }
            let colorName = tokens[2...].joined(separator: " ")
            guard let layer = doc.findLayer(named: colorName) else {
                print("[CAD] Layer '\(colorName)' not found.")
                clearCommand()
                return
            }
            let spec = tokens[1].uppercased()
            let color: ColorRGBA
            if spec.contains(",") {
                let parts = spec.split(separator: ",").compactMap {
                    UInt8($0.trimmingCharacters(in: .whitespaces))
                }
                guard parts.count == 3 else {
                    print("[CAD] Color must be ACI 1-255 or R,G,B.")
                    clearCommand()
                    return
                }
                color = ColorRGBA(r: parts[0], g: parts[1], b: parts[2])
            } else if let aci = Int32(spec), aci >= 1, aci <= 255 {
                color = DXFColorTable.aciToRGBA(aci, color24: -1)
            } else {
                print("[CAD] Color must be ACI 1-255 or R,G,B.")
                clearCommand()
                return
            }
            doc.setLayerColor(layer.handle, color: color)
            print("[CAD] Layer '\(layer.name)' color updated.")
            clearCommand()
        case "LT", "LTYPE":
            guard tokens.count >= 3 else {
                print("[CAD] -LAYER Ltype <linetype> <name>")
                clearCommand()
                return
            }
            let ltypeName = tokens[2...].joined(separator: " ")
            guard let layer = doc.findLayer(named: ltypeName) else {
                print("[CAD] Layer '\(ltypeName)' not found.")
                clearCommand()
                return
            }
            doc.setLayerLineType(layer.handle, lineType: tokens[1].uppercased())
            print("[CAD] Layer '\(layer.name)' linetype set to '\(tokens[1].uppercased())'.")
            clearCommand()
        case "LW", "LWEIGHT":
            guard tokens.count >= 3, let weight = Double(tokens[1]), weight >= 0 else {
                print("[CAD] -LAYER LWeight <mm> <name>")
                clearCommand()
                return
            }
            let lweightName = tokens[2...].joined(separator: " ")
            guard let layer = doc.findLayer(named: lweightName) else {
                print("[CAD] Layer '\(lweightName)' not found.")
                clearCommand()
                return
            }
            doc.setLayerLineWeight(layer.handle, lineWeight: weight)
            print("[CAD] Layer '\(layer.name)' lineweight set to \(weight) mm.")
            clearCommand()
        case "?":
            let counts = LayerSortPolicy.entityCounts(in: doc)
            print("[CAD] Layers (alphabetical):")
            for layer in doc.allLayers.sorted(by: { $0.name < $1.name }) {
                let state = layer.isVisible ? "On" : "Off"
                let current = doc.activeLayerID == layer.handle ? " (current)" : ""
                print("[CAD]   \(layer.name)\(current) — \(state), color \(DXFColorTable.rgbaToACI(layer.color)), lt \(layer.lineType), \(counts[layer.handle] ?? 0) ent")
            }
            clearCommand()
        case "R", "RENAME":
            guard tokens.count >= 3 else {
                print("[CAD] -LAYER Rename <oldName> <newName>")
                clearCommand()
                return
            }
            switch LayerTransactionService().renameLayer(in: doc, from: tokens[1], to: tokens[2]) {
            case .success(let outcome):
                print("[CAD] Layer renamed to '\(outcome.layer.name)'.")
            case .failure(let error):
                print("[CAD] \(error.description)")
            }
            clearCommand()
        case "DEL", "DELETE":
            guard let name = needName(1) else { return }
            switch LayerTransactionService().deleteLayer(in: doc, named: name) {
            case .success:
                print("[CAD] Layer '\(name)' deleted.")
            case .failure(let error):
                print("[CAD] \(error.description)")
            }
            clearCommand()
        case "P", "PLOT":
            guard let name = needName(1) else { return }
            switch LayerTransactionService().setPlottable(in: doc, named: name, plottable: true) {
            case .success(let outcome):
                print("[CAD] Layer '\(outcome.layer.name)' will plot.")
            case .failure(let error):
                print("[CAD] \(error.description)")
            }
            clearCommand()
        case "NP", "NOPLOT":
            guard let name = needName(1) else { return }
            switch LayerTransactionService().setPlottable(in: doc, named: name, plottable: false) {
            case .success(let outcome):
                print("[CAD] Layer '\(outcome.layer.name)' set to no-plot.")
            case .failure(let error):
                print("[CAD] \(error.description)")
            }
            clearCommand()
        case "T", "TRANS", "TRANSPARENCY":
            guard tokens.count >= 3, let pct = Int(tokens[1]), (0...90).contains(pct) else {
                print("[CAD] -LAYER Transparency <0-90> <name>")
                clearCommand()
                return
            }
            let transName = tokens[2...].joined(separator: " ")
            guard let layer = doc.findLayer(named: transName) else {
                print("[CAD] Layer '\(transName)' not found.")
                clearCommand()
                return
            }
            doc.setLayerTransparency(layer.handle, transparency: pct)
            print("[CAD] Layer '\(layer.name)' transparency set to \(pct)%.")
            clearCommand()
        case "DESCR", "DESCRIPTION":
            guard tokens.count >= 3 else {
                print("[CAD] -LAYER Description <name> <text>")
                clearCommand()
                return
            }
            guard let layer = doc.findLayer(named: tokens[1]) else {
                print("[CAD] Layer '\(tokens[1])' not found.")
                clearCommand()
                return
            }
            doc.setLayerDescription(layer.handle, description: tokens.dropFirst(2).joined(separator: " "))
            print("[CAD] Layer '\(layer.name)' description updated.")
            clearCommand()
        case "REC", "RECONCILE":
            guard let name = needName(1) else { return }
            if name == "*" {
                let count = LayerTransactionService().reconcileAllLayers(in: doc)
                print("[CAD] \(count) layer(s) reconciled.")
            } else {
                switch LayerTransactionService().setReconciled(in: doc, named: name, reconciled: true) {
                case .success(let outcome):
                    print("[CAD] Layer '\(outcome.layer.name)' reconciled.")
                case .failure(let error):
                    print("[CAD] \(error.description)")
                }
            }
            clearCommand()
        case "ST", "STATE":
            let rest = tokens.dropFirst().joined(separator: " ")
            runLayerStateCommand(text: "LAYERSTATE " + rest, upper: "LAYERSTATE " + rest.uppercased(), engine: engine)
        case "VPF", "VPFREEZE":
            guard tokens.count >= 3 else {
                print("[CAD] -LAYER VPFreeze <layer> <viewportId> (paper space)")
                clearCommand()
                return
            }
            if engine.tabManager.setViewportLayerFrozen(viewportID: Int(tokens[2]) ?? -1, layerNamed: tokens[1], frozen: true) {
                print("[CAD] Layer '\(tokens[1])' frozen in viewport \(tokens[2]).")
            } else {
                print("[CAD] Unknown viewport id \(tokens[2]) or layer '\(tokens[1])'. Use paper space.")
            }
            clearCommand()
        case "VPT", "VPTHAW":
            guard tokens.count >= 3 else {
                print("[CAD] -LAYER VPThaw <layer> <viewportId> (paper space)")
                clearCommand()
                return
            }
            if engine.tabManager.setViewportLayerFrozen(viewportID: Int(tokens[2]) ?? -1, layerNamed: tokens[1], frozen: false) {
                print("[CAD] Layer '\(tokens[1])' thawed in viewport \(tokens[2]).")
            } else {
                print("[CAD] Unknown viewport id \(tokens[2]) or layer '\(tokens[1])'. Use paper space.")
            }
            clearCommand()
        case "LCK", "ULK", "LOCK", "UNLOCK", "FRZ", "THW", "FREEZE", "THAW":
            guard let lockName = needName(1) else { return }
            let lockService = LayerTransactionService()
            let lockResult: Result<LayerTransactionService.Outcome, LayerEditError>
            switch verb {
            case "LCK", "LOCK":
                lockResult = lockService.setLocked(in: doc, named: lockName, locked: true)
            case "ULK", "UNLOCK":
                lockResult = lockService.setLocked(in: doc, named: lockName, locked: false)
            case "FRZ", "FREEZE":
                lockResult = lockService.setFrozen(in: doc, named: lockName, frozen: true)
            default:
                lockResult = lockService.setFrozen(in: doc, named: lockName, frozen: false)
            }
            switch lockResult {
            case .success(let outcome):
                print("[CAD] Layer '\(outcome.layer.name)' updated.")
            case .failure(let error):
                print("[CAD] \(error.description)")
            }
            clearCommand()
        default:
            print("[CAD] -LAYER ?/Make/Set/New/Rename/Delete/On/Off/Color/Ltype/LWeight/Transparency/Plot/NoPlot/Description/Reconcile/Lock/Unlock/Freeze/Thaw/VPFreeze/VPThaw/State <args>")
            clearCommand()
        }
    }

    // MARK: - Command Helpers

    /// `UNDO`/`U` command path. Identical to the Cmd/Ctrl+Z shortcut, which
    /// goes straight to `document.undo()`; kept here so the behaviour (and the
    /// user feedback) can never drift between the two entry points.
    private func performUndo(engine: PhrostEngine, steps: Int) {
        // Floated MSPACE edits the model document: undo there, then
        // reproject the sheet and prune stale floating handles.
        if engine.tabManager.isFloatingModelSpace,
           let modelDoc = engine.tabManager.modelDocumentForFloatingEdit() {
            let available = modelDoc.undoManager.undoDepth
            guard available > 0 else {
                print("[CAD] Nothing to undo.")
                return
            }
            let count = min(steps, available)
            for _ in 0..<count { engine.tabManager.undoFloatingEdit() }
            print("[CAD] Undo \(count == 1 ? "1 step" : "\(count) steps")"
                + (available > count ? " (\(available - count) more available)" : ""))
            return
        }
        let available = engine.document.undoManager.undoDepth
        guard available > 0 else {
            print("[CAD] Nothing to undo.")
            return
        }
        let count = min(steps, available)
        for _ in 0..<count { engine.document.undo() }
        print("[CAD] Undo \(count == 1 ? "1 step" : "\(count) steps")"
            + (available > count ? " (\(available - count) more available)" : ""))
    }

    /// `REDO` command path. Mirror of `performUndo(engine:steps:)`.
    private func performRedo(engine: PhrostEngine, steps: Int) {
        if engine.tabManager.isFloatingModelSpace,
           let modelDoc = engine.tabManager.modelDocumentForFloatingEdit() {
            let available = modelDoc.undoManager.redoDepth
            guard available > 0 else {
                print("[CAD] Nothing to redo.")
                return
            }
            let count = min(steps, available)
            for _ in 0..<count { engine.tabManager.redoFloatingEdit() }
            print("[CAD] Redo \(count == 1 ? "1 step" : "\(count) steps")"
                + (available > count ? " (\(available - count) more available)" : ""))
            return
        }
        let available = engine.document.undoManager.redoDepth
        guard available > 0 else {
            print("[CAD] Nothing to redo.")
            return
        }
        let count = min(steps, available)
        for _ in 0..<count { engine.document.redo() }
        print("[CAD] Redo \(count == 1 ? "1 step" : "\(count) steps")"
            + (available > count ? " (\(available - count) more available)" : ""))
    }

    // MARK: - PDF export file names

    /// Default file name offered by the PDFEXPORT save dialog.
    ///
    /// SDL's save dialog does not append the selected filter's extension, so
    /// the name must already carry `.pdf`: an extensionless URL falls through
    /// to the DXF branch in `TabManager` and writes DXF bytes to what the
    /// user believes is a PDF. Matching is case-insensitive and already-suffixed
    /// names are not doubled.
    public static func pdfExportDefaultName(for displayName: String?) -> String {
        var base = (displayName ?? "untitled").trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty { base = "untitled" }
        for ext in [".dxf", ".dwg", ".eab", ".pdf"] {
            if base.lowercased().hasSuffix(ext) {
                base = String(base.dropLast(ext.count))
                break
            }
        }
        return base + ".pdf"
    }

    /// Normalize a raw save-dialog URL from the PDFEXPORT flow. If SDL returned
    /// the name without an extension (or with a non-PDF one), append `.pdf` so
    /// the save pipeline routes to `PDFExporter` instead of `DXFExporter`.
    public static func pdfExportTargetURL(from url: URL) -> URL {
        url.pathExtension.lowercased() == "pdf" ? url : url.appendingPathExtension("pdf")
    }

    /// Resolve the `-EXPORTPDF [path]` output target without any dialog. An
    /// explicit path wins: absolute paths as given, relative paths anchored
    /// at the drawing's folder (falling back to the process working
    /// directory). Without a path, the drawing's folder plus the default
    /// `<drawing>.pdf` name. Returns nil when no path was given and the
    /// drawing was never saved.
    public static func dashExportPDFTarget(
        pathTail: String, displayName: String?, drawingFolder: URL?
    ) -> URL? {
        var tail = pathTail.trimmingCharacters(in: .whitespacesAndNewlines)
        if tail.count >= 2,
           (tail.hasPrefix("\"") && tail.hasSuffix("\""))
            || (tail.hasPrefix("'") && tail.hasSuffix("'")) {
            tail = String(tail.dropFirst().dropLast())
        }
        if !tail.isEmpty {
            let expanded = (tail as NSString).expandingTildeInPath
            let isAbsolute = expanded.hasPrefix("/")
                || expanded.hasPrefix("\\\\")
                || (expanded.count > 2
                    && expanded[expanded.index(expanded.startIndex, offsetBy: 1)] == ":")
            let url: URL
            if isAbsolute {
                url = URL(fileURLWithPath: expanded)
            } else if let folder = drawingFolder {
                url = folder.appendingPathComponent(expanded)
            } else {
                url = URL(fileURLWithPath: expanded)
            }
            return pdfExportTargetURL(from: url)
        }
        guard let folder = drawingFolder else { return nil }
        return folder.appendingPathComponent(pdfExportDefaultName(for: displayName))
    }

    /// `-EXPORTPDF [path]`: headless export with the persisted options — no
    /// popup, no save window. The background export reuses the save slot
    /// (`Exporting...`) without touching the tab's file association.
    private func runDashExportPDF(text: String, engine eng: PhrostEngine) {
        let tail = text.split(separator: " ", maxSplits: 1).map(String.init)
            .dropFirst().first ?? ""
        let tab = eng.tabManager.activeTab
        let folder = tab?.fileURL?.deletingLastPathComponent()
        guard let target = Self.dashExportPDFTarget(
            pathTail: tail, displayName: tab?.displayName, drawingFolder: folder)
        else {
            print("[CAD] -EXPORTPDF needs a path for an unsaved drawing: -EXPORTPDF <path>.")
            clearCommand()
            return
        }
        eng.tabManager.startExportPDFActiveTab(
            url: target, options: PDFExporter.PDFExportOptions.loadPersisted())
        print("[CAD] Exporting current layout to \(target.path)...")
        clearCommand()
    }

    /// Show the native file-save dialog and, on confirmation, save the active tab.
    private func showNativeSaveDialog(engine eng: PhrostEngine) {
        let defaultName = eng.tabManager.activeTab?.displayName ?? "untitled"
        let dxfVersion = eng.tabManager.activeTab?.dxfVersion ?? .r2018
        NativeFileDialog.showSaveDialog(
            window: eng.dialogParentWindow,
            filters: NativeFileDialog.drawingSaveFilters,

            defaultName: defaultName
        ) { [weak eng] url, filterIndex in
            guard let eng, let url else { return }
            eng.tabManager.startSaveActiveTabAs(url: NativeFileDialog.resolvedSaveURL(url, selectedFilterIndex: filterIndex), dxfVersion: dxfVersion)
        }
    }

    /// Registry plot sysvars for CLI plot flows.
    private func cliInt(_ name: String, fallback: Int) -> Int {
        if case .int(let v) = systemVariable(name) { return v }
        return fallback
    }

    private func cmdiaValue() -> Int {
        cliInt("CMDDIA", fallback: 1)
    }

    private func filediaValue() -> Int {
        cliInt("FILEDIA", fallback: 1)
    }

    /// Host services for modal plot CLI sessions.
    private func makePlotCliContext(engine: PhrostEngine) -> PlotCliContext {
        PlotCliContext(
            tabManager: engine.tabManager,
            printLine: { print($0) },
            requestSavePDF: { [weak engine] suggested, completion in
                guard let engine else { completion(nil); return }
                NativeFileDialog.showSaveDialog(
                    window: engine.dialogParentWindow,
                    filters: [NativeFileDialog.Filter(label: "PDF Document", extensions: ["pdf"])],
                    defaultName: suggested) { url, _ in completion(url) }
            },
            paperUpdate: cliInt("PAPERUPDATE", fallback: 0),
            plotOffset: cliInt("PLOTOFFSET", fallback: 0),
            transparencyOverride: cliInt("PLOTTRANSPARENCYOVERRIDE", fallback: 1),
            onFinish: { [weak self] in self?.clearCommand() })
    }

    /// Begin a modal `-PAGESETUP` / `-PLOT` / `-PSETUPIN` run.
    /// Open a support folder (plot styles, plotters) in the OS file manager.
    private func openSupportFolder(named folder: String, createIfMissing: Bool = false) {
        let url = URL(fileURLWithPath: folder)
        if createIfMissing {
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            print("[CAD] Folder not found: \(folder)")
            return
        }
        let process = Process()
        #if os(Windows)
        process.executableURL = URL(
            fileURLWithPath: "\(ProcessInfo.processInfo.environment["SystemRoot"] ?? "C:\\Windows")\\System32\\cmd.exe")
        process.arguments = ["/c", "start", "", url.path]
        #elseif os(macOS)
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = [url.path]
        #else
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xdg-open")
        process.arguments = [url.path]
        #endif
        do {
            try process.run()
        } catch {
            print("[CAD] Could not open \(folder): \(error)")
        }
    }

    /// `SCALELISTEDIT` list/add/delete/reset over the drawing custom scales.
    /// `SCALELISTEDIT` list/add/delete/reset over the drawing custom scales.
    /// Bare entry opens a pending verb prompt at the call site; the verb +
    /// rest arrive as their own submits (Space == Enter).
    private func runScaleListEdit(text: String, upper: String, engine: PhrostEngine) {
        let manager = engine.tabManager
        let tail = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: " ", maxSplits: 1).map(String.init)
            .dropFirst().first ?? ""
        let words = tail.split(separator: " ", maxSplits: 1).map(String.init)
        let verb = (words.first ?? "LIST").uppercased()
        let rest = words.count > 1 ? words[1].trimmingCharacters(in: .whitespaces) : ""
        func listScales() {
            let customs = manager.activeTab?.customScaleFactors ?? []
            if customs.isEmpty {
                print("[CAD] Custom scale list is empty (canonical 0-32 table only).")
            } else {
                for (i, f) in customs.enumerated() {
                    print("[CAD] \(i + 1): \(TabManager.customScaleLabel(for: f))")
                }
            }
        }
        if verb == "LIST" || verb == "?" || verb.isEmpty {
            listScales()
            print("[CAD] Usage: SCALELISTEDIT Add <a:b|a=b|factor> | Delete <n> | Reset | List")
        } else if verb == "ADD" {
            guard let f = PlotCliPrompts.parseScaleFactor(rest) else {
                print("[CAD] Cannot parse scale '\(rest)'. Try 1:50, 1=2, or 0.5.")
                clearCommand()
                return
            }
            if manager.addCustomScaleFactor(f) {
                print("[CAD] Added \(TabManager.customScaleLabel(for: f)).")
            } else {
                print("[CAD] Scale \(TabManager.customScaleLabel(for: f)) already listed.")
            }
            listScales()
        } else if verb == "DELETE" || verb == "DEL" {
            guard let n = Int(rest), manager.removeCustomScaleFactor(atOneBasedIndex: n) else {
                print("[CAD] Usage: SCALELISTEDIT Delete <list number>.")
                clearCommand()
                return
            }
            print("[CAD] Deleted entry \(n).")
            listScales()
        } else if verb == "RESET" {
            manager.resetCustomScaleFactors()
            print("[CAD] Custom scale list cleared.")
        } else {
            print("[CAD] Usage: SCALELISTEDIT Add <a:b|a=b|factor> | Delete <n> | Reset | List")
        }
        clearCommand()
    }

    /// Host services for a modal `-PUBLISH` session: open-tab snapshots,
    /// disk metadata reads, and a foreground publish that writes the CSV
    /// log beside the `.dsd` when the run finishes.
    func makePublishCliContext(engine: PhrostEngine) -> PublishCliContext {
        let metas = PublishMetadataInspector.readOpenTabs(from: engine.tabManager)
        var open: [UUID: [String: CADDocumentSnapshot]] = [:]
        for (index, meta) in metas.enumerated() {
            if index < engine.tabManager.tabs.count {
                open[meta.id] = PublishRunner.snapshotsByTabName(
                    engine.tabManager.tabs[index].drawingViews)
            }
        }
        let openCopy = open
        var transparency = 1
        var plotOffset = 0
        if case .int(let v) = systemVariable("PLOTTRANSPARENCYOVERRIDE") {
            transparency = v
        }
        if case .int(let v) = systemVariable("PLOTOFFSET") {
            plotOffset = v
        }
        let context = PDFExporter.PlotContext(
            transparencyOverride: transparency,
            plotOffset: plotOffset,
            plotTableLoader: PDFExporter.defaultPlotTableLoader)
        return PublishCliContext(
            printLine: { print($0) },
            metadataProvider: { path in
                if let hit = metas.first(where: {
                    $0.sourcePath.caseInsensitiveCompare(path) == .orderedSame
                }) { return hit }
                guard FileManager.default.fileExists(atPath: path) else { return nil }
                return try? PublishMetadataInspector.readFile(atPath: path)
            },
            openDrawings: openCopy,
            publish: { spec, dsdPath, completion in
                Task {
                    do {
                        let report = try await PublishRunner.run(
                            spec: spec, openDrawings: openCopy,
                            plotContext: context)
                        let logURL = try? PublishDSDLog.write(
                            report: report, spec: spec, besideDSDPath: dsdPath)
                        await MainActor.run { completion(report, logURL) }
                    } catch {
                        let message = error.localizedDescription
                        let failed = PublishJobReport(sheets: spec.sheets.map {
                            PublishSheetReport(
                                id: $0.id, sheetName: $0.sheetName,
                                status: .error, message: message)
                        })
                        await MainActor.run { completion(failed, nil) }
                    }
                }
            },
            onFinish: { [weak self] in self?.clearCommand() })
    }

    private func startPublishCliSession(engine: PhrostEngine, initialInput: String? = nil) {
        let ctx = makePublishCliContext(engine: engine)
        let session = PublishCliSession.start(ctx: ctx)
        publishCliSession = session
        startCommand("-PUBLISH", prompt: session.currentPrompt(ctx: ctx))
        if let initialInput {
            session.handle(initialInput, ctx: ctx)
        }
    }

    private func startPlotCliSession(_ flow: PlotCliSession.Flow, engine: PhrostEngine) {
        let ctx = makePlotCliContext(engine: engine)
        let session = PlotCliSession.start(flow: flow, ctx: ctx)
        plotCliSession = session
        let label: String
        switch flow {
        case .pageSetup: label = "-PAGESETUP"
        case .plot: label = "-PLOT"
        case .psetupin: label = "-PSETUPIN"
        }
        startCommand(label, prompt: session.currentPrompt(ctx: ctx))
    }

    internal func startCommand(_ name: String, prompt: String, selectingObjects: Bool = false) {
        dynamicPromptMenu = nil
        activeCommand = name
        commandPrompt = prompt
        commandRefPoint = nil
        isSelectingObjects = selectingObjects
        commandLineActive = false
        commandBuffer = ""
        promptInputKind = .token
        pendingPromptCommand = nil
        pendingPromptCollected = []
        pendingPromptPhaseIndex = 0
        pendingDistanceBuffer = ""
        commandSelectionIndex = 0
        _lastMatchInput = ""
        _cachedMatches = []
        _moveGhostWorldX = 0
        _moveGhostWorldY = 0
        _moveCursorWorldX = 0
        _moveCursorWorldY = 0
    }

    internal func handleObjectSelectionClick(worldX: Double, worldY: Double) {
        guard let engine = engine else { return }
        let threshold = 8.0 / max(engine.camera.zoom, 0.001)
        guard let handle = engine.cadSelection.hitTest(
            worldX: worldX,
            worldY: worldY,
            document: engine.document,
            threshold: threshold,
            simplifyComplexBlocks: engine.simplifyComplexBlocks
        ) else {
            return
        }

        applyObjectSelectionPick(handle)
    }

    /// Applies one Select-objects pick with Shift semantics (Shift removes,
    /// otherwise adds) and refreshes the prompt count. Shared by direct
    /// canvas clicks and deferred Selection-list row choices.
    internal func applyObjectSelectionPick(_ handle: UUID) {
        guard let engine = engine else { return }
        let shiftHeld = (engine.io != nil) ? engine.io.pointee.KeyShift : false
        if shiftHeld {
            engine.cadSelection.removeFromSelection(handle)
        } else {
            engine.cadSelection.addToSelection(handle)
        }
        updateObjectSelectionPrompt()
    }

    internal func updateObjectSelectionPrompt() {
        guard let cmd = activeCommand else { return }
        let count = engine?.cadSelection.selectedCount ?? 0
        let countSuffix = count > 0 ? " (\(count) selected)" : ""
        let action: String
        switch cmd {
        case "MOVE": action = "move"
        case "ROTATE": action = "rotate"
        case "SCALE": action = "scale"
        case "COPY": action = "copy"
        case "ERASE": action = "erase"
        case "COPYCLIP": action = "copy to clipboard"
        case "COPYBASE": action = "copy with base point"
        default: action = cmd.lowercased()
        }
        commandPrompt = "Select objects to \(action), then press Enter\(countSuffix)"
    }

    public func confirmObjectSelection() {
        guard isSelectingObjects else { return }
        guard let engine = engine, engine.cadSelection.hasSelection else {
            print("[CAD] No objects selected.")
            clearCommand()
            return
        }
        isSelectingObjects = false
        // Leaving the Select-objects phase retires any open Selection list:
        // deferred row picks no longer have a prompt to feed.
        engine.interaction.clearSelectionCyclingTransient()
        switch activeCommand {
        case "MOVE":
            commandPrompt = "Select base point"
        case "ROTATE":
            commandPrompt = "Pick rotation angle or drag"
        case "SCALE":
            commandPrompt = "Pick scale factor or drag"
        case "COPY":
            let result = engine.document.duplicateEntities(
                handles: engine.cadSelection.selectedHandles)
            for newBlock in result.clonedBlocks {
                engine.document.addBlock(newBlock)
            }
            var newHandles = Set<UUID>()
            for entity in result.entities {
                engine.document.addEntity(entity)
                newHandles.insert(entity.handle)
            }
            engine.cadSelection.clearSelection()
            for h in newHandles {
                engine.cadSelection.addToSelection(h)
            }
            activeCommand = "MOVE"
            commandPrompt = "Select base point"
            print("[CAD] Copied \(newHandles.count) entities. Specify destination.")
        case "ERASE":
            engine.deleteSelected()
            clearCommand()
        case "COPYCLIP":
            let copied = captureSelectionToClipboard(engine: engine)
            print("[CAD] Copied \(copied) entities to clipboard.")
            clearCommand()
        case "COPYBASE":
            commandPrompt = "Specify base point"
        default:
            clearCommand()
        }
    }

    // MARK: - Autocomplete Matching

    /// Fuzzy-match commands against the given input string.
    /// Returns descriptors whose canonical name or any alias contains the input's
    /// letters **in sequence**, ranked by a scoring heuristic.
    public func matchCommands(input rawInput: String) -> [(descriptor: CommandDescriptor, matchingAlias: String)] {
        commandMatcher.matches(input: rawInput)
    }

    /// Handle a world-space click during an active command.
    /// Called from the mouse-down handler in Engine+Loop.
    internal func handleCommandClick(worldX: Double, worldY: Double) {
        guard let engine = engine, let cmd = activeCommand else { return }
        switch cmd {
        case "-PAN":
            if commandRefPoint == nil {
                commandRefPoint = (worldX, worldY)
                commandPrompt = "Specify destination point"
            } else {
                let dx = worldX - commandRefPoint!.0
                let dy = worldY - commandRefPoint!.1
                engine.camera.offset.x -= dx
                engine.camera.offset.y -= dy
                clearCommand()
            }

        case "COPYBASE":
            guard engine.cadSelection.hasSelection else {
                clearCommand()
                return
            }
            let copied = captureSelectionToClipboard(engine: engine, basePoint: Vector3(x: worldX, y: worldY, z: 0))
            print("[CAD] Copied \(copied) entities to clipboard with base point.")
            clearCommand()

        case "MOVE":
            guard engine.cadSelection.hasSelection else {
                clearCommand()
                return
            }
            if commandRefPoint == nil {
                commandRefPoint = (worldX, worldY)
                _moveCursorWorldX = worldX
                _moveCursorWorldY = worldY
                _moveGhostWorldX = worldX
                _moveGhostWorldY = worldY
                commandPrompt = "Select destination point"
            } else {
                updateMoveGhostPreview(cursorWorldX: worldX, cursorWorldY: worldY)
                let dx = _moveGhostWorldX - commandRefPoint!.0
                let dy = _moveGhostWorldY - commandRefPoint!.1
                // Update GPU geometry immediately so grips/selection update
                engine.cadBridge.movePrimitivesDirect(
                    handles: engine.document.centerLinkedHandles(
                        following: engine.cadSelection.selectedHandles),
                    by: (dx, dy), in: engine.geometryManager,
                    spriteManager: engine.spriteManager)
                engine.cadSelection.moveAllSelected(by: Vector3(x: dx, y: dy, z: 0), document: engine.document)
                engine.interaction.cachedGripGeneration = -1
                clearCommand()
            }
        case "ROTATE":
            guard engine.cadSelection.hasSelection,
                let center = engine.cadSelection.collectiveCenter(document: engine.document)
            else {
                clearCommand()
                return
            }
            if commandRefPoint == nil {
                commandRefPoint = (worldX, worldY)
                engine.interaction.dragStartAngle = atan2(worldY - center.y, worldX - center.x)
                commandPrompt = "Drag to rotate"
                engine.interaction.dragActive = true
            } else {
                engine.interaction.dragActive = false
                engine.interaction.cachedGripGeneration = -1
                clearCommand()
            }
        case "SCALE":
            guard engine.cadSelection.hasSelection,
                let center = engine.cadSelection.collectiveCenter(document: engine.document)
            else {
                clearCommand()
                return
            }
            if commandRefPoint == nil {
                commandRefPoint = (worldX, worldY)
                engine.interaction.dragStartDistance = sqrt(
                    (worldX - center.x) * (worldX - center.x) + (worldY - center.y)
                        * (worldY - center.y))
                commandPrompt = "Drag to scale"
                engine.interaction.dragActive = true
            } else {
                engine.interaction.dragActive = false
                engine.interaction.cachedGripGeneration = -1
                clearCommand()
            }
        default:
            clearCommand()
        }
    }

    /// Handle mouse motion during an active command drag.
    /// Called from the mouse-motion handler in Engine+Loop.
    internal func handleCommandMotion(worldX: Double, worldY: Double) {
        guard let engine = engine else { return }

        if activeCommand == "MOVE" && commandRefPoint != nil {
            updateMoveGhostPreview(cursorWorldX: worldX, cursorWorldY: worldY)
        }

        guard let cmd = activeCommand, engine.interaction.dragActive else { return }
        switch cmd {
        case "ROTATE":
            guard let center = engine.cadSelection.collectiveCenter(document: engine.document) else { return }
            let currentAngle = atan2(worldY - center.y, worldX - center.x)
            let delta = (currentAngle - engine.interaction.dragStartAngle) * 180.0 / .pi
            if abs(delta) > 0.1 {
                engine.cadSelection.rotateAllSelected(
                    around: center, angleDeltaRadians: delta * .pi / 180.0, document: engine.document)
                engine.interaction.dragStartAngle = currentAngle
            }
        case "SCALE":
            guard let center = engine.cadSelection.collectiveCenter(document: engine.document) else { return }
            let currentDist = sqrt(
                (worldX - center.x) * (worldX - center.x) + (worldY - center.y)
                    * (worldY - center.y))
            if engine.interaction.dragStartDistance > 0.1 && abs(currentDist - engine.interaction.dragStartDistance) > 0.5 {
                let factor = currentDist / engine.interaction.dragStartDistance
                engine.cadSelection.scaleAllSelected(around: center, factor: factor, document: engine.document)
                engine.interaction.dragStartDistance = currentDist
            }
        default:
            break
        }
    }

    private func updateMoveGhostPreview(
        cursorWorldX: Double? = nil,
        cursorWorldY: Double? = nil,
        directDistanceOverride: Double? = nil
    ) {
        guard activeCommand == "MOVE", let base = commandRefPoint else { return }

        if let cursorWorldX {
            _moveCursorWorldX = cursorWorldX
        }
        if let cursorWorldY {
            _moveCursorWorldY = cursorWorldY
        }

        var targetX = _moveCursorWorldX
        var targetY = _moveCursorWorldY

        if let engine = engine,
           !engine.snap.orthoEnabled {
            if let snap = engine.snap.currentSnapResult,
               snap.entityHandle != PhrostEngine.drawingSnapSentinel {
                targetX = snap.worldPos.x
                targetY = snap.worldPos.y
            } else if let polar = engine.snap.lastPolarResult {
                targetX = polar.worldPos.x
                targetY = polar.worldPos.y
            }
        }

        var dx = targetX - base.0
        var dy = targetY - base.1

        if engine?.snap.orthoEnabled == true {
            let absDx = abs(dx)
            let absDy = abs(dy)
            if absDx < 1e-9 && absDy < 1e-9 {
                dx = 1.0
                dy = 0.0
            } else if absDx >= absDy {
                dx = dx >= 0 ? absDx : -absDx
                dy = 0.0
                engine?.snap.orthoLastWasHorizontal = true
                engine?.snap.orthoLastWasVertical = false
            } else {
                dx = 0.0
                dy = dy >= 0 ? absDy : -absDy
                engine?.snap.orthoLastWasHorizontal = false
                engine?.snap.orthoLastWasVertical = true
            }
        }

        let directDistance = directDistanceOverride ?? Double(pendingDistanceBuffer)
        if let directDistance {
            let length = sqrt(dx * dx + dy * dy)
            let ux = length > 1e-9 ? dx / length : 1.0
            let uy = length > 1e-9 ? dy / length : 0.0
            dx = ux * directDistance
            dy = uy * directDistance
        }

        _moveGhostWorldX = base.0 + dx
        _moveGhostWorldY = base.1 + dy
    }

    // MARK: - Clipboard Capture

    /// Snapshot the current selection into the clipboard entry (see
    /// CADClipboardCapture / CADDocument.importClipboardEntry). COPYCLIP
    /// anchors at the selection lower-left; COPYBASE supplies the picked
    /// or typed base point. Preserves the previous entry when nothing
    /// usable was selected. Returns the captured entity count.
    @discardableResult
    private func captureSelectionToClipboard(
        engine: PhrostEngine, basePoint: Vector3? = nil
    ) -> Int {
        guard let entry = CADClipboardCapture.capture(
            from: engine.document,
            handles: engine.cadSelection.selectedHandles,
            basePointOverride: basePoint)
        else { return 0 }
        clipboard.entry = entry
        return entry.entities.count
    }
}
