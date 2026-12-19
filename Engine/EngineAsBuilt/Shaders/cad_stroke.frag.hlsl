struct PSInput {
    float4 pos : SV_Position;
    float4 color : COLOR;
    float2 aaCoord : TEXCOORD1;
    nointerpolation uint aaEnabled : TEXCOORD2;
};

float4 main(PSInput input) : SV_Target {
    // Unconditional derivative work avoids undefined behavior across quad boundaries.
    float pixelFootprint = max(abs(ddx(input.aaCoord.y)) + abs(ddy(input.aaCoord.y)), 0.0001);
    float edgeAA = saturate((input.aaCoord.x + 0.5 * pixelFootprint - abs(input.aaCoord.y)) / pixelFootprint);

    if (input.aaEnabled != 0u) {
        return float4(input.color.rgb, input.color.a * edgeAA);
    }
    return input.color;
}
