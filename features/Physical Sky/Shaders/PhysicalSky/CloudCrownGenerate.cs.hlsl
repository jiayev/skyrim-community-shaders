#include "PhysicalSky/CloudBody.hlsli"

cbuffer CrownParameters : register(b1)
{
	float2 SpanMeters;
	float2 OriginMeters;
	float TransportPhase;
	uint Band;
};

Texture2D<float> Parent : register(t0);
Texture3D<float> Worley : register(t1);
SamplerState LinearWrap : register(s0);
RWTexture2D<float> Crown : register(u0);
groupshared uint OccupiedTop[8];

float WetAir(float3 p, uint width)
{
	const float2 uv = (p.xy - OriginMeters) / SpanMeters + 0.5;
	if (p.z <= 0.0 || p.z >= BodyHeight || any(uv < 0.0) || any(uv > 1.0))
		return 0.0;
	return SampleBodyAir(Parent, LinearWrap, width, uv, p.z);
}

float LiftSurplus(float air, float z)
{
	const float deficit = 72.0 + 0.28 * z;
	return (z + deficit) * air - deficit;
}

float3 EddyJitter(int3 cell)
{
	uint3 v = asuint(cell) * 1664525u + 1013904223u;
	v.x += v.y * v.z;
	v.y += v.z * v.x;
	v.z += v.x * v.y;
	v ^= v >> 16u;
	v.x += v.y * v.z;
	v.y += v.z * v.x;
	v.z += v.x * v.y;
	return float3(v >> 8u) * (1.0 / 16777216.0) - 0.5;
}

// Sample compact cellular noise at wet source sites. The squared-distance
// kernel can expand from a supported site in any direction. Taking its union
// with the parent preserves the supplied interior between neighbouring lobes.
float GrowCrown(float3 pos, float parent, uint width)
{
	const float spacing = Band == 0u ? 1.04 * BodyFeederSpacing : 0.51 * BodyFeederSpacing;
	const float3x3 frame = float3x3(2, -2, 1, 1, 2, 2, -2, -1, 2) / 3.0;
	const float3 shift = Band == 0u ? float3(0.24, 0.61, 0.37) : float3(0.73, 0.18, 0.53);
	const float3 cellPos = mul(frame, pos) / spacing + shift;
	const int3 cell = int3(floor(cellPos));
	float result = parent;
	// Jitter is at most 0.20 spacings per axis and the support is at most
	// 0.79 spacings. Only the eight surrounding lattice vertices can reach us.
	[loop] for (uint i = 0u; i < 8u; ++i)
	{
		const int3 site = cell + int3(i & 1u, (i >> 1u) & 1u, i >> 2u);
		const float3 delta = mul(float3(site) - cellPos + 0.40 * EddyJitter(site), frame) * spacing;
		const float dist2 = dot(delta, delta);
		const float support = 0.79 * spacing;
		if (dist2 >= support * support)
			continue;
		const float3 root = pos + delta;
		const float air = WetAir(root, width);
		const float surplus = LiftSurplus(air, root.z);
		if (surplus <= 0.0 || air <= result)
			continue;
		const float activity = Worley.SampleLevel(LinearWrap, root.zxy / (4.4 * spacing) + shift, 3.0);
		const float radius = support * smoothstep(160.0, 890.0, root.z) * smoothstep(0.0, 340.0, surplus) *
		                     lerp(0.55, 1.0, smoothstep(0.32, 0.72, activity));
		if (dist2 >= radius * radius)
			continue;
		// Probe along the route into the lobe. A narrow or drying tongue
		// supplies less growth than an equally moist point inside a thick core.
		const float3 neck = lerp(root, pos, 1.0 / 2.4);
		const float rooted = smoothstep(0.0, 140.0, LiftSurplus(WetAir(neck, width), neck.z));
		const float kernel = 1.0 - smoothstep(0.0, 1.0, dist2 / (radius * radius));
		result = max(result, air * rooted * kernel);
	}
	return result;
}

[numthreads(4, 2, 64)] void growCrown(uint3 id : SV_DispatchThreadID, uint3 local : SV_GroupThreadID) {
	uint w, h;
	Crown.GetDimensions(w, h);
	const uint width = w / 8u;
	const uint column = local.x + 4u * local.y;
	if (local.z == 0u)
		OccupiedTop[column] = 0u;
	GroupMemoryBarrierWithGroupSync();
	if (all(id.xy < width) && id.z < BodyLevels) {
		const float3 p = float3((id.xy + 0.5 - 0.5 * width) * (SpanMeters / width) + OriginMeters, BodySampleHeight(id.z + 0.5));
		const uint2 texel = BodyTile(id.z, width) + id.xy;
		const float parent = Parent.Load(int3(texel, 0));
		const float q = GrowCrown(p, parent, width);
		Crown[texel] = q;
		if (q > 0.0)
			InterlockedMax(OccupiedTop[column], id.z + 1u);
	}
	GroupMemoryBarrierWithGroupSync();
	if (local.z == 0u && all(id.xy < width)) {
		const uint top = OccupiedTop[column];
		Crown[BodyTile(BodyLevels, width) + id.xy] = top ? min(BodyHeight, BodySampleHeight(top + 1.0) + BodyMaxLift + 4.0) : 0.0;
	}
}
