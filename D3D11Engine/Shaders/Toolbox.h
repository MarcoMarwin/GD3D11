
void ClipDistanceEffect(float viewSpaceDepth, float drawDistance, float noise, float noiseScale)
{
	if(viewSpaceDepth + noise * noiseScale > drawDistance)
		discard;
}

float3x3 cotangent_frame( float3 N, float3 p, float2 uv )
{
    // get edge vectors of the pixel triangle
    float3 dp1 = ddx( p );
    float3 dp2 = ddy( p );
    float2 duv1 = ddx( uv );
    float2 duv2 = ddy( uv );
 
    // solve the linear system
    float3 dp2perp = cross( dp2, N );
    float3 dp1perp = cross( N, dp1 );
    float3 T = dp2perp * duv1.x + dp1perp * duv2.x;
    float3 B = dp2perp * duv1.y + dp1perp * duv2.y;
 
	// Negate because of left-handedness
	//T *= -1;
	//B *= -1;
 
    // construct a scale-invariant frame (guard against collapsed/degenerate UVs)
    float invmax = rsqrt( max( max( dot(T,T), dot(B,B) ), 1e-30f ) );
    return float3x3( T * invmax, B * invmax, N );
}

/** Resource-conscious parallax occlusion mapping using the derivative-built TBN frame. */
float2 parallax_occlusion_mapping( float3 N, float3 viewPosition, Texture2D heightMap,
    float2 texcoord, SamplerState samplerState, float strength,
    float3 dp1, float3 dp2, float2 uvGradientX, float2 uvGradientY )
{
    uint width;
    uint height;
    heightMap.GetDimensions( width, height );
    if ( width == 0 || height == 0 || strength <= 0.0001f )
        return texcoord;

    // Fade POM out before distant surfaces become sub-pixel sized.
    float distanceFade = saturate( (3500.0f - length(viewPosition)) / 1000.0f );
    float heightScale = 0.025f * clamp(strength, 0.0f, 1.0f) * distanceFade;
    if ( heightScale <= 0.0001f )
        return texcoord;

    float3 nNorm = normalize( N );
    float3 viewDir = normalize( -viewPosition );
    float3 dp2perp = cross( dp2, nNorm );
    float3 dp1perp = cross( nNorm, dp1 );
    float3 T = dp2perp * uvGradientX.x + dp1perp * uvGradientY.x;
    float3 B = dp2perp * uvGradientX.y + dp1perp * uvGradientY.y;
    float invmax = rsqrt( max( max( dot(T, T), dot(B, B) ), 1e-30f ) );
    float3x3 tbn = float3x3( T * invmax, B * invmax, nNorm );

    float3 viewDirTS = mul( tbn, viewDir );
    viewDirTS.xy = -viewDirTS.xy; // match cotangent_frame sign convention used in perturb_normal

    // Fade smoothly out at steep/grazing angles so layers neither shimmer nor slide across cliffs.
    float grazingFade = smoothstep( 0.14f, 0.38f, abs( viewDirTS.z ) );
    heightScale *= grazingFade;
    if ( heightScale <= 0.0001f )
        return texcoord;

    if ( viewDirTS.z < 0.0f )
        viewDirTS = -viewDirTS;

    viewDirTS.z = max( viewDirTS.z, 0.24f );
    const float layerCount = lerp( 28.0f, 10.0f, saturate(viewDirTS.z) );
    const float layerDepth = 1.0f / layerCount;
    const float2 deltaUV = (viewDirTS.xy / viewDirTS.z) * heightScale / layerCount;

    const bool invertDisplacement = (FF_GSwitches & GSWITCH_INVERT_DISPLACEMENT) != 0;
    float2 currentUV = texcoord;
    float currentLayerDepth = 0.0f;
    float sampledHeight = heightMap.SampleGrad( samplerState, currentUV, uvGradientX, uvGradientY ).r;
    float currentHeight = invertDisplacement ? sampledHeight : (1.0f - sampledHeight);

    [loop]
    for ( int step = 0; step < 28 && currentLayerDepth < currentHeight; ++step )
    {
        currentUV -= deltaUV;
        currentLayerDepth += layerDepth;
        sampledHeight = heightMap.SampleGrad( samplerState, currentUV, uvGradientX, uvGradientY ).r;
        currentHeight = invertDisplacement ? sampledHeight : (1.0f - sampledHeight);
    }

    const float2 previousUV = currentUV + deltaUV;
    const float prevSampledHeight = heightMap.SampleGrad( samplerState, previousUV, uvGradientX, uvGradientY ).r;
    const float previousHeight = invertDisplacement ? prevSampledHeight : (1.0f - prevSampledHeight);
    const float afterDepth = currentHeight - currentLayerDepth;
    const float beforeDepth = previousHeight - (currentLayerDepth - layerDepth);
    const float interpolation = saturate( afterDepth / (afterDepth - beforeDepth + 0.00001f) );
    return lerp( currentUV, previousUV, interpolation );
}

/** Perturbs a normal with a tangent-space normal map using the undisplaced triangle TBN frame. */
float3 perturb_normal( float3 N, Texture2D normalmap, float2 texcoord, SamplerState samplerState,
    float normalmapDepth, float3 dp1, float3 dp2, float2 uvGradientX, float2 uvGradientY )
{
    // N is the interpolated vertex normal; gradients come from the undisplaced triangle UVs
    // so POM UV jumps never twist the tangent frame or explode mipmap selection.
    float3 nrmmap = normalmap.SampleGrad( samplerState, texcoord, uvGradientX, uvGradientY ).xyz * 2 - 1;
	nrmmap.xy *= -1.0f;
	if ( (FF_GSwitches & GSWITCH_NORMALMAP_OPENGL) != 0 )
		nrmmap.y = -nrmmap.y;
	nrmmap.xy *= normalmapDepth;
	nrmmap = normalize(nrmmap);

    float3 dp2perp = cross( dp2, N );
    float3 dp1perp = cross( N, dp1 );
    float3 T = dp2perp * uvGradientX.x + dp1perp * uvGradientY.x;
    float3 B = dp2perp * uvGradientX.y + dp1perp * uvGradientY.y;
    float invmax = rsqrt( max( max( dot(T, T), dot(B, B) ), 1e-30f ) );
    float3x3 TBN = float3x3( T * invmax, B * invmax, N );
    return normalize( mul(transpose(TBN), nrmmap) );
}
