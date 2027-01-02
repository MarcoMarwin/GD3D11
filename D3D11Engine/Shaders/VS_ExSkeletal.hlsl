//--------------------------------------------------------------------------------------
// Simple vertex shader
//--------------------------------------------------------------------------------------

static const int NUM_MAX_BONES = 96;

#include "Globals_VS_ExConstants.h"

cbuffer Matrices_PerFrame : register( b0 )
{
	VS_ExConstantBuffer_PerFrame frame;
};

cbuffer Matrices_PerInstances : register( b1 )
{
	matrix M_World;
	matrix M_PrevWorld; // Helper for rigid motion of skeletal mesh
	float4 PI_ModelColor;
	float PI_ModelFatness;
	float3 PI_Pad1;
};

#if SKINNING_STRUCTURED
StructuredBuffer<float4x4> BoneTransforms : register( t0 );
StructuredBuffer<float4x4> PrevBoneTransforms : register( t1 );

cbuffer BoneTransformRange : register( b2 )
{
	uint BT_BoneOffset;
	uint BT_PrevBoneOffset;
	uint BT_BoneCount;
	uint BT_UseStructuredBones;
};

#define BT_CURR(idx) BoneTransforms[BT_BoneOffset + (idx)]
#define BT_PREV(idx) PrevBoneTransforms[BT_PrevBoneOffset + (idx)]
#else
cbuffer BoneTransforms : register( b2 )
{
	matrix BT_Transforms[NUM_MAX_BONES];
};

cbuffer PrevBoneTransforms : register( b3 )
{
	matrix BT_PrevTransforms[NUM_MAX_BONES];
};

#define BT_CURR(idx) BT_Transforms[(idx)]
#define BT_PREV(idx) BT_PrevTransforms[(idx)]
#endif

//--------------------------------------------------------------------------------------
// Input / Output structures
//--------------------------------------------------------------------------------------
struct VS_INPUT
{
	float4 vPosition[4]	: POSITION;
	float3 vNormal		: NORMAL;
	float3 vBindPoseNormal		: TEXCOORD0;
	float2 vTex1		: TEXCOORD1;
	uint4 BoneIndices : BONEIDS;
	float4 Weights 	: WEIGHTS;
};

struct VS_OUTPUT
{
	float2 vTexcoord		: TEXCOORD0;
	float2 vTexcoord2		: TEXCOORD1;
	float4 vDiffuse			: TEXCOORD2;
	float3 vNormalVS		: TEXCOORD4;
	float3 vViewPosition	: TEXCOORD5;
	float4 vCurrClipPos     : TEXCOORD6;
	float4 vPrevClipPos     : TEXCOORD7;
	float4 vPosition		: SV_POSITION;
};

void ApplySkinningCurrent(
	in float4 vPosition[4],
	in float3 vNormal,
	in uint4 boneIndices,
	in float4 weights,
	out float3 skinnedPos,
	out float3 skinnedNormal)
{
    skinnedPos = float3(0, 0, 0);
    // Gothic softskin vNormal is authored in boneIndices.x local space only.
    skinnedNormal = mul(vNormal, (float3x3)BT_CURR( boneIndices.x ));

    [unroll]
    for (int i = 0; i < 4; ++i)
    {
        uint boneIndex = boneIndices[i];
        float weight = weights[i];

		float4x4 boneTransform = BT_CURR( boneIndex );
		skinnedPos += weight * mul(float4(vPosition[i].xyz, 1.0f), boneTransform).xyz;
    }
}

void ApplySkinningPrevious(
	in float4 vPosition[4],
	in float3 vNormal,
	in uint4 boneIndices,
	in float4 weights,
	out float3 skinnedPos,
	out float3 skinnedNormal)
{
	skinnedPos = float3(0, 0, 0);
	skinnedNormal = mul(vNormal, (float3x3)BT_PREV( boneIndices.x ));

	[unroll]
	for (int i = 0; i < 4; ++i)
	{
		uint boneIndex = boneIndices[i];
		float weight = weights[i];

		float4x4 boneTransform = BT_PREV( boneIndex );
		skinnedPos += weight * mul(float4(vPosition[i].xyz, 1.0f), boneTransform).xyz;
	}
}

//--------------------------------------------------------------------------------------
// Vertex Shader
//--------------------------------------------------------------------------------------
VS_OUTPUT VSMain( VS_INPUT Input )
{
	VS_OUTPUT Output;
	
	float3 position, prevPosition;
    float3 normal, prevNormal;

	ApplySkinningCurrent( Input.vPosition, Input.vNormal, Input.BoneIndices, Input.Weights, position, normal );

	ApplySkinningPrevious( Input.vPosition, Input.vNormal, Input.BoneIndices, Input.Weights, prevPosition, prevNormal );

    // 3. Apply fatness and world transforms
    float3 positionWorld = mul(float4(position + PI_ModelFatness * normal, 1), M_World).xyz;
    float3 prevPositionWorld = mul(float4(prevPosition + PI_ModelFatness * prevNormal, 1), M_PrevWorld).xyz;
	
	// Keep head/shoulders and shoe tops eligible for snow while excluding the hip/coat-flap band
	// on upright humanoid NPCs (prevents asymmetric bind-pose coat-flap snow patches).
	// PI_Pad1.x == 1.0f for upright humanoids; 0.0f for creatures and lying/dead actors.
	float npcUpperBodyGate = 1.0f;
	if (PI_Pad1.x > 0.5f)
	{
		float3 actorOriginWorld = mul(float4(0.0f, 0.0f, 0.0f, 1.0f), M_World).xyz;
		float heightAbovePelvis = positionWorld.y - actorOriginWorld.y;
		float upperGate = smoothstep(22.0f, 38.0f, heightAbovePelvis);
		float shoeGate = smoothstep(-68.0f, -82.0f, heightAbovePelvis);
		npcUpperBodyGate = max(upperGate, shoeGate);
	}

	Output.vPosition = mul(float4(positionWorld,1), frame.M_ViewProj);
	Output.vTexcoord2 = float2(-100.0f - npcUpperBodyGate, -100.0f);
	Output.vTexcoord = Input.vTex1;
	Output.vDiffuse  = PI_ModelColor;
	// Use smooth bind-pose wedge normals for shading: vNormal lives in BoneIndices.x space only,
	// so rotating it by a single bone causes hard seams at multi-bone shoulders/joints.
	float3 normalVS = mul(Input.vBindPoseNormal, (float3x3)mul(M_World, frame.M_View));
	Output.vNormalVS = (dot(normalVS, normalVS) > 1e-12f) ? normalize(normalVS) : float3(0.0f, 0.0f, 1.0f);
	Output.vViewPosition = mul(float4(positionWorld,1), frame.M_View).xyz;

	// Motion Vectors - use UNJITTERED matrices for correct velocity
	Output.vCurrClipPos = mul(float4(positionWorld, 1.0), frame.M_UnjitteredViewProj);
	Output.vPrevClipPos = mul(float4(prevPositionWorld, 1.0), frame.M_PrevViewProj);
	
	
	return Output;
}
