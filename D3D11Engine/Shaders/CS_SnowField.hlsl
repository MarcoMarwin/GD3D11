//--------------------------------------------------------------------------------------
// Lean, realistic 3D snow shell compute passes (4 passes: Raw, BlurX, BlurY, Grid).
// Covers 25.6 m x 25.6 m around camera at 10 cm texels (256x256 field, 512x512 height map).
// Scales smoothly with AC_SnowAccumulation (0 -> ~8.5 cm -> 0), melts around campfires
// (SF_Heat[8]), protects roofs/trees (TX_RainMap), excludes water (TX_WaterMap), and
// stamps real 3D footprint troughs & displaced rims directly from TX_Prints.
//--------------------------------------------------------------------------------------
#define SNOW_FIELD_N        256u
#define SNOW_HEIGHT_N       512u
#define SNOW_FIELD_SIZE     2560.0f
#define SNOW_FIELD_TEXEL    (SNOW_FIELD_SIZE / SNOW_FIELD_N)
#define SNOW_HEIGHT_TEXEL   (SNOW_FIELD_SIZE / SNOW_HEIGHT_N)
#define SNOW_FIELD_STEP     22.0f
#define SNOW_DROP_THRESHOLD 18.0f
#define SNOW_ROUND_DIST     30.0f
#define SNOW_RISE_DIST      20.0f
#define SNOW_MAX_SLOPE      4.5f
#define SNOW_HEAT_MAX       8
#define SNOW_GRID_LEVELS    2u
#define SNOW_GRID_N         64u
#define SNOW_GRID_VN        65u
#define SNOW_GRID_CELL0     20.0f
#define SNOW_GRID_RECORDS   (SNOW_GRID_LEVELS * SNOW_GRID_VN * SNOW_GRID_VN)
#define SNOW_GRID_STRIDE    32u
#define SNOW_GRID_SINK      1.4f

cbuffer SnowFieldCB : register( b0 )
{
    float3   SF_CamPos;
    float    SF_ShellDepth;          // current height in cm (e.g. 0..8.5 cm)
    float2   SF_FieldOrigin;         // min (x, z) of the 25.6 m field
    float    SF_HeightTop;           // Y coordinate at depth 0
    float    SF_HeightRange;         // Y span down to depth 1
    matrix   SF_RainViewProj;        // ProjectionReplacement * ViewReplacement
    float    SF_PrintEnabled;        // > 0.5 when TX_Prints bound
    float3   SF_PrintPad;
    float3   SF_PrintOriginAndSize;  // AC_FootprintTrackOriginAndSize
    float    SF_WaterValid;          // > 0.5 when TX_WaterMap bound
    float4   SF_WaterMapping;        // xy = minXZ, zw = invSize
    float4   SF_Heat[SNOW_HEAT_MAX]; // xyz = flame pos, w = radius (0 = unused)
};

Texture2D<float>       TX_Heights  : register( t0 );
Texture2D<float>       TX_Light    : register( t1 );
Texture2D<float>       TX_RainMap  : register( t2 );
Texture2D<float>       TX_WaterMap : register( t3 );
Texture2D<float2>      TX_Field2   : register( t4 );
Texture2D<float4>      TX_Snow     : register( t5 );
Texture2D<float4>      TX_Prints   : register( t6 );
SamplerState           SS_Linear   : register( s0 );
SamplerComparisonState SS_Comp     : register( s1 );

float2 SF_Hash22( float2 p )
{
    float3 p3 = frac( float3( p.xyx ) * float3( 0.1031f, 0.1030f, 0.0973f ) );
    p3 += dot( p3, p3.yzx + 33.33f );
    return frac( (p3.xx + p3.yz) * p3.zy ) * 2.0f - 1.0f;
}

float SF_ValueNoise( float2 p )
{
    // 2D Simplex Noise matching PointLightShadows.h so 3D mounds align with shader drift shading.
    const float K1 = 0.366025404f;
    const float K2 = 0.211324865f;
    float2 i = floor( p + (p.x + p.y) * K1 );
    float2 a = p - i + (i.x + i.y) * K2;
    float m = step( a.y, a.x );
    float2 o = float2( m, 1.0f - m );
    float2 b = a - o + K2;
    float2 c = a - 1.0f + 2.0f * K2;
    float3 h = max( 0.5f - float3( dot( a, a ), dot( b, b ), dot( c, c ) ), 0.0f );
    float3 h2 = h * h;
    float3 h4 = h2 * h2;
    float3 n = h4 * float3(
        dot( a, SF_Hash22( i ) ),
        dot( b, SF_Hash22( i + o ) ),
        dot( c, SF_Hash22( i + 1.0f ) ) );
    return saturate( dot( n, float3( 70.0f, 70.0f, 70.0f ) ) * 0.5f + 0.5f );
}

float SF_HeightAt( int2 t )
{
    float d = TX_Heights.Load( int3( clamp( t, int2( 0, 0 ), int2( (int)SNOW_HEIGHT_N - 1, (int)SNOW_HEIGHT_N - 1 ) ), 0 ) );
    return (d >= 1.0f) ? -1.0e9f : (SF_HeightTop - d * SF_HeightRange);
}

float2 SF_FieldTexelXZ( uint2 t )
{
    return float2(
        SF_FieldOrigin.x + (t.x + 0.5f) * SNOW_FIELD_TEXEL,
        SF_FieldOrigin.y + SNOW_FIELD_SIZE - (t.y + 0.5f) * SNOW_FIELD_TEXEL );
}

float SF_SampleRainExposure( float3 wpos )
{
    float4 clip = mul( float4( wpos, 1.0f ), SF_RainViewProj );
    if ( abs( clip.w ) <= 1e-5f )
        return 1.0f;
    clip.xyz /= clip.www;
    float2 uv = clip.xy * float2( 0.5f, -0.5f ) + float2( 0.5f, 0.5f );
    if ( any( uv < 0.01f ) || any( uv > 0.99f ) || clip.z < 0.0f || clip.z > 1.0f )
        return 1.0f;

    float sx = length( float3( SF_RainViewProj._11, SF_RainViewProj._21, SF_RainViewProj._31 ) );
    float sy = length( float3( SF_RainViewProj._12, SF_RainViewProj._22, SF_RainViewProj._32 ) );
    float sz = length( float3( SF_RainViewProj._13, SF_RainViewProj._23, SF_RainViewProj._33 ) );
    float zRef = clip.z - (0.00018f + 95.0f * sz);
    float2 off = float2( sx, sy ) * 24.0f;
    float sum = TX_RainMap.SampleCmpLevelZero( SS_Comp, saturate( uv ), zRef ) * 1.4f;
    sum += TX_RainMap.SampleCmpLevelZero( SS_Comp, saturate( uv + float2(  off.x,  off.y ) ), zRef );
    sum += TX_RainMap.SampleCmpLevelZero( SS_Comp, saturate( uv + float2( -off.x,  off.y ) ), zRef );
    sum += TX_RainMap.SampleCmpLevelZero( SS_Comp, saturate( uv + float2(  off.x, -off.y ) ), zRef );
    sum += TX_RainMap.SampleCmpLevelZero( SS_Comp, saturate( uv + float2( -off.x, -off.y ) ), zRef );
    return saturate( sum / 5.4f );
}

float SF_SampleHeatMelt( float3 wpos )
{
    float melt = 0.0f;
    [unroll]
    for ( int i = 0; i < SNOW_HEAT_MAX; ++i )
    {
        float radius = SF_Heat[i].w;
        if ( radius > 0.0f )
        {
            float3 d = wpos - SF_Heat[i].xyz;
            float maxR = radius * 1.35f;
            if ( abs( d.x ) <= maxR && abs( d.z ) <= maxR && abs( d.y ) <= maxR * 2.0f )
            {
                d.y *= 0.5f;
                float r = length( d ) / radius + (SF_ValueNoise( wpos.xz * (1.0f / 60.0f) + i * 7.3f ) - 0.5f) * 0.22f;
                melt = max( melt, 1.0f - smoothstep( 0.45f, 1.0f, r ) );
            }
        }
    }
    return melt;
}

float SF_SampleWaterFactor( float3 wpos )
{
    if ( SF_WaterValid < 0.5f || SF_WaterMapping.z <= 0.0f || SF_WaterMapping.w <= 0.0f )
        return 1.0f;
    float2 uv = (wpos.xz - SF_WaterMapping.xy) * SF_WaterMapping.zw;
    if ( any( uv < 0.0f ) || any( uv >= 1.0f ) )
        return 1.0f;
    uint w = 1, h = 1;
    TX_WaterMap.GetDimensions( w, h );
    int2 t = clamp( int2( uv * float2( w, h ) ), int2( 0, 0 ), int2( (int)w - 1, (int)h - 1 ) );
    float wy = TX_WaterMap.Load( int3( t, 0 ) ).r;
    if ( wy <= -1.0e8f )
        return 1.0f;
    return smoothstep( 4.0f, 28.0f, wpos.y - wy );
}

#if CS_SNOW_RAW
RWTexture2D<float2> OutField : register( u0 );

static const int2 kDirs[8] = {
    int2( -1, -1 ), int2( 0, -1 ), int2( 1, -1 ), int2( -1, 0 ),
    int2(  1,  0 ), int2( -1,  1 ), int2( 0,  1 ), int2(  1, 1 )
};

[numthreads( 8, 8, 1 )]
void CSMain( uint3 id : SV_DispatchThreadID )
{
    if ( id.x >= SNOW_FIELD_N || id.y >= SNOW_FIELD_N )
        return;

    int2 h0 = int2( id.xy * 2u );
    float a = SF_HeightAt( h0 );
    float b = SF_HeightAt( h0 + int2( 1, 0 ) );
    float c = SF_HeightAt( h0 + int2( 0, 1 ) );
    float d = SF_HeightAt( h0 + int2( 1, 1 ) );
    float hMax = max( max( a, b ), max( c, d ) );
    float hMin = min( min( a, b ), min( c, d ) );
    if ( hMin < -1.0e8f || (hMax - hMin) > SNOW_FIELD_STEP )
    {
        OutField[id.xy] = float2( 0.0f, -1.0e9f );
        return;
    }

    float y = (a + b + c + d) * 0.25f;
    float2 xz = SF_FieldTexelXZ( id.xy );
    float3 wpos = float3( xz.x, y, xz.y );

    float gx = SF_HeightAt( h0 + int2( 3, 0 ) ) - SF_HeightAt( h0 + int2( -2, 0 ) );
    float gz = SF_HeightAt( h0 + int2( 0, -2 ) ) - SF_HeightAt( h0 + int2( 0, 3 ) );
    float2 slope = float2(
        abs( gx ) < SNOW_FIELD_STEP * 2.0f ? gx : 0.0f,
        abs( gz ) < SNOW_FIELD_STEP * 2.0f ? gz : 0.0f ) / (5.0f * SNOW_HEIGHT_TEXEL);
    float ny = rsqrt( dot( slope, slope ) + 1.0f );

    float reach = SF_SampleRainExposure( wpos );
    float heat = SF_SampleHeatMelt( wpos );
    float water = SF_SampleWaterFactor( wpos );
    float slopeMask = smoothstep( 0.35f, 0.78f, ny );
    float mask = reach * (1.0f - heat) * water * slopeMask;
    if ( mask <= 0.02f )
    {
        OutField[id.xy] = float2( 0.0f, y );
        return;
    }

    // Round down cleanly toward drops (eaves/stairs/cliffs) and rises (walls/posts/trees).
    float dropDist = SNOW_ROUND_DIST;
    float riseDist = SNOW_RISE_DIST;
    [unroll]
    for ( int s = 1; s <= 2; ++s )
    {
        float dist = (s == 1) ? 14.0f : 28.0f;
        int k = (int)round( dist / SNOW_HEIGHT_TEXEL );
        [unroll]
        for ( int dir = 0; dir < 8; ++dir )
        {
            float2 off = float2( kDirs[dir].x, -kDirs[dir].y ) * (k * SNOW_HEIGHT_TEXEL);
            float dh = SF_HeightAt( h0 + kDirs[dir] * k ) - (y + dot( slope, off ));
            if ( dh < -SNOW_DROP_THRESHOLD ) dropDist = min( dropDist, dist );
            if ( dh >  SNOW_DROP_THRESHOLD ) riseDist = min( riseDist, dist );
        }
    }
    float rounded = smoothstep( 0.0f, SNOW_ROUND_DIST, dropDist ) * smoothstep( 0.0f, SNOW_RISE_DIST, riseDist );

    // Match thin-blanket wind drifts (0.018 + 0.055) so 3D shell bumps harmonize with shader normals.
    float drift = 0.65f * SF_ValueNoise( xz * 0.018f ) + 0.35f * SF_ValueNoise( xz * 0.055f + 13.7f );
    float depth = SF_ShellDepth * mask * rounded * lerp( 0.72f, 1.18f, drift );
    OutField[id.xy] = float2( depth, y );
}

#elif CS_SNOW_BLUR_X || CS_SNOW_BLUR_Y
#if CS_SNOW_BLUR_X
RWTexture2D<float2> OutField : register( u0 );
#else
RWTexture2D<float4> OutSnow  : register( u0 );
#endif

static const float kBlur[5] = { 0.0625f, 0.25f, 0.375f, 0.25f, 0.0625f };

float2 FilterPass( int2 t, int2 dir )
{
    float2 center = TX_Field2.Load( int3( t, 0 ) );
    if ( center.y < -1.0e8f )
        return center;

    float dSum = 0.0f;
    float wSum = 0.0f;
    float cap = center.x;
    [unroll]
    for ( int i = -2; i <= 2; ++i )
    {
        int2 nt = clamp( t + dir * i, int2( 0, 0 ), int2( (int)SNOW_FIELD_N - 1, (int)SNOW_FIELD_N - 1 ) );
        float2 v = TX_Field2.Load( int3( nt, 0 ) );
        if ( v.y < -1.0e8f || abs( v.y - center.y ) > SNOW_FIELD_STEP * 1.4f )
        {
            cap = min( cap, abs( (float)i ) * SNOW_MAX_SLOPE );
            continue;
        }
        float w = kBlur[i + 2];
        dSum += v.x * w;
        wSum += w;
        cap = min( cap, v.x + abs( (float)i ) * SNOW_MAX_SLOPE );
    }
    float outD = (wSum > 0.0f) ? min( dSum / wSum, cap ) : 0.0f;
    return float2( max( outD, 0.0f ), center.y );
}

[numthreads( 8, 8, 1 )]
void CSMain( uint3 id : SV_DispatchThreadID )
{
    if ( id.x >= SNOW_FIELD_N || id.y >= SNOW_FIELD_N )
        return;

#if CS_SNOW_BLUR_X
    OutField[id.xy] = FilterPass( int2( id.xy ), int2( 1, 0 ) );
#else
    float2 res = FilterPass( int2( id.xy ), int2( 0, 1 ) );
    if ( res.y < -1.0e8f )
    {
        OutSnow[id.xy] = float4( -1.0e9f, 0.0f, 0.5f, 0.0f );
        return;
    }
    int2 h0 = int2( id.xy * 2u );
    float light = 0.25f * (
        TX_Light.Load( int3( h0, 0 ) ) +
        TX_Light.Load( int3( h0 + int2( 1, 0 ), 0 ) ) +
        TX_Light.Load( int3( h0 + int2( 0, 1 ), 0 ) ) +
        TX_Light.Load( int3( h0 + int2( 1, 1 ), 0 ) ) );
    OutSnow[id.xy] = float4( res.y + res.x, res.x, light, 1.0f );
#endif
}

#elif CS_SNOW_GRID
RWByteAddressBuffer OutGrid : register( u0 );

float4 SF_SampleFieldBilinear( float2 xz )
{
    float2 u = float2(
        (xz.x - SF_FieldOrigin.x) / SNOW_FIELD_TEXEL - 0.5f,
        (SF_FieldOrigin.y + SNOW_FIELD_SIZE - xz.y) / SNOW_FIELD_TEXEL - 0.5f );
    int2 b = int2( floor( u ) );
    float2 f = frac( u );

    float wSum = 0.0f;
    float surf = 0.0f;
    float depth = 0.0f;
    float light = 0.0f;
    float lo = 1.0e9f;
    float hi = -1.0e9f;

    [unroll]
    for ( int oy = 0; oy <= 1; ++oy )
    {
        [unroll]
        for ( int ox = 0; ox <= 1; ++ox )
        {
            int2 i = b + int2( ox, oy );
            if ( any( i < 0 ) || any( i >= (int)SNOW_FIELD_N ) )
                continue;
            float4 v = TX_Snow.Load( int3( i, 0 ) );
            if ( v.x < -1.0e8f )
                continue;
            float w = (ox != 0 ? f.x : 1.0f - f.x) * (oy != 0 ? f.y : 1.0f - f.y);
            wSum += w;
            surf += v.x * w;
            depth += v.y * w;
            light += v.z * w;
            lo = min( lo, v.x );
            hi = max( hi, v.x );
        }
    }
    if ( wSum <= 0.001f || (hi - lo) > SNOW_FIELD_STEP * 1.4f )
        return float4( -1.0e9f, -1.0f, 0.5f, 0.0f );
    return float4( surf / wSum, depth / wSum, light / wSum, 1.0f );
}

float SF_SampleFootprintOffset( float2 xz, float groundY, float snowDepth )
{
    if ( SF_PrintEnabled < 0.5f || snowDepth <= 0.25f )
        return 0.0f;
    float2 uv = (xz - SF_PrintOriginAndSize.xy) / max( SF_PrintOriginAndSize.z, 1.0f );
    if ( any( uv < 0.01f ) || any( uv > 0.99f ) )
        return 0.0f;
    float2 tpRG = TX_Prints.SampleLevel( SS_Linear, uv, 0 ).rg;
    if ( max( tpRG.r, tpRG.g ) <= 0.002f )
        return 0.0f;

    // Never bilinear-filter the encoded height channel (0.0 on unstamped border texels corrupts stampY).
    uint pw = 2048u, ph = 2048u;
    TX_Prints.GetDimensions( pw, ph );
    float2 dims = max( float2( (float)pw, (float)ph ), float2( 1.0f, 1.0f ) );
    int2 basePx = int2( floor( uv * dims - 0.5f ) );
    int2 maxPx = int2( (int)pw - 1, (int)ph - 1 );
    float encodedY = max(
        max( TX_Prints.Load( int3( clamp( basePx,                 int2( 0, 0 ), maxPx ), 0 ) ).b,
             TX_Prints.Load( int3( clamp( basePx + int2( 1, 0 ), int2( 0, 0 ), maxPx ), 0 ) ).b ),
        max( TX_Prints.Load( int3( clamp( basePx + int2( 0, 1 ), int2( 0, 0 ), maxPx ), 0 ) ).b,
             TX_Prints.Load( int3( clamp( basePx + int2( 1, 1 ), int2( 0, 0 ), maxPx ), 0 ) ).b ) );
    if ( encodedY < 20.0f )
        return 0.0f;

    float stampY = (encodedY - 400.0f) * 100.0f;
    float yMatch = 1.0f - smoothstep( 65.0f, 130.0f, abs( groundY - stampY ) );
    float trough = saturate( tpRG.r ) * min( snowDepth * 0.85f, 5.5f );
    float rim = saturate( tpRG.g ) * min( snowDepth * 0.30f, 1.8f );
    return (rim - trough) * yMatch;
}

float2 SF_GridLatticeXZ( uint level, int2 vi, out float cell )
{
    cell = SNOW_GRID_CELL0 * (float)(1u << level);
    float2 snap = 2.0f * cell;
    float2 center = round( SF_CamPos.xz / snap ) * snap;
    return center + (float2( vi ) - (SNOW_GRID_N * 0.5f)) * cell;
}

float SF_OuterFade( float2 xz )
{
    float2 rel = abs( xz - SF_CamPos.xz );
    float d = max( rel.x, rel.y );
    return 1.0f - smoothstep( 920.0f, 1220.0f, d );
}

float4 SF_EvalVertex( float2 xz, float cell, out float outLight )
{
    float4 s = SF_SampleFieldBilinear( xz );
    outLight = s.z;
    if ( s.y < 0.0f )
        return float4( xz.x, -1.0e9f, xz.y, -1.0f );

    float fade = SF_OuterFade( xz );
    float groundY = s.x - s.y;
    float d = s.y * fade;
    d += SF_SampleFootprintOffset( xz, groundY, d );
    d = max( d, 0.0f );
    // Slight skirt sink tuck keeps edges flush on the ground without gaps or z-fighting.
    float y = groundY + d - SNOW_GRID_SINK * (1.0f - saturate( d * 0.35f ));
    return float4( xz.x, y, xz.y, d );
}

[numthreads( 64, 1, 1 )]
void CSMain( uint3 id : SV_DispatchThreadID )
{
    uint r = id.x;
    if ( r >= SNOW_GRID_RECORDS )
        return;

    uint perLevel = SNOW_GRID_VN * SNOW_GRID_VN;
    uint level = r / perLevel;
    uint rest = r % perLevel;
    int2 vi = int2( (int)(rest % SNOW_GRID_VN), (int)(rest / SNOW_GRID_VN) );
    float cell;
    float2 xz = SF_GridLatticeXZ( level, vi, cell );

    float light;
    float4 c = SF_EvalVertex( xz, cell, light );

    if ( c.w >= 0.0f )
    {
        float unusedLight;
        float4 l = SF_EvalVertex( xz + float2( -cell, 0.0f ), cell, unusedLight );
        float4 ri = SF_EvalVertex( xz + float2( cell, 0.0f ), cell, unusedLight );
        float4 b = SF_EvalVertex( xz + float2( 0.0f, -cell ), cell, unusedLight );
        float4 f = SF_EvalVertex( xz + float2( 0.0f, cell ), cell, unusedLight );
        float stepMax = max( SNOW_FIELD_STEP * 1.4f, 1.8f * cell );
        bool okL = (l.w >= 0.0f) && abs( l.y - c.y ) <= stepMax;
        bool okR = (ri.w >= 0.0f) && abs( ri.y - c.y ) <= stepMax;
        bool okB = (b.w >= 0.0f) && abs( b.y - c.y ) <= stepMax;
        bool okF = (f.w >= 0.0f) && abs( f.y - c.y ) <= stepMax;

        // Stitch odd vertices on Level 0's outer border to Level 1 to prevent T-junction cracks.
        if ( level == 0u )
        {
            bool alongX = (vi.y == 0 || vi.y == (int)SNOW_GRID_N) && ((vi.x & 1) != 0);
            bool alongZ = (vi.x == 0 || vi.x == (int)SNOW_GRID_N) && ((vi.y & 1) != 0);
            if ( alongX && okL && okR )
            {
                c.y = 0.5f * (l.y + ri.y);
                c.w = 0.5f * (l.w + ri.w);
            }
            else if ( alongZ && okB && okF )
            {
                c.y = 0.5f * (b.y + f.y);
                c.w = 0.5f * (b.w + f.w);
            }
        }

        float dx = ((okR ? ri.y : c.y) - (okL ? l.y : c.y)) / ((okR ? cell : 0.0f) + (okL ? cell : 0.0f) + 1e-4f);
        float dz = ((okF ? f.y : c.y) - (okB ? b.y : c.y)) / ((okF ? cell : 0.0f) + (okB ? cell : 0.0f) + 1e-4f);
        float3 nrm = normalize( float3( -dx, 1.0f, -dz ) );
        OutGrid.Store4( r * SNOW_GRID_STRIDE, asuint( c ) );
        OutGrid.Store4( r * SNOW_GRID_STRIDE + 16u, asuint( float4( nrm, light ) ) );
        return;
    }

    OutGrid.Store4( r * SNOW_GRID_STRIDE, asuint( float4( xz.x, -1.0e9f, xz.y, -1.0f ) ) );
    OutGrid.Store4( r * SNOW_GRID_STRIDE + 16u, asuint( float4( 0.0f, 1.0f, 0.0f, light ) ) );
}
#endif
