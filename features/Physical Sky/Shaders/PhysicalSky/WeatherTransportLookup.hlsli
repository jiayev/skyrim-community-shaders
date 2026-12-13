#ifndef PHYSICAL_SKY_WEATHER_TRANSPORT_LOOKUP
#define PHYSICAL_SKY_WEATHER_TRANSPORT_LOOKUP

#include "PhysicalSky/WeatherTransportCommon.hlsli"

Texture2D<float4> WeatherTransportGrid : register(t47);
Texture3D<float4> WeatherTransportField : register(t48);
Texture2D<float4> PreviousTransportGrid : register(t49);
Texture3D<float4> PreviousTransportField : register(t50);
Texture2D<float> WeatherNarrowPhase : register(t51);
Texture3D<float4> WeatherSkyField : register(t52);
Texture3D<float4> PreviousSkyField : register(t53);

cbuffer WeatherTransportView : register(b8)
{
	uint WeatherPublishedLevels;
	uint WeatherPreviousLevels;
	float WeatherTransportBlend;
	float WeatherSkyBroadMean;
	uint WeatherSkyPublishedLevels;
	uint WeatherSkyPreviousLevels;
	float2 WeatherTransportViewPad;
	float4 WeatherTransportPhaseLut[16];
	float4 WeatherTransportRootUpdate;
};

struct WeatherSolarDisk
{
	float radius;
	float minimumMidpoint;
	float3 view;
	float broadPhase;
	float angle;
	float4 phaseW0;
	float4 phaseW1;
	float4 phaseW2;
	float2 phaseW3;
	float skyUpperW;
};

float SampleTransportCapPhase(float cosine)
{
	const float x = saturate(0.5 * cosine + 0.5) * 63.0;
	const uint i0 = min(uint(x), 62u);
	const uint i1 = i0 + 1u;
	const float v0 = WeatherTransportPhaseLut[i0 >> 2u][i0 & 3u];
	const float v1 = WeatherTransportPhaseLut[i1 >> 2u][i1 & 3u];
	return lerp(v0, v1, x - float(i0));
}

void FillWeatherSolarDiskPhase(inout WeatherSolarDisk disk)
{
	float w[TransportDirections];
	float wSum = 0.0;
	float wUp = 0.0;
	[unroll] for (uint k = 0; k < TransportDirections; ++k)
	{
		const float3 d = normalize(float3(TransportAxis[k]));
		w[k] = TransportQuadWeights[k] * SampleTransportCapPhase(dot(disk.view, d));
		wSum += w[k];
		if (TransportAxis[k].z > 0)
			wUp += w[k];
		else if (TransportAxis[k].z == 0)
			wUp += 0.5 * w[k];
	}
	const float invSum = rcp(max(wSum, 1e-20));
	disk.phaseW0 = float4(w[0], w[1], w[2], w[3]) * invSum;
	disk.phaseW1 = float4(w[4], w[5], w[6], w[7]) * invSum;
	disk.phaseW2 = float4(w[8], w[9], w[10], w[11]) * invSum;
	disk.phaseW3 = float2(w[12], w[13]) * invSum;
	disk.skyUpperW = wUp * invSum;
}

WeatherSolarDisk MakeWeatherSolarDisk(CloudLayer cloud, float3 view)
{
	WeatherSolarDisk disk = (WeatherSolarDisk)0;
	disk.view = view;

	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	const float cosine = clamp(dot(view, info.dirlightDir), -1.0, 1.0);
	disk.broadPhase = Phase::Draine(cosine, info.lowCloudPhase.y, info.lowCloudPhase.z);
	const float edge = 0.5 * sqrt(sqrt(1.0 - abs(cosine)));
	disk.angle = ((cosine >= 0.0 ? edge : 1.0 - edge) * 2047.0 + 0.5) / 2048.0;

	// Precompute normalized spherical-cap-averaged Draine weights for all 14 incoming
	// flight ordinates once per pixel so the raymarch inner loop is branchless.
	float w[TransportDirections];
	float wSum = 0.0;
	float wUp = 0.0;
	[unroll] for (uint k = 0; k < TransportDirections; ++k)
	{
		const float3 d = normalize(float3(TransportAxis[k]));
		w[k] = TransportQuadWeights[k] * SampleTransportCapPhase(dot(view, d));
		wSum += w[k];
		if (TransportAxis[k].z > 0)
			wUp += w[k];
		else if (TransportAxis[k].z == 0)
			wUp += 0.5 * w[k];
	}
	const float invSum = rcp(max(wSum, 1e-20));
	disk.phaseW0 = float4(w[0], w[1], w[2], w[3]) * invSum;
	disk.phaseW1 = float4(w[4], w[5], w[6], w[7]) * invSum;
	disk.phaseW2 = float4(w[8], w[9], w[10], w[11]) * invSum;
	disk.phaseW3 = float2(w[12], w[13]) * invSum;
	disk.skyUpperW = wUp * invSum;
#ifndef CLOUD_REFLECTION
	disk.radius = tan(SharedData::physSkyData.diskAngularRadius[CloudDiskIndex()]);
	uint width, height, depth, mips;
	TexWeatherDirectLight.GetDimensions(0u, width, height, depth, mips);
	disk.minimumMidpoint = 0.25 * max(cloud.highestAltitude - cloud.lowestAltitude, 1.0) / max(disk.radius * depth, 1e-8);
#endif
	return disk;
}

float3 SampleSolarTransportLevel(Texture3D<float4> field, float3 uvRaw, uint level, WeatherSolarDisk disk)
{
	const float3 halfTexel = 0.5 / float3(TransportDims);
	const float3 uv = clamp(uvRaw, halfTexel, 1.0 - halfTexel);
	const float z = (uv.z + float(level)) / float(TransportLevels);
	const float x0 = uv.x * 0.25;
	const float4 f0 = field.SampleLevel(TransmittanceSampler, float3(x0 + 0.00, uv.y, z), 0);
	const float4 f1 = field.SampleLevel(TransmittanceSampler, float3(x0 + 0.25, uv.y, z), 0);
	const float4 f2 = field.SampleLevel(TransmittanceSampler, float3(x0 + 0.50, uv.y, z), 0);
	const float4 f3 = field.SampleLevel(TransmittanceSampler, float3(x0 + 0.75, uv.y, z), 0);
	const float value = dot(f0, disk.phaseW0) + dot(f1, disk.phaseW1) + dot(f2, disk.phaseW2) + dot(f3.xy, disk.phaseW3);
	const float meanL = dot(f0, float4(TransportQuadWeights[0], TransportQuadWeights[1], TransportQuadWeights[2], TransportQuadWeights[3])) +
	                    dot(f1, float4(TransportQuadWeights[4], TransportQuadWeights[5], TransportQuadWeights[6], TransportQuadWeights[7])) +
	                    dot(f2, float4(TransportQuadWeights[8], TransportQuadWeights[9], TransportQuadWeights[10], TransportQuadWeights[11])) +
	                    dot(f3.xy, float2(TransportQuadWeights[12], TransportQuadWeights[13]));
	const float meanG = max(0.0, (meanL - TransportLumaWeights.r * f3.z - TransportLumaWeights.b * f3.w) / TransportLumaWeights.g);
	return (value / max(meanL, 1e-20)) * float3(f3.z, meanG, f3.w);
}

float3 SampleSkyTransportLevel(Texture3D<float4> skyField, float3 uvRaw, uint level, WeatherSolarDisk disk)
{
	const float3 halfTexel = 0.5 / float3(TransportSkyDims);
	const float3 uv = clamp(uvRaw, halfTexel, 1.0 - halfTexel);
	const float z = (uv.z + float(level)) / float(TransportLevels);
	const float4 s0 = skyField.SampleLevel(TransmittanceSampler, float3(uv.x * 0.5, uv.y, z), 0);
	const float4 s1 = skyField.SampleLevel(TransmittanceSampler, float3(uv.x * 0.5 + 0.5, uv.y, z), 0);
	const float3 base = lerp(s1.rgb, s0.rgb, disk.skyUpperW);
	const float horizMod = max(0.15, 1.0 + (3.0 * WeatherSkyBroadMean) * dot(disk.view.xy, float2(s0.a, s1.a)));
	return base * horizMod;
}

float3 WeatherTransportPosition(Texture2D<float4> grid, float3 pos, VolumetricCloudData info)
{
	const float4 frame = grid.Load(int3(5, 0, 0));
	// Convert curved-Earth world position to wind-frame horizontal XY and curved altitude above shell base.
	const float3 shifted = ShiftWeatherCloudPosition(pos, frame.xy - info.noiseWindOffset, info.cloudCurvatureRadius, frame.z);
	const float alt = WeatherCloudAltitude(shifted, frame.z);
	return float3(shifted.xy, alt) * GAME_UNIT_TO_M;
}

float4 WeatherTransportCell(Texture2D<float4> grid, float3 world, uint level)
{
	const float3 dims = float3(TransportDims);
	const float4 layout = grid.Load(int3(level, 0, 0));
	const float4 zMeta = grid.Load(int3(3, 0, 0));
	const float3 step = float3(layout.w, layout.w, max(zMeta.x, 1.0));
	const float3 uv = (world - layout.xyz) / (dims * step);
	// Origins scroll in two-cell increments. Only the address should move
	// with a scroll. Blend in the continuous camera frame, leaving room for
	// the 1.5-cell hysteresis and the wider sky reconstruction footprint.
	const float2 offset = abs(world.xy - grid.Load(int3(6, 0, 0)).xy) / layout.w;
	const float radius = max(offset.x, offset.y);
	const float wXY = level == 0u ? 1.0 - smoothstep(30.0, 31.0, radius) :
	                                1.0 - smoothstep(24.0, 29.0, radius);
	const float edgeZ = dims.z * min(uv.z, 1.0 - uv.z);
	const float wZ = level == 0u ? smoothstep(-1.0, 0.5, edgeZ) : 1.0;
	return float4(uv, wXY * wZ);
}

void SampleTransportedLight(float3 pos, WeatherSolarDisk disk, bool wantSolar, bool wantSky, out float3 solar, out float3 sky)
{
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	const uint2 published = uint2(wantSolar ? WeatherPublishedLevels : 0u, wantSky ? WeatherSkyPublishedLevels : 0u);
	solar = 0.0;
	sky = 0.0;
	const uint maxLevel = max(published.x, published.y);
	if (maxLevel == 0u) {
		if (wantSky)
			sky = WeatherAmbientSample(pos).rgb;
		return;
	}
	const float3 world = WeatherTransportPosition(WeatherTransportGrid, pos, info);
	float2 remaining = float2(published > 0u);
	[loop] for (int i = int(maxLevel) - 1; i >= 0 && any(remaining > 1e-5); --i)
	{
		const uint level = uint(i);
		float2 weight = remaining * float2(level < published);
		[branch] if (any(weight > 1e-5))
		{
			const float4 cell = WeatherTransportCell(WeatherTransportGrid, world, level);
			weight *= cell.w;
			if (weight.x > 1e-5)
				solar += weight.x * SampleSolarTransportLevel(WeatherTransportField, cell.xyz, level, disk);
			if (weight.y > 1e-5)
				sky += weight.y * SampleSkyTransportLevel(WeatherSkyField, cell.xyz, level, disk);
			remaining = max(0.0, remaining - weight);
		}
	}
	if (wantSolar)
		solar *= dot(GetCloudDirectionalLightColor(), TransportLumaWeights);
	const float skyFallback = remaining.y + (wantSky && published.y == 0u ? 1.0 : 0.0);
	if (wantSky && skyFallback > 1e-5)
		sky += skyFallback * WeatherAmbientSample(pos).rgb;
}

void SampleTransportedLightAt(float3 solarPos, float3 skyPos, WeatherSolarDisk disk, bool wantSolar, bool wantSky, out float3 solar, out float3 sky)
{
	solar = 0.0;
	sky = 0.0;
	float3 unusedA, unusedB;
	[branch] if (wantSolar)
		SampleTransportedLight(solarPos, disk, true, false, solar, unusedA);
	[branch] if (wantSky)
		SampleTransportedLight(skyPos, disk, false, true, unusedB, sky);
}

float3 SampleTransportedSunlight(float3 pos, WeatherSolarDisk disk)
{
	float3 solar, unusedSky;
	SampleTransportedLight(pos, disk, true, false, solar, unusedSky);
	return solar;
}

float3 SampleTransportedSky(float3 pos, WeatherSolarDisk disk)
{
	if (WeatherSkyPublishedLevels == 0u)
		return WeatherAmbientSample(pos).rgb;
	float3 unusedSolar, sky;
	SampleTransportedLight(pos, disk, false, true, unusedSolar, sky);
	return sky;
}

#endif
