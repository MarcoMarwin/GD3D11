#include "pch.h"
#include "D3D11SnowShell.h"
#include "D3D11GraphicsEngine.h"
#include "D3D11CShader.h"
#include "D3D11PShader.h"
#include "D3D11VShader.h"
#include "D3D11ShaderManager.h"
#include "D3D11PipelineStateCache.h"
#include "D3D11Effect.h"
#include "D3D11Texture.h"
#include "D3D11_Helpers.h"
#include "RenderToTextureBuffer.h"
#include "ShoreField.h"
#include "GothicAPI.h"
#include "GothicGraphicsState.h"
#include "WorldObjects.h"
#include "zCMaterial.h"
#include "zCTexture.h"
#include "D3D7/MyDirectDrawSurface7.h"
#include <algorithm>
#include <cmath>

using Microsoft::WRL::ComPtr;

namespace {
    constexpr UINT  kFieldN       = 256u;
    constexpr UINT  kHeightN      = 512u;
    constexpr float kFieldSize    = 2560.0f;
    constexpr float kHeightAbove  = 18000.0f;
    constexpr float kHeightRange  = 36000.0f;
    constexpr float kOriginSnap   = 100.0f;
    constexpr float kTopSnap      = 1000.0f;
    constexpr float kMaxSnowDepth = 8.5f;   // Realistic ankle/sole depth (~8.5 cm max, never meter-high slabs)
    constexpr UINT  kGridLevels   = 2u;
    constexpr UINT  kGridN        = 64u;
    constexpr UINT  kGridVN       = 65u;
    constexpr UINT  kGridRecords  = kGridLevels * kGridVN * kGridVN;
    constexpr UINT  kGridVertices = kGridLevels * kGridN * kGridN * 6u;
    constexpr UINT  kGridStride   = 32u;

    struct alignas( 16 ) HeightCB {
        XMFLOAT4X4 viewProj;
    };
    static_assert( sizeof( HeightCB ) == 64, "VS_SnowHeight.hlsl SnowHeightCB" );

    struct alignas( 16 ) HeightPSCB {
        uint32_t alphaTest;
        uint32_t pad[3];
    };
    static_assert( sizeof( HeightPSCB ) == 16, "PS_SnowHeight.hlsl SnowHeightPSCB" );

    struct alignas( 16 ) FieldCB {
        float camPos[3];
        float shellDepth;
        float fieldOrigin[2];
        float heightTop;
        float heightRange;
        XMFLOAT4X4 rainViewProj;
        float printEnabled;
        float printPad[3];
        float printOriginAndSize[3];
        float waterValid;
        float waterMapping[4];
        float4 heat[GothicAPI::MAX_SNOW_HEAT_SOURCES];
    };
    static_assert( sizeof( FieldCB ) == 272, "CS_SnowField.hlsl SnowFieldCB" );

    float Smoothstep01( float e0, float e1, float x ) {
        const float t = std::clamp( (x - e0) / std::max( e1 - e0, 1e-6f ), 0.0f, 1.0f );
        return t * t * (3.0f - 2.0f * t);
    }

    XMFLOAT4X4 MakeHeightViewProj( const float origin[2], float top ) {
        XMFLOAT4X4 m = {};
        m._11 = 2.0f / kFieldSize;
        m._41 = -2.0f * origin[0] / kFieldSize - 1.0f;
        m._32 = 2.0f / kFieldSize;
        m._42 = -2.0f * origin[1] / kFieldSize - 1.0f;
        m._23 = -1.0f / kHeightRange;
        m._43 = top / kHeightRange;
        m._44 = 1.0f;
        XMFLOAT4X4 transposed;
        XMStoreFloat4x4( &transposed, XMMatrixTranspose( XMLoadFloat4x4( &m ) ) );
        return transposed;
    }

    bool OverField( const zTBBox3D& box, const float origin[2] ) {
        return box.Max.x >= origin[0] && box.Min.x <= origin[0] + kFieldSize
            && box.Max.z >= origin[1] && box.Min.z <= origin[1] + kFieldSize;
    }

    bool HoldsSnow( const MeshKey& key ) {
        if ( !key.Material || !key.Info )
            return false;
        if ( key.Info->MaterialType != MaterialInfo::MT_None )
            return false;
        const int alphaFunc = key.Material->GetAlphaFunc();
        return !(alphaFunc > zMAT_ALPHA_FUNC_NONE && alphaFunc != zMAT_ALPHA_FUNC_TEST);
    }
}

void D3D11SnowShell::Release() {
    m_Height.Reset(); m_Light.Reset(); m_Raw.Reset(); m_Temp.Reset(); m_Snow.Reset();
    m_Grid.Reset();
    m_HeightDsv.Reset(); m_LightRtv.Reset();
    m_HeightSrv.Reset(); m_LightSrv.Reset(); m_RawSrv.Reset(); m_TempSrv.Reset(); m_SnowSrv.Reset(); m_GridSrv.Reset();
    m_RawUav.Reset(); m_TempUav.Reset(); m_SnowUav.Reset(); m_GridUav.Reset();
    m_HeightCB.Reset(); m_HeightPSCB.Reset(); m_FieldCB.Reset();
    m_LinearSampler.Reset(); m_CompSampler.Reset();
    m_Active = false;
    m_HeightValid = false;
    m_FieldValid = false;
    m_HeightWorld = nullptr;
    m_HeightSectionCount = 0;
    m_LastShellDepth = -1.0f;
    m_LastWaterValid = -1.0f;
    m_LastRainSrv = nullptr;
}

void D3D11SnowShell::UpdateDynamicCB( ID3D11DeviceContext* ctx, ID3D11Buffer* buf, const void* data, UINT size ) {
    D3D11_MAPPED_SUBRESOURCE mapped = {};
    if ( SUCCEEDED( ctx->Map( buf, 0, D3D11_MAP_WRITE_DISCARD, 0, &mapped ) ) ) {
        memcpy( mapped.pData, data, size );
        ctx->Unmap( buf, 0 );
    }
}

bool D3D11SnowShell::CreateResources( ID3D11Device* device ) {
    Release();

    auto makeTex = [&]( UINT size, DXGI_FORMAT fmt, UINT bind, const char* name, ComPtr<ID3D11Texture2D>& out ) {
        D3D11_TEXTURE2D_DESC td = {};
        td.Width = td.Height = size;
        td.MipLevels = td.ArraySize = 1;
        td.Format = fmt;
        td.SampleDesc.Count = 1;
        td.Usage = D3D11_USAGE_DEFAULT;
        td.BindFlags = bind;
        if ( FAILED( device->CreateTexture2D( &td, nullptr, out.ReleaseAndGetAddressOf() ) ) )
            return false;
        SetDebugName( out.Get(), name );
        return true;
    };
    auto makeSrv = [&]( ID3D11Texture2D* tex, DXGI_FORMAT fmt, ComPtr<ID3D11ShaderResourceView>& out ) {
        D3D11_SHADER_RESOURCE_VIEW_DESC d = {};
        d.Format = fmt;
        d.ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D;
        d.Texture2D.MipLevels = 1;
        return SUCCEEDED( device->CreateShaderResourceView( tex, &d, out.ReleaseAndGetAddressOf() ) );
    };
    auto makeUav = [&]( ID3D11Texture2D* tex, ComPtr<ID3D11UnorderedAccessView>& out ) {
        return SUCCEEDED( device->CreateUnorderedAccessView( tex, nullptr, out.ReleaseAndGetAddressOf() ) );
    };
    auto makeCB = [&]( UINT size, const char* name, ComPtr<ID3D11Buffer>& out ) {
        D3D11_BUFFER_DESC bd = {};
        bd.ByteWidth = size;
        bd.Usage = D3D11_USAGE_DYNAMIC;
        bd.BindFlags = D3D11_BIND_CONSTANT_BUFFER;
        bd.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;
        if ( FAILED( device->CreateBuffer( &bd, nullptr, out.ReleaseAndGetAddressOf() ) ) )
            return false;
        SetDebugName( out.Get(), name );
        return true;
    };

    constexpr UINT kSrvUav = D3D11_BIND_SHADER_RESOURCE | D3D11_BIND_UNORDERED_ACCESS;
    bool ok = makeTex( kHeightN, DXGI_FORMAT_R32_TYPELESS, D3D11_BIND_DEPTH_STENCIL | D3D11_BIND_SHADER_RESOURCE, "SnowShellHeight", m_Height )
        && makeTex( kHeightN, DXGI_FORMAT_R8_UNORM, D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE, "SnowShellLight", m_Light )
        && makeTex( kFieldN, DXGI_FORMAT_R32G32_FLOAT, kSrvUav, "SnowShellRaw", m_Raw )
        && makeTex( kFieldN, DXGI_FORMAT_R32G32_FLOAT, kSrvUav, "SnowShellTemp", m_Temp )
        && makeTex( kFieldN, DXGI_FORMAT_R32G32B32A32_FLOAT, kSrvUav, "SnowShellField", m_Snow )
        && makeCB( sizeof( HeightCB ), "SnowShellHeightCB", m_HeightCB )
        && makeCB( sizeof( HeightPSCB ), "SnowShellHeightPSCB", m_HeightPSCB )
        && makeCB( sizeof( FieldCB ), "SnowShellFieldCB", m_FieldCB );

    if ( ok ) {
        D3D11_DEPTH_STENCIL_VIEW_DESC dsv = {};
        dsv.Format = DXGI_FORMAT_D32_FLOAT;
        dsv.ViewDimension = D3D11_DSV_DIMENSION_TEXTURE2D;
        ok = SUCCEEDED( device->CreateDepthStencilView( m_Height.Get(), &dsv, m_HeightDsv.ReleaseAndGetAddressOf() ) )
            && SUCCEEDED( device->CreateRenderTargetView( m_Light.Get(), nullptr, m_LightRtv.ReleaseAndGetAddressOf() ) )
            && makeSrv( m_Height.Get(), DXGI_FORMAT_R32_FLOAT, m_HeightSrv )
            && makeSrv( m_Light.Get(), DXGI_FORMAT_R8_UNORM, m_LightSrv )
            && makeSrv( m_Raw.Get(), DXGI_FORMAT_R32G32_FLOAT, m_RawSrv )
            && makeSrv( m_Temp.Get(), DXGI_FORMAT_R32G32_FLOAT, m_TempSrv )
            && makeSrv( m_Snow.Get(), DXGI_FORMAT_R32G32B32A32_FLOAT, m_SnowSrv )
            && makeUav( m_Raw.Get(), m_RawUav )
            && makeUav( m_Temp.Get(), m_TempUav )
            && makeUav( m_Snow.Get(), m_SnowUav );
    }

    if ( ok ) {
        D3D11_BUFFER_DESC bd = {};
        bd.ByteWidth = kGridRecords * kGridStride;
        bd.Usage = D3D11_USAGE_DEFAULT;
        bd.BindFlags = kSrvUav;
        bd.MiscFlags = D3D11_RESOURCE_MISC_BUFFER_ALLOW_RAW_VIEWS;
        D3D11_SHADER_RESOURCE_VIEW_DESC sd = {};
        sd.Format = DXGI_FORMAT_R32_TYPELESS;
        sd.ViewDimension = D3D11_SRV_DIMENSION_BUFFEREX;
        sd.BufferEx.NumElements = bd.ByteWidth / 4u;
        sd.BufferEx.Flags = D3D11_BUFFEREX_SRV_FLAG_RAW;
        D3D11_UNORDERED_ACCESS_VIEW_DESC ud = {};
        ud.Format = DXGI_FORMAT_R32_TYPELESS;
        ud.ViewDimension = D3D11_UAV_DIMENSION_BUFFER;
        ud.Buffer.NumElements = bd.ByteWidth / 4u;
        ud.Buffer.Flags = D3D11_BUFFER_UAV_FLAG_RAW;
        ok = SUCCEEDED( device->CreateBuffer( &bd, nullptr, m_Grid.ReleaseAndGetAddressOf() ) )
            && SUCCEEDED( device->CreateShaderResourceView( m_Grid.Get(), &sd, m_GridSrv.ReleaseAndGetAddressOf() ) )
            && SUCCEEDED( device->CreateUnorderedAccessView( m_Grid.Get(), &ud, m_GridUav.ReleaseAndGetAddressOf() ) );
        if ( ok ) SetDebugName( m_Grid.Get(), "SnowShellGrid" );
    }

    if ( ok ) {
        D3D11_SAMPLER_DESC ls = {};
        ls.Filter = D3D11_FILTER_MIN_MAG_MIP_LINEAR;
        ls.AddressU = ls.AddressV = ls.AddressW = D3D11_TEXTURE_ADDRESS_CLAMP;
        ls.MaxLOD = D3D11_FLOAT32_MAX;
        D3D11_SAMPLER_DESC cs = {};
        cs.Filter = D3D11_FILTER_COMPARISON_MIN_MAG_LINEAR_MIP_POINT;
        cs.AddressU = cs.AddressV = cs.AddressW = D3D11_TEXTURE_ADDRESS_CLAMP;
        cs.ComparisonFunc = D3D11_COMPARISON_LESS_EQUAL;
        cs.MaxLOD = D3D11_FLOAT32_MAX;
        ok = SUCCEEDED( device->CreateSamplerState( &ls, m_LinearSampler.ReleaseAndGetAddressOf() ) )
            && SUCCEEDED( device->CreateSamplerState( &cs, m_CompSampler.ReleaseAndGetAddressOf() ) );
    }

    if ( !ok ) {
        Release();
        LogWarn() << "D3D11SnowShell: failed to create GPU resources; keeping shader-only snow.";
        return false;
    }
    return true;
}

void D3D11SnowShell::DrawHeightMap( D3D11GraphicsEngine& engine ) {
    MeshInfo* wm = Engine::GAPI->GetWrappedWorldMesh();
    if ( !wm || !wm->MeshVertexBuffer || !wm->MeshIndexBuffer )
        return;

    auto& ctx = engine.GetContext();
    ID3D11RenderTargetView* rtv = m_LightRtv.Get();
    ctx->OMSetRenderTargets( 1, &rtv, m_HeightDsv.Get() );
    ctx->ClearDepthStencilView( m_HeightDsv.Get(), D3D11_CLEAR_DEPTH, 1.0f, 0 );
    const float clearLight[4] = { 0.5f, 0.0f, 0.0f, 0.0f };
    ctx->ClearRenderTargetView( rtv, clearLight );
    const D3D11_VIEWPORT vp = { 0.0f, 0.0f, static_cast<float>(kHeightN), static_cast<float>(kHeightN), 0.0f, 1.0f };
    ctx->RSSetViewports( 1, &vp );

    auto& state = Engine::GAPI->GetRendererState();
    state.RasterizerState.SetDefault();
    state.RasterizerState.CullMode = GothicRasterizerStateInfo::CM_CULL_NONE;
    state.RasterizerState.DepthClipEnable = true;
    state.RasterizerState.SetDirty();
    state.DepthState.SetDefault();
    state.DepthState.DepthBufferCompareFunc = GothicDepthBufferStateInfo::CF_COMPARISON_LESS;
    state.DepthState.SetDirty();
    state.BlendState.SetDefault();
    state.BlendState.SetDirty();
    engine.UpdateRenderStates();

    engine.SetActiveVertexShader( VShaderID::VS_SnowHeight );
    engine.GetActiveVS()->Apply();
    HeightCB hcb = { MakeHeightViewProj( m_Origin, m_HeightTop ) };
    UpdateDynamicCB( ctx.Get(), m_HeightCB.Get(), &hcb, sizeof( hcb ) );
    ID3D11Buffer* hcbPtr = m_HeightCB.Get();
    ctx->VSSetConstantBuffers( 0, 1, &hcbPtr );

    engine.SetActivePixelShader( PShaderID::PS_SnowHeight );
    engine.GetActivePS()->Apply();
    ID3D11Buffer* hpsPtr = m_HeightPSCB.Get();
    ctx->PSSetConstantBuffers( 0, 1, &hpsPtr );
    ID3D11SamplerState* wrap = engine.GetLinearSamplerState();
    ctx->PSSetSamplers( 0, 1, &wrap );

    UINT vbStride = sizeof( ExVertexStruct );
    UINT vbOffset = 0;
    ctx->IASetVertexBuffers( 0, 1, wm->MeshVertexBuffer->GetVertexBuffer().GetAddressOf(), &vbStride, &vbOffset );
    D3D11PipelineStateCache::SetIndexBuffer( ctx.Get(), wm->MeshIndexBuffer->GetVertexBuffer().Get(), DXGI_FORMAT_R32_UINT, 0 );
    D3D11PipelineStateCache::SetPrimitiveTopology( ctx.Get(), D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST );

    int alphaBound = -1;
    for ( auto& [sx, row] : Engine::GAPI->GetWorldSections() ) {
        for ( auto& [sy, section] : row ) {
            if ( !OverField( section.BoundingBox, m_Origin ) )
                continue;
            for ( const auto& [key, mesh] : section.WorldMeshes ) {
                if ( !mesh || mesh->Indices.empty() || !HoldsSnow( key ) )
                    continue;
                if ( mesh->HasBoundingBox && !OverField( mesh->BoundingBox, m_Origin ) )
                    continue;

                const bool alpha = key.Material->GetAlphaFunc() == zMAT_ALPHA_FUNC_TEST;
                if ( alpha ) {
                    zCTexture* tex = key.Material->GetAniTexture();
                    if ( !tex || (tex->GetCacheState() != zRES_CACHED_IN && tex->CacheIn( 0.6f ) != zRES_CACHED_IN) )
                        continue;
                    MyDirectDrawSurface7* surf = tex->GetSurface();
                    D3D11Texture* engTex = surf ? surf->GetEngineTexture() : nullptr;
                    if ( !engTex )
                        continue;
                    ID3D11ShaderResourceView* srv = engTex->GetShaderResourceView().Get();
                    ctx->PSSetShaderResources( 0, 1, &srv );
                }

                const int wantAlpha = alpha ? 1 : 0;
                if ( wantAlpha != alphaBound ) {
                    HeightPSCB pscb = { static_cast<uint32_t>(wantAlpha), { 0u, 0u, 0u } };
                    UpdateDynamicCB( ctx.Get(), m_HeightPSCB.Get(), &pscb, sizeof( pscb ) );
                    alphaBound = wantAlpha;
                }
                engine.DrawVertexBufferIndexedUINT( nullptr, nullptr,
                    static_cast<unsigned int>(mesh->Indices.size()),
                    mesh->BaseIndexLocation );
            }
        }
    }

    ID3D11ShaderResourceView* nullSrv = nullptr;
    ctx->PSSetShaderResources( 0, 1, &nullSrv );
    ID3D11SamplerState* defSampler = engine.GetDefaultSamplerState();
    ctx->PSSetSamplers( 0, 1, &defSampler );
    ctx->OMSetRenderTargets( 0, nullptr, nullptr );
    engine.SetDefaultStates( true );
}

void D3D11SnowShell::Build( D3D11GraphicsEngine& engine ) {
    m_Active = false;
    const auto& settings = Engine::GAPI->GetRendererState().RendererSettings;
    if ( FeatureLevel10Compatibility
        || settings.RendererMode != GothicRendererSettings::E_RendererMode::RM_Deferred
        || !settings.WeatherSnow3DShell
        || m_ResourceFailed ) {
        return;
    }

    const float snowAccum = Engine::GAPI->GetSnowAccumulation();
    // Wait until the ground shader-snow blanket is established before raising the 3D shell.
    const float heightScale = Smoothstep01( 0.22f, 1.0f, snowAccum );
    if ( heightScale <= 0.01f )
        return;

    auto& sm = engine.GetShaderManager();
    if ( !sm.GetVShader( VShaderID::VS_SnowHeight )
        || !sm.GetPShader( PShaderID::PS_SnowHeight )
        || !sm.GetCShader( CShaderID::CS_SnowFieldRaw )
        || !sm.GetCShader( CShaderID::CS_SnowFieldBlurX )
        || !sm.GetCShader( CShaderID::CS_SnowFieldBlurY )
        || !sm.GetCShader( CShaderID::CS_SnowGrid )
        || !sm.GetVShader( VShaderID::VS_SnowGrid )
        || !sm.GetPShader( PShaderID::PS_SnowGrid ) ) {
        return;
    }

    if ( !engine.Effects || !engine.Effects->GetRainShadowmap() )
        return;
    ID3D11ShaderResourceView* rainSrv = engine.Effects->GetRainShadowmap()->GetShaderResView().Get();
    if ( !rainSrv )
        return;

    MeshInfo* wm = Engine::GAPI->GetWrappedWorldMesh();
    if ( !wm || !wm->MeshVertexBuffer || !wm->MeshIndexBuffer )
        return;

    if ( !m_Snow ) {
        m_ResourceFailed = !CreateResources( engine.GetDevice().Get() );
        if ( m_ResourceFailed )
            return;
    }

    const XMFLOAT3 cam = Engine::GAPI->GetCameraPosition();
    const float origin[2] = {
        std::floor( (cam.x - kFieldSize * 0.5f) / kOriginSnap ) * kOriginSnap,
        std::floor( (cam.z - kFieldSize * 0.5f) / kOriginSnap ) * kOriginSnap
    };
    const float top = std::ceil( (cam.y + kHeightAbove) / kTopSnap ) * kTopSnap;
    size_t sections = 0;
    for ( const auto& [sx, row] : Engine::GAPI->GetWorldSections() )
        sections += row.size();
    bool heightChanged = false;
    if ( !m_HeightValid || origin[0] != m_Origin[0] || origin[1] != m_Origin[1]
        || top != m_HeightTop || m_HeightWorld != wm || m_HeightSectionCount != sections ) {
        m_Origin[0] = origin[0];
        m_Origin[1] = origin[1];
        m_HeightTop = top;
        m_HeightWorld = wm;
        m_HeightSectionCount = sections;
        DrawHeightMap( engine );
        m_HeightValid = true;
        heightChanged = true;
    }

    FieldCB cb = {};
    cb.camPos[0] = cam.x; cb.camPos[1] = cam.y; cb.camPos[2] = cam.z;
    cb.shellDepth = kMaxSnowDepth * heightScale;
    cb.fieldOrigin[0] = m_Origin[0];
    cb.fieldOrigin[1] = m_Origin[1];
    cb.heightTop = m_HeightTop;
    cb.heightRange = kHeightRange;
    XMStoreFloat4x4( &cb.rainViewProj,
        XMLoadFloat4x4( &engine.Effects->GetRainShadowmapCameraRepl().ProjectionReplacement ) *
        XMLoadFloat4x4( &engine.Effects->GetRainShadowmapCameraRepl().ViewReplacement ) );

    float3 fpOrigin = float3( 0.0f, 0.0f, 0.0f );
    float fpEnabled = 0.0f;
    engine.GetFootprintTrackParams( fpOrigin, fpEnabled );
    ID3D11ShaderResourceView* fpSrv = engine.GetFootprintTrackSRV();
    cb.printEnabled = (fpEnabled > 0.5f && fpSrv) ? 1.0f : 0.0f;
    cb.printOriginAndSize[0] = fpOrigin.x;
    cb.printOriginAndSize[1] = fpOrigin.y;
    cb.printOriginAndSize[2] = fpOrigin.z;

    ID3D11ShaderResourceView* waterSrv = nullptr;
    if ( ShoreField* shore = Engine::GAPI->GetShoreField() ) {
        if ( shore->GetSurfaceHeightTexture() ) {
            waterSrv = shore->GetSurfaceHeightTexture()->GetShaderResourceView().Get();
            const XMFLOAT4 map = shore->GetMapping();
            cb.waterMapping[0] = map.x; cb.waterMapping[1] = map.y;
            cb.waterMapping[2] = map.z; cb.waterMapping[3] = map.w;
            cb.waterValid = waterSrv ? 1.0f : 0.0f;
        }
    }

    const auto& heat = Engine::GAPI->GetSnowHeatSources();
    for ( size_t i = 0; i < GothicAPI::MAX_SNOW_HEAT_SOURCES; ++i )
        cb.heat[i] = heat[i];

    auto& ctx = engine.GetContext();
    UpdateDynamicCB( ctx.Get(), m_FieldCB.Get(), &cb, sizeof( cb ) );
    ID3D11Buffer* fcbPtr = m_FieldCB.Get();
    ctx->CSSetConstantBuffers( 0, 1, &fcbPtr );
    ID3D11SamplerState* linPtr = m_LinearSampler.Get();
    ID3D11SamplerState* cmpPtr = m_CompSampler.Get();
    ctx->CSSetSamplers( 0, 1, &linPtr );
    ctx->CSSetSamplers( 1, 1, &cmpPtr );

    auto runPass = [&]( CShaderID id, ID3D11UnorderedAccessView* uav, ID3D11ShaderResourceView* const (&srvs)[7], UINT gx, UINT gy ) {
        ctx->CSSetUnorderedAccessViews( 0, 1, &uav, nullptr );
        ctx->CSSetShaderResources( 0, 7, srvs );
        sm.GetCShader( id )->Apply();
        ctx->Dispatch( gx, gy, 1 );
    };

    const UINT fg = kFieldN / 8u;
    const bool fieldInputsChanged = heightChanged
        || !m_FieldValid
        || rainSrv != m_LastRainSrv
        || std::abs( cb.shellDepth - m_LastShellDepth ) > 0.005f
        || cb.waterValid != m_LastWaterValid
        || memcmp( &cb.rainViewProj, &m_LastRainViewProj, sizeof( XMFLOAT4X4 ) ) != 0
        || memcmp( cb.waterMapping, m_LastWaterMapping, sizeof( m_LastWaterMapping ) ) != 0
        || memcmp( cb.heat, m_LastHeat, sizeof( m_LastHeat ) ) != 0;
    if ( fieldInputsChanged ) {
        runPass( CShaderID::CS_SnowFieldRaw,   m_RawUav.Get(),  { m_HeightSrv.Get(), nullptr, rainSrv, waterSrv, nullptr, nullptr, nullptr }, fg, fg );
        runPass( CShaderID::CS_SnowFieldBlurX, m_TempUav.Get(), { nullptr, nullptr, nullptr, nullptr, m_RawSrv.Get(), nullptr, nullptr }, fg, fg );
        runPass( CShaderID::CS_SnowFieldBlurY, m_SnowUav.Get(), { nullptr, m_LightSrv.Get(), nullptr, nullptr, m_TempSrv.Get(), nullptr, nullptr }, fg, fg );
        m_LastShellDepth = cb.shellDepth;
        m_LastRainViewProj = cb.rainViewProj;
        m_LastRainSrv = rainSrv;
        m_LastWaterValid = cb.waterValid;
        memcpy( m_LastWaterMapping, cb.waterMapping, sizeof( m_LastWaterMapping ) );
        memcpy( m_LastHeat, cb.heat, sizeof( m_LastHeat ) );
        m_FieldValid = true;
    }
    runPass( CShaderID::CS_SnowGrid, m_GridUav.Get(), { nullptr, nullptr, nullptr, nullptr, nullptr, m_SnowSrv.Get(), fpSrv }, (kGridRecords + 63u) / 64u, 1 );

    ID3D11UnorderedAccessView* nullUav = nullptr;
    ID3D11ShaderResourceView* nullSrvs[7] = {};
    ctx->CSSetUnorderedAccessViews( 0, 1, &nullUav, nullptr );
    ctx->CSSetShaderResources( 0, 7, nullSrvs );
    ctx->CSSetShader( nullptr, nullptr, 0 );
    m_Active = true;
}

void D3D11SnowShell::DrawGBuffer( D3D11GraphicsEngine& engine ) {
    if ( !m_Active || !m_GridSrv )
        return;

    auto& ctx = engine.GetContext();
    auto& state = Engine::GAPI->GetRendererState();
    const auto prevRaster = state.RasterizerState;
    const auto prevDepth = state.DepthState;
    const auto prevBlend = state.BlendState;
    state.RasterizerState.CullMode = GothicRasterizerStateInfo::CM_CULL_NONE;
    state.RasterizerState.SetDirty();
    state.DepthState.SetDefault();
    state.DepthState.SetDirty();
    state.BlendState.SetDefault();
    state.BlendState.SetDirty();
    engine.UpdateRenderStates();

    engine.SetActiveVertexShader( VShaderID::VS_SnowGrid );
    engine.GetActiveVS()->Apply();
    engine.SetupVS_ExConstantBuffer();
    engine.SetActivePixelShader( PShaderID::PS_SnowGrid );
    engine.GetActivePS()->Apply();

    ID3D11ShaderResourceView* gridSrv = m_GridSrv.Get();
    ctx->VSSetShaderResources( 0, 1, &gridSrv );
    D3D11PipelineStateCache::SetPrimitiveTopology( ctx.Get(), D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST );
    ctx->Draw( kGridVertices, 0 );

    ID3D11ShaderResourceView* nullSrv = nullptr;
    ctx->VSSetShaderResources( 0, 1, &nullSrv );
    state.RasterizerState = prevRaster;
    state.RasterizerState.SetDirty();
    state.DepthState = prevDepth;
    state.DepthState.SetDirty();
    state.BlendState = prevBlend;
    state.BlendState.SetDirty();
    engine.UpdateRenderStates();
}
