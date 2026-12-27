#pragma once
#include "pch.h"
#include <wrl/client.h>

class D3D11GraphicsEngine;
struct MeshInfo;

/**
 * Lean, frustum-culled 3D snow shell (~8.5 cm max height) for the Deferred D3D11 renderer.
 * Dynamically grows/melts with AC_SnowAccumulation, carves campfire melt rings from
 * SnowHeatSources, protects roofs/trees via RainShadowmap, excludes water via ShoreField,
 * and embeds 3D footprint troughs directly from FootprintTrackMap.
 */
class D3D11SnowShell {
public:
    D3D11SnowShell() = default;
    ~D3D11SnowShell() = default;

    D3D11SnowShell( const D3D11SnowShell& ) = delete;
    D3D11SnowShell& operator=( const D3D11SnowShell& ) = delete;

    void Release();
    void InvalidateHeightMap() { m_HeightValid = false; m_FieldValid = false; }
    void Build( D3D11GraphicsEngine& engine );
    void DrawGBuffer( D3D11GraphicsEngine& engine );
    bool IsActive() const { return m_Active; }

private:
    bool CreateResources( ID3D11Device* device );
    void DrawHeightMap( D3D11GraphicsEngine& engine );
    void UpdateDynamicCB( ID3D11DeviceContext* ctx, ID3D11Buffer* buf, const void* data, UINT size );

    bool m_Active = false;
    bool m_HeightValid = false;
    bool m_FieldValid = false;
    bool m_ResourceFailed = false;
    float m_Origin[2] = {};
    float m_HeightTop = 0.0f;
    const MeshInfo* m_HeightWorld = nullptr;
    size_t m_HeightSectionCount = 0;
    float m_LastShellDepth = -1.0f;
    XMFLOAT4X4 m_LastRainViewProj = {};
    float m_LastWaterValid = -1.0f;
    float m_LastWaterMapping[4] = {};
    float4 m_LastHeat[8] = {};
    const ID3D11ShaderResourceView* m_LastRainSrv = nullptr;

    Microsoft::WRL::ComPtr<ID3D11Texture2D> m_Height;
    Microsoft::WRL::ComPtr<ID3D11Texture2D> m_Light;
    Microsoft::WRL::ComPtr<ID3D11Texture2D> m_Raw;
    Microsoft::WRL::ComPtr<ID3D11Texture2D> m_Temp;
    Microsoft::WRL::ComPtr<ID3D11Texture2D> m_Snow;
    Microsoft::WRL::ComPtr<ID3D11Buffer>    m_Grid;

    Microsoft::WRL::ComPtr<ID3D11DepthStencilView>    m_HeightDsv;
    Microsoft::WRL::ComPtr<ID3D11RenderTargetView>    m_LightRtv;

    Microsoft::WRL::ComPtr<ID3D11ShaderResourceView>  m_HeightSrv;
    Microsoft::WRL::ComPtr<ID3D11ShaderResourceView>  m_LightSrv;
    Microsoft::WRL::ComPtr<ID3D11ShaderResourceView>  m_RawSrv;
    Microsoft::WRL::ComPtr<ID3D11ShaderResourceView>  m_TempSrv;
    Microsoft::WRL::ComPtr<ID3D11ShaderResourceView>  m_SnowSrv;
    Microsoft::WRL::ComPtr<ID3D11ShaderResourceView>  m_GridSrv;

    Microsoft::WRL::ComPtr<ID3D11UnorderedAccessView> m_RawUav;
    Microsoft::WRL::ComPtr<ID3D11UnorderedAccessView> m_TempUav;
    Microsoft::WRL::ComPtr<ID3D11UnorderedAccessView> m_SnowUav;
    Microsoft::WRL::ComPtr<ID3D11UnorderedAccessView> m_GridUav;

    Microsoft::WRL::ComPtr<ID3D11Buffer> m_HeightCB;
    Microsoft::WRL::ComPtr<ID3D11Buffer> m_HeightPSCB;
    Microsoft::WRL::ComPtr<ID3D11Buffer> m_FieldCB;
    Microsoft::WRL::ComPtr<ID3D11SamplerState> m_LinearSampler;
    Microsoft::WRL::ComPtr<ID3D11SamplerState> m_CompSampler;
};
