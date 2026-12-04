// Conservative altitude bounds pyramid for dual-window middle clouds.
// Output RGBA32F:
//   .xy = Near window [minAltRel, maxAltRel] in metres relative to middleLayer.w (reference altitude)
//   .zw = Far window  [minAltRel, maxAltRel] in metres relative to middleLayer.w
// Empty cells store (+1e30, -1e30).

#include "PhysicalSky/CloudBody.hlsli"

static const float MidBoundsHeightScaleMeters = 4000.0;
static const float MidBoundsVirgaScaleMeters = 2000.0;
static const float MidBoundsNoiseMarginMeters = 140.0;

Texture2D<float4> TexNearGeo : register(t99);
Texture2D<float4> TexFarGeo : register(t102);
Texture2D<float> TexNearVirga : register(t119);
Texture2D<float> TexFarVirga : register(t120);
Texture2D<float4> Bounds : register(t105);
RWTexture2D<float4> OutputBounds : register(u5);

groupshared float4 SharedBounds[64];

float2 AccumulateWindowBounds(Texture2D<float4> geoTex, Texture2D<float> virgaTex, uint2 group, uint2 thread, uint2 tiles)
{
	uint2 geoSize;
	geoTex.GetDimensions(geoSize.x, geoSize.y);
	if (geoSize.x == 0u || geoSize.y == 0u)
		return float2(1e30, -1e30);

	const int padding = int(CloudColumnFilterPadding);
	const int2 first = max(int2(group * geoSize / tiles) - padding, 0);
	const int2 end = min(int2(((group + 1u) * geoSize + tiles - 1u) / tiles) + padding, int2(geoSize));

	float2 bounds = float2(1e30, -1e30);
	for (int y = first.y + int(thread.y); y < end.y; y += 8) {
		for (int x = first.x + int(thread.x); x < end.x; x += 8) {
			const float4 geo = geoTex.Load(int3(x, y, 0));
			if (geo.x > 0.0) {
				const float invF = rcp(geo.x);
				const float zBaseM = (geo.y * invF - 0.5) * MidBoundsHeightScaleMeters;
				const float thickM = clamp(geo.z * invF * MidBoundsHeightScaleMeters, 40.0, MidBoundsHeightScaleMeters);
				const float virgaDropM = saturate(virgaTex.Load(int3(x, y, 0)) * invF) * MidBoundsVirgaScaleMeters;
				bounds.x = min(bounds.x, zBaseM - virgaDropM - MidBoundsNoiseMarginMeters);
				bounds.y = max(bounds.y, zBaseM + thickM + MidBoundsNoiseMarginMeters);
			}
		}
	}
	return bounds;
}

[numthreads(8, 8, 1)] void main(uint2 group : SV_GroupID, uint2 thread : SV_GroupThreadID, uint lane : SV_GroupIndex) {
	uint2 tiles;
	OutputBounds.GetDimensions(tiles.x, tiles.y);
	const float2 nearB = AccumulateWindowBounds(TexNearGeo, TexNearVirga, group, thread, tiles);
	const float2 farB = AccumulateWindowBounds(TexFarGeo, TexFarVirga, group, thread, tiles);
	SharedBounds[lane] = float4(nearB, farB);
	GroupMemoryBarrierWithGroupSync();

	[unroll] for (uint stride = 32u; stride > 0u; stride >>= 1u)
	{
		if (lane < stride) {
			const float4 a = SharedBounds[lane];
			const float4 b = SharedBounds[lane + stride];
			SharedBounds[lane] = float4(min(a.x, b.x), max(a.y, b.y), min(a.z, b.z), max(a.w, b.w));
		}
		GroupMemoryBarrierWithGroupSync();
	}
	if (lane == 0u)
		OutputBounds[group] = SharedBounds[0];
}

	[numthreads(8, 8, 1)] void reduceBounds(uint2 pixel : SV_DispatchThreadID)
{
	uint2 size;
	OutputBounds.GetDimensions(size.x, size.y);
	if (any(pixel >= size))
		return;
	const uint2 p = pixel * 2u;
	const float4 a = Bounds.Load(int3(p, 0));
	const float4 b = Bounds.Load(int3(p + uint2(1, 0), 0));
	const float4 c = Bounds.Load(int3(p + uint2(0, 1), 0));
	const float4 d = Bounds.Load(int3(p + 1u, 0));
	OutputBounds[pixel] = float4(
		min(min(a.x, b.x), min(c.x, d.x)),
		max(max(a.y, b.y), max(c.y, d.y)),
		min(min(a.z, b.z), min(c.z, d.z)),
		max(max(a.w, b.w), max(c.w, d.w)));
}
