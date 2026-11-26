import XCTest
import SwiftSDL
import SwiftSDL_ttf

/// Step 3a spike: probe SDL3_ttf SDF glyph output headless (no GPU) to lock
/// the atlas design before writing it. Prints the findings; asserts only
/// structural invariants so the test doubles as a regression guard.
///
/// Questions answered here:
/// 1. Pixel format of TTF_GetGlyphImage with SDF on (R8-extractable?)
/// 2. Spread padding: SDF surface size vs TTF_GetGlyphMetrics extents
/// 3. Advance drift: hinted (layout-font style) vs unhinted (canonical SDF)
/// 4. SDF value sanity: 0 background, strong interior, soft edge band
final class SDFSpikeTests: XCTestCase {
    private func arialURL() throws -> URL {
        let thisFile = URL(fileURLWithPath: #filePath)
        let root = thisFile
            .deletingLastPathComponent() // ZephyrTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // EngineAsBuilt
        let url = root.appendingPathComponent("Fonts/arial.ttf")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: url.path),
            "missing test font: \(url.path)")
        return url
    }

    private func open(_ url: URL, size: Float, sdf: Bool, hintNone: Bool) -> OpaquePointer? {
        guard let font = url.path.withCString({ TTF_OpenFont($0, size) }) else { return nil }
        if sdf { TTF_SetFontSDF(font, true) }
        if hintNone { TTF_SetFontHinting(font, TTF_HintingFlags(rawValue: 3)) }
        return font
    }

    private struct GlyphInfo {
        var minX: Int32 = 0, maxX: Int32 = 0
        var minY: Int32 = 0, maxY: Int32 = 0
        var advance: Int32 = 0
    }

    private func metrics(_ font: OpaquePointer?, _ ch: UInt32) -> GlyphInfo? {
        var g = GlyphInfo()
        guard TTF_GetGlyphMetrics(
            font, ch, &g.minX, &g.maxX, &g.minY, &g.maxY, &g.advance)
        else { return nil }
        return g
    }

    /// Layout-agnostic channel scan: exactly one byte channel varies
    /// spatially on a glyph surface (coverage/alpha); RGB/constant channels
    /// do not. Returns per-offset (min, max, hasMid) for offsets 0..<bpp.
    private func scanChannels(_ surf: UnsafeMutablePointer<SDL_Surface>?) -> [(min: Int, max: Int, mid: Bool)] {
        guard let surf else { return [] }
        let w = Int(surf.pointee.w), h = Int(surf.pointee.h)
        let pitch = Int(surf.pointee.pitch)
        guard w > 0, h > 0, pitch > 0, let px = surf.pointee.pixels else { return [] }
        let bpp = pitch / w
        guard bpp >= 1, bpp <= 4 else { return [] }
        let bytes = px.bindMemory(to: UInt8.self, capacity: h * pitch)
        var out = [(min: Int, max: Int, mid: Bool)]()
        for off in 0..<bpp {
            var mn = 255, mx = 0, mid = false
            var y = 0
            while y < h {
                var x = 0
                while x < w {
                    let v = Int(bytes[y * pitch + x * bpp + off])
                    if v < mn { mn = v }
                    if v > mx { mx = v }
                    if v >= 64 && v <= 192 { mid = true }
                    x += 1
                }
                y += 1
            }
            out.append((mn, mx, mid))
        }
        return out
    }

    private func inkBBox(_ surf: UnsafeMutablePointer<SDL_Surface>?, bpp: Int, off: Int) -> (x: Int, y: Int, w: Int, h: Int)? {
        guard let surf else { return nil }
        let w = Int(surf.pointee.w), h = Int(surf.pointee.h)
        let pitch = Int(surf.pointee.pitch)
        guard let px = surf.pointee.pixels else { return nil }
        let bytes = px.bindMemory(to: UInt8.self, capacity: h * pitch)
        var x0 = w, y0 = h, x1 = -1, y1 = -1
        for y in 0..<h {
            for x in 0..<w {
                if bytes[y * pitch + x * bpp + off] > 128 {
                    if x < x0 { x0 = x }
                    if x > x1 { x1 = x }
                    if y < y0 { y0 = y }
                    if y > y1 { y1 = y }
                }
            }
        }
        guard x1 >= x0 else { return nil }
        return (x0, y0, x1 - x0 + 1, y1 - y0 + 1)
    }

    /// Decisive placement probe: where does the ink sit inside the SDF
    /// cell? Compares the >128 bbox of the SDF surface against the plain
    /// surface for 'H'. The offset between them is the cell-origin rule
    /// the packer must use.
    func testSDFInkPlacement() throws {
        XCTAssertTrue(TTF_Init())
        let url = try arialURL()
        guard let sdfFont = open(url, size: 64, sdf: true, hintNone: true),
              let plainFont = open(url, size: 64, sdf: false, hintNone: false)
        else { XCTFail("open fonts"); return }
        defer { TTF_CloseFont(sdfFont); TTF_CloseFont(plainFont) }
        var dummy = TTF_ImageType(rawValue: 0)
        guard let sdfSurf = TTF_GetGlyphImage(sdfFont, 72, &dummy),
              let plainSurf = TTF_GetGlyphImage(plainFont, 72, &dummy)
        else { XCTFail("glyph images"); return }
        defer { SDL_DestroySurface(sdfSurf); SDL_DestroySurface(plainSurf) }
        let sdfBox = inkBBox(sdfSurf, bpp: 4, off: 3)
        let plainBox = inkBBox(plainSurf, bpp: 4, off: 3)
        print("[SDFSpike] 'H' sdf surface \(sdfSurf.pointee.w)x\(sdfSurf.pointee.h) ink>128 bbox=\(sdfBox.map { "\($0.x),\($0.y) \($0.w)x\($0.h)" } ?? "none")")
        print("[SDFSpike] 'H' plain surface \(plainSurf.pointee.w)x\(plainSurf.pointee.h) ink>128 bbox=\(plainBox.map { "\($0.x),\($0.y) \($0.w)x\($0.h)" } ?? "none")")
        XCTAssertNotNil(sdfBox)
        XCTAssertNotNil(plainBox)
    }

    func testSDFGlyphProbe() throws {
        XCTAssertTrue(TTF_Init(), "TTF_Init failed: \(String(cString: SDL_GetError()))")
        let url = try arialURL()

        // Dedicated canonical SDF instance (plan: 64px, hinting off, SDF on)
        // vs a layout-style instance (64px, default hinting, SDF off).
        guard let sdfFont = open(url, size: 64, sdf: true, hintNone: true) else {
            XCTFail("open SDF font: \(String(cString: SDL_GetError()))")
            return
        }
        defer { TTF_CloseFont(sdfFont) }
        guard let plainFont = open(url, size: 64, sdf: false, hintNone: false) else {
            XCTFail("open plain font: \(String(cString: SDL_GetError()))")
            return
        }
        defer { TTF_CloseFont(plainFont) }
        XCTAssertTrue(TTF_GetFontSDF(sdfFont))
        XCTAssertFalse(TTF_GetFontSDF(plainFont))

        // TTF_ImageType order in SDL_ttf.h: INVALID=0, ALPHA=1, COLOR=2, SDF=3.
        for ch: UInt32 in [72, 65, 105] { // H, A, i
            let label = String(UnicodeScalar(ch)!)
            guard let sm = metrics(sdfFont, ch), let pm = metrics(plainFont, ch) else {
                XCTFail("metrics for '\(label)'")
                continue
            }
            var sdfType = TTF_ImageType(rawValue: 0)
            var plainType = TTF_ImageType(rawValue: 0)
            guard let sdfSurf = TTF_GetGlyphImage(sdfFont, ch, &sdfType) else {
                XCTFail("SDF image for '\(label)': \(String(cString: SDL_GetError()))")
                continue
            }
            defer { SDL_DestroySurface(sdfSurf) }
            guard let plainSurf = TTF_GetGlyphImage(plainFont, ch, &plainType) else {
                XCTFail("plain image for '\(label)'")
                continue
            }
            defer { SDL_DestroySurface(plainSurf) }

            let sdfW = Int(sdfSurf.pointee.w), sdfH = Int(sdfSurf.pointee.h)
            let plainW = Int(plainSurf.pointee.w), plainH = Int(plainSurf.pointee.h)
            let spreadX = sdfW - plainW, spreadY = sdfH - plainH
            print("""
                [SDFSpike] '\(label)' U+\(String(ch, radix: 16, uppercase: true)):
                  metrics adv sdf=\(sm.advance) plain=\(pm.advance) \
                sdfBox=(\(sm.minX)..<\(sm.maxX), \(sm.minY)..<\(sm.maxY)) \
                plainBox=(\(pm.minX)..<\(pm.maxX), \(pm.minY)..<\(pm.maxY))
                  plain: type=\(plainType.rawValue) \(plainW)x\(plainH) fmt=\(plainSurf.pointee.format.rawValue) pitch=\(plainSurf.pointee.pitch)
                  sdf:   type=\(sdfType.rawValue) \(sdfW)x\(sdfH) fmt=\(sdfSurf.pointee.format.rawValue) pitch=\(sdfSurf.pointee.pitch) spread=+\(spreadX)x+\(spreadY)
                """)

            // 1. SDF pixels arrive as a white+alpha surface (type ALPHA=1;
            // some builds report SDF=3): RGB channels are constant 255 and
            // the distance field lives in the last byte of each pixel.
            XCTAssertTrue(
                sdfType.rawValue == 1 || sdfType.rawValue == 3,
                "glyph '\(label)' image type")
            XCTAssertEqual(sdfSurf.pointee.pitch / max(sdfSurf.pointee.w, 1), 4)
            // 2. FreeType SDF expands outward by `spread` per side on both
            // axes; the delta must be positive and split evenly.
            XCTAssertGreaterThan(spreadX, 0, "glyph '\(label)' spread X")
            XCTAssertGreaterThan(spreadY, 0, "glyph '\(label)' spread Y")
            XCTAssertEqual(spreadX % 2, 0, "glyph '\(label)' even spread X")
            XCTAssertEqual(spreadY % 2, 0, "glyph '\(label)' even spread Y")
            XCTAssertEqual(spreadX, spreadY, "glyph '\(label)' uniform spread")

            // 3. Advance drift between unhinted-canonical and hinted-layout.
            let drift = abs(Int(sm.advance) - Int(pm.advance))
            print("  [SDFSpike] advance drift '\(label)': \(drift)px")
            XCTAssertLessThanOrEqual(drift, 2, "glyph '\(label)' advance drift")

            // 4. Value sanity: RGB channels constant 255 (validates the
            // white+alpha layout the R8 extractor relies on); the last byte
            // varies 0..interior with a soft mid band (distance field, not
            // a hard coverage mask).
            let channels = scanChannels(sdfSurf)
            XCTAssertEqual(channels.count, 4)
            for off in 0..<3 {
                XCTAssertEqual(channels[off].min, 255, "glyph '\(label)' RGB[\(off)] const")
                XCTAssertEqual(channels[off].max, 255, "glyph '\(label)' RGB[\(off)] const")
            }
            let alpha = channels[3]
            XCTAssertEqual(alpha.min, 0, "glyph '\(label)' SDF background")
            XCTAssertGreaterThanOrEqual(alpha.max, 128, "glyph '\(label)' SDF interior")
            XCTAssertTrue(alpha.mid, "glyph '\(label)' has soft edge band")
            print("  [SDFSpike] alpha: min=\(alpha.min) max=\(alpha.max)")
        }
    }
}
