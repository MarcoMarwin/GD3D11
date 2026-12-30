// Writes camera motion vectors for true reversed-Z sky pixels (Padding.x <= 0.5)
// or for depth-tested water surface pixels (Padding.x > 0.5).
// All other geometry velocity remains untouched via discard.
cbuffer SkyVelocityConstants : register(b0)
{
    float4x4 InvViewProj;
    float4x4 PrevViewProj;
    float2 JitterOffset;
    float2 Padding;
};

Texture2D TX_Depth : register(t0);
Texture2D TX_WaterCoverage : register(t1);

struct PS_INPUT
{
    float2 vTexcoord : TEXCOORD0;
    float3 vEyeRay   : TEXCOORD1;
    float4 vPosition : SV_POSITION;
};

float2 PSMain(PS_INPUT input) : SV_TARGET
{
    const int3 pixel = int3(int2(input.vPosition.xy), 0);
    const float depth = TX_Depth.Load(pixel).r;
    const bool isWaterPass = Padding.x > 0.5f;
    if (isWaterPass)
    {
        const float waterCoverage = TX_WaterCoverage.Load(pixel).r;
        if (waterCoverage <= 0.5f || depth <= 1e-7f)
            discard;
    }
    else if (depth > 1e-7f)
    {
        discard;
    }

    // FSR receives jitter separately; motion vectors therefore use unjittered UVs.
    const float2 currentUV = input.vTexcoord - JitterOffset;
    const float4 currentClip = float4(
        currentUV.x * 2.0f - 1.0f,
        (1.0f - currentUV.y) * 2.0f - 1.0f,
        isWaterPass ? depth : 0.0f,
        1.0f);

    // Sky uses reversed-Z infinite depth (w=0, rotation only); water uses exact surface
    // depth so both camera rotation and translation reproject onto the water surface
    // instead of stale seabed or sky velocity.
    const float4 worldPos = mul(currentClip, InvViewProj);
    if (isWaterPass && abs(worldPos.w) < 1e-7f)
        return float2(0.0f, 0.0f);
    const float4 previousClip = mul(worldPos, PrevViewProj);
    if (abs(previousClip.w) < 1e-7f)
        return float2(0.0f, 0.0f);

    const float2 previousNDC = previousClip.xy / previousClip.w;
    const float2 previousUV = float2(
        previousNDC.x * 0.5f + 0.5f,
        1.0f - (previousNDC.y * 0.5f + 0.5f));

    // Same convention as the geometry MRT: previous UV minus current UV.
    return previousUV - currentUV;
}