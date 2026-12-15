#include "PhysicalSky/MiddleTransportCommon.hlsli"
#include "PhysicalSky/Volumetrics.cs.hlsl"

Texture2D<float4> SolveMidGrid : register(t46);
RWTexture2D<float4> NewMidGrid : register(u0);
RWTexture3D<float4> NewMidWaterExt : register(u1);
RWTexture3D<float4> NewMidWaterSun : register(u2);
RWTexture2D<float4> NewMidSkyBoundary : register(u3);

// Three nested horizontal levels covering from overhead clusters (16 km) to the curved-Earth horizon (240 km),
// sharing the exact tight active vertical range [midBottom, midTop] across all 8 Z slices.
[numthreads(1, 1, 1)] void SelectMidGrid(uint3 tid : SV_DispatchThreadID) {
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	const float3 eye = FrameBuffer::CameraPosAdjust.xyz - float3(0.0, 0.0, info.bottomZ);
	const float2 eyeMeters = eye.xy * GAME_UNIT_TO_M;
	const float2 windMeters = MiddleWindAndFlags.xy * GAME_UNIT_TO_M;
	const float zMinM = info.middleLayer.x * GAME_UNIT_TO_M;
	const float zMaxM = max(info.middleLayer.y * GAME_UNIT_TO_M, zMinM + 160.0);
	const float stepZM = (zMaxM - zMinM) / float(MidTransportDims.z);

	// L0: 240 km (7500 m/cell), L1: 64 km (2000 m/cell), L2: 16 km (500 m/cell).
	static const float levelStepXY[MidTransportLevels] = { 7500.0, 2000.0, 500.0 };
	const float2 halfXY = 0.5 * float2(MidTransportDims.xy);

	float4 parentLayout = 0.0;
	[unroll] for (uint i = 0u; i < MidTransportLevels; ++i)
	{
		const float stepXY = levelStepXY[i];
		// Snap origin to wind-relative integer cells so clouds remain world-anchored with zero shimmering.
		float2 origin = windMeters + (round((eyeMeters - windMeters) / stepXY) - halfXY) * stepXY;
		if (i > 0u) {
			const float2 parentMin = parentLayout.xy;
			const float2 parentMax = parentLayout.xy + float2(MidTransportDims.xy) * (parentLayout.w - stepXY);
			origin = clamp(origin, parentMin, parentMax);
		}
		parentLayout = float4(origin.x, origin.y, zMinM, stepXY);
		NewMidGrid[uint2(i, 0)] = parentLayout;
	}
	NewMidGrid[uint2(4, 0)] = float4(stepZM, zMinM, zMaxM, info.cloudCurvatureRadius);
	NewMidGrid[uint2(5, 0)] = float4(MiddleWindAndFlags.xy, 0.0, 0.0);
}

// Long grazing paths can leave the directional light cache.
float MidLowCloudGrazingTransmission(float3 pos, float3 sunDir, VolumetricCloudData info)
{
	if (sunDir.z >= 0.14 || info.lowCloudTopAltitude <= info.lowCloudBaseAltitude)
		return 1.0;
	const float2 outer = IntersectWeatherCloudBelow(pos, sunDir, info.lowCloudTopAltitude, info.cloudCurvatureRadius);
	if (outer.y <= 0.0)
		return 1.0;
	const float2 inner = IntersectWeatherCloudBelow(pos, sunDir, info.lowCloudBaseAltitude, info.cloudCurvatureRadius);
	const float tStart = max(outer.x, 0.0);
	const float tEnd = inner.x > tStart && inner.x < outer.y ? inner.x : min(outer.y, tStart + 45000.0 * GAME_UNITS_PER_METER);
	if (tEnd <= tStart)
		return 1.0;
	const uint steps = 4u;
	const float dt = (tEnd - tStart) / float(steps);
	const float dtM = dt * GAME_UNIT_TO_M;
	float depth = 0.0;
	[unroll] for (uint i = 0u; i < steps; ++i)
	{
		const float3 p = pos + sunDir * (tStart + (float(i) + 0.5) * dt);
		depth += WeatherCacheExtinction(p, 3u, 0.0) * dtM;
	}
	return exp(-depth * info.sunExtinction);
}

[numthreads(4, 4, 4)] void SampleMidWater(uint3 p : SV_DispatchThreadID) {
	if (any(p >= MidTransportDims))
		return;
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	const float4 layout = SolveMidGrid.Load(int3(MidTransportLevel, 0, 0));
	const float4 zMeta = SolveMidGrid.Load(int3(4, 0, 0));
	const float4 frame = SolveMidGrid.Load(int3(5, 0, 0));

	const float stepXY = layout.w;
	const float stepZ = zMeta.x;
	const float2 move = MiddleWindAndFlags.xy - frame.xy;
	const float3 lightColor = GetCloudDirectionalLightColor();
	const float3 normalizedSun = lightColor / max(dot(lightColor, TransportLumaWeights), 1e-15);

	// Ratio of ice-crystal transport extinction (1 - w*g_ice) to liquid transport extinction (1 - w*g_liq)
	// for similarity-scaled mixed-phase multiple scattering.
	const float iceTransportScale = (1.0 - info.msAlbedo * 0.76) / max(info.msTransportExtinction, 1e-4);

	// 2x2x2 stratified voxel integration preserves thin sheet mass and sub-cell gaps accurately.
	float sumNative = 0.0;
	float sumBroad = 0.0;
	float sumIce = 0.0;
	float3 sumLit = 0.0;

	[loop] for (uint kz = 0u; kz < 2u; ++kz)
	{
		[loop] for (uint ky = 0u; ky < 2u; ++ky)
		{
			[loop] for (uint kx = 0u; kx < 2u; ++kx)
			{
				const float3 fracCell = (float3(kx, ky, kz) + 0.5) * 0.5;
				const float2 xyM = layout.xy + (float2(p.xy) + fracCell.xy) * stepXY;
				const float altM = zMeta.y + (float(p.z) + fracCell.z) * stepZ;
				float2 xyGU = xyM * GAME_UNITS_PER_METER + move;
				const float3 pos = float3(xyGU, WeatherCloudWorldHeight(xyGU, altM * GAME_UNITS_PER_METER, info.cloudCurvatureRadius));

				MiddleSample s;
				EvaluateMiddleDensity(pos, stepXY * GAME_UNITS_PER_METER, 0.0, s);
				if (s.totalExtinction > 0.0) {
					const float iceFrac = s.iceExtinction / max(s.totalExtinction, 1e-12);
					const float broadFactor = lerp(1.0, iceTransportScale, iceFrac);
					sumNative += s.totalExtinction;
					sumBroad += s.totalExtinction * broadFactor;
					sumIce += s.iceExtinction;

					// Incident solar spectrum at exact curved altitude, attenuated by cirrus and intersecting towers.
					const float cirrusTr = exp(-CirrusSunDepth(pos, stepXY * GAME_UNITS_PER_METER) * info.sunExtinction);
					float lowTr = 1.0;
					[branch] if (MidTransportEmitter.z >= 0.14)
						lowTr = exp(-MiddleTowerSunDepth(pos, info));
					else lowTr = MidLowCloudGrazingTransmission(pos, MidTransportEmitter.xyz, info);
					const float3 sunTr = sampleExternalSunTransmittance(pos, MidTransportEmitter.xyz);
					sumLit += s.totalExtinction * normalizedSun * sunTr * (cirrusTr * lowTr);
				}
			}
		}
	}

	const float invSamples = 1.0 / 8.0;
	const float tauZNative = sumNative * (invSamples * stepZ * info.viewExtinction);
	const float tauZReduced = sumBroad * (invSamples * stepZ * MidTransportEmitter.w * info.viewExtinction);
	const float iceFraction = sumIce / max(sumNative, 1e-20);
	const float3 litAvg = sumNative > 0.0 ? sumLit / sumNative : 0.0;

	const uint3 outCoord = p + uint3(MidTransportLevel * MidTransportDims.x, 0u, 0u);
	NewMidWaterExt[outCoord] = float4(tauZNative, tauZReduced, iceFraction, 0.0);
	NewMidWaterSun[outCoord] = float4(litAvg, sumNative > 0.0 ? 1.0 : 0.0);
}

	// Project the 8-band ambient sky/ground palette at each of the 8 middle-cloud altitudes onto the 14 transport ordinates,
	// including overhead cirrus attenuation and low-cloud upward reflection / overcast occlusion on the lower hemisphere.
	[numthreads(14, 8, 1)] void BuildMidSkyBoundary(uint2 tid : SV_DispatchThreadID)
{
	const uint ray = tid.x;
	const uint slice = tid.y;
	if (ray >= TransportDirections || slice >= MidTransportSkyDims.z)
		return;

	static const float4 basis0[TransportDirections] = {
		float4(0.000000, 0.000000, 0.000000, 0.000000),
		float4(0.000000, 0.000000, 0.015836, 0.015836),
		float4(0.000000, 0.008729, 0.076962, 0.008729),
		float4(0.000000, 0.000000, 0.000000, 0.000000),
		float4(0.000000, 0.015836, 0.015836, 0.000000),
		float4(0.008729, 0.000000, 0.008729, 0.076962),
		float4(0.000000, 0.000000, 0.000000, 0.000000),
		float4(0.000001, 0.000001, 0.000001, 0.000001),
		float4(0.008729, 0.076962, 0.008729, 0.000000),
		float4(0.000000, 0.000000, 0.000000, 0.000000),
		float4(0.015836, 0.000000, 0.000000, 0.015836),
		float4(0.076962, 0.008729, 0.000000, 0.008729),
		float4(0.000000, 0.000000, 0.000000, 0.000000),
		float4(0.015836, 0.015836, 0.000000, 0.000000)
	};
	static const float4 basis1[TransportDirections] = {
		float4(0.000000, 0.000000, 0.986375, 0.013625),
		float4(0.149823, 0.818505, 0.000000, 0.000000),
		float4(0.153464, 0.252115, 0.450396, 0.049604),
		float4(0.000000, 0.000000, 0.986375, 0.013625),
		float4(0.149823, 0.818505, 0.000000, 0.000000),
		float4(0.153464, 0.252115, 0.450396, 0.049604),
		float4(0.000000, 0.000000, 1.000000, 0.000000),
		float4(0.024571, 0.975427, 0.000000, 0.000000),
		float4(0.153464, 0.252115, 0.450396, 0.049604),
		float4(0.000000, 0.000000, 0.986375, 0.013625),
		float4(0.149823, 0.818505, 0.000000, 0.000000),
		float4(0.153464, 0.252115, 0.450396, 0.049604),
		float4(0.000000, 0.000000, 0.986375, 0.013625),
		float4(0.149823, 0.818505, 0.000000, 0.000000)
	};

	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	const float4 root = SolveMidGrid.Load(int3(0, 0, 0));
	const float4 zMeta = SolveMidGrid.Load(int3(4, 0, 0));
	const float altM = zMeta.y + (float(slice) + 0.5) * zMeta.x;
	const float altGU = altM * GAME_UNITS_PER_METER;
	const float2 centerXY = (root.xy + 0.5 * float2(MidTransportDims.xy) * root.w) * GAME_UNITS_PER_METER;
	const float3 pos = float3(centerXY, WeatherCloudWorldHeight(centerXY, altGU, info.cloudCurvatureRadius));
	const float skyCoord = WeatherAmbientCoordinate(altGU, info, true);

	// Estimate the sunlit deck below this slice from registered weather,
	// not the upper bound of the storm shell. Exclude penetrating columns.
	const float lowBase = info.lowCloudBaseAltitude + WeatherLayerBaseOffsets(info).x * GAME_UNITS_PER_METER;
	const float2 centerM = (centerXY - info.noiseWindOffset) * GAME_UNIT_TO_M;
	float lowCoverage = 0.0;
	float depthSum = 0.0;
	if (altGU > lowBase) {
		[loop] for (uint i = 0u; i < 16u; ++i)
		{
			const float2 xy = centerM + (float2(i & 3u, i >> 2u) - 1.5) * 3200.0;
			const float2 uv = xy * ColumnFrequency - ColumnOriginUV + 0.5;
			float4 column = 0.0;
			if ((FiniteCloudWeather & WeatherHasColumns) != 0u && all(uv >= 0.0) && all(uv <= 1.0))
				column = TexCloudColumns.SampleLevel(TransmittanceSampler, uv, 3.0);
			const float2 profile = SampleCloudWeather(xy, info).xy;
			const float depth = max(WeatherColumnDepth(column.xyz),
				profile.x > 0.0 ? WeatherTypeProperties(profile.y, 0u).y * WeatherLayerDepthMeters.x : 0.0);
			const float gap = (altGU - lowBase) * GAME_UNIT_TO_M - depth;
			const float weight = max(column.x, profile.x) * smoothstep(0.0, 240.0, gap);
			lowCoverage += weight;
			depthSum += weight * depth;
		}
	}
	const float lowTop = lowBase + depthSum * GAME_UNITS_PER_METER / max(lowCoverage, 1e-5);
	lowCoverage = saturate(lowCoverage / 16.0);
	const float3 lowTopPos = float3(centerXY, WeatherCloudWorldHeight(centerXY, lowTop, info.cloudCurvatureRadius));
	const float sunElev = max(info.dirlightDir.z, 0.0);
	const float3 sunAtLowTop = CloudIncidentSunlight(lowTopPos) * UpperSunTransmission(lowTopPos);
	const float3 skyAtLowTop = WeatherAmbientClear(3u, WeatherAmbientCoordinate(lowTop, info, true));
	const float3 lowDeckUpward = 0.62 * (sunAtLowTop * (sunElev * RCP_PI) + 0.75 * skyAtLowTop);
	const float3 airTr = WeatherAmbientAirTransmission(pos, lowTopPos, float3(0.0, 0.0, -1.0), info);

	const float4 w0 = basis0[ray];
	const float4 w1 = basis1[ray];
	float3 radiance = 0.0;
	[unroll] for (uint b = 0u; b < 4u; ++b)
	{
		float3 bandLo = WeatherAmbientClear(WeatherAmbientPaletteStart + b, skyCoord);
		float3 bandHi = WeatherAmbientClear(WeatherAmbientPaletteStart + 4u + b, skyCoord);

		// Attenuate upper-sky bands through overhead cirrus when enabled.
		if (info.cirrusEnabled != 0u && (4u + b == 4u || 4u + b == 5u)) {
			const float3 dirBand = WeatherAmbientBandDirection(4u + b);
			const WeatherAmbientLayer cirrusLayer = WeatherAmbientCirrus(pos, dirBand, 2000.0 * GAME_UNITS_PER_METER, info);
			if (cirrusLayer.rayDepth > 0.0)
				bandHi = WeatherAmbientThroughLayer(bandHi, bandHi, pos, dirBand, cirrusLayer, 4u + b, true, 2000.0 * GAME_UNITS_PER_METER, info);
		}
		// Modulate nadir & lower-hemisphere bands (6, 7) by low-cloud deck reflection below.
		if (lowCoverage > 0.01 && (4u + b == 6u || 4u + b == 7u)) {
			const float blend = lowCoverage * (4u + b == 6u ? 0.75 : 0.35);
			bandHi = lerp(bandHi, bandHi * (1.0 - 0.65 * airTr) + airTr * lowDeckUpward, blend);
		}
		radiance += w0[b] * bandLo + w1[b] * bandHi;
	}

	NewMidSkyBoundary[uint2(ray, slice)] = float4(max(radiance, 0.0), 0.0);
}
