struct VSInput {
    float2 a : TEXCOORD0;
    float2 b : TEXCOORD1;
    float4 color : TEXCOORD2;
    float widthPx : TEXCOORD3;
    uint entityIndex : TEXCOORD4;
    uint flags : TEXCOORD5;
    uint vertexID : SV_VertexID;
};

struct VSOutput {
    float4 pos : SV_Position;
    float4 color : COLOR;
    nointerpolation uint entityIndex : TEXCOORD2;
};

cbuffer PickUniform : register(b0, space1) {
    float4x4 u_matrix;
    float4 viewportParams; // x = viewportW_px, y = viewportH_px, z = 0, w = widthScale
};

VSOutput main(VSInput input) {
    VSOutput output;

    float4 clipA = mul(u_matrix, float4(input.a, 0.0, 1.0));
    float4 clipB = mul(u_matrix, float4(input.b, 0.0, 1.0));

    float2 halfVP = max(viewportParams.xy * 0.5, float2(0.5, 0.5));
    float2 pxA = clipA.xy * halfVP;
    float2 pxB = clipB.xy * halfVP;

    float2 d = pxB - pxA;
    float len = length(d);
    float2 dir = (len > 1e-4) ? (d / len) : float2(1.0, 0.0);
    float2 n = float2(-dir.y, dir.x);

    float coreHalf = max(input.widthPx * viewportParams.w, 1.0) * 0.5;

    uint vi = input.vertexID;
    float t = (vi == 1u || vi == 4u || vi == 5u) ? 1.0 : 0.0;
    float s = (vi == 2u || vi == 3u || vi == 5u) ? 1.0 : -1.0;

    float2 along = lerp(pxA - dir * coreHalf, pxB + dir * coreHalf, t);
    float2 posPx = along + n * (coreHalf * s);

    output.pos = float4(posPx / halfVP, 0.0, 1.0);
    output.color = input.color;
    output.entityIndex = input.entityIndex;
    return output;
}
