#ifndef PHYSICAL_SKY_UPPER_CLOUD_HLSLI
#define PHYSICAL_SKY_UPPER_CLOUD_HLSLI

#include "PhysicalSky/CloudDiffraction.hlsli"
#include "PhysicalSky/MidCloudBounds.hlsli"
#include "PhysicalSky/MiddleTransportLookup.hlsli"

// Diffraction corona around sun/moons. Middle-cloud corona is gated specifically
// by supercooled liquid optical depth so glaciated As and ice virga do not form false halos.
float3 UpperCloudCoronaSource(float3 position, float3 direction, float transmission, float liquidDepth, float cirrusDepth)
{
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	const float coronaFadeStart = 0.01;
	float3 source = 0.0;
	[branch] if (transmission > coronaFadeStart && transmission < 1.0 && any(UpperCloudCorona.xy > 0.0))
	{
		const SharedData::PhysSkyData sky = SharedData::physSkyData;
		const float3 cosines = float3(dot(direction, sky.sunDir), dot(direction, sky.masserDir), dot(direction, sky.secundaDir));
		const float3 chordSquared = 0.5 * max(0.0, 1.0 - cosines);
		const float3 halfAngles = 0.5 * (sky.diskAngularRadius.xyz + CloudCoronaExtent);
		// sin(x) <= x gives a cheap conservative test before any LUT reads.
		const bool3 nearby = chordSquared < halfAngles * halfAngles;
		[branch] if (any(nearby))
		{
			const float totalDepth = -log(transmission);
			const float sheetDepth = min(cirrusDepth, totalDepth);
			const float midLiquid = min(liquidDepth, max(totalDepth - sheetDepth, 0.0));
			const float2 weights = UpperCloudCorona.xy * float2(midLiquid * info.msAlbedo, sheetDepth) *
			                       transmission * smoothstep(coronaFadeStart, 0.025, transmission);
			const float3 directions[3] = { sky.sunDir, sky.masserDir, sky.secundaDir };
			const float3 colors[3] = { sky.sunlightColor, sky.masserColor, sky.secundaColor };
			const float3 planetPosition = CloudAtmospherePosition(position);
			[unroll] for (uint i = 0u; i < 3u; ++i)
			{
				[branch] if (nearby[i] && any(colors[i] > 0.0))
				{
					const float coordinate = saturate(sqrt(chordSquared[i]) / sin(halfAngles[i]));
					const float u = (0.5 + coordinate * (CloudCoronaLutSize - 1u)) / DISK_PHASE_LUT_SIZE;
					float3 phase = 0.0;
					[branch] if (weights.x > 0.0)
						phase += weights.x * TexDiskPhaseLut.SampleLevel(TransmittanceSampler, float2(u, (3.5 + i) / 12.0), 0).rgb;
					[branch] if (weights.y > 0.0)
						phase += weights.y * TexDiskPhaseLut.SampleLevel(TransmittanceSampler, float2(u, (6.5 + i) / 12.0), 0).rgb;
					float3 light = colors[i] * SampleAtmosphereLightTr(TexTransmittance, TransmittanceSampler, planetPosition, directions[i], sky.diskAngularRadius[i]);
#ifdef ENABLE_ACESCG
					light = max(AP1TosRGB(light), 0.0);
#endif
					source += Color::LinearSRGBToWorking(light * phase);
				}
			}
		}
	}
	return info.cloudLightingScale * source;
}

RWTexture2D<float2> RWUpperSunDepth : register(u0);
[numthreads(8, 8, 1)] void buildUpperSunDepth(uint2 pixel : SV_DispatchThreadID) {
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	const float2 xy = UpperSunGridCenter() + ((float2(pixel) + 0.5) / 256.0 - 0.5) * (2.0 * info.rayMarchRange);
	[branch] if (info.middleLayer.z <= 0.0 && info.cirrusEnabled != 0u)
	{
		const float3 sheet = float3(xy, WeatherCloudWorldHeight(xy, info.cirrusAltitude, info.cloudCurvatureRadius));
		const float depth = CirrusSolarDepthAtSheet(sheet, 2.0 * info.rayMarchRange / 256.0);
		RWUpperSunDepth[pixel] = float2(pow(abs(depth), 1.0 / 3.0), 0.0);
		return;
	}
	const float3 bottom = float3(xy, WeatherCloudWorldHeight(xy, info.lowCloudBaseAltitude, info.cloudCurvatureRadius));
	const float3 top = float3(xy, WeatherCloudWorldHeight(xy, info.lowCloudTopAltitude, info.cloudCurvatureRadius));
	RWUpperSunDepth[pixel] = min(float2(MiddleRayDepth(bottom, info.dirlightDir).x + CirrusSunDepth(bottom, 2.0 * info.rayMarchRange / 256.0),
									 MiddleRayDepth(top, info.dirlightDir).x + CirrusSunDepth(top, 2.0 * info.rayMarchRange / 256.0)),
		80.0);
}

// Compute curved-shell ray segments using unified WeatherCloudAltitude curvature.
CloudRaySegments GetMiddleRaySegments(float3 eye, float3 direction, float minAlt, float maxAlt, float maxRange)
{
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	CloudRaySegments result = (CloudRaySegments)0;
	const float2 outer = IntersectWeatherCloudBelow(eye, direction, maxAlt, info.cloudCurvatureRadius);
	if (outer.y <= 0.0 || outer.x >= maxRange)
		return result;
	const float2 inner = IntersectWeatherCloudBelow(eye, direction, minAlt, info.cloudCurvatureRadius);
	const float start = max(outer.x, 0.0);
	const float end = min(outer.y, maxRange);
	result.nearSegment = float2(start, end);
	if (inner.y > inner.x && inner.y > start && inner.x < end) {
		result.nearSegment.y = max(start, inner.x);
		result.farSegment = float2(min(end, inner.y), end);
	}
	return result;
}

float MiddleRayStepSize(float2 interval)
{
	const float span = interval.y - interval.x;
	const float spanM = span * GAME_UNIT_TO_M;
	const float distM = max(interval.x * GAME_UNIT_TO_M, 1000.0);
	const float lodScale = lerp(1.0, 0.45, smoothstep(20000.0, 100000.0, distM));
	const float targetStepM = max(70.0, spanM / 18.0) / lodScale;
	return min(targetStepM * GAME_UNITS_PER_METER, span / 5.0);
}

// Bounds may change across a weather tile or mip. Skip whole cells on the shell's
// integration grid so the positions and weights of retained samples stay fixed.
float2 ClipMiddleRaySteps(float2 interval, float stepSize, CloudRaySegments tight)
{
	float2 occupied = float2(interval.y, interval.x);
	const float2 nearHit = float2(max(interval.x, tight.nearSegment.x), min(interval.y, tight.nearSegment.y));
	const float2 farHit = float2(max(interval.x, tight.farSegment.x), min(interval.y, tight.farSegment.y));
	if (nearHit.y > nearHit.x)
		occupied = nearHit;
	if (farHit.y > farHit.x)
		occupied = float2(min(occupied.x, farHit.x), max(occupied.y, farHit.y));
	if (occupied.y <= occupied.x)
		return 0.0;
	const float2 steps = (occupied - interval.x) / stepSize;
	return min(interval.x + float2(floor(steps.x), ceil(steps.y)) * stepSize, interval.y);
}

// Exact Delta-Eddington interval solar scattering matching low-cloud EvaluateWeatherSolarInterval,
// generalized cleanly to mixed-phase (supercooled liquid + ice crystals) middle clouds.
void EvaluateMiddleSolarInterval(float3 pos, WeatherSolarDisk disk, MiddleSample s, float liquidPhase, float icePhase,
	float2 sunTr, float nativeSunDepth, float viewPrefix, float tau, float opacity, float footprintWidth,
	float3 solarWorld, float solarCoverage, out float3 native, out float3 transported)
{
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	const float iceFrac = s.iceExtinction / max(s.totalExtinction, 1e-12);
	const float phase = lerp(liquidPhase, icePhase, iceFrac);
	const float cirrusTr = exp(-CirrusSunDepth(pos, footprintWidth) * info.sunExtinction);
	const float3 local = info.msAlbedo * info.cloudLightingScale * CloudIncidentSunlight(pos) * cirrusTr;

	native = opacity * phase * sunTr.x * local;
	transported = 0.0;

	[branch] if (info.msStrength > 0.0 && info.msAlbedo > 0.0)
	{
		const float broad = info.lowCloudPhase.w;
		const float reduced = 1.0 - info.msAlbedo * (1.0 - broad);
		const float interval = CloudOpacity(reduced * tau) / max(reduced, 1e-4);
		const float distance = nativeSunDepth + viewPrefix + tau * WeatherAbsorptionCentroid(tau, exp(-tau), max(opacity, 1e-20));
		const float narrow = WeatherNarrowPhase.SampleLevel(TransmittanceSampler, float2(disk.angle, (0.5 + min(80.0, distance)) / 81.0), 0) * (1.0 - 0.65 * iceFrac);
		const float firstBroad = broad * disk.broadPhase;
		native -= info.msStrength * opacity * firstBroad * sunTr.x * local;
		const float3 world = info.msAlbedo * info.cloudLightingScale * solarWorld;
		const float fallbackMs = (1.0 - solarCoverage) * ((0.25 * RCP_PI) * 0.55) * sunTr.y;
		transported = info.msStrength * interval * ((sunTr.y * (firstBroad + narrow) + fallbackMs) * local + broad * world);
	}
}

// Earliest possible material on the same shell/scene intervals as the march.
float UpperCloudFirstDistance(float3 eye, float3 direction, float sceneDistance)
{
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	bool middle = false;
	float first = 1e30;
	if (info.middleLayer.z > 0.0) {
		float maxRange = sceneDistance > 0.0 ? sceneDistance : 1e30;
		const float2 ground = IntersectSpherePair(eye + float3(-FrameBuffer::CameraPosAdjust.xy, info.planetRadius), direction, info.planetRadius);
		if (ground.x >= 0.0 && ground.y > 0.0)
			maxRange = min(maxRange, ground.x);
		const CloudRaySegments segments = GetMiddleRaySegments(eye, direction, info.middleLayer.x, info.middleLayer.y, maxRange);
		if (segments.nearSegment.y > segments.nearSegment.x && !MiddleIntervalEmpty(eye + direction * segments.nearSegment.x, eye + direction * segments.nearSegment.y)) {
			middle = true;
			first = min(first, segments.nearSegment.x);
		}
		if (segments.farSegment.y > segments.farSegment.x && !MiddleIntervalEmpty(eye + direction * segments.farSegment.x, eye + direction * segments.farSegment.y)) {
			middle = true;
			first = min(first, segments.farSegment.x);
		}
	}
	bool cirrus = false;
	if (info.cirrusEnabled != 0u) {
		const float sheet = CirrusSheetDistance(eye, direction);
		cirrus = sheet >= 0.0 && (sceneDistance <= 0.0 || sheet < sceneDistance);
		if (cirrus)
			first = min(first, sheet);
	}
	if (!middle && !cirrus)
		return 1e30;
	return first;
}

bool UpperCloudOccluded(float firstDistance, float foregroundDepth)
{
	const float encoded = EncodeCloudDepth(firstDistance);
	return foregroundDepth < encoded - max(encoded * 0.002, EncodeCloudDepth(GAME_UNITS_PER_METER));
}

VolumetricCloudResult RenderUpperCloudRay(float3 direction, float3 eye, float sceneDistance, float angularFootprint = 0.0, float2 raySegment = float2(0.0, 1.0))
{
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	VolumetricCloudResult result = (VolumetricCloudResult)0;
	result.transmittance = 1.0;
	result.cloud_depth = info.rayMarchRange;
#ifdef CLOUD_REFLECTION
	result.rawTransmission = 1.0;
#endif
	CloudRaySegments segments = (CloudRaySegments)0;
	float2 steps = 1.0;
	float maxRange = sceneDistance > 0.0 ? sceneDistance : 1e30;
	if (info.middleLayer.z > 0.0) {
		const float2 ground = IntersectSpherePair(eye + float3(-FrameBuffer::CameraPosAdjust.xy, info.planetRadius), direction, info.planetRadius);
		if (ground.x >= 0.0 && ground.y > 0.0)
			maxRange = min(maxRange, ground.x);
		segments = GetMiddleRaySegments(eye, direction, info.middleLayer.x, info.middleLayer.y, maxRange);

		// Keep quadrature anchored to the full shell, even when empty cells are skipped.
		[unroll] for (uint p = 0u; p < 2u; ++p)
		{
			const float2 iv = p == 0u ? segments.nearSegment : segments.farSegment;
			if (iv.y > iv.x) {
				steps[p] = MiddleRayStepSize(iv);
				const float2 tightAlt = MiddleIntervalAltitudeBounds(eye + direction * iv.x, eye + direction * iv.y);
				float2 clipped = 0.0;
				if (tightAlt.y > tightAlt.x) {
					const CloudRaySegments tightSeg = GetMiddleRaySegments(eye, direction, tightAlt.x, tightAlt.y, maxRange);
					clipped = ClipMiddleRaySteps(iv, steps[p], tightSeg);
				}
				if (p == 0u)
					segments.nearSegment = clipped;
				else
					segments.farSegment = clipped;
			}
		}
	}

	float sheetDistance = -1.0;
	if (info.cirrusEnabled != 0u) {
		sheetDistance = CirrusSheetDistance(eye, direction);
		if (sceneDistance > 0.0 && sheetDistance >= sceneDistance)
			sheetDistance = -1.0;
	}

#ifdef CLOUD_REFLECTION
	const uint2 counts = uint2(
		ceil(max(segments.nearSegment.y - segments.nearSegment.x, 0.0) / steps.x - 1e-5),
		ceil(max(segments.farSegment.y - segments.farSegment.x, 0.0) / steps.y - 1e-5));
	const float2 indices = floor(raySegment * float(counts.x + counts.y));
	const float2 mapped = indices <= float(counts.x) ?
	                          min(segments.nearSegment.xx + indices * steps.x, segments.nearSegment.yy) :
	                          min(segments.farSegment.xx + (indices - float(counts.x)) * steps.y, segments.farSegment.yy);
	raySegment = float2(raySegment.x == 0.0 ? 0.0 : mapped.x, raySegment.y == 1.0 ? 1e30 : mapped.y);
	if (sheetDistance < raySegment.x || sheetDistance >= raySegment.y)
		sheetDistance = -1.0;
	segments.nearSegment = float2(max(segments.nearSegment.x, raySegment.x), min(segments.nearSegment.y, raySegment.y));
	segments.farSegment = float2(max(segments.farSegment.x, raySegment.x), min(segments.farSegment.y, raySegment.y));
#endif

	const CloudAmbient ambient = MakeCloudAmbient();
	const float cirrusPhase = info.cirrusEnabled != 0u ? (1.0 - UpperCloudCorona.y) * CloudCirrusPhase(direction) : 0.0;
	const bool hasMiddle = info.middleLayer.z > 0.0;
	const float middleLiquidPhase = hasMiddle ? (1.0 - UpperCloudCorona.x) * CloudLowPhase(direction) : 0.0;
	const float middleIcePhase = hasMiddle ? CloudMidIcePhase(direction) : 0.0;
	WeatherSolarDisk midDisk = (WeatherSolarDisk)0;
	if (hasMiddle)
		midDisk = MakeWeatherSolarDisk(GetCloudLayer(info), direction);
	const float reducedFactor = 1.0 - info.msAlbedo * (1.0 - info.lowCloudPhase.w);
	const bool wantSolar = info.msStrength > 0.0 && info.msAlbedo > 0.0;
	const bool wantSky = info.ambientStrength > 0.0 && info.msAlbedo > 0.0;
#ifndef CLOUD_REFLECTION
	const CloudAerialRay air = MakeCloudAerialRay(direction);
#endif

	float transmission = 1.0, transport = 1.0;
	float viewPrefix = 0.0;
	float depthSum = 0.0, weightSum = 0.0, cirrusWeight = 0.0;
	float cirrusDepth = 0.0, liquidOpticalDepth = 0.0;
	float midDepthSum = 0.0, midWeightSum = 0.0, midPrefix = 0.0;
	float3 midSkyDiffuse = 0.0;
	// Project the ray segment into the same stretched liquid-noise domain as
	// the density sample. A vertical ray crosses little horizontal structure.
	const float2 crossFlow = MiddleStrain(direction.xy);
	const float filamentRayWidth = length(float3(crossFlow, direction.z * (MidFilamentPeriod / MidFilamentVerticalPeriod) + dot(crossFlow, float2(0.39, -0.53))));

	[loop] for (uint piece = 0u; piece < 2u; ++piece)
	{
		const float2 interval = piece == 0u ? segments.nearSegment : segments.farSegment;
		if (interval.y <= interval.x)
			continue;

		float distance = interval.x;
		const float end = interval.y;
		const float stepSize = steps[piece];
#ifdef CLOUD_REFLECTION
		const float firstIndex = piece == 0u ? 0.0 : float(counts.x);
		const float2 ownedSteps = clamp(indices - firstIndex, 0.0, float(counts[piece]));
		uint remainingSteps = uint(ownedSteps.y - ownedSteps.x);
#endif
		float cellEnd = min(distance + stepSize, end);

		[loop] while (distance < end && CloudViewHasSignal(transmission, info.ambientStrength > 0.0 ? transport : 0.0))
		{
			if (sheetDistance >= 0.0 && sheetDistance <= distance) {
#ifdef CLOUD_REFLECTION
				cirrusDepth = IntegrateReflectionCirrus(eye + direction * sheetDistance, direction, sheetDistance, angularFootprint, cirrusPhase, ambient,
					result, transmission, transport, depthSum, weightSum, cirrusWeight);
#else
				cirrusDepth = IntegrateCirrus(eye + direction * sheetDistance, direction, sheetDistance, angularFootprint, cirrusPhase, ambient,
					result.lum, transmission, transport, depthSum, weightSum, cirrusWeight, air);
#endif
				sheetDistance = -1.0;
			}
			const bool splitAtSheet = sheetDistance > distance && sheetDistance < cellEnd;
			const float next = splitAtSheet ? sheetDistance : cellEnd;
			const float stepSizeHere = next - distance;

			const float sampleDistance = distance + 0.5 * stepSizeHere;
			const float3 position = eye + direction * sampleDistance;
			const float footprint = sampleDistance * angularFootprint;
			const float fineDetail = 1.0 - smoothstep(30000.0, 42000.0, sampleDistance * GAME_UNIT_TO_M);
			// Middle-layer eddies are stretched vertically. A steep ray covers
			// less of their horizontal detail over one integration step.
			const float densityFootprint = max(footprint, 0.5 * stepSizeHere * sqrt(1.0 - 0.75 * direction.z * direction.z));

			MiddleSample sample;
			const float filamentFootprint = max(footprint, 0.5 * stepSizeHere * filamentRayWidth);
			EvaluateMiddleDensity(position, densityFootprint, fineDetail, sample, filamentFootprint);
			if (sample.totalExtinction > 0.0) {
				const float stepMeters = stepSizeHere * GAME_UNIT_TO_M;
				const float viewDepth = sample.totalExtinction * stepMeters * info.viewExtinction;
				const float opacity = CloudOpacity(viewDepth);
				liquidOpticalDepth += sample.liquidExtinction * stepMeters * info.viewExtinction;

				float3 solarWorld = 0.0, skyWorld = 0.0;
				float2 farSunDepth = 0.0;
				float solarCoverage;
				SampleMiddleTransportedLight(position, midDisk, wantSolar, wantSky, solarWorld, skyWorld, farSunDepth, solarCoverage);

				const float localDepth = MiddleLocalSunDepth(position, info.dirlightDir, sample.totalExtinction, 1.0 - solarCoverage) * info.sunExtinction;
				const float nativeSunDepth = localDepth + farSunDepth.x;
				const float reducedSunDepth = localDepth * reducedFactor + farSunDepth.y;
				const float2 sunTr = exp(-float2(nativeSunDepth, reducedSunDepth));

				float3 nativeSolar, transportedSolar;
				EvaluateMiddleSolarInterval(position, midDisk, sample, middleLiquidPhase, middleIcePhase,
					sunTr, nativeSunDepth, viewPrefix, viewDepth, opacity, footprint,
					solarWorld, solarCoverage, nativeSolar, transportedSolar);

#ifdef CLOUD_REFLECTION
				const ViewAtmosphere::Medium perspective = ViewAtmosphere::Identity();
#else
				const ViewAtmosphere::Medium perspective = SampleCloudAerialPerspective(air, sampleDistance);
				const float backgroundBefore = transmission;
#endif
				const float reducedTrans = exp(-reducedFactor * viewPrefix);
				result.lum += perspective.transmittance * (transmission * nativeSolar + reducedTrans * transportedSolar);

				const float reducedDepth = viewDepth * CloudAmbientPhase.x;
				if (wantSky) {
					const float3 stepSky = transmission * opacity * CloudAmbientPhase.y * info.ambientStrength * info.cloudLightingScale * skyWorld;
					midSkyDiffuse += stepSky;
#ifdef CLOUD_REFLECTION
					result.transportLum += stepSky;
#else
					result.lum += perspective.transmittance * stepSky;
#endif
				}

				const float weight = transmission * opacity;
				depthSum += weight * sampleDistance;
				weightSum += weight;
				midDepthSum += weight * sampleDistance;
				midWeightSum += weight;
				result.stormMotion += weight * float4(MiddleCloudDisplacement(position), 1.0);
				viewPrefix += viewDepth;
				midPrefix += viewDepth;
				transmission *= exp(-viewDepth);
				transport *= exp(-reducedDepth);
#ifndef CLOUD_REFLECTION
				const float backgroundAfter = transmission;
				result.lum += (backgroundBefore - backgroundAfter) * perspective.luminance;
#endif
			}
			distance = next;
			if (!splitAtSheet) {
#ifdef CLOUD_REFLECTION
				--remainingSteps;
				cellEnd = remainingSteps == 1u ? end : min(distance + stepSize, end);
#else
				cellEnd = min(distance + stepSize, end);
#endif
			}
		}
	}

#ifndef CLOUD_REFLECTION
	// Apply Delta-Eddington forward-scattered ambient sky light for thin/translucent middle clouds.
	if (wantSky && midWeightSum > 0.0 && midPrefix > 0.0) {
		const float midDist = midDepthSum / midWeightSum;
		const float midTrans = exp(-midPrefix);
		const float3 fwdCorr = MiddleForwardSkyCorrection(midSkyDiffuse, eye + direction * midDist, direction, midTrans, 1.0, angularFootprint, info);
		result.lum += SampleCloudAerialPerspective(air, midDist).transmittance * fwdCorr;
	}
#endif

	if (sheetDistance >= 0.0)
#ifdef CLOUD_REFLECTION
		cirrusDepth = IntegrateReflectionCirrus(eye + direction * sheetDistance, direction, sheetDistance, angularFootprint, cirrusPhase, ambient,
			result, transmission, transport, depthSum, weightSum, cirrusWeight);
	result.rawTransmission = float2(transmission, info.ambientStrength > 0.0 ? transport : transmission);
	result.integralWeights = float4(depthSum, weightSum, cirrusWeight, cirrusDepth);
#else
		cirrusDepth = IntegrateCirrus(eye + direction * sheetDistance, direction, sheetDistance, angularFootprint, cirrusPhase, ambient,
			result.lum, transmission, transport, depthSum, weightSum, cirrusWeight, air);
	result.transmittance = transmission;
	if (weightSum > 0.0) {
		result.cloud_depth = depthSum / weightSum;
		result.stormMotion *= (1.0 - result.transmittance.x) / weightSum;
		result.motionMetadata.x = saturate(cirrusWeight / weightSum);
		if (sceneDistance <= 0.0) {
			const float3 corona = UpperCloudCoronaSource(eye + direction * result.cloud_depth, direction, transmission, liquidOpticalDepth, cirrusDepth);
			[branch] if (any(corona > 0.0))
				result.lum += corona * SampleCloudAerialPerspective(air, result.cloud_depth).transmittance;
		}
	}
#endif
	return result;
}

// Shared layer composition for primary view and reflections.
void CompositeUpperCloud(VolumetricCloudResult upper, inout float transmission, inout float4 color, inout float4 metadata, inout float4 motion, inout float2 lightning)
{
	const float upperDepth = EncodeCloudDepth(upper.cloud_depth);
	const float opacity = 1.0 - upper.transmittance.x;
	float front = 1.0;
	if (opacity > 0.0 && transmission < 1.0) {
		if (color.a <= -1.0) {
			front = 1.0 - saturate((-color.a - 1.0) / (1.0 - transmission));
		} else {
			const float meanDepth = max(metadata.x, upperDepth);
			const float scale = max(meanDepth * 0.002, EncodeCloudDepth(CloudViewStep(DecodeCloudDepth(meanDepth), 0.0)));
			front = smoothstep(-scale, scale, metadata.x - upperDepth);
		}
	}
	const float upperVisibility = lerp(transmission, 1.0, front);
	const float lowerVisibility = lerp(1.0, upper.transmittance.x, front);
	const float upperWeight = opacity * upperVisibility;
	const float lowerWeight = (1.0 - transmission) * lowerVisibility;
	const float weight = upperWeight + lowerWeight;
	if (weight > 0.0)
		metadata.x = (upperWeight * upperDepth + lowerWeight * metadata.x) / weight;
	metadata.zw = metadata.zw * lowerVisibility + upper.motionMetadata * upperWeight;
	motion = motion * lowerVisibility + upper.stormMotion * upperVisibility;
	lightning *= lowerVisibility;
	transmission *= upper.transmittance.x;
	color = float4(min(color.rgb * lowerVisibility + upper.lum * upperVisibility, 65504.0), 1.0 - transmission);
}

#endif
