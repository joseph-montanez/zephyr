import XCTest
import CSDL3
@testable import ZephyrCore

/// AutoCAD LT alias parity gate (Phase 0 of
/// plans/autocad-lt-command-alignment.md).
///
/// The LT golden rows pin the post-remap state: each input must resolve to
/// the stated canonical command through `matchCommands` (the S1 surface).
/// Exact-alias matches always outrank prefix matches, so these rows are
/// deterministic. The invariant tests pin the structural rules that keep
/// the four dispatch surfaces (S1 descriptors, S2 switch, S3 registry, S4
/// scripted set) from drifting apart again.
@MainActor
final class CommandAliasParityTests: XCTestCase {

    /// (typed input, expected canonical command)
    private static let goldenRows: [(String, String)] = [
        ("AA", "AREA"),
        ("DT", "TEXT"), ("TB", "TABLE"), ("DATATABLE", "TABLE"),
        ("R", "REDRAW"),
        ("RO", "ROTATE"), ("SC", "SCALE"), ("S", "STRETCH"),
        ("MI", "MIRROR"), ("MIRROR", "MIRROR"),
        ("BR", "BREAK"), ("BREAK", "BREAK"),
        ("EX", "EXTEND"), ("EXTEND", "EXTEND"),
        ("BREAKATPOINT", "BREAKATPOINT"),
        ("D", "DIMSTYLE"), ("PS", "PSPACE"), ("PSPACE", "PSPACE"),
        ("MS", "MSPACE"), ("MSPACE", "MSPACE"), ("CL", "CENTERLINE"),
        ("PLINE", "PLINE"), ("POLYLINE", "PLINE"), ("PL", "PLINE"),
        ("RECTANG", "RECTANG"), ("RECTANGLE", "RECTANG"),
        ("REC", "RECTANG"), ("RECT", "RECTANG"),
        ("SPLINEDIT", "SPLINEDIT"), ("SPLINEEDIT", "SPLINEDIT"),
        ("SPE", "SPLINEDIT"),
        ("PEDIT", "PEDIT"), ("PE", "PEDIT"),
        ("MT", "MTEXT"), ("T", "MTEXT"), ("MTEXT", "MTEXT"),
        ("TEXT", "TEXT"), ("DTEXT", "TEXT"),
        ("TEXTEDIT", "TEXTEDIT"), ("TEDIT", "TEXTEDIT"),
        ("DDEDIT", "TEXTEDIT"), ("ED", "TEXTEDIT"),
        ("EPDF", "EXPORTPDF"), ("PDFEXPORT", "EXPORTPDF"),
        ("EXPORTPDF", "EXPORTPDF"),
        ("ME", "MEASURE"), ("JOG", "DIMJOGGED"),
        ("DIMALI", "DIMALIGNED"), ("DAL", "DIMALIGNED"),
        ("DCO", "DIMCONTINUE"), ("DIMCONTINUE", "DIMCONTINUE"),
        ("DBA", "DIMBASELINE"), ("DIMBASELINE", "DIMBASELINE"),
        ("DIM", "DIM"),
        ("CM", "CENTERMARK"), ("CENTERMARK", "CENTERMARK"),
        ("DCE", "DIMCENTER"), ("DIMCENTER", "DIMCENTER"),
        ("DIMREASSOCIATE", "DIMREASSOCIATE"), ("DRE", "DIMREASSOCIATE"),
        ("DIMDISASSOCIATE", "DIMDISASSOCIATE"), ("DDA", "DIMDISASSOCIATE"),
        ("DIMEDIT", "DIMEDIT"), ("DED", "DIMEDIT"),
        ("DIMTEDIT", "DIMTEDIT"),
        ("DIMBREAK", "DIMBREAK"),
        ("DIMSPACE", "DIMSPACE"),
        ("FIND", "FIND"),
        ("TEXTALIGN", "TEXTALIGN"), ("TA", "TEXTALIGN"),
        ("TXT2MTXT", "TXT2MTXT"),
        ("FIELD", "FIELD"),
        ("SPELL", "SPELL"), ("SP", "SPELL"),
        ("SELECTSIMILAR", "SELECTSIMILAR"),
        ("QSELECT", "QSELECT"),
        ("FILTER", "FILTER"), ("FI", "FILTER"),
        ("PURGE", "PURGE"), ("PU", "PURGE"),
        ("-PURGE", "-PURGE"),
        ("OVERKILL", "OVERKILL"),
        ("-OVERKILL", "-OVERKILL"),
        ("B", "BLOCK"), ("BMAKE", "BLOCK"),
        ("XR", "XREF"), ("ER", "XREF"),
        ("IAT", "IMAGEATTACH"),
        ("UN", "UNITS"), ("UNIT", "UNITS"), ("DDUNITS", "UNITS"),
        ("V", "VIEW"), ("VIEWS", "VIEW"),
        ("LO", "LAYOUT"), ("SHEET", "LAYOUT"), ("LAYOUT", "LAYOUT"), ("-LAYOUT", "LAYOUT"),
        ("I", "INSERT"), ("-I", "INSERT"),
        ("CP", "COPY"), ("BH", "HATCH"), ("U", "UNDO"),
        ("GD", "GRADIENT"),
        ("G", "GROUP"), ("UNGROUP", "UNGROUP"), ("W", "WBLOCK"),
        ("TO", "TOOLBAR"), ("TOR", "TORIENT"),
        ("PR", "PROPERTIES"), ("CH", "PROPERTIES"), ("MO", "PROPERTIES"),
        ("PROPS", "PROPERTIES"), ("PROPERTIES", "PROPERTIES"),
        ("AALINES", "AALINES"), ("RAY", "RAY"),
        ("PSTROKE", "PENSTROKE"),
        ("OSNAP", "OSNAP"),
        ("COMMANDLINE", "COMMANDLINE"), ("CLI", "COMMANDLINE"),
        ("CLEANSCREENON", "CLEANSCREENON"),
        ("CLEANSCREENOFF", "CLEANSCREENOFF"),
        ("DRAWORDER", "DRAWORDER"), ("DR", "DRAWORDER"),
        ("HATCHEDIT", "HATCHEDIT"), ("HE", "HATCHEDIT"),
        ("-HATCH", "-HATCH"),
        ("-TEXT", "-TEXT"),
        ("-LAYER", "-LAYER"), ("-LA", "-LAYER"),
        ("CHPROP", "CHPROP"), ("CHANGE", "CHANGE"),
        ("DIST", "DIST"), ("DI", "DIST"),
        ("ID", "ID"),
        ("LIST", "LIST"), ("LI", "LIST"), ("LS", "LIST"),
        ("AREA", "AREA"), ("AA", "AREA"),
        ("XLINE", "XLINE"), ("XL", "XLINE"),
        ("POLYGON", "POLYGON"), ("POL", "POLYGON"),
        ("BOUNDARY", "BOUNDARY"), ("BO", "BOUNDARY"),
        ("POINT", "POINT"), ("PO", "POINT"),
        ("PTYPE", "PTYPE"), ("DDPTYPE", "PTYPE"),
        ("DONUT", "DONUT"), ("DO", "DONUT"),
        ("LAYOFF", "LAYOFF"), ("LAYON", "LAYON"),
        ("LAYISO", "LAYISO"), ("LAYUNISO", "LAYUNISO"),
        ("LAYMCUR", "LAYMCUR"), ("AI_MOLC", "LAYMCUR"),
        ("LAYMCH", "LAYMCH"),
        ("MV", "MVIEW"), ("MVIEW", "MVIEW"),
        ("CHSPACE", "CHSPACE"),
        ("PAGESETUP", "PAGESETUP"),
        ("PLOT", "PLOT"), ("PRINT", "PLOT"),
        ("PREVIEW", "PREVIEW"),
        ("PUBLISH", "PUBLISH"), ("+PUBLISH", "+PUBLISH"), ("-PUBLISH", "-PUBLISH"),
        ("NEWSHEETSET", "NEWSHEETSET"), ("OPENSHEETSET", "OPENSHEETSET"),
        ("SHEETSET", "SHEETSET"), ("SSM", "SHEETSET"), ("SHEETSETHIDE", "SHEETSETHIDE"),
        ("-PUBLISHSET", "-PUBLISHSET"), ("SHEETLISTTABLE", "SHEETLISTTABLE"),
        ("-TRANSMITSET", "-TRANSMITSET"),
        ("PLACEVIEW", "PLACEVIEW"), ("PLACECALLOUT", "PLACECALLOUT"),
        ("-PAGESETUP", "-PAGESETUP"), ("-PLOT", "-PLOT"),
        ("PSETUPIN", "PSETUPIN"), ("-PSETUPIN", "-PSETUPIN"),
        ("SCALELISTEDIT", "SCALELISTEDIT"), ("-SCALELISTEDIT", "-SCALELISTEDIT"),
        ("STYLESMANAGER", "STYLESMANAGER"), ("PLOTTERMANAGER", "PLOTTERMANAGER"),
    ]

    func testGoldenLTAliasesResolveToCanonical() {
        let processor = CADCommandProcessor()
        for (input, expected) in Self.goldenRows {
            let top = processor.matchCommands(input: input)
                .prefix(3)
                .map { $0.descriptor.canonicalName }
            XCTAssertTrue(
                top.contains(expected),
                "'\(input)' should resolve to \(expected); top-3 was \(top)")
        }
    }

    /// No alias may map to two different canonicals across the descriptor
    /// registry. This is the `R` → ROTATE-vs-RAY class of bug.
    func testNoAliasMapsToTwoCanonicals() {
        var owners: [String: Set<String>] = [:]
        for desc in CommandDescriptor.allCommands {
            for key in desc.allMatches {
                owners[key, default: []].insert(desc.canonicalName)
            }
        }
        let collisions = owners.filter { $0.value.count > 1 }
        XCTAssertTrue(
            collisions.isEmpty,
            "Aliases owned by multiple commands: \(collisions)")
    }

    /// Every S4 scripted name must be an S1 canonical, an S1 alias, or a
    /// documented scripted-only name (interactive form lands separately).
    func testScriptedSetCoveredByDescriptors() {
        let canonicals = Set(CommandDescriptor.allCommands.map { $0.canonicalName })
        let aliases = Set(CommandDescriptor.allCommands.flatMap { $0.aliases })
        // Audited scripted-only surface: SELECT has no interactive command.
        // CHPROP/CHANGE/-HATCH/-TEXT gained interactive forms in 0.5.
        let scriptedOnly: Set<String> = [
            "SELECT",
        ]
        for name in LispScriptedCommands.scripted {
            XCTAssertTrue(
                canonicals.contains(name) || aliases.contains(name)
                    || scriptedOnly.contains(name),
                "Scripted command '\(name)' has no descriptor and is not documented scripted-only")
        }
    }

    /// The canonical alias table itself must be collision-free.
    func testAliasTableHasNoInternalCollisions() {
        var owners: [String: String] = [:]
        for row in CADCommandAliasTable.entries {
            for key in [row.canonicalName] + row.aliases {
                if let prior = owners[key] {
                    XCTFail("Table key '\(key)' claimed by \(prior) and \(row.canonicalName)")
                } else {
                    owners[key] = row.canonicalName
                }
            }
        }
    }

    /// Reserved stubs report honestly and real commands never stub-report.
    func testStubMessages() {
        for stub in ["G", "GROUP", "W", "WBLOCK", "SP", "SPELL"] {
            XCTAssertNotNil(
                CADCommandAliasTable.stubMessage(for: stub),
                "'\(stub)' should report not-implemented-yet")
        }
        for real in ["LINE", "L", "COPY", "TRIM", "EXTEND", "EX", "STRETCH", "S", "AA", "R", "TABLE",
                     "PS", "PSPACE", "MS", "MSPACE",
                     "MV", "MVIEW", "CHSPACE"] {
            XCTAssertNil(
                CADCommandAliasTable.stubMessage(for: real),
                "'\(real)' must not stub-report")
        }
    }

    /// The registry tracks key ownership (the `R` → ROTATE-vs-RAY guard) and
    /// never duplicates descriptors: registering TABLE twice — once via the
    /// static list, once via table synthesis — leaves exactly one entry.
    /// (`CADCommandAliasTable.entry(descriptor)` content is pinned by the
    /// golden rows above resolving through `matchCommands`.)
    func testRegistryKeysTrackedAndDescriptorsIdempotent() {
        let processor = CADCommandProcessor()
        let before = CommandDescriptor.allCommands.filter {
            $0.canonicalName == "TABLE"
        }.count
        processor.registerFeatureCommand(
            name: "TABLE",
            aliases: ["TB", "DATATABLE"],
            factory: { SynthProbeCommand() })
        processor.registerFeatureCommand(
            name: "TABLE",
            aliases: ["TB", "DATATABLE"],
            factory: { SynthProbeCommand() })
        let after = CommandDescriptor.allCommands.filter {
            $0.canonicalName == "TABLE"
        }.count
        XCTAssertEqual(before, after)
        XCTAssertGreaterThanOrEqual(after, 1)
        XCTAssertEqual(
            CommandDescriptor.allCommands.first {
                $0.canonicalName == "TABLE"
            }?.aliases,
            ["TB", "DATATABLE"])
        XCTAssertEqual(processor.featureCommandKeys["TB"], "TABLE")
        XCTAssertEqual(processor.featureCommandKeys["TABLE"], "TABLE")
        XCTAssertEqual(processor.featureCommandKeys["LAYOUT"], "LAYOUT")
        XCTAssertEqual(processor.featureCommandKeys["LO"], "LAYOUT")
        XCTAssertEqual(processor.featureCommandKeys["SHEET"], "LAYOUT")
        XCTAssertEqual(processor.featureCommandKeys["-LAYOUT"], "LAYOUT")
        XCTAssertNotNil(
            CommandDescriptor.allCommands.first {
                $0.canonicalName == "LAYOUT"
            })
        assertLayoutCommandFlow(processor: processor)
    }

    private func assertLayoutCommandFlow(processor: CADCommandProcessor) {
        let modelDoc = CADDocument()
        let sheetDoc = CADDocument()
        let manager = TabManager()
        manager.addTab(DocumentTab(
            document: modelDoc,
            displayName: "LayoutParity",
            drawingViews: [
                DrawingView(name: "Model", kind: .model, document: modelDoc),
                DrawingView(name: "Layout1", kind: .sheet, document: sheetDoc),
            ]))

        let cmd = LayoutCommand()
        cmd.start(tabManager: manager, processor: processor)
        XCTAssertTrue(processor.commandLineActive)
        XCTAssertEqual(processor.commandPrompt, LayoutCommand.optionPrompt)
        XCTAssertEqual(cmd.phase, .option)
        XCTAssertEqual(
            cmd.commandTextOptions(for: "").map(\.value),
            ["C", "D", "N", "T", "R", "SA", "S", "?"])

        // "n" + Enter prompts for new layout name with <Layout2> default
        XCTAssertEqual(
            cmd.handleCommandText("n", tabManager: manager, processor: processor),
            .consumed)
        XCTAssertTrue(processor.commandLineActive)
        XCTAssertEqual(cmd.phase, .newName(defaultName: "Layout2"))
        XCTAssertEqual(processor.commandPrompt, "Enter new Layout name <Layout2>:")
        XCTAssertTrue(cmd.commandTextOptions(for: "Floor").isEmpty)

        // Duplicate/invalid names stay in .newName
        XCTAssertEqual(
            cmd.handleCommandText("Layout1", tabManager: manager, processor: processor),
            .consumed)
        XCTAssertEqual(cmd.phase, .newName(defaultName: "Layout2"))

        // Custom layout name creates and activates layout
        XCTAssertEqual(
            cmd.handleCommandText("FloorPlan", tabManager: manager, processor: processor),
            .finished)
        XCTAssertFalse(processor.commandLineActive)
        XCTAssertEqual(manager.activeViewName, "FloorPlan")

        // Bare Enter on .newName uses default <Layout2>
        let cmdDefault = LayoutCommand()
        cmdDefault.start(tabManager: manager, processor: processor)
        _ = cmdDefault.handleCommandText("N", tabManager: manager, processor: processor)
        XCTAssertEqual(cmdDefault.phase, .newName(defaultName: "Layout2"))
        XCTAssertEqual(
            cmdDefault.handleCommandText("", tabManager: manager, processor: processor),
            .finished)
        XCTAssertEqual(manager.activeViewName, "Layout2")
    }
}

/// Minimal FeatureCommand for registry-mechanism tests.
@MainActor
private final class SynthProbeCommand: FeatureCommand {
    func start(engine: PhrostEngine, processor: CADCommandProcessor) {}
    func cancel(engine: PhrostEngine, processor: CADCommandProcessor) {}
    func handleMouseClick(
        worldX: Double, worldY: Double, engine: PhrostEngine,
        processor: CADCommandProcessor
    ) -> CommandResult { .continue }
    func handleMouseMotion(
        worldX: Double, worldY: Double, engine: PhrostEngine,
        processor: CADCommandProcessor
    ) {}
    func handleKeyDown(
        scancode: SDL_Scancode, engine: PhrostEngine,
        processor: CADCommandProcessor
    ) -> CommandResult { .continue }
    func renderOverlay(cam: CameraTransform, engine: PhrostEngine) {}
}
