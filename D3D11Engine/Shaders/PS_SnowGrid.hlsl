//--------------------------------------------------------------------------------------
// Writes the lean 3D snow shell directly into the Deferred G-Buffer so CSM shadows,
// XeGTAO, Tiled PointLights, Footprints, SnowSparkle, Fog, HDR & Bloom work identically
// to surrounding shader-snow beyond 25.6 m.
//--------------------------------------------------------------------------------------
#include <DS_Defines.h>

struct PS_INPUT
{
    float3 vNormalVS    : TEXCOORD0;
    float  vLight       : TEXCOORD1;
    float4 vCurrClipPos : TEXCOORD2;
    float4 vPrevClipPos : TEXCOORD3;
    float4 vPosition    : SV_POSITION;
};

float2 CalculateSnowVelocity( float4 currClipPos, float4 prevClipPos )
{
    if ( currClipPos.w == 0.0f || prevClipPos.w == 0.0f )
        return float2( 0.0f, 0.0f );
    float2 currNDC = currClipPos.xy / currClipPos.w;
    float2 prevNDC = prevClipPos.xy / prevClipPos.w;
    float2 currUV = float2( currNDC.x * 0.5f + 0.5f, 1.0f - (currNDC.y * 0.5f + 0.5f) );
    float2 prevUV = float2( prevNDC.x * 0.5f + 0.5f, 1.0f - (prevNDC.y * 0.5f + 0.5f) );
    return prevUV - currUV;
}

DEFERRED_PS_OUTPUT PSMain( PS_INPUT Input ) : SV_TARGET
{
    DEFERRED_PS_OUTPUT output;
    // Cool compressed snow base keeps deep footprint troughs slightly darker than fresh surface powder.
    output.vDiffuse = float4( 0.58f, 0.62f, 0.68f, saturate( Input.vLight ) );
    output.vNrm = EncodeNormalGBuffer( normalize( Input.vNormalVS ) );
    output.vSI_SP = float4( 0.22f, 28.0f, 0.0f, 0.0f );
    output.vVelocity = CalculateSnowVelocity( Input.vCurrClipPos, Input.vPrevClipPos );
    output.vTransparencyAndCompositionMask = 0.0f;
    output.vReactiveMask = 0.0f;
    output.vNpcMask = 0.0f;
    return output;
}
