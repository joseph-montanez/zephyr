struct PSInput {
    float4 pos : SV_Position;
    float4 color : COLOR;
    float2 uv : TEXCOORD1;
    nointerpolation uint mode : TEXCOORD2;
};

// SDL3 D3D12: pixel-stage sampled textures and samplers MUST be in space2.
Texture2D t_image : register(t0, space2);
SamplerState s_image : register(s0, space2);

// Raster images and PDF underlays on the unified 32-byte vertex layout.
// The image is bound per batch at slot 0; the vertex color tints it.
float4 main(PSInput input) : SV_Target {
    return input.color * t_image.Sample(s_image, input.uv);
}
