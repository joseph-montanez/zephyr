import XCTest
import SwiftSDL
@testable import ZephyrCore

final class GPUShaderConventionTests: XCTestCase {
    private func shaderSource(_ name: String) throws -> String {
        let thisFile = URL(fileURLWithPath: #filePath)
        let testsDir = thisFile.deletingLastPathComponent()
        let root = testsDir.deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent("Shaders/\(name)")
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// Step 2: the uber-shader fragment must carry the analytical-AA
    /// branch on mode 2 with unconditionally computed derivatives, in both
    /// HLSL and MSL. ddx/fwidth inside a divergent branch is undefined on
    /// some backends, so the footprint computation must sit above the
    /// mode branch in each source.
    func testUnifiedAAModeBranch() throws {
        let fragHLSL = try shaderSource("cad_unified.frag.hlsl")
        XCTAssertTrue(fragHLSL.contains("input.mode == 2"))
        let ddxUse = fragHLSL.range(of: "ddx(input.uv.y)")
        let branchUse = fragHLSL.range(of: "input.mode == 2")
        XCTAssertNotNil(ddxUse)
        XCTAssertNotNil(branchUse)
        if let ddxUse, let branchUse {
            XCTAssertLessThan(ddxUse.lowerBound, branchUse.lowerBound)
        }
        let fragMSL = try shaderSource("cad_unified.frag.msl")
        XCTAssertTrue(fragMSL.contains("in_var_MODE == 2"))
        let fwidthUse = fragMSL.range(of: "fwidth(in.in_var_TEXCOORD1.y)")
        let mslBranch = fragMSL.range(of: "in_var_MODE == 2")
        XCTAssertNotNil(fwidthUse)
        XCTAssertNotNil(mslBranch)
        if let fwidthUse, let mslBranch {
            XCTAssertLessThan(fwidthUse.lowerBound, mslBranch.lowerBound)
        }
    }

    /// Step 3: the uber-fragment declares the SDF uniform in the
    /// fragment-uniform space (space3/[[buffer(0)]]) and the atlas sampler
    /// in the fragment-sampler space, samples the R8 `.r` channel, and
    /// branches mode 1 after the unconditional derivative work.
    func testUnifiedSDFResources() throws {
        let fragHLSL = try shaderSource("cad_unified.frag.hlsl")
        XCTAssertTrue(fragHLSL.contains("register(b0, space3)"))
        XCTAssertTrue(fragHLSL.contains("register(t0, space2)"))
        XCTAssertTrue(fragHLSL.contains("input.mode == 1"))
        let firstBranch = fragHLSL.range(of: "if (input.mode")
        XCTAssertNotNil(firstBranch)
        for needle in ["ddx(input.uv.x)", "t_atlas.Sample", ").r;"] {
            guard let use = fragHLSL.range(of: needle), let firstBranch else {
                XCTFail("missing \(needle)"); continue
            }
            XCTAssertLessThan(use.lowerBound, firstBranch.lowerBound, needle)
        }
        let fragMSL = try shaderSource("cad_unified.frag.msl")
        XCTAssertTrue(fragMSL.contains("[[buffer(0)]]"))
        XCTAssertTrue(fragMSL.contains("[[texture(0)]]"))
        XCTAssertTrue(fragMSL.contains("in_var_MODE == 1"))

        // Raster images ride the same 32-byte vertex with a dedicated
        // textured frag (slot-0 sampler, no uniform block).
        let texHLSL = try shaderSource("cad_unified_textured.frag.hlsl")
        XCTAssertTrue(texHLSL.contains("register(t0, space2)"))
        XCTAssertFalse(texHLSL.contains("space3"))
        let texMSL = try shaderSource("cad_unified_textured.frag.msl")
        XCTAssertTrue(texMSL.contains("[[texture(0)]]"))
        XCTAssertFalse(texMSL.contains("[[buffer(0)]]"))
        let firstMSLBranch = fragMSL.range(of: "if (in.in_var_MODE")
        XCTAssertNotNil(firstMSLBranch)
        for needle in ["dfdx(in.in_var_TEXCOORD1.x)", ".sample(", ").r;"] {
            guard let use = fragMSL.range(of: needle), let firstMSLBranch else {
                XCTFail("missing \(needle)"); continue
            }
            XCTAssertLessThan(use.lowerBound, firstMSLBranch.lowerBound, needle)
        }
    }

    /// Step 1: the unified vertex must not interpolate the integer mode/aux
    /// channels. A missing [[flat]] compiles on some Metal setups and then
    /// silently interpolates or fails validation.
    func testUnifiedModeIsFlat() throws {
        let vertHLSL = try shaderSource("cad_unified.vert.hlsl")
        XCTAssertTrue(vertHLSL.contains("nointerpolation uint mode"))
        let vertMSL = try shaderSource("cad_unified.vert.msl")
        XCTAssertTrue(vertMSL.contains("attribute(4)") && vertMSL.contains("flat"))
        let fragHLSL = try shaderSource("cad_unified.frag.hlsl")
        XCTAssertTrue(fragHLSL.contains("nointerpolation uint mode"))
        let fragMSL = try shaderSource("cad_unified.frag.msl")
        XCTAssertTrue(fragMSL.contains("flat"))
    }

    func testPlatformShaderConvention() {
        let convention = EngineRenderer.gpuShaderConvention()
        #if os(macOS) || os(iOS)
        XCTAssertEqual(convention.fileExt, ".msl")
        XCTAssertEqual(convention.format, UInt32(SDL_GPU_SHADERFORMAT_MSL))
        XCTAssertEqual(convention.entrypoint, "main0")
        #elseif os(Linux)
        XCTAssertEqual(convention.fileExt, ".spv")
        XCTAssertEqual(convention.format, UInt32(SDL_GPU_SHADERFORMAT_SPIRV))
        XCTAssertEqual(convention.entrypoint, "main")
        #else
        XCTAssertEqual(convention.fileExt, ".dxil")
        XCTAssertEqual(convention.format, UInt32(SDL_GPU_SHADERFORMAT_DXIL))
        XCTAssertEqual(convention.entrypoint, "main")
        #endif
    }
}
