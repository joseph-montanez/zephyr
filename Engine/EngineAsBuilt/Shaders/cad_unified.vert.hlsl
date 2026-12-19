struct VSInput {
    float2 pos : TEXCOORD0;
    float2 uv : TEXCOORD1;
    float4 color : TEXCOORD2;
    uint entityIndex : TEXCOORD3;
    nointerpolation uint mode : TEXCOORD4;
    nointerpolation uint aux : TEXCOORD5;
};

struct VSOutput {
    float4 pos : SV_Position;
    float4 color : COLOR;
    float2 uv : TEXCOORD1;
    nointerpolation uint mode : TEXCOORD2;
};

// SDL3 D3D12: vertex-stage uniform buffers MUST be in space1.
cbuffer CameraUniform : register(b0, space1) {
    float4x4 u_matrix;
    uint hiddenHandleCount;
    uint3 hiddenPadding;
    uint4 hiddenHandles[4]; // 16 hidden entities max
    float4 viewportParams;  // x = viewportW_px, y = viewportH_px, z = aaEnabled, w = widthScale
};

VSOutput main(VSInput input) {
    VSOutput output;

    bool isHidden = false;
    for (uint i = 0; i < hiddenHandleCount; ++i) {
        if (input.entityIndex == hiddenHandles[i / 4][i % 4]) {
            isHidden = true;
            break;
        }
    }

    if (isHidden) {
        output.pos = float4(2.0, 2.0, 2.0, 1.0); // Outside clip space
    } else {
        output.pos = mul(u_matrix, float4(input.pos, 0.0, 1.0));
    }
    output.color = input.color;
    output.uv = input.uv;
    output.mode = input.mode;
    return output;
}
