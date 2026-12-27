//--------------------------------------------------------------------------------------
// Lean frustum-culled 3D snow shell vertex shader (reads vertex records from CS_SnowField).
//--------------------------------------------------------------------------------------
#include "Globals_VS_ExConstants.h"

cbuffer Matrices_PerFrame : register( b0 )
{
    VS_ExConstantBuffer_PerFrame frame;
};

ByteAddressBuffer TX_SnowGrid : register( t0 );

#define SNOW_GRID_N      64u
#define SNOW_GRID_VN     65u
#define SNOW_GRID_STRIDE 32u

uint RecordOffset( uint level, uint2 vi )
{
    return ((level * SNOW_GRID_VN + vi.y) * SNOW_GRID_VN + vi.x) * SNOW_GRID_STRIDE;
}

struct VS_OUTPUT
{
    float3 vNormalVS    : TEXCOORD0;
    float  vLight       : TEXCOORD1;
    float4 vCurrClipPos : TEXCOORD2;
    float4 vPrevClipPos : TEXCOORD3;
    float4 vPosition    : SV_POSITION;
};

VS_OUTPUT VSMain( uint vid : SV_VertexID )
{
    static const uint2 kCorner[6] = {
        uint2( 0, 0 ), uint2( 0, 1 ), uint2( 1, 0 ),
        uint2( 1, 0 ), uint2( 0, 1 ), uint2( 1, 1 )
    };

    uint perLevel = SNOW_GRID_N * SNOW_GRID_N * 6u;
    uint level = vid / perLevel;
    uint q = (vid % perLevel) / 6u;
    uint2 qi = uint2( q % SNOW_GRID_N, q / SNOW_GRID_N );
    uint cornerIdx = vid % 6u;

    uint selfOff = RecordOffset( level, qi + kCorner[cornerIdx] );
    float4 r0 = asfloat( TX_SnowGrid.Load4( selfOff ) );
    float4 r1 = asfloat( TX_SnowGrid.Load4( selfOff + 16u ) );

    float cell = 20.0f * (float)(1u << level);
    float stepMax = max( 30.0f, 1.8f * cell );
    bool keep = (r0.w >= 0.0f);
    float maxDepth = 0.0f;
    float minY = 1.0e9f;
    float maxY = -1.0e9f;

    float2 qMin = 0.0f;
    int outsideNegX = 0, outsidePosX = 0, outsideNegY = 0, outsidePosY = 0, behindCam = 0;

    [unroll]
    for ( uint j = 0; j < 4; ++j )
    {
        uint off = RecordOffset( level, qi + uint2( j & 1u, j >> 1 ) );
        float4 c0 = asfloat( TX_SnowGrid.Load4( off ) );
        if ( j == 0u ) qMin = c0.xz;
        keep = keep && (c0.w >= 0.0f);
        maxDepth = max( maxDepth, c0.w );
        minY = min( minY, c0.y );
        maxY = max( maxY, c0.y );

        float4 clip = mul( float4( c0.xyz, 1.0f ), frame.M_ViewProj );
        outsideNegX += (clip.x < -clip.w) ? 1 : 0;
        outsidePosX += (clip.x >  clip.w) ? 1 : 0;
        outsideNegY += (clip.y < -clip.w) ? 1 : 0;
        outsidePosY += (clip.y >  clip.w) ? 1 : 0;
        behindCam   += (clip.w <= 0.0f)   ? 1 : 0;
    }

    // Frustum-cull entire offscreen quads on the GPU (major savings vs. Kirides' 360-degree grid).
    if ( outsideNegX == 4 || outsidePosX == 4 || outsideNegY == 4 || outsidePosY == 4 || behindCam == 4 )
        keep = false;
    if ( (maxY - minY) > stepMax || maxDepth <= 0.35f )
        keep = false;

    // Outer ring drops quads already covered by the finer inner ring.
    if ( level > 0u )
    {
        float2 innerMin = asfloat( TX_SnowGrid.Load4( RecordOffset( 0u, uint2( 0u, 0u ) ) ) ).xz;
        float2 innerMax = asfloat( TX_SnowGrid.Load4( RecordOffset( 0u, uint2( SNOW_GRID_N, SNOW_GRID_N ) ) ) ).xz;
        if ( all( qMin >= innerMin - 0.1f ) && all( qMin + cell <= innerMax + 0.1f ) )
            keep = false;
    }

    VS_OUTPUT o;
    float nan = asfloat( 0x7fc00000u );
    o.vNormalVS = normalize( mul( float4( r1.xyz, 0.0f ), frame.M_View ).xyz );
    o.vLight = r1.w;
    o.vCurrClipPos = mul( float4( r0.xyz, 1.0f ), frame.M_ViewProj );
    o.vPrevClipPos = mul( float4( r0.xyz, 1.0f ), frame.M_PrevViewProj );
    o.vPosition = keep ? o.vCurrClipPos : nan.xxxx;
    return o;
}
