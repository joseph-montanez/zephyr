import XCTest
@testable import ZephyrCore
import SwiftSDL
import SwiftSDL_ttf

/// Durable orientation facts behind the SDF glyph path (regression:
/// Vivienda DWG title text rendered upside down). The tessellator pairs
/// the atlas cell's first rows (v == uv.y) with the glyph quad's min-Y
/// edge because (a) SDL_ttf SDF surfaces are top-down in memory — pinned
/// here — and (b) the app world is Y-down, so the min-Y edge renders at
/// the screen top (see testGlyphCellTopPairsWithMinYEdge).
@MainActor
final class GlyphOrientationTests: XCTestCase {
    private func arialPath() -> String {
        let thisFile = URL(fileURLWithPath: #filePath)
        let root = thisFile
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return root.appendingPathComponent("Fonts/arial.ttf").path
    }

    /// Ink span (maxX-minX+1, alpha>128) for each row of a glyph surface,
    /// plus the mean span of the first and last ink thirds in surface row
    /// order. For 'A' in a top-down surface: first-third < last-third.
    private func rowProfile(font: OpaquePointer, codepoint: UInt32) -> (firstThird: Double, lastThird: Double)? {
        var imgType = TTF_ImageType(rawValue: 0)
        guard let surf = TTF_GetGlyphImage(font, codepoint, &imgType) else { return nil }
        defer { SDL_DestroySurface(surf) }
        let w = Int(surf.pointee.w), h = Int(surf.pointee.h)
        let pitch = Int(surf.pointee.pitch)
        guard w > 0, h > 0, let raw = surf.pointee.pixels else { return nil }
        let px = raw.bindMemory(to: UInt8.self, capacity: h * pitch)
        let bpp = max(pitch / w, 1)
        var spans: [Int] = []
        for y in 0..<h {
            var minX = w, maxX = -1
            for x in 0..<w {
                let a: UInt8 = bpp >= 4 ? px[y * pitch + x * 4 + 3] : px[y * pitch + x * bpp]
                if a > 128 { minX = min(minX, x); maxX = max(maxX, x) }
            }
            spans.append(maxX >= minX ? maxX - minX + 1 : 0)
        }
        let ink = spans.filter { $0 > 0 }
        guard ink.count >= 6 else { return nil }
        let third = ink.count / 3
        let first = ink.prefix(third).map(Double.init).reduce(0, +) / Double(third)
        let last = ink.suffix(third).map(Double.init).reduce(0, +) / Double(third)
        return (first, last)
    }

    /// 'A' has a narrow apex and a wide base, so a top-down surface
    /// (row 0 = ink top) has first-third span < last-third span. The SDF
    /// surface must agree with the plain surface; if an SDL_ttf/FreeType
    /// upgrade ever flips SDF rows, glyph extraction in GlyphLayout must
    /// flip with it.
    func testSDFSurfaceRowOrderIsTopDown() {
        XCTAssertTrue(TTF_Init())
        let path = arialPath()
        guard let plain = path.withCString({ TTF_OpenFont($0, 64) }) else {
            XCTFail("open plain font at \(path)"); return
        }
        defer { TTF_CloseFont(plain) }
        guard let sdf = path.withCString({ TTF_OpenFont($0, 64) }) else {
            XCTFail("open sdf font"); return
        }
        defer { TTF_CloseFont(sdf) }
        TTF_SetFontSDF(sdf, true)
        TTF_SetFontHinting(sdf, TTF_HintingFlags(rawValue: 3))

        guard let p = rowProfile(font: plain, codepoint: 65) else { XCTFail("plain profile"); return }
        guard let s = rowProfile(font: sdf, codepoint: 65) else { XCTFail("sdf profile"); return }
        XCTAssertLessThan(p.firstThird, p.lastThird, "plain surface unexpectedly not top-down")
        XCTAssertLessThan(s.firstThird, s.lastThird, "SDF surface row order differs from plain (bottom-up?)")
    }
}
