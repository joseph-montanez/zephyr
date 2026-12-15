import Foundation
import SwiftSDL
import SwiftSDL_ttf

// =========================================================================
// MARK: - Step 3 Glyph Layout + Pre-pass
//
// Main-actor glyph path for TTF text behind `ZEPHYR_UNIFIED_BATCH`.
// Dedicated canonical 64px SDF font instances (never shared with the
// sprite fallback) feed a shelf-packed R8 atlas; per-entity layout emits
// renderOrigin-local glyph quads that tessellate and draw in one batch
// with the vector geometry.
//
// Placement math mirrors `addCADTextSprites` (same line breaking,
// alignment, fit/aligned, rotation, oblique shear, masks, underlines)
// but every measurement comes from the canonical SDF metrics so the
// layout is self-consistent. Provenance of the key empirical facts:
//   - SDF surfaces are white+alpha 32-bit; R8 = byte 3 (`SDFSpikeTests`
//     channel scan: RGB const 255, alpha varies 0..interior).
//   - Spread is uniformly +16px both axes at 64px = 8px/side; ink sits
//     at cell (8,8) (`testSDFInkPlacement`: ink bbox (8,8,36x46)).
//   - SDF `minx`/`maxy` equal the plain ink bearings; `advance` drifts
//     ≤1px vs hinted layout (`testSDFGlyphProbe`).
// Fallback (sprites, unchanged path): clipped entities, complex scripts,
// raster failures, missing fonts, atlas overflow after one reset.
// =========================================================================

/// Canonical SDF raster size for every packed glyph.
private let kSDFCanonicalSize: Float = 64
/// Raw value of TTF_HINTING_NONE (SDL_ttf.h: INVALID=-1, NORMAL=0,
// LIGHT=1, MONO=2, NONE=3).
private let kTTFHintingNone = TTF_HintingFlags(rawValue: 3)

/// Per-font-file canonical data, measured once. Main-actor confined
/// (never crosses isolation domains), so no Sendable conformance.
struct CanonicalFontInfo {
    var sdfFont: OpaquePointer
    var capHeightPx: Double
    var lineHeightPx: Double
    var ascentPx: Double
    var descentPx: Double
    var spreadPx: Float
}

@MainActor
extension EngineTextManager {
    // MARK: - Canonical SDF fonts

    private static var sdfFontInfos: [String: CanonicalFontInfo] = [:]

    /// Dedicated canonical SDF instance for `path` (64px, SDF on, hinting
    /// off), plus the spread measured against a temporary plain instance.
    /// Never shared with the sprite fallback path.
    internal func canonicalSDFFont(path: String) -> CanonicalFontInfo? {
        if let info = Self.sdfFontInfos[path] { return info }
        let cacheKey = "\(path):SDF64"
        let sdfFont: OpaquePointer?
        if let cached = fontCache[cacheKey] {
            sdfFont = cached
        } else {
            guard let opened = path.withCString({ TTF_OpenFont($0, kSDFCanonicalSize) }) else {
                return nil
            }
            TTF_SetFontSDF(opened, true)
            TTF_SetFontHinting(opened, kTTFHintingNone)
            fontCache[cacheKey] = opened
            sdfFont = opened
        }
        guard let sdfFont else { return nil }
        // Measure spread + ink metrics from a temporary plain instance.
        // The SDF metric box is asymmetrically expanded (right+bottom),
        // so plain bearings are the ground truth for scaling.
        guard let plainFont = path.withCString({ TTF_OpenFont($0, kSDFCanonicalSize) }) else {
            return nil
        }
        defer { TTF_CloseFont(plainFont) }
        var pMinX: Int32 = 0, pMaxX: Int32 = 0, pMinY: Int32 = 0, pMaxY: Int32 = 0, pAdv: Int32 = 0
        var sMinX: Int32 = 0, sMaxX: Int32 = 0, sMinY: Int32 = 0, sMaxY: Int32 = 0, sAdv: Int32 = 0
        guard TTF_GetGlyphMetrics(plainFont, 72, &pMinX, &pMaxX, &pMinY, &pMaxY, &pAdv),
              TTF_GetGlyphMetrics(sdfFont, 72, &sMinX, &sMaxX, &sMinY, &sMaxY, &sAdv)
        else { return nil }
        var imgType = TTF_ImageType(rawValue: 0)
        guard let sdfSurf = TTF_GetGlyphImage(sdfFont, 72, &imgType),
              let plainSurf = TTF_GetGlyphImage(plainFont, 72, &imgType)
        else { return nil }
        defer {
            SDL_DestroySurface(sdfSurf)
            SDL_DestroySurface(plainSurf)
        }
        let sdfW = Int(sdfSurf.pointee.w), sdfH = Int(sdfSurf.pointee.h)
        let plainW = Int(plainSurf.pointee.w), plainH = Int(plainSurf.pointee.h)
        guard sdfW > plainW, sdfH > plainH else { return nil }
        let spread = Float((sdfW - plainW) + (sdfH - plainH)) / 4.0
        guard spread.isFinite, spread > 0, spread < 32 else { return nil }
        let capHeight = max(Double(pMaxY - pMinY), 1.0)
        let lineHeight = max(Double(TTF_GetFontHeight(sdfFont)), capHeight)
        let ascent = max(Double(TTF_GetFontAscent(sdfFont)), capHeight)
        let descent = min(Double(TTF_GetFontDescent(sdfFont)), 0.0)
        let info = CanonicalFontInfo(
            sdfFont: sdfFont,
            capHeightPx: capHeight,
            lineHeightPx: lineHeight,
            ascentPx: ascent,
            descentPx: descent,
            spreadPx: spread)
        Self.sdfFontInfos[path] = info
        return info
    }

    // MARK: - Script gate

    /// Glyph path supports simple LTR scripts with precomposed spacing:
    /// ASCII, Latin-1 Supplement, Latin Extended-A/B, General Punctuation,
    /// and Currency Symbols. Anything needing shaping (Arabic joining,
    /// Indic reordering, combining marks, CJK) stays on whole-string
    /// sprite rasterization, which is also the shaping gate.
    internal static func supportsGlyphPath(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x20...0x7E, 0xA0...0x24F, 0x2000...0x206F, 0x20A0...0x20CF:
                continue
            default:
                return false
            }
        }
        return true
    }

    // MARK: - SDF raster + pack

    private struct GlyphBits {
        var bytes: [UInt8] // R8, row-major, w*h
        var w: Int
        var h: Int
        var padL: Int
        var padT: Int
        var padR: Int
        var padB: Int
        var minX: Int
        var maxY: Int
        var advance: Int
    }

    /// Rasterize one codepoint from the canonical SDF font: validates the
    /// white+alpha layout, extracts R8, measures the ink bbox (pads) and
    /// reads SDF bearings/advance. Returns nil on any failure (caller
    /// falls back to sprites); blank glyphs (space) yield zero-size bytes
    /// with a valid advance — including blank surfaces whose layout fails
    /// the white check (SDF clears to non-white): with no ink there is
    /// nothing to extract, so the layout is irrelevant.
    private func rasterizeSDFGlyph(font: OpaquePointer, codepoint: UInt32) -> GlyphBits? {
        var minX: Int32 = 0, maxX: Int32 = 0, minY: Int32 = 0, maxY: Int32 = 0, advance: Int32 = 0
        guard TTF_GetGlyphMetrics(font, codepoint, &minX, &maxX, &minY, &maxY, &advance),
              advance >= 0
        else { return nil }
        var imgType = TTF_ImageType(rawValue: 0)
        guard let surf = TTF_GetGlyphImage(font, codepoint, &imgType) else {
            // No image (e.g. space): advance-only, no quad.
            return GlyphBits(
                bytes: [], w: 0, h: 0,
                padL: 0, padT: 0, padR: 0, padB: 0,
                minX: Int(minX), maxY: Int(maxY), advance: Int(advance))
        }
        defer { SDL_DestroySurface(surf) }
        let w = Int(surf.pointee.w), h = Int(surf.pointee.h)
        let pitch = Int(surf.pointee.pitch)
        guard w > 0, h > 0, pitch >= w * 4, surf.pointee.pixels != nil else { return nil }
        let px = surf.pointee.pixels!.bindMemory(to: UInt8.self, capacity: h * pitch)
        // Validate white+alpha and locate the ink bbox in one scan. The
        // white check is deferred past the blank test: a blank surface
        // carries no ink to extract, so its layout cannot matter.
        var x0 = w, y0 = h, x1 = -1, y1 = -1
        var nonWhite = false
        var bytes = [UInt8](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let base = y * pitch + x * 4
                if px[base] != 255 || px[base + 1] != 255 || px[base + 2] != 255 {
                    nonWhite = true
                }
                let v = px[base + 3]
                bytes[y * w + x] = v
                if v > 128 {
                    if x < x0 { x0 = x }
                    if x > x1 { x1 = x }
                    if y < y0 { y0 = y }
                    if y > y1 { y1 = y }
                }
            }
        }
        guard x1 >= x0 else {
            // Fully blank (space-like): advance-only, whatever the clear color.
            return GlyphBits(
                bytes: [], w: 0, h: 0,
                padL: 0, padT: 0, padR: 0, padB: 0,
                minX: Int(minX), maxY: Int(maxY), advance: Int(advance))
        }
        // Fail closed: ink with non-white color channels means the surface
        // layout is not what the R8 extractor assumes.
        guard !nonWhite else { return nil }
        return GlyphBits(
            bytes: bytes, w: w, h: h,
            padL: x0, padT: y0, padR: w - (x1 + 1), padB: h - (y1 + 1),
            minX: Int(minX), maxY: Int(maxY), advance: Int(advance))
    }

    // MARK: - Layout

    /// Placed quads for one text entity, in renderOrigin-local coords.
    /// Mask corners and underline segments are returned (not created) so
    /// an overflow replay can discard the whole attempt without leaving
    /// duplicate geometry behind; the driver creates them only for
    /// layouts that survive.
    struct GlyphLayoutResult {
        var quads: [GlyphQuad]
        var maskCorners: [SDL_FPoint]?
        var maskColor: (UInt8, UInt8, UInt8, UInt8)
        var maskUsesViewportBackground: Bool
        var maskZ: Double
        var underlineSegments: [(SDL_FPoint, SDL_FPoint)]
        var underlineColor: (UInt8, UInt8, UInt8, UInt8)
        var underlineZ: Double
        var entityIndex: UInt32
        var sortZ: Double
    }

    enum GlyphLayoutOutcome {
        case quads(GlyphLayoutResult)
        case fallback(GlyphFallbackReason)
        case overflow
    }

    /// Why one text entity stayed on whole-string sprite rasterization.
    /// Carried by `GlyphLayoutOutcome.fallback` so regen logs can attribute
    /// the sprite population per cause (see the `[CADBridge] textRoutes`
    /// line). Raw values are the log tokens; do not renumber casually.
    enum GlyphFallbackReason: String, Sendable, CaseIterable {
        case notTrueType = "not-ttf"
        case sdfFontOpen = "sdf-open"
        case degenerateScale = "bad-scale"
        case unsupportedScript = "script"
        case runFontOpen = "run-sdf-open"
        case missingMetrics = "metrics"
        case rasterizeFailed = "rasterize"
    }

    /// Per-codepoint canonical metrics, cached per font path.
    private static var canonicalMetricsCache: [String: [UInt32: (minX: Int, maxY: Int, advance: Int)]] = [:]

    private func canonicalMetrics(font: OpaquePointer, fontPath: String, codepoint: UInt32) -> (minX: Int, maxY: Int, advance: Int)? {
        if let hit = Self.canonicalMetricsCache[fontPath]?[codepoint] { return hit }
        var minX: Int32 = 0, maxX: Int32 = 0, minY: Int32 = 0, maxY: Int32 = 0, advance: Int32 = 0
        guard TTF_GetGlyphMetrics(font, codepoint, &minX, &maxX, &minY, &maxY, &advance),
              advance >= 0
        else { return nil }
        let m = (minX: Int(minX), maxY: Int(maxY), advance: Int(advance))
        Self.canonicalMetricsCache[fontPath, default: [:]][codepoint] = m
        return m
    }

    private func canonicalKerning(font: OpaquePointer, prev: UInt32, ch: UInt32) -> Double {
        var kern: Int32 = 0
        guard TTF_GetGlyphKerning(font, prev, ch, &kern) else { return 0 }
        return Double(kern)
    }

    /// Per-codepoint ink metrics (full TTF box), cached per font path.
    /// Separate from `canonicalMetricsCache` so the glyph path's tuple
    /// stays untouched; used by the measure-only solid-block layout.
    private static var canonicalInkMetricsCache: [String: [UInt32: (minX: Int, minY: Int, maxX: Int, maxY: Int, advance: Int)]] = [:]

    private func canonicalInkMetrics(font: OpaquePointer, fontPath: String, codepoint: UInt32) -> (minX: Int, minY: Int, maxX: Int, maxY: Int, advance: Int)? {
        if let hit = Self.canonicalInkMetricsCache[fontPath]?[codepoint] { return hit }
        var minX: Int32 = 0, maxX: Int32 = 0, minY: Int32 = 0, maxY: Int32 = 0, advance: Int32 = 0
        guard TTF_GetGlyphMetrics(font, codepoint, &minX, &maxX, &minY, &maxY, &advance),
              advance >= 0
        else { return nil }
        let m = (minX: Int(minX), minY: Int(minY), maxX: Int(maxX), maxY: Int(maxY), advance: Int(advance))
        Self.canonicalInkMetricsCache[fontPath, default: [:]][codepoint] = m
        return m
    }

    /// Horizontal line offset for an alignment inside (or without) a
    /// reference box. Shared by the glyph layout and the measure-only
    /// solid-block layout so both place lines identically.
    private func horizontalOffset(
        lineWidthWorld: Double, alignment: Int, maxWidth: Double?,
        specAlignH: Int, specFitWidth: Double?,
        leftIndentWorld: Double, rightIndentWorld: Double
    ) -> Double {
        if alignment != 0, let maxWidth, maxWidth > 0 {
            let referenceBoxLeft: Double
            switch specAlignH {
            case 1, 4: referenceBoxLeft = -maxWidth * 0.5
            case 2: referenceBoxLeft = -maxWidth
            default: referenceBoxLeft = 0
            }
            // Paragraph indents inset the reference box (SHX parity).
            let contentLeft = referenceBoxLeft + leftIndentWorld
            let contentWidth = maxWidth - leftIndentWorld - rightIndentWorld
            switch alignment == 5 ? 0 : alignment {
            case 1, 4: return contentLeft + (contentWidth - lineWidthWorld) * 0.5
            case 2: return contentLeft + contentWidth - lineWidthWorld
            default: return contentLeft
            }
        }
        let effectiveAlignment: Int
        if alignment != 0 {
            effectiveAlignment = alignment == 5 ? 0 : alignment
        } else if specAlignH == 3 || specAlignH == 5 {
            effectiveAlignment = (specFitWidth ?? 0) > 0 ? 0 : 1
        } else {
            effectiveAlignment = specAlignH
        }
        switch effectiveAlignment {
        case 1, 4: return -lineWidthWorld * 0.5
        case 2: return -lineWidthWorld
        default: return leftIndentWorld
        }
    }

    // Styled runs, mirroring styledSegments(for:).
    private func styledRuns(for line: CADTextFormatter.Line) -> [(text: String, bold: Bool, italic: Bool, scale: Double)] {
        var result: [(text: String, bold: Bool, italic: Bool, scale: Double)] = []
        for glyph in line.glyphs {
            if let last = result.last,
               last.bold == glyph.bold,
               last.italic == glyph.italic,
               last.scale == glyph.heightScale {
                result[result.count - 1].text += glyph.text
            } else {
                result.append((
                    text: glyph.text,
                    bold: glyph.bold,
                    italic: glyph.italic,
                    scale: glyph.heightScale))
            }
        }
        return result
    }

    /// Lay out one text entity into atlas-backed glyph quads, creating the
    /// background mask and underline geometry the sprite path would create.
    /// Threading: main actor (owns fonts + atlas + geometry manager).
    /// Returns `.fallback` for anything the glyph path does not cover
    /// (caller keeps sprites); `.overflow` when the atlas filled mid-entity
    /// (caller applies the single-reset rule and replays).
    func layoutGlyphQuads(
        spec: TextSpriteSpec,
        entityIndex: UInt32,
        atlas: UnifiedAtlas,
        renderOrigin: CADRenderOrigin,
        viewportBackground: (UInt8, UInt8, UInt8, UInt8)
    ) -> GlyphLayoutOutcome {
        // TTF path only: a failed open covers non-TrueType files.
        let lowerPath = spec.fontPath.lowercased()
        guard lowerPath.hasSuffix(".ttf") || lowerPath.hasSuffix(".otf") || lowerPath.hasSuffix(".ttc") else {
            return .fallback(.notTrueType)
        }
        guard let base = canonicalSDFFont(path: spec.fontPath) else { return .fallback(.sdfFontOpen) }

        // World scale is self-consistent: entity height over the canonical
        // cap height. No layout-font pixels anywhere on this path.
        let wpp = spec.height / base.capHeightPx
        guard wpp.isFinite, wpp > 0 else { return .fallback(.degenerateScale) }
        var horizontalWpp = wpp * max(spec.widthFactor, 1e-9)
        let maxWidthCanon = spec.maxWidth.map { $0 / horizontalWpp }

        // Advances in canonical px (kerning excluded from wrapping, exactly
        // like the sprite path excludes it from its measure closures).
        let baseFont = base.sdfFont
        let basePath = spec.fontPath
        let measure: (String) -> Double = { [self] s in
            var total = 0.0
            for scalar in s.unicodeScalars {
                guard let m = self.canonicalMetrics(
                    font: baseFont, fontPath: basePath, codepoint: scalar.value)
                else { return 0 }
                total += Double(m.advance)
            }
            return total
        }

        let lines: [CADTextFormatter.Line]
        if let formatted = spec.formattedText {
            lines = CADTextFormatter.layout(
                formatted: formatted, defaultHeightMeasure: base.capHeightPx,
                maxWidth: maxWidthCanon, measure: measure)
        } else {
            lines = CADTextFormatter.layout(
                spec.text, maxWidth: maxWidthCanon, measure: measure)
        }

        // Script gate over the laid-out glyphs (covers formatted runs too).
        for line in lines {
            guard Self.supportsGlyphPath(line.text) else { return .fallback(.unsupportedScript) }
        }

        // Per-line canonical widths for fit/align/masks.
        var lineWidthsCanon: [Double] = []
        lineWidthsCanon.reserveCapacity(lines.count)
        for line in lines {
            var w = 0.0
            var idx = line.glyphs.startIndex
            while idx < line.glyphs.endIndex {
                let scale = line.glyphs[idx].heightScale
                var end = line.glyphs.index(after: idx)
                while end < line.glyphs.endIndex, line.glyphs[end].heightScale == scale {
                    end = line.glyphs.index(after: end)
                }
                w += measure(line.glyphs[idx..<end].map(\.text).joined()) * scale
                idx = end
            }
            lineWidthsCanon.append(w)
        }

        // Fit / Aligned rescale, mirroring the sprite path in canonical
        // units (alignH==3 also grows the world scale).
        var effectiveHeight = spec.height
        var wppEff = wpp
        if let fitWidth = spec.fitWidth, fitWidth > 0, (spec.alignH == 3 || spec.alignH == 5),
           lines.count == 1, let firstW = lineWidthsCanon.first, firstW > 0 {
            let naturalWorld = firstW * horizontalWpp
            if naturalWorld > 1e-12 {
                let k = fitWidth / naturalWorld
                horizontalWpp *= k
                if spec.alignH == 3 {
                    effectiveHeight *= k
                    wppEff *= k
                }
            }
        }

        let cosR = cos(spec.rotation)
        let sinR = sin(spec.rotation)
        let spacingFactor = max(spec.lineSpacingFactor, 0.01)
        let requestedLineHeight = effectiveHeight * (5.0 / 3.0) * spacingFactor
        let renderedLineHeight = base.lineHeightPx * wppEff
        let lineHeightWorld = spec.lineSpacingStyle == 2
            ? requestedLineHeight
            : max(requestedLineHeight, renderedLineHeight)

        func worldPoint(localX: Double, localY: Double) -> Vector3 {
            Vector3(
                x: spec.x + localX * cosR - localY * sinR,
                y: spec.y + localX * sinR + localY * cosR,
                z: spec.z)
        }

        struct CharSlot {
            var entry: GlyphEntry? // nil = advance-only (space/blank)
            var scale: Double
            var kernCanon: Double
            var advanceCanon: Double
            var spreadCanon: Double
            var fakeBold: Bool
        }

        // ---- Pass 1: pack every glyph of every line ----
        var lineSlots: [[CharSlot]] = []
        lineSlots.reserveCapacity(lines.count)
        for line in lines {
            var slots: [CharSlot] = []
            for run in styledRuns(for: line) where !run.text.isEmpty {
                let runPath = (run.bold || run.italic)
                    ? styledFontPath(basePath: spec.fontPath, bold: run.bold, italic: run.italic)
                    : spec.fontPath
                guard let runInfo = canonicalSDFFont(path: runPath) else { return .fallback(.runFontOpen) }
                let fakeBold = run.bold && runPath == spec.fontPath
                var prev: UInt32? = nil
                for scalar in run.text.unicodeScalars {
                    let cp = scalar.value
                    guard let m = canonicalMetrics(
                        font: runInfo.sdfFont, fontPath: runPath, codepoint: cp)
                    else {
                        recordGlyphMiss(fontPath: runPath, codepoint: cp)
                        return .fallback(.missingMetrics)
                    }
                    let kern = prev.map { canonicalKerning(font: runInfo.sdfFont, prev: $0, ch: cp) } ?? 0
                    prev = cp
                    let key = GlyphCacheKey(fontPath: runPath, codepoint: cp)
                    if let entry = atlas.entry(for: key) {
                        slots.append(CharSlot(
                            entry: entry, scale: run.scale,
                            kernCanon: kern, advanceCanon: Double(m.advance) * run.scale,
                            spreadCanon: Double(runInfo.spreadPx),
                            fakeBold: fakeBold))
                        continue
                    }
                    guard let bits = rasterizeSDFGlyph(font: runInfo.sdfFont, codepoint: cp) else {
                        recordGlyphMiss(fontPath: runPath, codepoint: cp)
                        return .fallback(.rasterizeFailed)
                    }
                    if bits.bytes.isEmpty {
                        slots.append(CharSlot(
                            entry: nil, scale: run.scale,
                            kernCanon: kern, advanceCanon: Double(m.advance) * run.scale,
                            spreadCanon: 0,
                            fakeBold: false))
                        continue
                    }
                    let spread = Float((bits.padL + bits.padR + bits.padT + bits.padB)) / 4.0
                    guard let packed = atlas.pack(
                        key: key,
                        bytes: bits.bytes, w: bits.w, h: bits.h,
                        padL: bits.padL, padT: bits.padT,
                        padR: bits.padR, padB: bits.padB,
                        bearingX: bits.minX, bearingY: bits.maxY,
                        advance: m.advance,
                        measuredSpread: spread)
                    else {
                        // Atlas full: caller resets once and replays.
                        return .overflow
                    }
                    slots.append(CharSlot(
                        entry: packed, scale: run.scale,
                        kernCanon: kern, advanceCanon: Double(m.advance) * run.scale,
                        spreadCanon: Double(runInfo.spreadPx),
                        fakeBold: fakeBold))
                }
            }
            lineSlots.append(slots)
        }

        // ---- Pass 2: line scales and widths ----
        var lineMaxScales: [Double] = []
        var lineWidthsWorld: [Double] = []
        lineMaxScales.reserveCapacity(lineSlots.count)
        lineWidthsWorld.reserveCapacity(lineSlots.count)
        for slots in lineSlots {
            var maxScale = 0.0, widthCanon = 0.0
            for s in slots {
                widthCanon += (s.kernCanon + s.advanceCanon / max(s.scale, 1e-9)) * s.scale
                maxScale = max(maxScale, s.scale)
            }
            lineMaxScales.append(maxScale > 0 ? maxScale : 1.0)
            lineWidthsWorld.append(widthCanon * horizontalWpp)
        }

        let lastLineScale = lineMaxScales.last ?? 1.0
        let lastLineHeight = max(base.lineHeightPx * lastLineScale, 1.0) * wppEff
        let blockHeight = Double(max(lines.count, 1) - 1) * lineHeightWorld + lastLineHeight
        let baseY: Double
        if spec.alignH == 4 {
            baseY = -blockHeight * 0.5
        } else {
            switch spec.alignV {
            case 1: baseY = -blockHeight
            case 2, 4: baseY = -blockHeight * 0.5
            case 3: baseY = -(max(0.0, base.ascentPx - base.capHeightPx)) * wppEff
            default: baseY = -effectiveHeight
            }
        }

        // ---- Pass 3: emit quads (+ masks + underlines) ----
        var quads: [GlyphQuad] = []
        var underlineSegs: [(SDL_FPoint, SDL_FPoint)] = []
        let shearK = tan(spec.obliqueAngle * .pi / 180.0)
        // Background mask box over the laid-out lines, mirroring the
        // sprite path (masks are vector fills, shared by both paths).
        var maskMinX = Double.greatestFiniteMagnitude
        var maskMinY = Double.greatestFiniteMagnitude
        var maskMaxX = -Double.greatestFiniteMagnitude
        var maskMaxY = -Double.greatestFiniteMagnitude

        for (li, slots) in lineSlots.enumerated() {
            let line = lines[li]
            let lineWidthWorld = lineWidthsWorld[li]
            let offsetX = horizontalOffset(
                lineWidthWorld: lineWidthWorld,
                alignment: line.alignment,
                maxWidth: spec.maxWidth,
                specAlignH: spec.alignH,
                specFitWidth: spec.fitWidth,
                leftIndentWorld: line.leftIndent * horizontalWpp,
                rightIndentWorld: line.rightIndent * horizontalWpp)
            let lineScale = lineMaxScales[li]
            let lineHeightActual = max(base.lineHeightPx * lineScale, 1.0) * wppEff
            let offsetY = baseY + Double(li) * lineHeightWorld
            let baselineLocalY = offsetY + base.ascentPx * lineScale * wppEff
            let lineCenterY = offsetY + lineHeightActual * 0.5
            let topShift = shearK * lineHeightActual
            var penCanon = 0.0

            // Line-local (unrotated) world coords -> sheared -> rotated ->
            // renderOrigin-local, mirroring the sprite transform.
            func place(_ lx: Double, _ ly: Double) -> SDL_FPoint {
                let sx = lx + ((ly - lineCenterY) > 0 ? topShift : 0)
                let p = worldPoint(localX: sx, localY: ly)
                return SDL_FPoint(x: renderOrigin.localX(p.x), y: renderOrigin.localY(p.y))
            }

            for s in slots {
                penCanon += s.kernCanon * s.scale
                if let e = s.entry {
                    let wppRun = wppEff * s.scale
                    let hwppRun = horizontalWpp * s.scale
                    let leftW = offsetX + (penCanon + (Double(e.bearingX) - s.spreadCanon) * s.scale) * horizontalWpp
                    let cellTopY = baselineLocalY - (Double(e.bearingY) + s.spreadCanon) * wppRun
                    let rightW = leftW + Double(e.cellW) * hwppRun
                    let cellBottomY = cellTopY + Double(e.cellH) * wppRun
                    let corners = [place(leftW, cellBottomY), place(rightW, cellBottomY),
                                   place(rightW, cellTopY), place(leftW, cellTopY)]
                    let uv = SDL_FRect(x: e.uvX, y: e.uvY, w: e.uvW, h: e.uvH)
                    quads.append(GlyphQuad(
                        corners: corners, uv: uv, color: spec.color, entityIndex: entityIndex))
                    if s.fakeBold {
                        // Simulated bold: second strike one layout pixel
                        // right, mirroring the sprite double-draw.
                        let shift = wppEff * 64.0 / max(Double(spec.fontSize), 1.0)
                        let corners2 = [place(leftW + shift, cellBottomY), place(rightW + shift, cellBottomY),
                                        place(rightW + shift, cellTopY), place(leftW + shift, cellTopY)]
                        quads.append(GlyphQuad(
                            corners: corners2, uv: uv, color: spec.color, entityIndex: entityIndex))
                    }
                }
                penCanon += s.advanceCanon
            }

            maskMinX = min(maskMinX, offsetX)
            maskMaxX = max(maskMaxX, offsetX + lineWidthWorld)
            maskMinY = min(maskMinY, offsetY)
            maskMaxY = max(maskMaxY, offsetY + lineHeightActual)

            // Underlines replicate the sprite-path geometry exactly.
            let ranges = CADTextFormatter.underlineRanges(for: line) { value in
                measure(value)
            }
            let underlineOffsetPx = max(1.0, min(base.capHeightPx, -base.descentPx))
            let underlineY = offsetY + (base.ascentPx * lineScale + underlineOffsetPx) * wppEff
            for range in ranges {
                let x1 = offsetX + range.x * horizontalWpp
                let x2 = offsetX + (range.x + range.width) * horizontalWpp
                let p1 = worldPoint(localX: x1, localY: underlineY)
                let p2 = worldPoint(localX: x2, localY: underlineY)
                underlineSegs.append((
                    SDL_FPoint(x: renderOrigin.localX(p1.x), y: renderOrigin.localY(p1.y)),
                    SDL_FPoint(x: renderOrigin.localX(p2.x), y: renderOrigin.localY(p2.y))))
            }
        }

        // Background mask, mirroring addCADTextSprites.
        var maskCorners: [SDL_FPoint]? = nil
        var maskColor: (UInt8, UInt8, UInt8, UInt8) = (0, 0, 0, 0)
        if let backgroundScale = spec.backgroundScale,
           let backgroundColor = spec.backgroundColor ?? (spec.backgroundUsesViewportColor ? viewportBackground : nil),
           backgroundScale >= 1.0,
           maskMinX.isFinite, maskMinY.isFinite, maskMaxX.isFinite, maskMaxY.isFinite {
            let margin = max(0.0, (backgroundScale - 1.0) * effectiveHeight * 0.5)
            let localCorners = [
                (maskMinX - margin, maskMinY - margin),
                (maskMaxX + margin, maskMinY - margin),
                (maskMaxX + margin, maskMaxY + margin),
                (maskMinX - margin, maskMaxY + margin),
            ]
            maskCorners = localCorners.map { corner in
                let point = worldPoint(localX: corner.0, localY: corner.1)
                return SDL_FPoint(x: renderOrigin.localX(point.x), y: renderOrigin.localY(point.y))
            }
            maskColor = backgroundColor
        }

        return .quads(GlyphLayoutResult(
            quads: quads,
            maskCorners: maskCorners,
            maskColor: maskColor,
            maskUsesViewportBackground: spec.backgroundUsesViewportColor,
            maskZ: spec.z - 0.02,
            underlineSegments: underlineSegs,
            underlineColor: spec.color,
            underlineZ: spec.z + 0.01,
            entityIndex: entityIndex,
            sortZ: spec.z))
    }

    /// Measure-only twin of `layoutGlyphQuads` for far-zoom solid blocks:
    /// same line breaking, fit rescale, line pitch, and alignment, but no
    /// rasterization or atlas packing — advances and ink extents come from
    /// TTF glyph metrics alone. Returns renderOrigin-local corners for one
    /// filled quad covering the laid-out lines (the same union the glyph
    /// path's mask box spans, without SDF spread margins), or nil when the
    /// glyph path would fall back (non-TTF file, missing font, complex
    /// script) so the caller keeps full sprite rendering.
    func solidTextCorners(
        spec: TextSpriteSpec,
        renderOrigin: CADRenderOrigin,
        minWorld: Double
    ) -> [SDL_FPoint]? {
        let lowerPath = spec.fontPath.lowercased()
        guard lowerPath.hasSuffix(".ttf") || lowerPath.hasSuffix(".otf") || lowerPath.hasSuffix(".ttc") else {
            return nil
        }
        guard let base = canonicalSDFFont(path: spec.fontPath) else { return nil }
        let wpp = spec.height / base.capHeightPx
        guard wpp.isFinite, wpp > 0 else { return nil }
        var horizontalWpp = wpp * max(spec.widthFactor, 1e-9)
        let maxWidthCanon = spec.maxWidth.map { $0 / horizontalWpp }
        let baseFont = base.sdfFont
        let basePath = spec.fontPath
        let measure: (String) -> Double = { [self] s in
            var total = 0.0
            for scalar in s.unicodeScalars {
                guard let m = self.canonicalMetrics(
                    font: baseFont, fontPath: basePath, codepoint: scalar.value)
                else { return 0 }
                total += Double(m.advance)
            }
            return total
        }
        let lines: [CADTextFormatter.Line]
        if let formatted = spec.formattedText {
            lines = CADTextFormatter.layout(
                formatted: formatted, defaultHeightMeasure: base.capHeightPx,
                maxWidth: maxWidthCanon, measure: measure)
        } else {
            lines = CADTextFormatter.layout(
                spec.text, maxWidth: maxWidthCanon, measure: measure)
        }
        guard !lines.isEmpty else { return nil }
        for line in lines {
            guard Self.supportsGlyphPath(line.text) else { return nil }
        }
        var lineWidthsCanon: [Double] = []
        lineWidthsCanon.reserveCapacity(lines.count)
        for line in lines {
            var w = 0.0
            var idx = line.glyphs.startIndex
            while idx < line.glyphs.endIndex {
                let scale = line.glyphs[idx].heightScale
                var end = line.glyphs.index(after: idx)
                while end < line.glyphs.endIndex, line.glyphs[end].heightScale == scale {
                    end = line.glyphs.index(after: end)
                }
                w += measure(line.glyphs[idx..<end].map(\.text).joined()) * scale
                idx = end
            }
            lineWidthsCanon.append(w)
        }
        var effectiveHeight = spec.height
        var wppEff = wpp
        if let fitWidth = spec.fitWidth, fitWidth > 0, (spec.alignH == 3 || spec.alignH == 5),
           lines.count == 1, let firstW = lineWidthsCanon.first, firstW > 0 {
            let naturalWorld = firstW * horizontalWpp
            if naturalWorld > 1e-12 {
                let k = fitWidth / naturalWorld
                horizontalWpp *= k
                if spec.alignH == 3 {
                    effectiveHeight *= k
                    wppEff *= k
                }
            }
        }
        let spacingFactor = max(spec.lineSpacingFactor, 0.01)
        let requestedLineHeight = effectiveHeight * (5.0 / 3.0) * spacingFactor
        let renderedLineHeight = base.lineHeightPx * wppEff
        let lineHeightWorld = spec.lineSpacingStyle == 2
            ? requestedLineHeight
            : max(requestedLineHeight, renderedLineHeight)

        // Per-line ink tops/bottoms in canonical px (true TTF ink box, no
        // SDF spread): baseline-relative, scaled per styled run.
        var lineTops: [Double] = []
        var lineBottoms: [Double] = []
        var lineMaxScales: [Double] = []
        for line in lines {
            var top = -Double.greatestFiniteMagnitude
            var bottom = Double.greatestFiniteMagnitude
            var maxScale = 0.0
            for run in styledRuns(for: line) where !run.text.isEmpty {
                maxScale = max(maxScale, run.scale)
                let runPath = (run.bold || run.italic)
                    ? styledFontPath(basePath: spec.fontPath, bold: run.bold, italic: run.italic)
                    : spec.fontPath
                guard let runInfo = canonicalSDFFont(path: runPath) else { return nil }
                let spread2 = Int((runInfo.spreadPx * 2.0).rounded())
                for scalar in run.text.unicodeScalars {
                    guard let m = canonicalInkMetrics(
                        font: runInfo.sdfFont, fontPath: runPath, codepoint: scalar.value)
                    else { return nil }
                    let plainMinY = min(m.maxY, m.minY + spread2)
                    top = max(top, Double(m.maxY) * run.scale)
                    bottom = min(bottom, Double(plainMinY) * run.scale)
                }
            }
            if top < bottom {
                top = 0.0
                bottom = 0.0
            }
            lineTops.append(top)
            lineBottoms.append(bottom)
            lineMaxScales.append(maxScale > 0 ? maxScale : 1.0)
        }
        let lastLineScale = lineMaxScales.last ?? 1.0
        let lastLineHeight = max(base.lineHeightPx * lastLineScale, 1.0) * wppEff
        let blockHeight = Double(max(lines.count, 1) - 1) * lineHeightWorld + lastLineHeight
        let baseY: Double
        if spec.alignH == 4 {
            baseY = -blockHeight * 0.5
        } else {
            switch spec.alignV {
            case 1: baseY = -blockHeight
            case 2, 4: baseY = -blockHeight * 0.5
            case 3: baseY = -(max(0.0, base.ascentPx - base.capHeightPx)) * wppEff
            default: baseY = -effectiveHeight
            }
        }
        var gMinX = Double.greatestFiniteMagnitude
        var gMinY = Double.greatestFiniteMagnitude
        var gMaxX = -Double.greatestFiniteMagnitude
        var gMaxY = -Double.greatestFiniteMagnitude
        for li in lines.indices {
            let lineWidthWorld = lineWidthsCanon[li] * horizontalWpp
            let offsetX = horizontalOffset(
                lineWidthWorld: lineWidthWorld,
                alignment: lines[li].alignment,
                maxWidth: spec.maxWidth,
                specAlignH: spec.alignH,
                specFitWidth: spec.fitWidth,
                leftIndentWorld: lines[li].leftIndent * horizontalWpp,
                rightIndentWorld: lines[li].rightIndent * horizontalWpp)
            let lineScale = lineMaxScales[li]
            let offsetY = baseY + Double(li) * lineHeightWorld
            let baselineLocalY = offsetY + base.ascentPx * lineScale * wppEff
            gMinX = min(gMinX, offsetX)
            gMaxX = max(gMaxX, offsetX + lineWidthWorld)
            if lineTops[li] > lineBottoms[li] {
                gMinY = min(gMinY, baselineLocalY - lineTops[li] * wppEff)
                gMaxY = max(gMaxY, baselineLocalY - lineBottoms[li] * wppEff)
            } else {
                gMinY = min(gMinY, offsetY)
                gMaxY = max(gMaxY, offsetY + base.lineHeightPx * lineScale * wppEff)
            }
        }
        guard gMinX.isFinite, gMinY.isFinite, gMaxX.isFinite, gMaxY.isFinite else { return nil }
        return TextLOD.solidCorners(
            bounds: (minX: gMinX, maxX: gMaxX, minY: gMinY, maxY: gMaxY),
            origin: Vector3(x: spec.x, y: spec.y, z: spec.z),
            rotation: spec.rotation,
            obliqueAngle: spec.obliqueAngle,
            minWorld: minWorld,
            renderOrigin: renderOrigin)
    }
}
