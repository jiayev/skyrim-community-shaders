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

// Integrate a light-space column once for all receivers. Clip each
// quadrature cell to its local moist slab before sampling the vertical
// profile. Point samples over the whole weather shell miss thin Ac.
// Returns sqrt(effective beam depth) and its weighted centre and half-width in km.
float3 MiddleSunChord(float3 anchor, VolumetricCloudData info)
{
	const float3 sun = info.dirlightDir;
	const float2 outer = IntersectWeatherCloudBelow(anchor, sun, info.middleLayer.y, info.cloudCurvatureRadius);
	const float2 inner = IntersectWeatherCloudBelow(anchor, sun, info.middleLayer.x, info.cloudCurvatureRadius);
	const float reach = 128000.0 * GAME_UNITS_PER_METER;
	const float start = max(-reach, inner.y > inner.x ? inner.y : outer.x);
	const float end = min(reach, outer.y);
	if (end <= start)
		return 0.0;

	// Use the low-cloud base as a common receiver for the disk footprint.
	// At grazing incidence the vertical projection spans several shadow
	// texels. Spend some of this bandwidth on a slightly longer step.
	const float scatter = saturate(info.msStrength) * info.msAlbedo;
	const float forward = scatter * (1.0 - info.lowCloudPhase.w);
	const float gap = max(0.0, info.middleLayer.w - info.lowCloudBaseAltitude);
	const float travel = min(info.rayMarchRange, gap / max(abs(sun.z), 0.1));
	const float diskHeight = travel * SharedData::physSkyData.diskAngularRadius[CloudDiskIndex()] * length(sun.xy);
	const float texelHeight = info.rayMarchRange * max(dot(UpperSunPlaneNormal(sun), sun), 0.05) / 128.0;
	const float extraM = clamp((diskHeight - 0.5 * texelHeight) * GAME_UNIT_TO_M * 0.5, 0.0, 100.0);
	const uint count = clamp(uint(ceil((end - start) * GAME_UNIT_TO_M / (650.0 + scatter * extraM))), 6u, 18u);
	const float dt = (end - start) / count;
	const float stepM = dt * GAME_UNIT_TO_M;
	const bool detail = info.skipShapeNoise == 0u && (info.useVoxelNoise & MidFlagHasVoxelNoise) != 0u;
	float3 moments = 0.0;
	[loop] for (uint i = 0u; i < count; ++i)
	{
		const float t = start + (float(i) + 0.5) * dt;
		const float3 pos = anchor + t * sun;
		const MiddleColumn col = SampleMiddleColumn(pos.xy);
		if (col.footprint <= 0.0)
			continue;
		const float altitude = WeatherCloudAltitude(pos, info.cloudCurvatureRadius);
		const float slope = abs(dot(pos, sun) + 0.5 * info.cloudCurvatureRadius * sun.z) /
		                    max(0.5 * info.cloudCurvatureRadius + altitude, 1.0);
		// Match the vertical variance of a uniform disk (r^2/4) and a
		// box (dz^2/12). Widen only the profile lookup, keeping the same
		// integration length and the original ice and virga path.
		const float thickM = col.thickness * GAME_UNIT_TO_M;
		const float shallow = MiddleShallowLiquid(col.cumuliform * (1.0 - col.glaciation), thickM);
		const float liquid = smoothstep(0.40, 0.68, shallow);
		const float spread = 3.0 * diskHeight * diskHeight * liquid * scatter;
		const float span = max(1.0, dt * slope);
		const float dz = sqrt(span * span + spread);
		const float2 bounds = clamp((col.baseAlt - altitude + float2(0.0, col.thickness)) / dz, -0.5, 0.5);
		const float center = 0.5 * (bounds.x + bounds.y);
		const float lengthFraction = bounds.y - bounds.x;
		const float h = (altitude - col.baseAlt + center * dz) / col.thickness;
		const float offset = 0.38729833 * lengthFraction * dz / col.thickness;
		// Three-point Gauss-Legendre integration over the clipped interval.
		const float profile = (5.0 * MiddleVerticalProfile(h - offset, col.cumuliform, thickM, col.erosion, col.footprint) +
								  8.0 * MiddleVerticalProfile(h, col.cumuliform, thickM, col.erosion, col.footprint) +
								  5.0 * MiddleVerticalProfile(h + offset, col.cumuliform, thickM, col.erosion, col.footprint)) /
		                      18.0;
		// The ambient boundary leaves the narrow forward lobe in the
		// solar path. Carry that energy through shallow liquid patches.
		const float activity = detail ? MiddleLiquidActivity(shallow, MiddleOptics.x * col.erosion) : 0.0;
		const float water = lerp(1.0, MiddleLiquidMeanWater(smoothstep(0.52, 0.86, col.erosion)), activity);
		const float reduced = 1.0 - forward * (1.0 - col.glaciation) * liquid;
		const float beam = stepM * col.footprint * col.extinction * lengthFraction * profile * water * reduced;
		// Average transmission exceeds transmission at the mean depth.
		// Fit the unresolved variance to the shallow Ac profile (variance
		// about 0.05 thickness^2). Opaque chords still converge to black.
		const float variance = activity * saturate(spread / (0.6 * col.thickness * col.thickness));
		const float tau = beam * rsqrt(1.0 + variance * beam * info.sunExtinction);
		const float distance = (t + center * dt) * (0.001 * GAME_UNIT_TO_M);
		const float width = lengthFraction * stepM * 0.001;
		moments += tau * float3(1.0, distance, distance * distance + width * width / 12.0);

		if (col.virgaStrength > 0.005 && col.virgaDepth > 0.0) {
			const float v = (col.baseAlt + 0.12 * col.thickness - altitude) / col.virgaDepth;
			const float ice = smoothstep(0.0, 0.12, v) * pow(saturate(1.0 - v), 1.35) * 0.65 * col.virgaStrength * (0.26 + 0.22 * col.virgaStrength);
			const float km = t * (0.001 * GAME_UNIT_TO_M);
			moments += stepM * col.footprint * col.extinction * ice * float3(1.0, km, km * km);
		}
	}
	const float2 mean = moments.yz / max(1e-6, moments.x);
	const float radius = sqrt(max(0.0, 3.0 * (mean.y - mean.x * mean.x)));
	return sqrt(min(moments.x, 80.0)) * float3(1.0, mean.x, radius);
}

RWTexture2D<float4> RWUpperSunDepth : register(u0);
[numthreads(8, 8, 1)] void buildUpperSunDepth(uint2 pixel : SV_DispatchThreadID) {
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	const float2 xy = UpperSunGridCenter() + ((float2(pixel) + 0.5) / 256.0 - 0.5) * (2.0 * info.rayMarchRange);
	[branch] if (info.middleLayer.z <= 0.0 && info.cirrusEnabled != 0u)
	{
		const float3 sheet = float3(xy, WeatherCloudWorldHeight(xy, info.cirrusAltitude, info.cloudCurvatureRadius));
		const float depth = CirrusSolarDepthAtSheet(sheet, 2.0 * info.rayMarchRange / 256.0);
		RWUpperSunDepth[pixel] = float4(pow(abs(depth), 1.0 / 3.0), 0.0, 0.0, 0.0);
		return;
	}
	const float3 normal = UpperSunPlaneNormal(info.dirlightDir);
	const float3 anchor = float3(xy, info.middleLayer.w - dot(normal.xy, xy - UpperSunGridCenter()));
	float cirrus = 0.0;
	if (info.cirrusEnabled != 0u) {
		const float2 hit = IntersectWeatherCloudBelow(anchor, info.dirlightDir, info.cirrusAltitude, info.cloudCurvatureRadius);
		if (hit.y > hit.x)
			cirrus = CirrusSolarDepthAtSheet(anchor + hit.y * info.dirlightDir, 2.0 * info.rayMarchRange / 256.0);
	}
	RWUpperSunDepth[pixel] = float4(MiddleSunChord(anchor, info), min(80.0, cirrus));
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

// Thin decks share world-space shells. Deep banks and tangent chords
// use the logarithmic distance grid to resolve the near field.
static const float MiddleFixedCells = 16.0;
static const uint MiddleMaxCells = 48u;

struct MiddleRayGrid
{
	float2 interval;
	float2 cells;
	float shellAxis;
	float shellOffset;
	float shellStep;  // Signed increment in squared radius, zero for the distance grid.
	float scale;
	float logStep;
	float tailStart;
	float stretch;
};

float2 MiddleRayDistance(MiddleRayGrid grid, float2 index)
{
	float2 distance;
	[branch] if (grid.shellStep != 0.0)
	{
		// Solve t(t + 2 axis) = c on the occupied branch of the sphere.
		// Use the conjugate root for an intersection close to the eye.
		const float2 c = grid.shellOffset + index * grid.shellStep;
		const float2 root = sqrt(max(0.0, grid.shellAxis * grid.shellAxis + c));
		const float side = sign(grid.shellStep);
		const float axis = side * grid.shellAxis;
		distance = side * (axis >= 0.0 ? c / max(1.0, root + axis) : root - axis);
	}
	else
	{
		const float2 tail = max(index - grid.tailStart, 0.0);
		const float2 radialIndex = index + grid.stretch * tail * tail;
		distance = grid.scale * (exp2(grid.logStep * radialIndex) - 1.0);
	}
	return clamp(distance, grid.interval.x, grid.interval.y);
}

MiddleRayGrid MakeMiddleRayGrid(float3 eye, float3 direction, float2 interval, float maxRange)
{
	MiddleRayGrid grid = (MiddleRayGrid)0;
	if (interval.y <= interval.x)
		return grid;
	const float2 tightAlt = MiddleIntervalAltitudeBounds(eye + direction * interval.x, eye + direction * interval.y);
	if (tightAlt.y <= tightAlt.x)
		return grid;
	const CloudRaySegments tight = GetMiddleRaySegments(eye, direction, tightAlt.x, tightAlt.y, maxRange);
	float2 occupied = float2(interval.y, interval.x);
	const float2 nearHit = float2(max(interval.x, tight.nearSegment.x), min(interval.y, tight.nearSegment.y));
	const float2 farHit = float2(max(interval.x, tight.farSegment.x), min(interval.y, tight.farSegment.y));
	if (nearHit.y > nearHit.x)
		occupied = nearHit;
	if (farHit.y > farHit.x)
		occupied = float2(min(occupied.x, farHit.x), max(occupied.y, farHit.y));
	if (occupied.y <= occupied.x)
		return grid;

	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	grid.interval = interval;
	// Keep the same noise phase when the eye moves along a sight line.
	// Uniform increments in squared radius allow a closed-form inverse
	// for tile clipping and reflection lanes. Only use monotone chords
	// whose full envelope fits the budget at <= 40 m vertical spacing.
	const float radius = info.cloudCurvatureRadius;
	const float axis = dot(eye, direction) + 0.5 * radius * direction.z;
	const float span = info.middleLayer.y - info.middleLayer.x;
	const float side = axis + interval.x >= 0.0 ? 1.0 : (axis + interval.y <= 0.0 ? -1.0 : 0.0);
	[branch] if (side != 0.0 && span <= float(MiddleMaxCells) * 40.0 * GAME_UNITS_PER_METER)
	{
		const float reference = info.middleLayer.w;
		const float minStep = (UsePerformanceCloudSteps != 0u ? 34.0 : 27.0) * GAME_UNITS_PER_METER;
		const float extent = span * (radius + info.middleLayer.x + info.middleLayer.y);
		grid.shellAxis = axis;
		grid.shellOffset = (reference - eye.z) * (radius + reference + eye.z) - dot(eye.xy, eye.xy);
		grid.shellStep = side * max(minStep * (radius + 2.0 * reference), extent / float(MiddleMaxCells));
		const float2 cells = (occupied * (occupied + 2.0 * axis) - grid.shellOffset) / grid.shellStep;
		grid.cells = float2(floor(cells.x), ceil(cells.y));
		return grid;
	}

	// The first cell resolves the vertical depth of the layer. Grow the
	// spacing in proportion to range, more slowly when the eye is well
	// above or below the layer. Both parameters are independent of the ray.
	const float altitude = WeatherCloudAltitude(eye, info.cloudCurvatureRadius);
	const float gap = max(0.0, max(info.middleLayer.x - altitude, altitude - info.middleLayer.y));
	const float firstStep = clamp(0.05 * (info.middleLayer.y - info.middleLayer.x),
		65.0 * GAME_UNITS_PER_METER, 135.0 * GAME_UNITS_PER_METER);
	grid.scale = length(float2(16.0 * firstStep, 2.5 * gap));
	grid.logStep = log2(1.0 + firstStep / grid.scale);

	// Only stretch the tail on chords exceeding the budget. A quadratic
	// offset preserves the spacing at the join and reaches the shell exit.
	const float2 edges = log2(1.0 + interval / grid.scale) / grid.logStep;
	const float tailCells = float(MiddleMaxCells) - MiddleFixedCells;
	grid.tailStart = edges.x + MiddleFixedCells;
	grid.stretch = max(0.0, edges.y - edges.x - float(MiddleMaxCells)) / (tailCells * tailCells);

	// Invert the same mapping for conservative tile bounds. Round out to
	// whole cells so clipping and reflection lanes share exact boundaries.
	const float2 radialIndex = log2(1.0 + occupied / grid.scale) / grid.logStep;
	const float2 tail = max(radialIndex - grid.tailStart, 0.0);
	const float2 index = min(radialIndex, grid.tailStart) + 2.0 * tail / (1.0 + sqrt(1.0 + 4.0 * grid.stretch * tail));
	grid.cells = float2(floor(index.x), ceil(index.y));
	return grid;
}

// One light sample cannot resolve the illuminated skin of an opaque bank.
// Estimate the unshaped column with a bilinear geometry read. This controls
// quadrature only: even a missed column still gets the full density test.
float2 MiddleCellCuts(float3 eye, float3 direction, float start, float end)
{
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	const float3 pos = eye + direction * (0.5 * (start + end));
	const float widthM = (end - start) * GAME_UNIT_TO_M;
	// A long tangent through dilute cloud does not imply a sharp interface.
	// Test at most 200 m of material, before the vertical taper and erosion.
	const float testWidth = min(widthM, 200.0);
	// MidCloudGenerate caps generated and painted density at 4. Use 5
	// to allow for half-float rounding when ruling out the first split.
	float4 geo = 0.0;
	[branch] if (testWidth * info.middleLayer.z * info.viewExtinction >= 0.2)
	{
		const float2 airMeters = (pos.xy - MiddleWindAndFlags.xy) * GAME_UNIT_TO_M;
		geo = SampleMiddleMoments(airMeters, false, false).geo;
	}
	const float extinction = info.middleLayer.z * geo.w / max(geo.z, 1e-6);
	// A partially covered column attenuates less than a full one. Keep
	// most of the estimate as a guard for unresolved neighbouring tufts.
	const float tau = testWidth * extinction * info.viewExtinction * lerp(0.75, 1.0, geo.x);
	if (tau <= 1.0 || geo.x <= 1e-4)
		return float2(start, end);

	const float altitude = WeatherCloudAltitude(pos, info.cloudCurvatureRadius);
	const float2 slab = geo.yz * (MidHeightScaleMeters / geo.x);
	const float h = (altitude - info.middleLayer.w) * GAME_UNIT_TO_M + 0.5 * MidHeightScaleMeters - slab.x;
	const float slope = (dot(pos, direction) + 0.5 * info.cloudCurvatureRadius * direction.z) /
	                    max(0.5 * info.cloudCurvatureRadius + altitude, 1.0);
	// Pad both faces for cloud relief and changes in height along the ray.
	const float gap = min(abs(h), abs(h - slab.y)) - 0.65 * widthM * abs(slope);
	const float edge = 1.0 - smoothstep(60.0, 140.0, gap);

	// Grow new intervals from zero width. The parent boundaries stay fixed
	// as optical depth varies, including across reflection lane boundaries.
	const float halves = edge * smoothstep(1.0, 1.6, tau);
	const float thirds = UsePerformanceCloudSteps != 0u ? 0.0 : edge * smoothstep(1.6, 2.6, tau);
	return float2(start, end) + (end - start) * float2(0.5 * halves - thirds / 6.0, -thirds / 3.0);
}

// This cache contains only the lower weather field. A tower can
// eclipse an elevated bank even with the sun well above the horizon.
float MiddleTowerSunDepth(float3 pos, VolumetricCloudData info)
{
	if (WeatherLightGrid.w <= 0.0)
		return 0.0;
	const float3 uvw = WeatherSunUVW(pos, WeatherLightGrid);
	[branch] if (WeatherSunInsideGrid(uvw))
	{
		const float depth = WeatherDecodeSunColumn(TexWeatherDirectLight.SampleLevel(TransmittanceSampler, uvw, 0).r);
		return depth * WeatherLightBorder(uvw.xy) * info.sunExtinction;
	}
	return 0.0;
}

// Keep the local beam and the original phase response near the sun.
static const float MiddleForwardCosine = 0.99;

// The 14-direction solve uses liquid phase weights with a transport-depth
// correction for ice. A mixed-phase path trace still shows missing side and
// back scatter. Fit only the cached solar field, leaving the direct beam,
// forward lobe and sky alone. The gain is bounded to [1, 3] for pure ice.
float MiddleIceSolarGain(float iceFraction, float viewZ, float sunCosine, float sunDepth)
{
	const float shadow = saturate((sunDepth - 3.0) * 0.125);
	// Fade at the lit surface, where the early orders dominate.
	const float side = saturate(0.75 - 0.875 * sunCosine + shadow * (1.0 - 0.75 * saturate(viewZ))) * saturate(sunDepth);
	const float top = saturate(-viewZ) * saturate(0.5 * sunDepth);
	const float offSun = saturate(20.0 * (MiddleForwardCosine - sunCosine));
	return 1.0 + iceFraction * offSun * (side + top);
}

// The angular field already includes the illumination of neighbouring cells.
// Only the beam and its forward-scattered orders need a local shadow ray.
void EvaluateMiddleSolarInterval(float3 pos, WeatherSolarDisk disk, MiddleSample s, float liquidPhase, float icePhase,
	float2 farSunDepth, float viewPrefix, float tau, float opacity, float footprintWidth, float detail,
	float3 solarWorld, float solarCoverage, out float3 native, out float3 transported)
{
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	const float broad = info.lowCloudPhase.w;
	const float reduced = 1.0 - info.msAlbedo * (1.0 - broad);
	const float interval = CloudOpacity(reduced * tau) / max(reduced, 1e-4);
	const float iceFrac = s.iceExtinction / max(s.totalExtinction, 1e-12);
	const float sunCosine = dot(disk.view, info.dirlightDir);
	const float iceGain = MiddleIceSolarGain(iceFrac, disk.view.z, sunCosine, farSunDepth.y);
	const float3 world = info.msAlbedo * info.cloudLightingScale * iceGain * solarWorld;
	native = 0.0;
	transported = info.msStrength * interval * (broad * world);

	// The missing local and tower depths are nonnegative. Use the less
	// attenuated path as a bound and retain the narrow peak around the sun.
	const float beamDepth = reduced * viewPrefix + min(farSunDepth.x, farSunDepth.y);
	[branch] if (beamDepth >= 12.0 && sunCosine < MiddleForwardCosine) return;

	const float localDepth = MiddleLocalSunDepth(pos, info.dirlightDir, s.totalExtinction, 1.0 - solarCoverage, footprintWidth, detail) * info.sunExtinction;
	const float towerDepth = MiddleTowerSunDepth(pos, info);
	const float nativeSunDepth = localDepth + farSunDepth.x + towerDepth;
	const float reducedSunDepth = (localDepth + towerDepth) * reduced + farSunDepth.y;
	const float2 sunTr = exp(-float2(nativeSunDepth, reducedSunDepth));
	const float phase = lerp(liquidPhase, icePhase, iceFrac);
	const float cirrusTr = exp(-CirrusSunDepth(pos, footprintWidth) * info.sunExtinction);
	const float3 local = info.msAlbedo * info.cloudLightingScale * CloudIncidentSunlight(pos) * cirrusTr;

	native = opacity * phase * sunTr.x * local;

	[branch] if (info.msStrength > 0.0 && info.msAlbedo > 0.0)
	{
		const float viewDepth = viewPrefix + tau * WeatherAbsorptionCentroid(tau, exp(-tau), max(opacity, 1e-20));
		const float distance = nativeSunDepth + viewDepth;
		// Several shallow Ac cells fit in a single transport voxel. Restore
		// the variation in broad scattering between a translucent rim and
		// a sunlit core using the local beam and the view collision depth.
		// This bounded fit to mixed-phase path traces affects only the
		// cached source. Fade it out in shadow and before the beam cutoff.
		const float forward = saturate(sunCosine);
		const float gain = 0.60 + 1.20 * forward * forward + sunTr.y * (0.58 - 1.52 * exp(-reduced * viewDepth));
		const float visibility = (1.0 - smoothstep(1.0, 4.0, farSunDepth.y + reduced * towerDepth)) *
		                         (1.0 - smoothstep(8.0, 12.0, beamDepth));
		transported *= lerp(1.0, clamp(gain, 0.25, 1.8), s.shallowWeight * visibility);
		const float narrow = WeatherNarrowPhase.SampleLevel(TransmittanceSampler, float2(disk.angle, (0.5 + min(80.0, distance)) / 81.0), 0) * (1.0 - 0.65 * iceFrac);
		const float firstBroad = broad * disk.broadPhase;
		native -= info.msStrength * opacity * firstBroad * sunTr.x * local;
		const float fallbackMs = (1.0 - solarCoverage) * ((0.25 * RCP_PI) * 0.55) * sunTr.y;
		transported += info.msStrength * interval * (sunTr.y * (firstBroad + narrow) + fallbackMs) * local;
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

VolumetricCloudResult RenderUpperCloudRay(float3 direction, float3 eye, float sceneDistance, float lowerDistance, float angularFootprint, float2 raySegment = float2(0.0, 1.0))
{
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	VolumetricCloudResult result = (VolumetricCloudResult)0;
	result.transmittance = 1.0;
	result.cloud_depth = info.rayMarchRange;
#ifdef CLOUD_REFLECTION
	result.rawTransmission = 1.0;
#endif
	MiddleRayGrid nearGrid = (MiddleRayGrid)0;
	MiddleRayGrid farGrid = (MiddleRayGrid)0;
	float maxRange = sceneDistance > 0.0 ? sceneDistance : 1e30;
	if (info.middleLayer.z > 0.0) {
		const float2 ground = IntersectSpherePair(eye + float3(-FrameBuffer::CameraPosAdjust.xy, info.planetRadius), direction, info.planetRadius);
		if (ground.x >= 0.0 && ground.y > 0.0)
			maxRange = min(maxRange, ground.x);
		const CloudRaySegments segments = GetMiddleRaySegments(eye, direction, info.middleLayer.x, info.middleLayer.y, maxRange);
		nearGrid = MakeMiddleRayGrid(eye, direction, segments.nearSegment, maxRange);
		farGrid = MakeMiddleRayGrid(eye, direction, segments.farSegment, maxRange);
	}

	float sheetDistance = -1.0;
	if (info.cirrusEnabled != 0u) {
		sheetDistance = CirrusSheetDistance(eye, direction);
		if (sceneDistance > 0.0 && sheetDistance >= sceneDistance)
			sheetDistance = -1.0;
	}

#ifdef CLOUD_REFLECTION
	// Assign whole cells to lanes, then place the cirrus sheet in the
	// corresponding half-open distance interval, including empty gaps.
	const float2 counts = float2(nearGrid.cells.y - nearGrid.cells.x, farGrid.cells.y - farGrid.cells.x);
	const float2 indices = floor(raySegment * (counts.x + counts.y));
	nearGrid.cells = nearGrid.cells.x + min(indices, counts.x);
	farGrid.cells = farGrid.cells.x + max(indices - counts.x, 0.0);
	const float2 mapped = indices <= counts.x ? MiddleRayDistance(nearGrid, nearGrid.cells) : MiddleRayDistance(farGrid, farGrid.cells);
	raySegment = float2(raySegment.x == 0.0 ? 0.0 : mapped.x, raySegment.y == 1.0 ? 1e30 : mapped.y);
	if (sheetDistance < raySegment.x || sheetDistance >= raySegment.y)
		sheetDistance = -1.0;
#endif

	const bool sheetInFront = sheetDistance >= 0.0 && sheetDistance < lowerDistance;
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
	float midDepthSum = 0.0, midWeightSum = 0.0;
	float3 midSkyDiffuse = 0.0;
	// Project the ray segment into the same stretched liquid-noise domain as
	// the density sample. A vertical ray crosses little horizontal structure.
	const float2 crossFlow = MiddleStrain(direction.xy);
	const float filamentRayWidth = length(MiddleLiquidCoordinates(crossFlow, direction.z * (MidFilamentPeriod / MidFilamentVerticalPeriod), MidLiquidTilt));

	[loop] for (uint piece = 0u; piece < 2u; ++piece)
	{
		MiddleRayGrid grid = nearGrid;
		if (piece != 0u)
			grid = farGrid;
		if (grid.cells.y <= grid.cells.x)
			continue;

		float distance = MiddleRayDistance(grid, grid.cells.x).x;
		float boundary = grid.cells.x + 1.0;
		float2 cuts = 0.0;
		float cellEnd = distance;

		// Up to three intervals per cell, two clipped ends and one cirrus split.
		[loop] for (uint step = 0u; step < 3u * (MiddleMaxCells + 2u) + 1u && boundary <= grid.cells.y && CloudViewHasSignal(transmission, info.ambientStrength > 0.0 ? transport : 0.0); ++step)
		{
#ifndef CLOUD_REFLECTION
			// Sky uses native visibility here. The forward correction and
			// transported sunlight both use the reduced optical depth. Only
			// reflection lanes pass the slower ambient tail to the next lane.
			if (viewPrefix >= -log(CloudStoredTransmissionCutoff) && reducedFactor * viewPrefix >= -log(CloudScatteringCutoff) &&
				dot(direction, info.dirlightDir) < MiddleForwardCosine)
				break;
#endif
			if (distance >= cellEnd) {
				cellEnd = MiddleRayDistance(grid, boundary).x;
				// The inverse can round an entry just below an integer.
				if (cellEnd <= distance) {
					boundary += 1.0;
					continue;
				}
				// Keep the fine shell lattice fixed as optical depth changes.
				[branch] if (grid.shellStep != 0.0)
					cuts = float2(distance, cellEnd);
				else cuts = MiddleCellCuts(eye, direction, distance, cellEnd);
			}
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
			const float intervalEnd = distance < cuts.x ? cuts.x : (distance < cuts.y ? cuts.y : cellEnd);
			const float next = sheetDistance > distance ? min(sheetDistance, intervalEnd) : intervalEnd;
			const float stepSizeHere = next - distance;

			const float sampleDistance = distance + 0.5 * stepSizeHere;
			const float3 position = eye + direction * sampleDistance;
			const float footprint = sampleDistance * angularFootprint;
			const float fineDetail = 1.0 - smoothstep(30000.0, 42000.0, sampleDistance * GAME_UNIT_TO_M);
			// A steep ray covers less horizontal structure per step.
			const float alongRay = stepSizeHere * sqrt(saturate(1.0 - 0.86 * direction.z * direction.z));
			// Four column taps share a single volume-noise lookup. Match
			// its filter width to the spacing between projected taps.
			const float densityFootprint = max(footprint, 0.28 * alongRay);
			const float2 segmentM = direction.xy * (stepSizeHere * GAME_UNIT_TO_M);
			const float slope = (dot(position, direction) + 0.5 * info.cloudCurvatureRadius * direction.z) /
			                    max(0.5 * info.cloudCurvatureRadius + info.middleLayer.w, 1.0);

			MiddleSample sample;
			const bool resolveLiquid = grid.shellStep != 0.0;
			const float filamentFootprint = resolveLiquid ? footprint : max(footprint, 0.20 * stepSizeHere * filamentRayWidth);
			EvaluateMiddleDensity(position, densityFootprint, fineDetail, sample, filamentFootprint, stepSizeHere * slope, segmentM, true, resolveLiquid);
			if (sample.totalExtinction > 0.0) {
				const float stepMeters = stepSizeHere * GAME_UNIT_TO_M;
				const float viewDepth = sample.totalExtinction * stepMeters * info.viewExtinction;
				const float opacity = CloudOpacity(viewDepth);
				liquidOpticalDepth += sample.liquidExtinction * stepMeters * info.viewExtinction;
				const float collisionDistance = sampleDistance + stepSizeHere * sample.rayOffset;
				const float3 collision = eye + direction * collisionDistance;

				float3 solarWorld = 0.0, skyWorld = 0.0;
				float2 farSunDepth = 0.0;
				float solarCoverage;
				SampleMiddleTransportedLight(collision, midDisk, wantSolar, wantSky, solarWorld, skyWorld, farSunDepth, solarCoverage);

				float3 nativeSolar, transportedSolar;
				EvaluateMiddleSolarInterval(collision, midDisk, sample, middleLiquidPhase, middleIcePhase,
					farSunDepth, viewPrefix, viewDepth, opacity, footprint, fineDetail,
					solarWorld, solarCoverage, nativeSolar, transportedSolar);

#ifdef CLOUD_REFLECTION
				const ViewAtmosphere::Medium perspective = ViewAtmosphere::Identity();
#else
				const ViewAtmosphere::Medium perspective = SampleCloudAerialPerspective(air, collisionDistance);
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

				// Retain the opacity in front of the lower hit, including a
				// partial interval through a tower flank. Comparing two mean
				// distances loses this ordering in broken and translucent layers.
				const float before = saturate((lowerDistance - distance) / max(stepSizeHere, 1e-5));
				result.layerPrefix += transmission * CloudOpacity(viewDepth * before);
				const float weight = transmission * opacity;
				depthSum += weight * collisionDistance;
				weightSum += weight;
				midDepthSum += weight * collisionDistance;
				midWeightSum += weight;
				result.stormMotion += weight * float4(MiddleCloudDisplacement(collision), 1.0);
				viewPrefix += viewDepth;
				transmission *= exp(-viewDepth);
				transport *= exp(-reducedDepth);
#ifndef CLOUD_REFLECTION
				const float backgroundAfter = transmission;
				result.lum += (backgroundBefore - backgroundAfter) * perspective.luminance;
#endif
			}
			distance = next;
			if (distance >= cellEnd)
				boundary += 1.0;
		}
	}

#ifndef CLOUD_REFLECTION
	// Apply Delta-Eddington forward-scattered ambient sky light for thin/translucent middle clouds.
	if (wantSky && midWeightSum > 0.0 && viewPrefix > 0.0) {
		const float midDist = midDepthSum / midWeightSum;
		const float midTrans = exp(-viewPrefix);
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
	if (sheetInFront)
		result.layerPrefix += cirrusWeight;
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
		} else if (VolumetricCloudBuffer[0].middleLayer.z > 0.0) {
			front = saturate(upper.layerPrefix / opacity);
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
