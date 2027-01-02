//--------------------------------------------------------------------------------------
// Procedural Flame & Extinguish-Steam Billboards for Burning/Frosted Grass & Korn
// Zero external textures, zero vertex buffers, hardware Z-tested, HDR-bloom ready.
//--------------------------------------------------------------------------------------
cbuffer GrassBurnFlameCB : register( b0 )
{
    float4x4 GF_ViewProj;
    float3   GF_CamRight;
    float    GF_Time;
    float3   GF_WindLean; // xz world lean scaled by wind
    float    GF_Count;
    float4   GF_FlamesPosSize[128]; // xyz = world base pos, w = half width (cm)
    float4   GF_FlamesParams[128];  // x = intensity/alpha [0..1], y = height (cm), z = seed, w = 0 flame | 1+dayLight steam
};

struct VS_OUTPUT
{
    float4 vPosition : SV_POSITION;
    float2 vUV       : TEXCOORD0; // x in [-1, 1], y in [0, 1] (0 = base, 1 = tip)
    float3 vParams   : TEXCOORD1; // x = intensity/alpha, y = seed, z = w mode (0 = flame, >=1 = steam)
};

VS_OUTPUT VSMain( uint vid : SV_VertexID )
{
    static const float2 kCorners[6] =
    {
        float2( -1.0f, 0.0f ),
        float2( -1.0f, 1.0f ),
        float2(  1.0f, 1.0f ),
        float2( -1.0f, 0.0f ),
        float2(  1.0f, 1.0f ),
        float2(  1.0f, 0.0f )
    };

    uint idx = vid / 6;
    uint corner = vid % 6;
    float2 uv = kCorners[corner];
    float4 posSize = GF_FlamesPosSize[idx];
    float4 params = GF_FlamesParams[idx];

    float seed = params.z;
    bool isSteam = ( params.w > 0.5f );
    float width;
    float height;
    float sway;
    float bend = uv.y * uv.y;
    if ( isSteam )
    {
        width = posSize.w * lerp( 0.85f, 1.25f, uv.y );
        height = params.y;
        sway = sin( GF_Time * 2.2f + seed * 17.3f + uv.y * 2.4f ) * 10.0f * bend;
    }
    else
    {
        float flicker = 0.86f + 0.14f * sin( GF_Time * ( 9.0f + frac( seed * 13.7f ) * 5.0f ) + seed * 41.3f );
        width = posSize.w * lerp( 0.92f, 1.12f, flicker );
        height = params.y * flicker;
        sway = sin( GF_Time * 7.5f + seed * 19.1f + uv.y * 3.0f ) * 6.0f * bend;
    }

    // Lean flames and rising steam organically with the wind.
    float leanScale = isSteam ? 0.65f : 0.45f;
    float3 wsPos = posSize.xyz
        + GF_CamRight * ( uv.x * width + sway )
        + float3( GF_WindLean.x, 0.0f, GF_WindLean.z ) * ( bend * height * leanScale )
        + float3( 0.0f, uv.y * height, 0.0f );

    VS_OUTPUT output;
    output.vPosition = mul( float4( wsPos, 1.0f ), GF_ViewProj );
    output.vUV = uv;
    output.vParams = float3( params.x, seed, params.w );
    return output;
}

float FlameHash21( float2 p )
{
    p = frac( p * float2( 123.34f, 456.21f ) );
    p += dot( p, p + 45.32f );
    return frac( p.x * p.y );
}

float FlameNoise( float2 p )
{
    float2 i = floor( p );
    float2 f = frac( p );
    f = f * f * ( 3.0f - 2.0f * f );
    float a = FlameHash21( i );
    float b = FlameHash21( i + float2( 1.0f, 0.0f ) );
    float c = FlameHash21( i + float2( 0.0f, 1.0f ) );
    float d = FlameHash21( i + float2( 1.0f, 1.0f ) );
    return lerp( lerp( a, b, f.x ), lerp( c, d, f.x ), f.y );
}

float4 PSMain( VS_OUTPUT Input ) : SV_TARGET
{
    float intensity = saturate( Input.vParams.x );
    if ( intensity <= 0.005f )
        discard;

    float seed = Input.vParams.y;
    float x = Input.vUV.x;
    float y = Input.vUV.y;

    // Soft alpha-blended extinguish/thaw steam puff (drawn in separate alpha-blended pass).
    if ( Input.vParams.z > 0.5f )
    {
        float dayLight = saturate( Input.vParams.z - 1.0f );
        float tSteam = GF_Time * 0.95f + seed * 13.7f;
        float s0 = FlameNoise( float2( x * 1.9f + seed * 4.3f, y * 2.1f - tSteam ) );
        float s1 = FlameNoise( float2( x * 3.8f - s0 * 0.55f, y * 3.9f - tSteam * 1.35f ) );
        float wisp = s0 * 0.60f + s1 * 0.40f;

        float2 centered = float2( x, ( y - 0.5f ) * 2.0f );
        float radial = length( centered );
        float puff = 1.0f - smoothstep( 0.25f, 1.0f, radial + ( 0.48f - wisp ) * 0.52f );
        float bottomFade = smoothstep( 0.0f, 0.22f, y );
        float topFade = 1.0f - smoothstep( 0.58f, 1.0f, y );
        float mask = saturate( puff * bottomFade * topFade ) * intensity;
        if ( mask <= 0.004f )
            discard;

        float lit = saturate( 0.35f + y * 0.45f + ( wisp - 0.5f ) * 0.30f );
        float3 steamCol = lerp( float3( 0.44f, 0.47f, 0.52f ), float3( 0.84f, 0.87f, 0.91f ), lit )
            * lerp( 0.28f, 1.0f, dayLight );
        return float4( steamCol, mask );
    }

    float t = GF_Time * ( 3.2f + frac( seed * 7.1f ) * 1.4f ) + seed * 17.0f;
    float n0 = FlameNoise( float2( x * 2.2f + seed * 5.0f, y * 2.8f - t ) );
    float n1 = FlameNoise( float2( x * 4.5f - n0 * 0.6f, y * 5.2f - t * 1.55f ) );
    float turb = n0 * 0.62f + n1 * 0.38f;

    // Tapered organic teardrop flame silhouette.
    float bendX = sin( y * 5.5f - t * 1.2f ) * 0.16f * y;
    float widthAtY = lerp( 0.72f, 0.06f, pow( max( saturate( y ), 1e-4f ), 0.85f ) );
    float dx = abs( x - bendX ) / max( widthAtY, 0.05f );

    float shape = 1.0f - smoothstep( 0.32f, 1.0f, dx + ( 0.45f - turb ) * 0.55f * ( 0.35f + y * 0.65f ) );
    float baseFade = smoothstep( 0.0f, 0.14f, y );
    float tipFade = 1.0f - smoothstep( 0.48f, 0.98f, y + ( 0.42f - turb ) * 0.35f );

    float mask = saturate( shape * baseFade * tipFade ) * intensity;
    if ( mask <= 0.004f )
        discard;

    // HDR blackbody gradient: bright cream-yellow base -> vivid orange -> deep crimson tip.
    float colHeat = saturate( mask * ( 1.15f - y * 0.65f ) + ( turb - 0.5f ) * 0.25f );
    float3 deepRed = float3( 0.95f, 0.16f, 0.02f );
    float3 orange = float3( 1.85f, 0.58f, 0.06f );
    float3 yellow = float3( 2.85f, 1.95f, 0.62f );
    float3 col = lerp( deepRed, orange, smoothstep( 0.12f, 0.55f, colHeat ) );
    col = lerp( col, yellow, smoothstep( 0.58f, 0.95f, colHeat ) );

    // SetAdditiveBlending uses SrcBlend = SRC_ALPHA, DestBlend = ONE (do not pre-multiply col by mask).
    return float4( col, mask );
}
