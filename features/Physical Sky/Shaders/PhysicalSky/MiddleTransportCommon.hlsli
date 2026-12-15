#ifndef MIDDLE_TRANSPORT_COMMON_HLSLI
#define MIDDLE_TRANSPORT_COMMON_HLSLI

#include "PhysicalSky/CloudGeometry.hlsli"
#include "PhysicalSky/WeatherTransportCommon.hlsli"

// Shallow-3D nested radiative transport tailored to elevated middle-cloud shells (As / Ac):
//   - 3 nested horizontal clipmap levels (L0 = 240 km, L1 = 64 km, L2 = 16 km)
//   - Tight 8-slice vertical resolution fitted to active [midBottom, midTop]
//   - Reuses the exact 14-direction quadrature, angular scattering operator, and narrow-phase LUT of low clouds.
static const uint MidTransportLevels = 3u;
static const uint3 MidTransportDims = uint3(32u, 32u, 8u);
static const uint3 MidTransportSkyDims = uint3(16u, 16u, 8u);
static const float MidTransportGuardCells = 3.0;
static const float MidLocalShadowRangeMeters = 300.0;

// From inside a shell the occupied distances are [0,x] and [y,z].
// A grazing ray can dip below the bank and return on the other side.
// Use the same radial projection and stable sphere roots as the view.
float3 MiddleSunPath(float axis, float2 radialDelta, float limit)
{
	const float end = min(limit, WeatherSphereRoots(axis, min(radialDelta.y, 0.0)).y);
	const float2 inner = WeatherSphereRoots(axis, max(radialDelta.x, 0.0));
	if (inner.y > inner.x && inner.y > 0.0)
		return float3(min(inner, end), end);
	return end.xxx;
}

cbuffer MiddleTransportSolve : register(b11)
{
	float4 MidTransportScatter[56];   // Four padded rows of four incoming ordinates per outgoing direction.
	float4 MidTransportMaterial[14];  // Diagonal scatter weight, incident beam phase per sr, reduced albedo, quadrature weight.
	float4 MidTransportEmitter;       // Direction toward emitter and reduced extinction fraction.
	uint MidTransportLevel;
	uint MidTransportSolvePad;
	uint MidTransportExtrapolate;
	float MidTransportSunScale;
};

#endif
