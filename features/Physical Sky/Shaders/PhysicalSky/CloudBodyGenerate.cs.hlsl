#include "PhysicalSky/CloudBody.hlsli"

cbuffer BodyParameters : register(b1)
{
	float2 SpanMeters;
	float2 OriginMeters;
	float TransportPhase;
	uint RowOffset;
};
Texture2D<float4> Sources : register(t0);
Texture3D<float4> Air : register(t1);
SamplerState WrapSampler : register(s0);
SamplerState BorderSampler : register(s1);
RWTexture2D<float> BodyAtlas : register(u0);

// Filter footprint, depth, billow and headroom over the same area. For
// rectangular registrations several samples cover the longer texture axis.
float4 MeanFeeder(float2 uv, float width)
{
	const float2 size = width / SpanMeters;
	uint sourceWidth, sourceHeight;
	Sources.GetDimensions(sourceWidth, sourceHeight);
	const float isotropic = max(rcp(float(sourceWidth)), max(min(size.x, size.y), 0.25 * max(size.x, size.y)));
	const float mip = log2(sourceWidth * isotropic);
	const float2 axis = 0.5 * max(0.0, size - isotropic);
	float4 mean;
	[branch] if (any(axis > 1e-6))
	{
		mean = 0.25 * (Sources.SampleLevel(BorderSampler, uv - axis, mip) +
						  Sources.SampleLevel(BorderSampler, uv - axis / 3.0, mip) +
						  Sources.SampleLevel(BorderSampler, uv + axis / 3.0, mip) +
						  Sources.SampleLevel(BorderSampler, uv + axis, mip));
	}
	else
	{
		mean = Sources.SampleLevel(BorderSampler, uv, mip);
	}
	return mean;
}

static const float FeederSpacing = 1320.0;
struct ThermalRelease
{
	float2 excursion;
	float radius;
	float reach;
	float moisture;
};

// Share the 7x7 feeder-cell neighbourhood across a 4x2 tile of columns (~4x fewer MeanFeeder fetches).
static const uint BodyTileX = 4u;
static const uint BodyTileY = 2u;
static const uint BodyColumnsPerGroup = BodyTileX * BodyTileY;
groupshared float2 SharedInletGrid[49];
groupshared float2 SharedRadiusMoist[49];
groupshared ThermalRelease SharedReleases[49][2];
groupshared uint Nearby[BodyColumnsPerGroup];
groupshared uint OccupiedTop[BodyColumnsPerGroup];

float3 FeederVariation(int2 cell)
{
	uint3 h = asuint(int3(cell, cell.x + cell.y));
	h = (h ^ (h.zxy >> 8u)) * 1103515245u;
	h = (h ^ (h.zxy >> 8u)) * 1103515245u;
	return float3(h) * (1.0 / 4294967296.0);
}

float PlumeFraction(float2 offset, float z, float radius, float reach)
{
	const float height = z / max(1.0, reach);
	const float width = max(1.0, radius * (0.58 + 0.54 * saturate(height)));
	const float cap = max(0.0, 1.0 - (reach - z) / width);
	return saturate(1.0 - dot(offset, offset) / (width * width) - cap * cap);
}

[numthreads(BodyTileX, BodyTileY, 64)] void buildCloudBody(uint2 group : SV_GroupID, uint3 local : SV_GroupThreadID, uint flat : SV_GroupIndex) {
	const uint column = local.y * BodyTileX + local.x;
	const uint lane = local.z;
	const uint2 pixel = uint2(group.x * BodyTileX + local.x, RowOffset + group.y * BodyTileY + local.y);
	uint w, h;
	BodyAtlas.GetDimensions(w, h);
	const uint width = w / 8u;
	const float2 uv = (pixel + 0.5) / width;
	const float z = BodySampleHeight(lane + 0.5);
	const float2 world = (float2(pixel) + 0.5 - 0.5 * width) * (SpanMeters / width) + OriginMeters;
	const float2 along = float2(0.8, 0.6);
	const float2 across = float2(-0.6, 0.8);
	const float2 grid = float2(dot(world, along), dot(world, across)) / FeederSpacing;

	const float2 centerPixel = float2(group.x * BodyTileX + 0.5 * BodyTileX, RowOffset + group.y * BodyTileY + 0.5 * BodyTileY);
	const float2 centerWorld = (centerPixel - 0.5 * width) * (SpanMeters / width) + OriginMeters;
	const int2 baseCell = int2(floor(float2(dot(centerWorld, along), dot(centerWorld, across)) / FeederSpacing));

	if (lane == 0u) {
		Nearby[column] = 0u;
		OccupiedTop[column] = 0u;
	}
	if (flat < 49u) {
		const int2 rel = int2(flat % 7u, flat / 7u) - 3;
		const int2 cell = baseCell + rel;
		const float3 variation = FeederVariation(cell);
		const float2 cellGridPos = (float2(cell) + 0.15 + 0.70 * variation.xy) * FeederSpacing;
		const float2 cellWorld = cellGridPos.x * along + cellGridPos.y * across;
		const float2 sourceUV = (cellWorld - OriginMeters) / SpanMeters + 0.5;
		// Locate the inflow at the moisture centroid of the supplying area.
		// A narrow filament grazing that area contributes little mass.
		const float halfWidth = FeederSpacing * (0.38 + 0.13 * variation.z);
		float4 patch = 0.0;
		float2 firstMoment = 0.0;
		[unroll] for (uint k = 0u; k < 4u; ++k)
		{
			const float2 delta = (float2(k & 1u, k >> 1u) - 0.5) * halfWidth;
			const float4 sample = MeanFeeder(sourceUV + (delta.x * along + delta.y * across) / SpanMeters, halfWidth);
			firstMoment += delta * sample.x;
			patch += sample;
		}
		const float2 inletGridPos = cellGridPos + firstMoment / max(patch.x, 1e-8);
		patch *= 0.25;
		const float invMass = rcp(max(patch.x, 1e-8));
		const float meanRise = BodyHeight * patch.y * invMass;
		const float reserve = BodyHeight * patch.w * invMass;
		const float mass = patch.x * CloudSourceActivity(patch, invMass, meanRise);
		const float radius = min(1080.0, (290.0 + min(730.0, 0.31 * meanRise)) * (0.80 + 0.45 * variation.z) * sqrt(mass));
		// Unspent buoyancy and the mixing length of the inlet both limit ascent.
		const float phase = frac(max(0.0, TransportPhase)) + variation.x + variation.z;
		const float potential = min(meanRise + reserve * mass * 0.78, 260.0 + 4.0 * radius);
		const float moist = mass * reserve / (380.0 + reserve);
		const float angle = 6.2831853 * variation.y;
		const float2 axis = float2(cos(angle), sin(angle));
		SharedInletGrid[flat] = inletGridPos;
		SharedRadiusMoist[flat] = float2(radius, moist);
		// Successive releases share an inlet. Each rises and broadens, then
		// loses moisture at its attained height as the next release catches up.
		[unroll] for (uint pulseIndex = 0u; pulseIndex < 2u; ++pulseIndex)
		{
			const float age = frac(phase + 0.5 * pulseIndex);
			const float riseFraction = smoothstep(0.0, 0.68, age);
			ThermalRelease head;
			head.radius = radius * (0.57 + 0.53 * riseFraction);
			head.reach = potential * riseFraction;
			head.moisture = moist * smoothstep(0.0, 0.16, age) * (1.0 - smoothstep(0.58, 1.0, age));
			head.excursion = (pulseIndex == 0u ? 0.65 : -0.57) * radius * axis;
			SharedReleases[flat][pulseIndex] = head;
		}
	}
	GroupMemoryBarrierWithGroupSync();

	const int2 colShift = clamp(int2(floor(grid)) - baseCell, -1, 1);
	if (lane < 25u) {
		const int2 offset = int2(lane % 5u, lane / 5u) - 2;
		const int2 idx2 = colShift + offset + 3;
		const uint cellIdx = uint(idx2.y * 7 + idx2.x);
		const float2 rm = SharedRadiusMoist[cellIdx];
		const float2 centre = SharedInletGrid[cellIdx] - grid * FeederSpacing;
		// Maximum excursion + expanded plume radius, plus transport displacement.
		if (rm.y > 0.0 && length(centre) < (0.65 + 1.12 * 1.10) * rm.x + 570.0)
			InterlockedOr(Nearby[column], 1u << lane);
	}
	GroupMemoryBarrierWithGroupSync();

	float3 travel = 0.0;
	float moistPulse = 0.5;
	[branch] if (TransportPhase >= 0.0)
	{
		const float2 xy = float2(dot(world, along), dot(world, across)) / 6900.0;
		const float level = (5.5 + min(18.5, z / 195.0)) / 32.0;
		const float4 parcel = ReadConvectiveAir(Air, WrapSampler, xy, level, TransportPhase);
		travel = (parcel.rgb - 0.5) / float3(1.5, 1.5, 0.85);
		// The tracer locates recent moist thermals throughout the volume.
		// Neutral air at the same height can retain the earlier cloud wake.
		moistPulse = parcel.a;
	}

	// Air at the inlet has not travelled yet. Aloft, entrainment widens
	// the feeding area and a parcel can project beyond the local footprint.
	const float rise = z / (z + 750.0);
	const float2 upstream = uv + rise * 1850.0 * (travel.x * along + travel.y * across) / SpanMeters;
	const float4 inlet = MeanFeeder(upstream, 270.0 + 0.25 * z + 470.0 * z / (z + 460.0));
	const float inv = rcp(max(inlet.x, 1e-8));
	const float depth = BodyHeight * inlet.y * inv;
	const float feed = inlet.x * CloudSourceActivity(inlet, inv, depth);
	// Background air and pulses are drawn from the same humid layer. The
	// visible head includes their overlap with older cloud and diluted wakes.
	const float departure = max(0.70 * z, z - rise * 1300.0 * travel.z);
	const float ascent = departure / max(1.0, depth * (0.80 + 0.20 * moistPulse));
	float retained = feed * saturate(1.0 - ascent * ascent);
	const float2 gridMeters = grid * FeederSpacing + rise * 1200.0 * travel.xy;
	[loop] for (uint bits = Nearby[column]; bits != 0u; bits &= bits - 1u)
	{
		const uint i = firstbitlow(bits);
		const int2 offset = int2(i % 5u, i / 5u) - 2;
		const int2 idx2 = colShift + offset + 3;
		const uint cellIdx = uint(idx2.y * 7 + idx2.x);
		const float2 offsetM = SharedInletGrid[cellIdx] - gridMeters;
		[unroll] for (uint pulseIndex = 0u; pulseIndex < 2u; ++pulseIndex)
		{
			const ThermalRelease head = SharedReleases[cellIdx][pulseIndex];
			if (departure < head.reach) {
				const float spread = smoothstep(0.0, head.reach + 1.0, departure);
				const float plume = PlumeFraction(offsetM + spread * head.excursion, departure, head.radius, head.reach);
				const float air = plume * head.moisture * lerp(0.65, 1.0, moistPulse);
				retained += (1.0 - retained) * air;
			}
		}
	}
	if (lane < BodyLevels && pixel.x < width && pixel.y < width) {
		BodyAtlas[BodyTile(lane, width) + pixel] = retained;
		if (retained > 0.0)
			InterlockedMax(OccupiedTop[column], lane + 1u);
	}
	GroupMemoryBarrierWithGroupSync();
	if (lane == 0u && pixel.x < width && pixel.y < width) {
		const uint top = OccupiedTop[column];
		// Include vertical interpolation, the largest upward displacement and R16F rounding.
		BodyAtlas[BodyTile(BodyLevels, width) + pixel] = top > 0u ? min(BodyHeight, BodySampleHeight(top + 1.0) + BodyMaxLift + 4.0) : 0.0;
	}
}
