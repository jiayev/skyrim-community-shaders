#include "PhysicalSky/WeatherTransportCommon.hlsli"

cbuffer SkyResponseParams : register(b7)
{
	uint SkyResponseIndex;
};

Texture2D<float4> ReferenceSkyBoundary : register(t46);

// Four angular bands, each split into two overlapping altitude ramps. Their
// sum is one at every boundary sample. Each solution has unit RGB radiance.
float SkyResponseWeight(uint mode, uint ray, uint slice, uint slices)
{
	const int3 axis = TransportAxis[ray];
	const uint band = axis.z < 0 ? 3u : axis.z == 0    ? 0u :
	                                (axis.x || axis.y) ? 1u :
	                                                     2u;
	const float height = float(slice) / max(1u, slices - 1u);
	const float density = dot(ReferenceSkyBoundary.Load(int3(ray, slice, 0)).rgb, TransportLumaWeights);
	return band == (mode & 3u) ? density * ((mode & 4u) ? height : 1.0 - height) : 0.0;
}

RWTexture2D<float4> OutputBasis : register(u3);
[numthreads(14, 1, 1)] void BuildSkyResponse(uint2 p : SV_DispatchThreadID) {
	uint rays, slices;
	ReferenceSkyBoundary.GetDimensions(rays, slices);
	OutputBasis[p] = float4(SkyResponseWeight(SkyResponseIndex, p.x, p.y, slices).xxx, 0.0);
}

Texture2D<float4> RequestedSkyBoundary : register(t43);
Texture2D<float4> LastSkyBoundary : register(t47);
// The eight masks are disjoint in angle, so the positive fit reduces to four
// independent two-variable least squares problems per color channel.
RWTexture2D<float4> SkyResponseFit : register(u0);
groupshared float3 ErrorAndEnergy[4];
[numthreads(4, 1, 1)] void FitSkyResponse(uint band : SV_GroupIndex) {
	uint rays, slices;
	ReferenceSkyBoundary.GetDimensions(rays, slices);
	float aa = 0.0, ab = 0.0, bb = 0.0;
	float3 av = 0.0, bv = 0.0;
	[loop] for (uint z = 0; z < slices; ++z)
	{
		[loop] for (uint ray = 0; ray < TransportDirections; ++ray)
		{
			const float a = SkyResponseWeight(band, ray, z, slices);
			const float b = SkyResponseWeight(band + 4u, ray, z, slices);
			const float weight = TransportQuadWeights[ray];
			const float3 v = RequestedSkyBoundary.Load(int3(ray, z, 0)).rgb;
			aa += weight * a * a;
			ab += weight * a * b;
			bb += weight * b * b;
			av += weight * a * v;
			bv += weight * b * v;
		}
	}
	const float inv = rcp(max(aa * bb - ab * ab, 1e-12));
	float3 lower = (bb * av - ab * bv) * inv;
	float3 upper = (aa * bv - ab * av) * inv;
	upper = lower < 0.0 ? bv / max(bb, 1e-12) : max(0.0, upper);
	lower = (aa * bv - ab * av) < 0.0 ? av / max(aa, 1e-12) : max(0.0, lower);
	SkyResponseFit[uint2(band, 0)] = float4(lower, 0.0);
	SkyResponseFit[uint2(band + 4u, 0)] = float4(upper, 0.0);
	float3 residual = 0.0;
	[loop] for (uint z2 = 0; z2 < slices; ++z2)
	{
		[loop] for (uint k = 0; k < TransportDirections; ++k)
		{
			const float a = SkyResponseWeight(band, k, z2, slices);
			const float b = SkyResponseWeight(band + 4u, k, z2, slices);
			const int3 axis = TransportAxis[k];
			const uint kBand = axis.z < 0 ? 3u : axis.z == 0    ? 0u :
			                                 (axis.x || axis.y) ? 1u :
			                                                      2u;
			if (band == kBand) {
				const float3 v = RequestedSkyBoundary.Load(int3(k, z2, 0)).rgb;
				const float3 last = LastSkyBoundary.Load(int3(k, z2, 0)).rgb;
				residual += TransportQuadWeights[k] * float3(dot(abs(a * lower + b * upper - v), 1.0), dot(v, 1.0), dot(abs(v - last), 1.0));
			}
		}
	}
	ErrorAndEnergy[band] = residual;
	GroupMemoryBarrierWithGroupSync();
	if (band == 0) {
		const float3 totals = ErrorAndEnergy[0] + ErrorAndEnergy[1] + ErrorAndEnergy[2] + ErrorAndEnergy[3];
		const bool changed = SkyResponseIndex != 0u || totals.z > 0.03 * totals.y;
		bool fits = totals.x <= 0.05 * totals.y;
		[unroll] for (uint i = 0; i < 4; ++i)
			fits = fits && ErrorAndEnergy[i].x <= 0.15 * ErrorAndEnergy[i].y + 0.01 * totals.y;
		const float state = changed ? (fits ? 1.0 : 0.0) : -1.0;
		SkyResponseFit[uint2(8, 0)] = float4(state, 0.0, 0.0, 0.0);
	}
}

Texture3D<float4> SkyResponseAtlas : register(t43);
Texture2D<float4> SkyResponseWeights : register(t44);
RWTexture3D<float4> NewSkyResponse : register(u5);
groupshared float4 MixWeights[9];
[numthreads(8, 4, 2)] void MixSkyResponse(uint3 p : SV_DispatchThreadID, uint lane : SV_GroupIndex) {
	if (lane < 9u)
		MixWeights[lane] = SkyResponseWeights.Load(int3(lane, 0, 0));
	GroupMemoryBarrierWithGroupSync();
	if (MixWeights[8].x <= 0.0)
		return;
	uint packedWidth, height, depth;
	NewSkyResponse.GetDimensions(packedWidth, height, depth);
	const uint width = packedWidth / 2u;
	const uint3 lower = p + uint3(width, 0, 0);
	float3 top = 0.0, bottom = 0.0;
	float2 flux = 0.0;
	[unroll] for (uint i = 0; i < 8u; ++i)
	{
		const float4 response = SkyResponseAtlas.Load(int4(p + uint3(i * width, 0, 0), 0));
		const float3 w = MixWeights[i].rgb;
		top += response.x * w;
		bottom += response.y * w;
		flux += response.zw * dot(w, TransportLumaWeights);
	}
	const float2 dipole = clamp(flux / max(dot(0.5 * (top + bottom), TransportLumaWeights), 1e-8), -0.95, 0.95);
	NewSkyResponse[p] = float4(top, dipole.x);
	NewSkyResponse[lower] = float4(bottom, dipole.y);
}
