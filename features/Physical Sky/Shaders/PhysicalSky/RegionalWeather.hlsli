#ifndef PHYSICAL_SKY_REGIONAL_WEATHER_HLSLI
#define PHYSICAL_SKY_REGIONAL_WEATHER_HLSLI

// Both generators query the same low-layer air mass. The middle layer supplies
// its accumulated displacement relative to that air mass, in metres.
struct RegionalWeather
{
	float strength;
	float fronts;
	float2 normal;
	float inverseScale;
	float displacement;
	float2 windDelta;
	uint seed;
	float3 padding;
};

float RegionHash(int2 cell, uint seed)
{
	uint h = asuint(cell.x) * 0x9e3779b9u ^ asuint(cell.y) * 0x85ebca6bu ^ seed;
	h = (h ^ (h >> 16)) * 0x7feb352du;
	h = (h ^ (h >> 15)) * 0x846ca68bu;
	return float((h ^ (h >> 16)) >> 8) / 16777216.0;
}

float RegionNoise(float2 p, uint seed)
{
	const int2 c = int2(floor(p));
	const float2 t = smoothstep(0.0, 1.0, frac(p));
	return lerp(lerp(RegionHash(c, seed), RegionHash(c + int2(1, 0), seed), t.x),
		lerp(RegionHash(c + int2(0, 1), seed), RegionHash(c + 1, seed), t.x), t.y);
}

// Low moisture, middle moisture, ascent, and potential for a deep updraft.
float4 RegionalEnvironment(float2 metres, RegionalWeather r)
{
	const float2 xy = metres + r.windDelta;
	const float2 tangent = float2(-r.normal.y, r.normal.x);
	const float2 p = float2(dot(xy, r.normal) - r.displacement, dot(xy, tangent)) * r.inverseScale;
	const float bend = RegionNoise(p * float2(0.8, 1.9) + 0.5, r.seed);
	const float pocket = RegionNoise(p * 2.8 + float2(0.7, 0.2), r.seed ^ 0x3b95u);
	const float middle = RegionNoise(p * 1.9 + float2(1.8, 0.7), r.seed ^ 0xc3b1u);
	// A wavering frontal zone and a broader elevated moist tongue ahead of it.
	// Each wet sector can widen, turn or break up along the front. The long
	// deformation also varies the distance to the next boundary downwind.
	const float broad = RegionNoise(p * float2(0.92, 0.65) + 1.3, r.seed ^ 0x428bu);
	const float phase = p.x + 0.64 * (broad - 0.5) + 0.40 * (bend - 0.5) + 0.085 * (pocket - 0.5);
	const float wave = sin(6.2831853 * phase);
	const float elevated = sin(6.2831853 * (phase + 0.085));
	const float front = r.fronts * (0.60 + 0.40 * smoothstep(0.12, 0.65, broad));
	const float ascent = lerp(middle, exp2(-9.0 * elevated * elevated), front);
	const float low = lerp(smoothstep(0.17, 0.83, pocket), smoothstep(-0.36, 0.36, wave), front);
	const float mid = lerp(smoothstep(0.18, 0.82, 0.76 * middle + 0.24 * pocket),
		smoothstep(-0.53, 0.53, elevated + 0.45 * (middle - 0.5)), front);
	// Elevated instability can occur on either side of the moisture boundary.
	// Moist but capped air can therefore carry a layered deck without towers.
	const float instability = RegionNoise(p * float2(2.7, 3.4) + float2(4.1, 0.8), r.seed ^ 0xf13bu);
	return float4(low, mid, ascent, instability);
}

float RegionalCoverage(float baseline, float moisture, float strength)
{
	// The local condensation threshold spans part of the regional humidity
	// distribution. Both the clear and fully saturated endpoints stay exact.
	const float threshold = saturate((baseline - 0.68 * (1.0 - moisture)) / 0.32);
	// Even inside a moist sector, individual thermals still compete for water.
	// A partly cloudy preset should not flatten into a uniformly saturated deck.
	const float local = threshold - 0.38 * max(threshold - baseline, 0.0);
	return lerp(baseline, local, strength);
}

float2 RegionalDetailUV(float2 metres, float2 tileSpan, RegionalWeather r)
{
	const float2 p = metres / 46000.0;
	const float2 offset = float2(RegionNoise(p, r.seed ^ 0x9e31u), RegionNoise(p, r.seed ^ 0x71aeu)) - 0.5;
	const float2 cross = float2(p.x + 0.65 * p.y, p.y - 0.65 * p.x) * 2.1;
	const float2 banks = float2(RegionNoise(cross, r.seed ^ 0x31b7u), RegionNoise(cross, r.seed ^ 0x029fu)) - 0.5;
	const float2 warp = (0.76 * offset + 0.18 * banks) * min(tileSpan, 32000.0) * r.strength;
	return frac((metres + warp) / tileSpan + 0.5);
}
#endif
