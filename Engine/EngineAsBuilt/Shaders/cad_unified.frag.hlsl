struct PSInput {
    float4 pos : SV_Position;
    float4 color : COLOR;
    float2 uv : TEXCOORD1;
    nointerpolation uint mode : TEXCOORD2;
};

// SDL3 D3D12: fragment-stage uniform buffers MUST be in space3.
cbuffer SdfUniform : register(b0, space3) {
    float atlasSize;
    float sdfSpreadPx;
    float glyphFadeMinScale;
    float glyphFadeMaxScale;
};

// SDL3 D3D12: pixel-stage sampled textures and samplers MUST be in space2.
Texture2D t_atlas : register(t0, space2);
SamplerState s_atlas : register(s0, space2);

float4 main(PSInput input) : SV_Target {
    float4 color = input.color;

    // ALL derivative and sampling work is unconditional: ddx/ddy and
    // implicit-derivative Sample() inside a divergent branch are undefined
    // on some backends (notably at batch edges where neighboring pixels
    // take different modes). Modes below only select among these values.
    // Same AA formula as cad_aa.frag.
    float pixelFootprint = max(abs(ddx(input.uv.y)) + abs(ddy(input.uv.y)), 0.0001);
    float edgeAA = saturate(
        (input.uv.x + 0.5 * pixelFootprint - abs(input.uv.y)) / pixelFootprint);
    float2 uvDeriv = float2(
        length(float2(ddx(input.uv.x), ddy(input.uv.x))),
        length(float2(ddx(input.uv.y), ddy(input.uv.y))));
    float screenPxPerTexel = 1.0 / max(max(uvDeriv.x, uvDeriv.y) * atlasSize, 1e-5);
    float smoothing = clamp(0.5 / max(screenPxPerTexel * sdfSpreadPx, 0.5), 0.01, 0.45);
    float sdfDist = t_atlas.Sample(s_atlas, input.uv).r;

    if (input.mode == 2) {
        // uv = (coreHalfPixels, signedDistancePixels) baked by the
        // tessellator; zero-core guard mirrors cad_aa.frag.
        float aa = (input.uv.x > 0.0) ? edgeAA : 1.0;
        return float4(color.rgb, color.a * aa);
    }

    if (input.mode == 1) {
        // SDF glyphs from the unified R8 atlas (value in .r). Smoothing
        // derives from the uv derivatives so it stays smooth across
        // rotations, oblique shear, and stretched Fit text, and clamps
        // gracefully at extreme zoom-out.
        float zoomFade = (glyphFadeMaxScale > glyphFadeMinScale)
            ? saturate((screenPxPerTexel - glyphFadeMinScale) / (glyphFadeMaxScale - glyphFadeMinScale))
            : 1.0;
        float alpha = smoothstep(0.5 - smoothing, 0.5 + smoothing, sdfDist) * zoomFade;
        return float4(color.rgb, color.a * alpha);
    }
    // Mode 0 (solid) falls through here.
    return color;
}
