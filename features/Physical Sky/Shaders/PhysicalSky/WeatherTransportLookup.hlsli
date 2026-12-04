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
static const float WeatherTransportGuardCells = 6.0;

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
	float4 WeatherTransportRootUpdate;  // solar fade, sky fade, rapid refresh enabled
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
	return ShiftWeatherCloudPosition(pos, frame.xy - info.noiseWindOffset, info.cloudCurvatureRadius, frame.z) * GAME_UNIT_TO_M;
}

float4 WeatherTransportCell(Texture2D<float4> grid, float3 world, uint level)
{
	const float3 dims = float3(TransportDims);
	const float4 layout = grid.Load(int3(level, 0, 0));
	const float3 uv = (world - layout.xyz) / (dims * layout.w);
	const float3 edge = dims * min(uv, 1.0 - uv);
	const float verticalScale = max(1.5, 8.0 * WeatherTransportGuardCells / dims.z);
	const float weight = smoothstep(0.0, level == 0u ? 1.0 : WeatherTransportGuardCells, min(edge.x, min(edge.y, edge.z * verticalScale)));
	return float4(uv, weight);
}

float TransportArrival(uint level, uint count, float blend)
{
	return level + 1u < count ? 1.0 : level < count ? blend :
	                                                  0.0;
}

void SampleTransportedLight(float3 pos, WeatherSolarDisk disk, bool wantSolar, bool wantSky, out float3 solar, out float3 sky)
{
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	const uint2 incoming = uint2(wantSolar ? WeatherPublishedLevels : 0u, wantSky ? WeatherSkyPublishedLevels : 0u);
	const uint2 prior = uint2(wantSolar ? WeatherPreviousLevels : 0u, wantSky ? WeatherSkyPreviousLevels : 0u);
	const float2 blend = float2(WeatherTransportBlend, WeatherTransportViewPad.y > 0.0 ? WeatherTransportViewPad.x : WeatherTransportBlend);
	const uint2 levels = max(incoming, prior);
	const float3 world = any(incoming > 0u) ? WeatherTransportPosition(WeatherTransportGrid, pos, info) : 0.0;
	const float3 oldWorld = any(prior > incoming) || (any(prior > 0u) && any(blend < 1.0)) ?
	                            WeatherTransportPosition(PreviousTransportGrid, pos, info) :
	                            0.0;
	float2 remaining = float2(wantSolar, wantSky);
	float2 oldDetail = 0.0;
	solar = 0.0;
	sky = 0.0;
	[loop] for (int i = int(max(levels.x, levels.y)) - 1; i >= 0 && max(remaining.x, remaining.y) > 1e-5; --i)
	{
		const uint level = uint(i);
		const float2 arrival = float2(TransportArrival(level, incoming.x, blend.x), TransportArrival(level, incoming.y, blend.y));
		float2 newWeight = remaining * arrival;
		float2 oldWeight = remaining * (1.0 - arrival) * float2(level < prior.x, level < prior.y);
		[branch] if (any(newWeight > 1e-5))
		{
			const float4 cell = WeatherTransportCell(WeatherTransportGrid, world, level);
			newWeight *= cell.w;
			if (newWeight.x > 1e-5)
				solar += newWeight.x * SampleSolarTransportLevel(WeatherTransportField, cell.xyz, level, disk);
			if (newWeight.y > 1e-5)
				sky += newWeight.y * SampleSkyTransportLevel(WeatherSkyField, cell.xyz, level, disk);
		}
		else
		{
			newWeight = 0.0;
		}
		[branch] if (any(oldWeight > 1e-5))
		{
			const float4 cell = WeatherTransportCell(PreviousTransportGrid, oldWorld, level);
			oldWeight *= cell.w;
			if (oldWeight.x > 1e-5)
				solar += oldWeight.x * SampleSolarTransportLevel(PreviousTransportField, cell.xyz, level, disk);
			if (oldWeight.y > 1e-5)
				sky += oldWeight.y * SampleSkyTransportLevel(PreviousSkyField, cell.xyz, level, disk);
			if (level > 0u)
				oldDetail += oldWeight;
		}
		else
		{
			oldWeight = 0.0;
		}
		remaining = max(0.0, remaining - newWeight - oldWeight);
	}
	// Compare roots at the same world position. Replacing a detailed sample
	// with a coarse one would also expose the root's spatial approximation.
	const float2 correction = oldDetail * WeatherTransportRootUpdate.xy * float2(incoming > 0u);
	[branch] if (WeatherTransportRootUpdate.z > 0.0 && any(correction > 1e-5))
	{
		const float4 root = WeatherTransportCell(WeatherTransportGrid, world, 0u);
		const float4 oldRoot = WeatherTransportCell(PreviousTransportGrid, oldWorld, 0u);
		const float2 weight = correction * min(root.w, oldRoot.w);
		if (weight.x > 1e-5) {
			const float3 change = SampleSolarTransportLevel(WeatherTransportField, root.xyz, 0u, disk) -
			                      SampleSolarTransportLevel(PreviousTransportField, oldRoot.xyz, 0u, disk);
			solar = max(0.0, solar + weight.x * change);
		}
		if (weight.y > 1e-5) {
			const float3 change = SampleSkyTransportLevel(WeatherSkyField, root.xyz, 0u, disk) -
			                      SampleSkyTransportLevel(PreviousSkyField, oldRoot.xyz, 0u, disk);
			sky = max(0.0, sky + weight.y * change);
		}
	}
	if (wantSolar)
		solar *= dot(GetCloudDirectionalLightColor(), TransportLumaWeights);
	if (wantSky && remaining.y > 1e-5)
		sky += remaining.y * WeatherAmbientSample(pos).rgb;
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
	if (WeatherSkyPublishedLevels == 0u && WeatherSkyPreviousLevels == 0u)
		return WeatherAmbientSample(pos).rgb;
	float3 unusedSolar, sky;
	SampleTransportedLight(pos, disk, false, true, unusedSolar, sky);
	return sky;
}

#endif
