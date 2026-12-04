#ifndef MIDDLE_TRANSPORT_LOOKUP_HLSLI
#define MIDDLE_TRANSPORT_LOOKUP_HLSLI

#include "PhysicalSky/MiddleTransportCommon.hlsli"

Texture2D<float4> MiddleTransportGrid : register(t78);
Texture3D<float4> MiddleTransportField : register(t79);
Texture2D<float4> PreviousMiddleTransportGrid : register(t80);
Texture3D<float4> PreviousMiddleTransportField : register(t81);
Texture3D<float4> MiddleSkyField : register(t82);
Texture3D<float4> PreviousMiddleSkyField : register(t83);
Texture3D<float2> MiddleSolarDepth : register(t84);
Texture3D<float2> PreviousMiddleSolarDepth : register(t71);

cbuffer MiddleTransportView : register(b10)
{
	uint MidPublishedLevels;
	uint MidPreviousLevels;
	float MidTransportBlend;
	float MidSkyBroadMean;
	uint MidSkyPublishedLevels;
	uint MidSkyPreviousLevels;
	float MidDetailFade;
	float MidRootBlend;
	float4 MidSkyPreview;
};

float3 SampleMiddleSolarLevel(Texture3D<float4> field, float3 uvRaw, uint level, WeatherSolarDisk disk)
{
	const float3 halfTexel = 0.5 / float3(MidTransportDims);
	const float3 uv = clamp(uvRaw, halfTexel, 1.0 - halfTexel);
	const float z = (uv.z + float(level)) / float(MidTransportLevels);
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

float2 SampleMiddleSolarDepthLevel(Texture3D<float2> depthField, float3 uvRaw, uint level)
{
	const float3 halfTexel = 0.5 / float3(MidTransportDims);
	const float3 uv = clamp(uvRaw, halfTexel, 1.0 - halfTexel);
	const float z = (uv.z + float(level)) / float(MidTransportLevels);
	return depthField.SampleLevel(TransmittanceSampler, float3(uv.x, uv.y, z), 0);
}

float3 SampleMiddleSkyLevel(Texture3D<float4> skyField, float3 uvRaw, uint level, WeatherSolarDisk disk)
{
	const float3 halfTexel = 0.5 / float3(MidTransportSkyDims);
	const float3 uv = clamp(uvRaw, halfTexel, 1.0 - halfTexel);
	const float z = (uv.z + float(level)) / float(MidTransportLevels);
	const float4 s0 = skyField.SampleLevel(TransmittanceSampler, float3(uv.x * 0.5, uv.y, z), 0);
	const float4 s1 = skyField.SampleLevel(TransmittanceSampler, float3(uv.x * 0.5 + 0.5, uv.y, z), 0);
	const float3 base = lerp(s1.rgb, s0.rgb, disk.skyUpperW);
	const float horizMod = max(0.15, 1.0 + (3.0 * MidSkyBroadMean) * dot(disk.view.xy, float2(s0.a, s1.a)));
	return base * horizMod;
}

void MiddleWorldTransport(Texture2D<float4> grid, Texture3D<float4> field, Texture3D<float4> skyField, Texture3D<float2> depthField,
	uint solarLevels, uint skyLevels, float detailFade, float3 pos, WeatherSolarDisk disk, bool wantSolar, bool wantSky, bool sampleDepth,
	out float3 solar, out float3 sky, out float2 farSunDepth, out float skyRemaining, out float solarRemaining)
{
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	const float4 zMeta = grid.Load(int3(4, 0, 0));  // stepZ (m), zMin (m), zMax (m), curvatureRadius (gu)
	const float4 frame = grid.Load(int3(5, 0, 0));  // midWindOffsetXY (gu), 0, 0
	const float altitudeM = WeatherCloudAltitude(pos, info.cloudCurvatureRadius) * GAME_UNIT_TO_M;
	const float2 worldXY = (pos.xy + (frame.xy - MiddleWindAndFlags.xy)) * GAME_UNIT_TO_M;
	const float uvZ = saturate((altitudeM - zMeta.y) / max(zMeta.z - zMeta.y, 1.0));
	const float2 dimsXY = float2(MidTransportDims.xy);
	const uint maxLevels = max(wantSolar ? solarLevels : 0u, wantSky ? skyLevels : 0u);

	solar = 0.0;
	sky = 0.0;
	farSunDepth = 0.0;
	float solarRem = wantSolar && solarLevels > 0u ? 1.0 : 0.0;
	float skyRem = wantSky && skyLevels > 0u ? 1.0 : 0.0;

	[loop] for (int i = int(maxLevels) - 1; i >= 0 && max(solarRem, skyRem) > 1e-5; --i)
	{
		const float4 layout = grid.Load(int3(i, 0, 0));  // originX (m), originY (m), zMin (m), stepXY (m)
		const float2 uvXY = (worldXY - layout.xy) / (dimsXY * max(layout.w, 1.0));
		const float2 edge = dimsXY * min(uvXY, 1.0 - uvXY);
		const float weight = smoothstep(0.0, i == 0 ? 1.0 : MidTransportGuardCells, min(edge.x, edge.y));
		[branch] if (weight > 0.0)
		{
			const float3 uvRaw = float3(uvXY, uvZ);
			if (solarRem > 1e-5 && i < int(solarLevels)) {
				const float w = weight * (1.0 - (i + 1 == int(solarLevels) ? detailFade : 0.0));
				if (w > 0.0) {
					solar += (solarRem * w) * SampleMiddleSolarLevel(field, uvRaw, uint(i), disk);
					if (sampleDepth)
						farSunDepth += (solarRem * w) * SampleMiddleSolarDepthLevel(depthField, uvRaw, uint(i));
					solarRem *= 1.0 - w;
				}
			}
			if (skyRem > 1e-5 && i < int(skyLevels)) {
				const float w = weight * (1.0 - (i + 1 == int(skyLevels) ? detailFade : 0.0));
				if (w > 0.0) {
					sky += (skyRem * w) * SampleMiddleSkyLevel(skyField, uvRaw, uint(i), disk);
					skyRem *= 1.0 - w;
				}
			}
		}
	}
	skyRemaining = skyRem;
	solarRemaining = solarRem;
}

float3 MiddleClearSkyAtAltitude(float3 position, float3 viewDir, VolumetricCloudData info)
{
	const float altitude = WeatherCloudAltitude(position, info.cloudCurvatureRadius);
	const float hCoord = WeatherAmbientCoordinate(altitude, info, true);
	const float3 upper = WeatherAmbientClear(3u, hCoord);
	const float3 lower = WeatherAmbientClear(4u, hCoord);
	const float azimuth = 4.0 * frac(atan2(viewDir.y, viewDir.x) * (0.5 * RCP_PI));
	const uint sector = uint(azimuth) & 3u;
	const float3 horizon = lerp(
		WeatherAmbientClear(WeatherAmbientPaletteStart + sector, hCoord),
		WeatherAmbientClear(WeatherAmbientPaletteStart + ((sector + 1u) & 3u), hCoord),
		frac(azimuth));
	const float upperW = 0.5 + 0.5 * viewDir.z;
	return lerp(lower, upper + 0.35 * exp(-abs(viewDir.z) * 4.0) * horizon, upperW);
}

void SampleMiddleTransportedLight(float3 pos, WeatherSolarDisk disk, bool wantSolar, bool wantSky,
	out float3 solar, out float3 sky, out float2 farSunDepth, out float solarCoverage)
{
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	solar = 0.0;
	sky = 0.0;
	farSunDepth = 0.0;
	float skyRemSum = 0.0;
	float solarRemSum = 0.0;
	const bool curHas = (wantSolar && MidPublishedLevels > 0u) || (wantSky && MidSkyPublishedLevels > 0u);
	const bool prevHas = (wantSolar && MidPreviousLevels > 0u) || (wantSky && MidSkyPreviousLevels > 0u);

	[branch] if (curHas && MidTransportBlend > 0.0)
	{
		float3 curSolar, curSky;
		float2 curDepth;
		float curSkyRem, curSolarRem;
		MiddleWorldTransport(MiddleTransportGrid, MiddleTransportField, MiddleSkyField, MiddleSolarDepth,
			MidPublishedLevels, MidSkyPublishedLevels, MidDetailFade, pos, disk, wantSolar, wantSky, true,
			curSolar, curSky, curDepth, curSkyRem, curSolarRem);
		solar += MidTransportBlend * curSolar;
		sky += MidTransportBlend * curSky;
		farSunDepth += MidTransportBlend * curDepth;
		skyRemSum += wantSky ? MidTransportBlend * (MidSkyPublishedLevels > 0u ? curSkyRem : 1.0) : 0.0;
		solarRemSum += wantSolar ? MidTransportBlend * (MidPublishedLevels > 0u ? curSolarRem : 1.0) : 0.0;
	}
	else
	{
		if (wantSky)
			skyRemSum += MidTransportBlend;
		if (wantSolar)
			solarRemSum += MidTransportBlend;
	}

	[branch] if (prevHas && MidTransportBlend < 1.0)
	{
		float3 prevSolar, prevSky;
		float2 prevDepth;
		float prevSkyRem, prevSolarRem;
		MiddleWorldTransport(PreviousMiddleTransportGrid, PreviousMiddleTransportField, PreviousMiddleSkyField, PreviousMiddleSolarDepth,
			MidPreviousLevels, MidSkyPreviousLevels, 0.0, pos, disk, wantSolar, wantSky, true,
			prevSolar, prevSky, prevDepth, prevSkyRem, prevSolarRem);
		const float prevW = 1.0 - MidTransportBlend;
		solar += prevW * prevSolar;
		sky += prevW * prevSky;
		farSunDepth += prevW * prevDepth;
		skyRemSum += wantSky ? prevW * (MidSkyPreviousLevels > 0u ? prevSkyRem : 1.0) : 0.0;
		solarRemSum += wantSolar ? prevW * (MidPreviousLevels > 0u ? prevSolarRem : 1.0) : 0.0;
	}
	else if (MidTransportBlend < 1.0)
	{
		if (wantSky)
			skyRemSum += 1.0 - MidTransportBlend;
		if (wantSolar)
			solarRemSum += 1.0 - MidTransportBlend;
	}

	[branch] if (MidRootBlend > 0.0 && prevHas && curHas && MidTransportBlend < 1.0)
	{
		const bool changeSolar = wantSolar && MidPreviousLevels > 0u && MidPublishedLevels > 0u;
		const bool changeSky = wantSky && MidSkyPreview.x == 0.0 && MidSkyPreviousLevels > 0u && MidSkyPublishedLevels > 0u;
		float3 newSolar, oldSolar, newSky, oldSky;
		float2 newDepth, oldDepth;
		float newSkyRem, oldSkyRem, newSolarRem, oldSolarRem;
		MiddleWorldTransport(MiddleTransportGrid, MiddleTransportField, MiddleSkyField, MiddleSolarDepth,
			1u, 1u, 0.0, pos, disk, changeSolar, changeSky, false, newSolar, newSky, newDepth, newSkyRem, newSolarRem);
		MiddleWorldTransport(PreviousMiddleTransportGrid, PreviousMiddleTransportField, PreviousMiddleSkyField, PreviousMiddleSolarDepth,
			1u, 1u, 0.0, pos, disk, changeSolar, changeSky, false, oldSolar, oldSky, oldDepth, oldSkyRem, oldSolarRem);
		const float weight = (1.0 - MidTransportBlend) * MidRootBlend;
		if (newSolarRem < 1.0 && oldSolarRem < 1.0)
			solar = max(0.0, solar + weight * (newSolar - oldSolar));
		if (newSkyRem < 1.0 && oldSkyRem < 1.0)
			sky = max(0.0, sky + weight * (newSky - oldSky));
	}

	solarCoverage = wantSolar ? saturate(1.0 - solarRemSum) : 0.0;
	if (wantSolar)
		solar *= dot(GetCloudDirectionalLightColor(), TransportLumaWeights);
	if (wantSky && skyRemSum > 1e-5)
		sky += skyRemSum * MiddleClearSkyAtAltitude(pos, disk.view, info);
}

// Middle-altitude directional boundary radiance for thin-sheet forward sky scattering correction.
float3 MiddleBoundaryRadiance(float3 position, float3 direction, float lobeWidth, VolumetricCloudData info)
{
	const float altitude = WeatherCloudAltitude(position, info.cloudCurvatureRadius);
	const float hCoord = WeatherAmbientCoordinate(altitude, info, true);
	const float4 elevation = WeatherAmbientElevation(abs(direction.z));
	const float3 lower = elevation.z * WeatherAmbientClear(WeatherAmbientPaletteStart + 6u, hCoord) +
	                     elevation.w * WeatherAmbientClear(WeatherAmbientPaletteStart + 7u, hCoord);
	const float azimuth = 4.0 * frac(atan2(direction.y, direction.x) * (0.5 * RCP_PI));
	const uint sector = uint(azimuth) & 3u;
	const float horizon = exp(-abs(direction.z) / 0.07);
	float3 top = elevation.x * WeatherAmbientClear(WeatherAmbientPaletteStart + 4u, hCoord) +
	             elevation.y * WeatherAmbientClear(WeatherAmbientPaletteStart + 5u, hCoord);
	top += horizon * lerp(
						 WeatherAmbientClear(WeatherAmbientPaletteStart + sector, hCoord),
						 WeatherAmbientClear(WeatherAmbientPaletteStart + ((sector + 1u) & 3u), hCoord),
						 frac(azimuth));
	const float upperWeight = 0.5 + RCP_PI * atan(direction.z / lobeWidth);
	return lerp(lower, top, upperWeight);
}

// Delta-Eddington forward-scattered ambient sky correction for optically thin / translucent middle clouds.
float3 MiddleForwardSkyCorrection(float3 diffuse, float3 position, float3 direction, float transmission,
	float foreground, float angularFootprint, VolumetricCloudData info)
{
	if (transmission <= 0.0 || transmission >= 1.0)
		return 0.0;
	const float forwardFraction = info.msAlbedo * (1.0 - info.lowCloudPhase.w);
	const float viewDepth = -log(transmission);
	const float forward = max(0.0, exp(-(1.0 - forwardFraction) * viewDepth) - transmission);
	const float g = info.lowCloudPhase.x;
	const float lobeWidth = (1.0 - g) * rsqrt(max(0.1, g)) * (1.0 + 0.5 * forwardFraction * viewDepth);
	const float footprint = max(1e-5, max(lobeWidth, 0.5 * angularFootprint));
	const float3 incident = MiddleBoundaryRadiance(position, direction, footprint, info) *
	                        (foreground * info.ambientStrength * info.cloudLightingScale);
	return forward * (incident - diffuse / max(1.0 - transmission, 1e-6));
}

#endif
