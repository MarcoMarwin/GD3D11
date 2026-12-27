//--------------------------------------------------------------------------------------
// Height + baked light pixel shader for lean 3D snow shell (simple 1-tap alpha test).
//--------------------------------------------------------------------------------------
cbuffer SnowHeightPSCB : register( b0 )
{
    uint  SH_AlphaTest;
    uint3 SH_Pad;
};

Texture2D    TX_Texture0 : register( t0 );
SamplerState SS_Linear   : register( s0 );

struct PS_INPUT
{
    float3 vWorldPos : TEXCOORD0;
    float3 vNormal   : TEXCOORD1;
    float2 vTexcoord : TEXCOORD2;
    float  vLight    : TEXCOORD3;
    float4 vPosition : SV_POSITION;
};

float PSMain( PS_INPUT Input ) : SV_TARGET
{
    // Use the triangle face normal (flipped to vertex normals) so averaged wall/floor
    // normals in Gothic's world mesh never leak vertical walls into the height map.
    float3 faceN = cross( ddy( Input.vWorldPos ), ddx( Input.vWorldPos ) );
    faceN *= (dot( faceN, Input.vNormal ) < 0.0f) ? -1.0f : 1.0f;
    float faceLen = length( faceN );
    if ( faceLen <= 1e-6f || faceN.y < 0.22f * faceLen )
        discard;

    [branch]
    if ( SH_AlphaTest != 0u )
    {
        if ( TX_Texture0.Sample( SS_Linear, Input.vTexcoord ).a < 0.5f )
            discard;
    }

    return saturate( Input.vLight );
}
