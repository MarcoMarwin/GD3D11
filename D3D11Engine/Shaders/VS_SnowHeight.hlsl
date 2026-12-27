//--------------------------------------------------------------------------------------
// Top-down orthographic height + baked vertex light pass for lean 3D snow shell.
// Input layout matches VS_Ex (ExVertexStruct).
//--------------------------------------------------------------------------------------
cbuffer SnowHeightCB : register( b0 )
{
    matrix SH_ViewProj;
};

struct VS_INPUT
{
    float3 vPosition : POSITION;
    float3 vNormal   : NORMAL;
    float2 vTex1     : TEXCOORD0;
    float2 vTex2     : TEXCOORD1;
    float4 vDiffuse  : DIFFUSE;
};

struct VS_OUTPUT
{
    float3 vWorldPos : TEXCOORD0;
    float3 vNormal   : TEXCOORD1;
    float2 vTexcoord : TEXCOORD2;
    float  vLight    : TEXCOORD3;
    float4 vPosition : SV_POSITION;
};

VS_OUTPUT VSMain( VS_INPUT Input )
{
    VS_OUTPUT o;
    o.vPosition = mul( float4( Input.vPosition, 1.0f ), SH_ViewProj );
    o.vWorldPos = Input.vPosition;
    o.vNormal = Input.vNormal;
    o.vTexcoord = Input.vTex1;
    o.vLight = Input.vDiffuse.a;
    return o;
}
