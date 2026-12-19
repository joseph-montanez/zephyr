import Foundation

// =========================================================================
// MARK: - PDFPrimitives
//
// Defines the PDF drawing primitive types used by the PDF exporter.
// Abstracts away from the raw PDF content stream generation, providing
// a clean interface for emitting lines, polygons, text, and fills.

// =========================================================================
// MARK: - PDFPrimitives
// =========================================================================

/// Maps each `CADPrimitive` variant to PDF content stream operators.
/// All path coordinates are in entity-local space; the entity-level CTM and
/// the page-level (Y-flipping) CTM handle placement and unit conversion.
///
/// ## Entity transform (IMPORTANT)
/// The entity CTM is built from the transform's **basis vectors**
/// (`transformPoint` of origin / x̂ / ŷ), not from the
/// position/rotation/scale decomposition. `Transform3D.scale` returns column
/// *magnitudes* — always positive — so the previous decomposition destroyed
/// the negative-Y-scale mirror that `DXFImporter.insertTransform` bakes in
/// for `(0,0,-1)`-extrusion (OCS-mirrored) block inserts, and
/// `rotation = atan2(m10, m00)` on a mirrored matrix returns the wrong
/// angle. Result: mirrored blocks (stoves, fixtures) rendered flipped and on
/// the wrong side. The basis-vector form reproduces the exact affine map the
/// renderer applies through `transformPoint`, including mirror and skew.
///
/// ## Text
/// Text never goes through a (possibly mirrored) entity CTM. Like the
/// renderer (`CADPrimitiveGenerator` `.text` case), placement is computed in
/// world space from transformed basis vectors with positive height/width
/// scales, keeping glyphs readable under mirrored placements (MIRRTEXT=0
/// behavior), then exploded via the same SHX font path the screen uses.
enum PDFPrimitives {

    // ---------------------------------------------------------------------
    // MARK: Entity writer
    // ---------------------------------------------------------------------

    /// Write a geometry entity's primitives (resolving block references).
    /// Fills are emitted before strokes within the entity, matching the
    /// renderer's z-ordering (`CADRendererBridge` draws fills below strokes).
    static func writeEntity(_ entity: CADEntity, in document: CADDocument,
                            entityColor: ColorRGBA, lineWeightMM: Double,
                            pageScale: Double, isLightBackground: Bool = false,
                            to cb: PDFContentBuilder,
                            options: PDFExporter.PDFExportOptions = .default,
                            catalog: PDFTextEmitter.PDFFontCatalog? = nil,
                            plotInk: PDFExporter.PlotInk? = nil) {
        guard var geometry = entity.resolvedGeometry(in: document), !geometry.isEmpty
        else { return }
        var primStylesVar = document.primitiveStyles(for: entity)
        var primXDataVar = document.primitiveXData(for: entity)
        if let bid = entity.blockID, let blk = document.block(for: bid), !blk.attributeDefinitions.isEmpty {
            var filtered: [CADPrimitive] = []
            var filteredStyles: [Int: CADPrimitiveStyle] = [:]
            var filteredXData: [Int: [String: XDataValue]] = [:]
            for (idx, prim) in geometry.enumerated() {
                let xd = primXDataVar[idx] ?? [:]
                if case .string(let t) = xd["dxf.attributeType"], t.caseInsensitiveCompare("ATTDEF") == .orderedSame {
                    let fl: Int = { if case .int(let v) = xd["dxf.attributeFlags"] { return v }; return 0 }()
                    if (fl & 2) == 0 { continue }
                }
                let ni = filtered.count
                filtered.append(prim)
                if let s = primStylesVar[idx] { filteredStyles[ni] = s }
                if let x = primXDataVar[idx] { filteredXData[ni] = x }
            }
            for item in CADAttributeDisplay.styledPrimitivesWithXData(definitions: blk.attributeDefinitions, values: entity.attributeValues) {
                filteredXData[filtered.count] = item.xdata
                filtered.append(item.primitive)
            }
            geometry = filtered
            primStylesVar = filteredStyles
            primXDataVar = filteredXData
            guard !geometry.isEmpty else { return }
        }

        // Per-primitive styles (block contents): hidden style layers are
        // skipped and style colour/lineweight win over the entity's.
        let primStyles = primStylesVar
        let layersByName = document.layersByUppercasedName()
        func styleLayer(_ index: Int) -> Layer? {
            guard let name = primStyles[index]?.effectiveLayerUppercased else { return nil }
            return layersByName[name]
        }
        func resolvedColor(_ index: Int, _ prim: CADPrimitive) -> ColorRGBA {
            if let c = primColor(prim) { return c.displayAdjusted(forLightBackground: isLightBackground) }
            if let style = primStyles[index], let c = style.color { return c.displayAdjusted(forLightBackground: isLightBackground) }
            // entityColor is already final (adjusted upstream in collectItems);
            // re-adjusting it would invert explicit TrueColor white twice.
            if primStyles[index]?.isColorByBlock == true { return entityColor }
            guard let slc = styleLayer(index)?.color else { return entityColor }
            return slc.displayAdjusted(forLightBackground: isLightBackground)
        }
        func mappedTextColor(trueColor: ColorRGBA, display: ColorRGBA) -> ColorRGBA {
            guard let ink = plotInk, let settings = ink.settings, let table = ink.table else {
                return display
            }
            return PDFExporter.resolveTextPlotColor(
                display: display,
                source: PDFExporter.TextPlotSource(rawColor: trueColor, layerID: entity.layerID),
                document: document, settings: settings,
                plotTable: table, screeningOn: ink.screeningOn)
        }
        func resolvedMappedColor(_ index: Int, _ prim: CADPrimitive) -> ColorRGBA {
            if let c = primColor(prim) {
                return mappedTextColor(
                    trueColor: c,
                    display: c.displayAdjusted(forLightBackground: isLightBackground))
            }
            if let style = primStyles[index], let c = style.color {
                return mappedTextColor(
                    trueColor: c,
                    display: c.displayAdjusted(forLightBackground: isLightBackground))
            }
            // ByBlock / unset: entityColor is already plot-mapped upstream.
            if primStyles[index]?.isColorByBlock == true { return entityColor }
            guard let slc = styleLayer(index)?.color else { return entityColor }
            return mappedTextColor(
                trueColor: slc,
                display: slc.displayAdjusted(forLightBackground: isLightBackground))
        }
        func resolvedLineWeightMM(_ index: Int) -> Double {
            let style = primStyles[index]
            if style?.isLineWeightByBlock == true { return lineWeightMM }
            if let w = style?.lineWeight, w >= 0 { return w }
            return styleLayer(index)?.lineWeight ?? lineWeightMM
        }

        // Split: fills first (renderer parity), text handled outside the CTM.
        var fills: [(Int, CADPrimitive)] = []
        var strokes: [(Int, CADPrimitive)] = []
        var texts: [(Int, CADPrimitive)] = []
        var tables: [(Int, CADPrimitive)] = []
        for (index, prim) in geometry.enumerated() {
            guard CADPrimitiveVisibility.isVisible(
                style: primStyles[index], layersByName: layersByName),
                  CADPrimitiveVisibility.isPlottable(
                style: primStyles[index], layersByName: layersByName) else { continue }
            switch prim {
            case .fillPolygon, .fillComplexPolygon, .gradient, .hatch, .hatchPath, .fillRect, .image:
                fills.append((index, prim))
            case .text:
                texts.append((index, prim))
            case .table:
                tables.append((index, prim))
            default:
                strokes.append((index, prim))
            }
        }

        // Full affine from basis vectors — preserves mirror and skew.
        let t = entity.transform
        let o  = t.transformPoint(Vector3(x: 0, y: 0, z: 0))
        let ex = t.transformPoint(Vector3(x: 1, y: 0, z: 0)) - o
        let ey = t.transformPoint(Vector3(x: 0, y: 1, z: 0)) - o

        let clip = CADClipMetadata.value(from: entity)
        if !fills.isEmpty || !strokes.isEmpty {
            cb.raw("q ")
            cb.num(ex.x); cb.num(ex.y); cb.num(ey.x); cb.num(ey.y)
            cb.num(o.x); cb.num(o.y); cb.raw("cm\n")

            // Entity clip (XCLIP): local-space boundary as a PDF clip path.
            if let clip, clip.isEnabled, clip.boundary.count >= 3 {
                if clip.isInverted {
                    let b = 1e7
                    cb.num(-b); cb.num(-b); cb.num(2 * b); cb.num(2 * b); cb.raw("re ")
                }
                subpath(clip.boundary, close: true, to: cb)
                cb.raw(clip.isInverted ? "W* n\n" : "W n\n")
            }

            // Stroke width: target device points, expressed in the local user
            // space active at stroke time (page scale × entity scale).
            let entScale = max((ex.magnitude + ey.magnitude) / 2, 1e-9)
            var currentWeightMM: Double? = nil
            func setWeightIfNeeded(_ mm: Double) {
                guard currentWeightMM != mm else { return }
                currentWeightMM = mm
                let weightPt = max(mm, 0.05) * 72.0 / 25.4
                cb.num(weightPt / (pageScale * entScale)); cb.raw("w\n")
            }
            setWeightIfNeeded(lineWeightMM)

            var currentColor: ColorRGBA? = nil
            for (index, prim) in fills + strokes {
                // Vector strokes and fills follow the plot pen like text.
                // Raster images keep their tint and gradients keep their
                // authored blend (plot styles target vector ink, and only
                // the first gradient stop is visible to the resolver).
                let color: ColorRGBA
                switch prim {
                case .image, .gradient:
                    color = resolvedColor(index, prim)
                default:
                    color = resolvedMappedColor(index, prim)
                }
                setColorIfNeeded(color, current: &currentColor, to: cb)
                setWeightIfNeeded(resolvedLineWeightMM(index))
                writePrimitive(prim, effectiveScale: pageScale * entScale, to: cb)
            }
            cb.raw("Q\n")
        }

        // Text rides outside the entity CTM so glyphs stay readable under
        // mirrored transforms — exactly the renderer's policy.
        for (index, prim) in texts {
            // Clip gating by insertion point (glyph-exact clipping would
            // need the exploded strokes re-clipped per glyph run).
            if clip?.isEnabled == true,
               case .text(let pos, _, _, _, _, _, _, _, _) = prim,
               !CADClipMetadata.accepts(worldPoint: t.transformPoint(pos), entity: entity) {
                continue
            }
            writeTextPrimitive(prim, transform: t, document: document,
                               entityColor: resolvedMappedColor(index, prim),
                               lineWeightMM: resolvedLineWeightMM(index),
                               pageScale: pageScale, isLightBackground: isLightBackground, to: cb,
                               primitiveXData: primXDataVar[index],
                               options: options, catalog: catalog)
        }

        // Native tables (ACAD_TABLE): expand through the same tessellator
        // the screen uses, with the entity transform baked into world
        // space — mirroring `CADPrimitiveGenerator`'s `.table` case, which
        // tessellates then continues with an identity transform.
        for (index, prim) in tables {
            guard case .table(let data, let origin, _) = prim else { continue }
            if clip?.isEnabled == true,
               !CADClipMetadata.accepts(worldPoint: t.transformPoint(origin), entity: entity) {
                continue
            }
            let visuals = DataTableTessellator.generateVisualPrimitives(
                data: data, origin: origin, transform: t)
            writeWorldVisuals(visuals, defaultColor: resolvedMappedColor(index, prim),
                              lineWeightMM: resolvedLineWeightMM(index),
                              pageScale: pageScale, isLightBackground: isLightBackground,
                              document: document, to: cb,
                              options: options, catalog: catalog,
                              plotInk: plotInk, plotEntity: entity)
        }
    }

    /// Write world-space table visuals: path geometry directly, text through
    /// the renderer-parity text path (identity transform — positions are
    /// already world-space from the tessellator).
    static func writeWorldVisuals(_ prims: [CADPrimitive], defaultColor: ColorRGBA,
                                 lineWeightMM: Double, pageScale: Double,
                                 isLightBackground: Bool = false,
                                 document: CADDocument, to cb: PDFContentBuilder,
                                 options: PDFExporter.PDFExportOptions = .default,
                                 catalog: PDFTextEmitter.PDFFontCatalog? = nil,
                                 plotInk: PDFExporter.PlotInk? = nil,
                                 plotEntity: CADEntity? = nil) {
        guard !prims.isEmpty else { return }
        var paths: [CADPrimitive] = []
        var texts: [CADPrimitive] = []
        for prim in prims {
            if case .text = prim { texts.append(prim) }
            else if case .table = prim { continue } // no nested tables
            else { paths.append(prim) }
        }
        func mappedNested(trueColor: ColorRGBA) -> ColorRGBA {
            guard let ink = plotInk, let settings = ink.settings,
                  let table = ink.table, let entity = plotEntity else {
                return trueColor.displayAdjusted(forLightBackground: isLightBackground)
            }
            return PDFExporter.resolveTextPlotColor(
                display: trueColor.displayAdjusted(forLightBackground: isLightBackground),
                source: PDFExporter.TextPlotSource(rawColor: trueColor, layerID: entity.layerID),
                document: document, settings: settings,
                plotTable: table, screeningOn: ink.screeningOn)
        }
        if !paths.isEmpty {
            writeWorldPrimitives(paths, defaultColor: defaultColor,
                                 lineWeightMM: lineWeightMM, pageScale: pageScale,
                                 isLightBackground: isLightBackground, to: cb,
                                 plotInk: plotInk, plotEntity: plotEntity, document: document)
        }
        for prim in texts {
            let final: ColorRGBA
            if case .text(_, _, _, _, _, _, _, _, let color) = prim, let c = color {
                final = mappedNested(trueColor: c)
            } else {
                final = defaultColor
            }
            writeTextPrimitive(prim, transform: .identity, document: document,
                               entityColor: final,
                               lineWeightMM: lineWeightMM,
                               pageScale: pageScale, isLightBackground: isLightBackground, to: cb,
                               options: options, catalog: catalog)
        }
    }

    /// Write pre-exploded world-space primitives (SHX text strokes) with no
    /// entity transform.
    static func writeWorldPrimitives(_ prims: [CADPrimitive], defaultColor: ColorRGBA,
                                     lineWeightMM: Double, pageScale: Double,
                                     isLightBackground: Bool = false,
                                     to cb: PDFContentBuilder,
                                     plotInk: PDFExporter.PlotInk? = nil,
                                     plotEntity: CADEntity? = nil,
                                     document: CADDocument? = nil) {
        guard !prims.isEmpty else { return }
        cb.raw("q\n")
        let weightPt = max(lineWeightMM, 0.05) * 72.0 / 25.4
        cb.num(weightPt / pageScale); cb.raw("w\n")
        var currentColor: ColorRGBA? = nil
        for prim in prims {
            if case .text = prim { continue }   // SHX explosion never yields nested text
            // defaultColor arrives final (adjusted upstream in collectItems);
            // only unknown-source primitive colors remap here.
            let c: ColorRGBA
            if let pc = primColor(prim) {
                if let ink = plotInk, let settings = ink.settings,
                   let table = ink.table, let entity = plotEntity, let doc = document {
                    c = PDFExporter.resolveTextPlotColor(
                        display: pc.displayAdjusted(forLightBackground: isLightBackground),
                        source: PDFExporter.TextPlotSource(rawColor: pc, layerID: entity.layerID),
                        document: doc, settings: settings,
                        plotTable: table, screeningOn: ink.screeningOn)
                } else {
                    c = pc.displayAdjusted(forLightBackground: isLightBackground)
                }
            } else {
                c = defaultColor
            }
            setColorIfNeeded(c, current: &currentColor, to: cb)
            writePrimitive(prim, effectiveScale: pageScale, to: cb)
        }
        cb.raw("Q\n")
    }

    // ---------------------------------------------------------------------
    // MARK: Text primitive (block / inline text)
    // ---------------------------------------------------------------------

    /// Renderer-parity text placement: transform the insertion point and the
    /// local X/Y basis through the FULL entity matrix, derive world rotation
    /// from the transformed X direction and positive height/width scales from
    /// the basis magnitudes. TrueType faces go through the shared live-text
    /// pipeline (`PDFTextEmitter`); SHX faces explode through the same SHX
    /// font the renderer would pick.
    private static func writeTextPrimitive(_ prim: CADPrimitive, transform: Transform3D,
                                           document: CADDocument, entityColor: ColorRGBA,
                                           lineWeightMM: Double, pageScale: Double,
                                           isLightBackground: Bool = false,
                                           to cb: PDFContentBuilder,
                                           primitiveXData: [String: XDataValue]? = nil,
                                           options: PDFExporter.PDFExportOptions = .default,
                                           catalog: PDFTextEmitter.PDFFontCatalog? = nil) {
        guard case .text(let pos, let text, let height, let rotation, let style,
                         let alignH, let alignV, let mtextWidth, _) = prim
        else { return }
        guard !text.isEmpty else { return }

        let origin = transform.transformPoint(pos)
        let localX = Vector3(x: cos(rotation), y: sin(rotation), z: 0)
        let localY = Vector3(x: -sin(rotation), y: cos(rotation), z: 0)
        let worldX = transform.transformPoint(pos + localX) - origin
        let worldY = transform.transformPoint(pos + localY) - origin

        let finalRotation = atan2(worldX.y, worldX.x)
        let heightScale = max(worldY.magnitude, 1e-12)
        let widthScale = max(worldX.magnitude, 1e-12)
        let finalHeight = height * heightScale
        let finalMaxWidth = mtextWidth.map { $0 * widthScale }
        let textFitWidthWorld: Double?
        if let xd = primitiveXData?["dxf.textFitWidth"], case .double(let v) = xd, v > 0 {
            textFitWidthWorld = v * widthScale
        } else {
            textFitWidthWorld = nil
        }

        // Callers pre-resolve precedence + plot mapping into entityColor;
        // prim color is already accounted for upstream. Display-adjust here
        // is idempotent for mapped ink (black stays black).
        let resolvedColor = entityColor
            .displayAdjusted(forLightBackground: isLightBackground)

        // ---- TTF route (block-nested MTEXT, table cells, attributes) ----
        // Formatted runs ride primitive xdata when the importer captured
        // them; per-run families beyond bold/italic degrade to the base
        // face in v1 (documented in PDFTextEmitter).
        let formatted: FormattedText?
        if let xd = primitiveXData?["dxf.formattedText"],
           case .string(let json) = xd,
           let jsonData = json.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(FormattedText.self, from: jsonData) {
            formatted = decoded
        } else {
            formatted = nil
        }
        // Renderer parity with the screen (CADRendererBridge `.text`
        // case): a nil or unknown style resolves to the drawing Standard
        // style, never the simplex.shx filename fallback that would force
        // SHX strokes for style-less primitives such as ACAD_TABLE cells.
        let resolvedTextStyle = CADTextStyle.resolve(style, in: document.textStyles)
        if CADFontManager.hasMissingBigFont(for: resolvedTextStyle, formatted: formatted) {
            return
        }
        let styleRef: String = {
            if let formatted, !formatted.defaultFont.isEmpty { return formatted.defaultFont }
            if let style, !style.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return style }
            return resolvedTextStyle.name
        }()
        // Renderer parity with the screen (see PDFExporter.collectItems):
        // SHX-backed styles explode to strokes; only an all-TTF formatted
        // run set — or a style with no SHX face at all — takes live text.
        let primitiveStyleFont = resolvedTextStyle.fontFile
        let exactPrimitiveSHXFont = CADFontManager.getOrLoadSHXFont(
            filename: primitiveStyleFont, allowFallback: false)
        let primitiveFormattedTTFPath = formatted.flatMap {
            CADFontManager.resolveFormattedTTFPath(
                $0, styleName: style, textStyleFonts: document.textStyleFonts)
        }
        let rendererPrimitiveTTFPath = primitiveFormattedTTFPath
            ?? (exactPrimitiveSHXFont == nil ? CADFontManager.getTTFEquivalent(filename: primitiveStyleFont) : nil)
        let pdfPrimGenFlags: Int = { if let xd = primitiveXData?["dxf.textGenerationFlags"], case .int(let v) = xd { return v }; return 0 }()
        let pdfPrimIsMText: Bool = { if let xd = primitiveXData?["dxf.textEntityType"], case .string(let t) = xd { return t.uppercased() == "MTEXT" }; return false }()
        let pdfPrimMirrorX = !pdfPrimIsMText && (pdfPrimGenFlags & 2) != 0
        let pdfPrimMirrorY = !pdfPrimIsMText && (pdfPrimGenFlags & 4) != 0
        let pdfPrimVertical: Bool = { if pdfPrimIsMText, let d = primitiveXData?["dxf.mtextDirection"], case .int(let v) = d { return v == 3 }; return false }()
        let pdfPrimSpacing: Double = { if let xd = primitiveXData?["dxf.mtextLineSpacing"], case .double(let v) = xd, v > 0 { return v }; return 1.0 }()
        if rendererPrimitiveTTFPath != nil, !(pdfPrimMirrorX || pdfPrimMirrorY || pdfPrimVertical),
           let baseFace = PDFTextEmitter.resolveBaseFace(
               formatted: formatted, styleName: styleRef,
               textStyleFonts: document.textStyleFonts) {
            // Optional width/oblique/line-spacing overrides from xdata.
            // Renderer parity: MTEXT reference widths are NOT width
            // factors — `dxf.textWidthScale` applies to TEXT prims only.
            let isMTextPrimitive: Bool
            if let xd = primitiveXData?["dxf.textEntityType"], case .string(let t) = xd {
                isMTextPrimitive = t.uppercased() == "MTEXT"
            } else {
                isMTextPrimitive = false
            }
            var widthFactor = 1.0
            if !isMTextPrimitive,
               let xd = primitiveXData?["dxf.textWidthScale"], case .double(let v) = xd, v > 0 {
                widthFactor = v
            }
            var oblique = 0.0
            if !isMTextPrimitive,
               let xd = primitiveXData?["dxf.textOblique"], case .double(let v) = xd {
                oblique = v
            }
            var spacing = 1.0
            if let xd = primitiveXData?["dxf.mtextLineSpacing"], case .double(let v) = xd, v > 0 {
                spacing = v
            }
            var spacingStyle = 1
            if let xd = primitiveXData?["dxf.mtextLineSpacingStyle"], case .int(let v) = xd, v == 2 {
                spacingStyle = 2
            }
            let fitAdj = PDFTextEmitter.fitAdjustedMetrics(
                plainText: text, heightWorld: finalHeight,
                widthFactor: widthFactor * widthScale / heightScale,
                alignH: alignH, fitWidthWorld: textFitWidthWorld,
                baseFace: baseFace)
            let laid = PDFTextEmitter.layout(
                formatted: formatted, plainText: text,
                origin: origin, rotation: finalRotation,
                heightWorld: fitAdj.heightWorld, widthFactor: fitAdj.widthFactor,
                maxWidthWorld: finalMaxWidth,
                alignH: fitAdj.alignH, alignV: alignV,
                lineSpacingFactor: spacing, lineSpacingStyle: spacingStyle,
                baseFace: baseFace)
            let displayName: String
            if let runFont = formatted?.paragraphs.first?.runs.first?.fontName,
               !runFont.isEmpty {
                displayName = runFont
            } else {
                displayName = styleRef
            }
            if options.convertAllTextToGeometry, baseFace.font.hasGlyphOutlines {
                writeWorldPrimitives(
                    PDFTextEmitter.geometryOutlines(
                        laid, rotation: finalRotation,
                        widthFactor: fitAdj.widthFactor,
                        obliqueDegrees: oblique),
                    defaultColor: resolvedColor,
                    lineWeightMM: lineWeightMM, pageScale: pageScale,
                    isLightBackground: false, to: cb)
            } else {
                let catalog = catalog ?? PDFTextEmitter.PDFFontCatalog()
                PDFTextEmitter.emit(
                    laid, displayName: displayName,
                    rotation: finalRotation,
                    widthFactor: fitAdj.widthFactor,
                    obliqueDegrees: oblique, color: resolvedColor,
                    options: options, catalog: catalog, to: cb)
            }
            return
        }

        let fontFile = primitiveStyleFont

        if let font = CADFontManager.getOrLoadSHXFont(filename: fontFile) {
            // Screen parity (CADRendererBridge .text case): entity width
            // factor/oblique apply when present as overrides, else style.
            let isMTextPrim: Bool = {
                if let xd = primitiveXData?["dxf.textEntityType"], case .string(let t) = xd {
                    return t.uppercased() == "MTEXT"
                }
                return false
            }()
            var shxWidthFactor = resolvedTextStyle.widthFactor
            if !isMTextPrim,
               let xd = primitiveXData?["dxf.textWidthScale"], case .double(let v) = xd, v > 0 {
                let isOverride: Bool
                if let ov = primitiveXData?["dxf.textWidthScaleOverride"], case .int(let f) = ov {
                    isOverride = f != 0
                } else {
                    isOverride = abs(v - 1.0) > 1e-12
                }
                if isOverride { shxWidthFactor = v }
            }
            var shxOblique = resolvedTextStyle.obliqueAngle
            if !isMTextPrim,
               let xd = primitiveXData?["dxf.textOblique"], case .double(let v) = xd {
                let isOverride: Bool
                if let ov = primitiveXData?["dxf.textObliqueOverride"], case .int(let f) = ov {
                    isOverride = f != 0
                } else {
                    isOverride = abs(v) > 1e-12
                }
                if isOverride { shxOblique = v }
            }
            let glyphPrims = font.renderText(
                text,
                origin: origin,
                height: finalHeight,
                rotation: finalRotation,
                alignH: alignH,
                alignV: alignV,
                widthFactor: shxWidthFactor * widthScale / heightScale,
                obliqueAngle: shxOblique,
                maxWidth: finalMaxWidth, fitWidth: textFitWidthWorld,
                mirrorX: pdfPrimMirrorX, mirrorY: pdfPrimMirrorY,
                vertical: pdfPrimVertical, lineSpacingFactor: pdfPrimSpacing)
            writeWorldPrimitives(glyphPrims, defaultColor: resolvedColor,
                                 lineWeightMM: lineWeightMM, pageScale: pageScale,
                                 isLightBackground: false, to: cb)
            if options.includeHiddenTextForSHX {
                PDFTextEmitter.emitHiddenText(
                    Self.strippedPlainText(text, formatted: formatted),
                    position: origin, rotation: finalRotation,
                    height: finalHeight, to: cb)
            }
        } else {
            cb.raw("q\n")
            setColor(resolvedColor, to: cb)
            writeFallbackText(text, position: origin, rotation: finalRotation,
                              height: finalHeight, to: cb)
            cb.raw("Q\n")
        }
    }

    /// Plain display text for routes that cannot interpret MTEXT codes
    /// (hidden/searchable text): parse only when the string actually
    /// carries control sequences, otherwise return it untouched.
    private static func strippedPlainText(_ text: String, formatted: FormattedText?) -> String {
        if let formatted { return formatted.toPlainText() }
        guard text.contains("\\") || text.contains("{") || text.contains("}") || text.contains("%%") else { return text }
        return MTEXTFormatter.parse(text).toPlainText()
    }

    /// Standard-14 Helvetica fallback (no SHX font available).
    ///
    /// Engine coordinates are Y-down and the page CTM flips Y, so the text
    /// matrix is pre-mirrored (negative determinant) to make the composed
    /// device matrix orientation-preserving — i.e. upright, readable glyphs.
    /// Height is baked into the matrix; alignment offsets are not applied
    /// (this path is a last resort; simplex.shx ships with the app).
    static func writeFallbackText(_ text: String, position: Vector3, rotation: Double,
                                  height: Double, to cb: PDFContentBuilder) {
        let c = cos(rotation); let s = sin(rotation)
        cb.raw("BT /F1 1 Tf ")
        cb.num(height * c);  cb.num(height * s)     // a, b
        cb.num(height * s);  cb.num(-height * c)    // c, d  (pre-flip)
        cb.num(position.x);  cb.num(position.y)     // e, f
        cb.raw("Tm (\(escapePDFText(text))) Tj ET\n")
    }

    // ---------------------------------------------------------------------
    // MARK: Per-primitive writers
    // ---------------------------------------------------------------------

    static func writePrimitive(_ p: CADPrimitive, effectiveScale: Double = 1.0, to cb: PDFContentBuilder) {
        switch p {
        case .point(let pos, _):
            let rPt: Double = 1.5
            let r = rPt / max(effectiveScale, 1e-9)
            cb.num(pos.x - r); cb.num(pos.y - r); cb.num(r * 2); cb.num(r * 2); cb.raw("re f\n")

        case .line(let start, let end, _):
            cb.num(start.x); cb.num(start.y); cb.raw("m ")
            cb.num(end.x);   cb.num(end.y);   cb.raw("l S\n")

        case .rect(let o, let s, _):
            cb.num(o.x); cb.num(o.y); cb.num(s.x); cb.num(s.y); cb.raw("re S\n")
        case .fillRect(let o, let s, _):
            cb.num(o.x); cb.num(o.y); cb.num(s.x); cb.num(s.y); cb.raw("re f\n")

        case .polygon(let pts, _):
            subpath(pts, close: true, to: cb)
            cb.raw("S\n")
        case .polyline(let path, _):
            subpath(path.tessellatedPoints(), close: false, to: cb)
            cb.raw("S\n")
        case .fillPolygon(let pts, _):
            subpath(pts, close: true, to: cb)
            cb.raw("f\n")

        case .fillComplexPolygon(let outer, let holes, _):
            // Build ALL loops as subpaths of ONE path, then a single even-odd
            // fill. (The old code stroked each loop with `S` — which CLEARS
            // the current path — and then issued `f*` on an empty path; holes
            // never punched and the fill never painted.) Even-odd matches the
            // renderer's even-odd nesting tessellation.
            subpath(outer, close: true, to: cb)
            for hole in holes { subpath(hole, close: true, to: cb) }
            cb.raw("f*\n")

        case .circle(let c, let r, _):
            writeCircleArc(center: c, radius: r, start: 0, end: 2 * .pi, to: cb)

        case .arc(let c, let r, let start, let end, _):
            writeCircleArc(center: c, radius: r, start: start, end: end, to: cb)

        case .ellipse(let center, let major, let ratio, _):
            let mx = major.magnitude; let my = mx * ratio
            let rot = atan2(major.y, major.x)
            cb.raw("q ")
            cb.num(cos(rot)); cb.num(sin(rot)); cb.num(-sin(rot)); cb.num(cos(rot))
            cb.num(center.x); cb.num(center.y); cb.raw("cm\n")
            writeEllipseBezier(rx: mx, ry: my, to: cb)
            cb.raw("S Q\n")

        case .spline(let cps, let knots, let deg, let weights, _):
            let pts = NURBSEvaluator.evaluateByKnotSpans(
                degree: deg, knots: knots, controlPoints: cps,
                weights: weights ?? Array(repeating: 1.0, count: cps.count), segmentsPerSpan: 12)
            guard pts.count >= 2 else { break }
            subpath(pts, close: false, to: cb)
            cb.raw("S\n")

        case .penStroke(let vertices, _, _):
            guard vertices.count >= 2 else { break }
            let pts = vertices.map { $0.position }
            subpath(pts, close: false, to: cb)
            cb.raw("S\n")

        case .hatch(let boundary, let pat, let hatchScale, let hatchAngle, _, _):
            guard boundary.count >= 3 else { break }
            if pat.uppercased() == "SOLID" || pat.isEmpty {
                subpath(boundary, close: true, to: cb)
                cb.raw("f\n")
            } else {
                // Patterned hatch: use the same AutoCAD-style pattern registry
                // as the renderer so ANSI31-ANSI38, scale, angle, and dash segments
                // match the screen path.
                let adaptiveMinimumSpacing = DXFHatchGenerator.adaptiveMinimumSpacing(for: boundary)
                let hatchLines = DXFHatchGenerator.generatePatternHatch(
                    polygon: boundary,
                    patternName: pat,
                    scale: hatchScale,
                    angleDegrees: hatchAngle * 180.0 / .pi,
                    minimumSpacing: adaptiveMinimumSpacing
                )
                for hline in hatchLines {
                    switch hline {
                    case .line(let s, let e, _):
                        cb.num(s.x); cb.num(s.y); cb.raw("m ")
                        cb.num(e.x); cb.num(e.y); cb.raw("l S\n")
                    case .point(let p, _):
                        cb.num(p.x); cb.num(p.y); cb.raw("m ")
                        cb.num(p.x + 0.01); cb.num(p.y); cb.raw("l S\n")
                    default:
                        break
                    }
                }
                subpath(boundary, close: true, to: cb)
                cb.raw("S\n")
            }

        case .hatchPath(let boundaryPath, let holePaths, let pat, let hatchScale, let hatchAngle, _, _):
            let boundary = boundaryPath.tessellatedPoints()
            let holes = holePaths.map { $0.tessellatedPoints() }.filter { $0.count >= 3 }
            guard boundary.count >= 3 else { break }
            if pat.uppercased() == "SOLID" || pat.isEmpty {
                subpath(boundary, close: true, to: cb)
                for hole in holes { subpath(hole, close: true, to: cb) }
                cb.raw("f*\n")
            } else {
                let adaptiveMinimumSpacing = DXFHatchGenerator.adaptiveMinimumSpacing(for: boundary)
                let hatchLines = DXFHatchGenerator.generatePatternHatch(
                    outer: boundary,
                    holes: holes,
                    patternName: pat,
                    scale: hatchScale,
                    angleDegrees: hatchAngle * 180.0 / .pi,
                    minimumSpacing: adaptiveMinimumSpacing
                )
                for hline in hatchLines {
                    switch hline {
                    case .line(let s, let e, _):
                        cb.num(s.x); cb.num(s.y); cb.raw("m ")
                        cb.num(e.x); cb.num(e.y); cb.raw("l S\n")
                    case .point(let p, _):
                        cb.num(p.x); cb.num(p.y); cb.raw("m ")
                        cb.num(p.x + 0.01); cb.num(p.y); cb.raw("l S\n")
                    default:
                        break
                    }
                }
            }

        case .ray(let start, let dir, _):
            let mag = dir.magnitude
            guard mag > 1e-12 else { break }
            // Same 100,000-unit extension as the renderer; the page MediaBox
            // clips it, as the viewport does on screen.
            let far = Vector3(x: start.x + dir.x / mag * 100_000,
                              y: start.y + dir.y / mag * 100_000, z: 0)
            cb.num(start.x); cb.num(start.y); cb.raw("m ")
            cb.num(far.x); cb.num(far.y); cb.raw("l S\n")

        case .xline(let point, let dir, _):
            let mag = dir.magnitude
            guard mag > 1e-12 else { break }
            // Both directions; the page MediaBox clips, as on screen.
            let far = Vector3(x: point.x + dir.x / mag * 100_000,
                              y: point.y + dir.y / mag * 100_000, z: 0)
            let back = Vector3(x: point.x - dir.x / mag * 100_000,
                               y: point.y - dir.y / mag * 100_000, z: 0)
            cb.num(back.x); cb.num(back.y); cb.raw("m ")
            cb.num(far.x); cb.num(far.y); cb.raw("l S\n")

        case .gradient(let outer, let holes, _, _, let c1, _):
            // Flat-fill approximation of the gradient (axial /Sh shading is a
            // possible future upgrade). Fill color is c1; holes punch via
            // even-odd, matching the on-screen silhouette.
            guard outer.count >= 3 else { break }
            let r = Double(c1.r)/255; let g = Double(c1.g)/255; let b = Double(c1.b)/255
            cb.num(r); cb.num(g); cb.num(b); cb.raw("rg ")
            subpath(outer, close: true, to: cb)
            for hole in holes { subpath(hole, close: true, to: cb) }
            cb.raw("f*\n")

        case .text:
            // Text is intercepted in writeEntity / writeWorldPrimitives and
            // never reaches the path writer (it must not be drawn under a
            // possibly-mirrored entity CTM).
            break
        case .image:
            // Images are written via PDFExporter.collectItems/writeContent with
            // image XObjects, not through the path writer.
            break
        case .table: break
        }
    }

    // ---------------------------------------------------------------------
    // MARK: Shared geometry helpers
    // ---------------------------------------------------------------------

    /// Emit a subpath (m / l … / optional h) WITHOUT a painting operator, so
    /// multiple loops can be combined into one path for even-odd fills.
    private static func subpath(_ pts: [Vector3], close: Bool, to cb: PDFContentBuilder) {
        guard let first = pts.first else { return }
        cb.num(first.x); cb.num(first.y); cb.raw("m ")
        for pt in pts.dropFirst() { cb.num(pt.x); cb.num(pt.y); cb.raw("l ") }
        if close { cb.raw("h ") }
    }

    /// Circular arc as cubic beziers.
    ///
    /// DXF arcs are CCW; the sweep is normalized exactly like the render path
    /// (`CADPrimitiveGenerator`: `if span < 0 { span += 2π }`). The previous
    /// implementation skipped normalization AND clamped `sin(halfAngle)` with
    /// `max(s, 1e-9)`: for any arc with end < start (e.g. a door swing
    /// crossing 0°) the half-angle went negative, the clamp kicked in, and the
    /// bezier handle length blew up to ~radius·10¹⁰ — the stray lines shooting
    /// across the exported page. The handle length here is the exact
    /// `(4/3)·tan(δ/4)·r` form, well-defined for δ ≤ π/2 per segment.
    private static func writeCircleArc(center: Vector3, radius: Double,
                                       start: Double, end: Double, to cb: PDFContentBuilder) {
        var span = end - start
        if span < 0 { span += 2.0 * .pi }
        guard span > 1e-12, radius > 1e-12 else { return }

        let segs = max(1, Int(ceil(span / (.pi / 2))))
        let delta = span / Double(segs)
        let h = (4.0 / 3.0) * tan(delta / 4.0) * radius

        let x0 = center.x + radius * cos(start)
        let y0 = center.y + radius * sin(start)
        cb.num(x0); cb.num(y0); cb.raw("m ")

        for i in 0..<segs {
            let a0 = start + delta * Double(i)
            let a1 = a0 + delta
            let p1x = center.x + radius * cos(a1)
            let p1y = center.y + radius * sin(a1)
            // CCW tangents: (-sin a, cos a)
            cb.num(center.x + radius * cos(a0) - h * sin(a0))
            cb.num(center.y + radius * sin(a0) + h * cos(a0))
            cb.num(p1x + h * sin(a1))
            cb.num(p1y - h * cos(a1))
            cb.num(p1x); cb.num(p1y); cb.raw("c ")
        }
        cb.raw("S\n")
    }

    private static func writeEllipseBezier(rx: Double, ry: Double, to cb: PDFContentBuilder) {
        let k: Double = 0.5522847498
        cb.num(rx); cb.num(0); cb.raw("m ")
        cb.num(rx); cb.num(ry*k); cb.num(rx*k); cb.num(ry); cb.num(0); cb.num(ry); cb.raw("c ")
        cb.num(-rx*k); cb.num(ry); cb.num(-rx); cb.num(ry*k); cb.num(-rx); cb.num(0); cb.raw("c ")
        cb.num(-rx); cb.num(-ry*k); cb.num(-rx*k); cb.num(-ry); cb.num(0); cb.num(-ry); cb.raw("c ")
        cb.num(rx*k); cb.num(-ry); cb.num(rx); cb.num(-ry*k); cb.num(rx); cb.num(0); cb.raw("c ")
    }

    // ---------------------------------------------------------------------
    // MARK: Color / misc helpers
    // ---------------------------------------------------------------------

    /// Per-primitive color override, mirroring `CADPrimitiveGenerator`'s
    /// `finalColor = primColor ?? entityColor`.
    private static func primColor(_ p: CADPrimitive) -> ColorRGBA? {
        switch p {
        case .point(_, let c), .circle(_, _, let c), .ellipse(_, _, _, let c):
            return c
        case .line(_, _, let c), .rect(_, _, let c), .fillRect(_, _, let c):
            return c
        case .polygon(_, let c), .polyline(_, let c), .fillPolygon(_, let c):
            return c
        case .fillComplexPolygon(_, _, let c):
            return c
        case .arc(_, _, _, _, let c):
            return c
        case .spline(_, _, _, _, let c):
            return c
        case .penStroke(_, _, let c):
            return c
        case .text(_, _, _, _, _, _, _, _, let c):
            return c
        case .hatch(_, _, _, _, let c, _):
            return c
        case .hatchPath(_, _, _, _, _, let c, _):
            return c
        case .ray(_, _, let c):
            return c
        case .xline(_, _, let c):
            return c
        case .gradient(_, _, _, _, let c1, _):
            return c1
        case .image(_, _, _, _, _, let c):
            return c
        case .table(_, _, let c):
            return c
        }
    }

    static func setColor(_ color: ColorRGBA, to cb: PDFContentBuilder) {
        let r = Double(color.r)/255; let g = Double(color.g)/255; let b = Double(color.b)/255
        cb.num(r); cb.num(g); cb.num(b); cb.raw("RG ")
        cb.num(r); cb.num(g); cb.num(b); cb.raw("rg\n")
    }

    private static func setColorIfNeeded(_ color: ColorRGBA, current: inout ColorRGBA?,
                                         to cb: PDFContentBuilder) {
        guard current != color else { return }
        setColor(color, to: cb)
        current = color
    }

    fileprivate static func escapePDFText(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
         .replacingOccurrences(of: "(", with: "\\(")
         .replacingOccurrences(of: ")", with: "\\)")
         .replacingOccurrences(of: "\r", with: "")
         .replacingOccurrences(of: "\n", with: "\\n")
    }
}