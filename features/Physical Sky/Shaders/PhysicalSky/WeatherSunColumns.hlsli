#ifndef PHYSICAL_SKY_WEATHER_SUN_COLUMNS_HLSLI
#define PHYSICAL_SKY_WEATHER_SUN_COLUMNS_HLSLI

Texture3D<float> TexPreviousWeatherSunColumns : register(t95);
Texture3D<float> TexWeatherSunColumns : register(t96);
RWTexture3D<float> RWWeatherSunColumns : register(u0);

cbuffer WeatherSunColumns : register(b13)
{
	float4 SunColumnCross;
	float4 SunColumnUp;
	float4 SunColumnDirection;
	float SunColumnWeight;
	uint SunColumnRowPhase;
	uint SunColumnRowStride;
	float2 SunColumnFineOrigin;
	float4 PreviousSunColumnCross;
	float4 PreviousSunColumnUp;
	float4 PreviousSunColumnDirection;
	float4 PreviousSunColumnFineAndWeight;
};

static const float SunColumnSpacing = 128.0;
static const float SunColumnHandoff = 192.0;
static const float3 SunColumnDimensions = float3(128, 96, 128);
static const float SunColumnFineSpacing = 32.0;
static const float2 SunColumnFineDimensions = float2(64, 64);
static const float3 SunColumnTextureDimensions = float3(SunColumnDimensions.x + SunColumnFineDimensions.x, SunColumnDimensions.yz);

float WeatherSunColumnDepthSpacing(float sunElevation)
{
	// Grazing rays can cross several cloud banks before leaving the layer.
	// Extend only the sunward axis; cross-sun spacing controls shadow detail.
	return lerp(SunColumnSpacing, 192.0, 1.0 - smoothstep(0.11, 0.22, abs(sunElevation)));
}

float WeatherSunColumnExtinction(float3 pos, VolumetricCloudData info, CloudLayer cloud, WeatherDensityParameters parameters,
	float minimumDetailMip = -2.0, bool checkBounds = true)
{
#ifdef WEATHER_EMPTY_BOUNDS
	[branch] if (checkBounds && CloudWeatherEmptyAt(pos, cloud, info, parameters)) return 0.0;
#endif
	float4 weather;
	float3 base, anvil;
	float2 peak, height;
	const WeatherOpticalSample sample = SampleWeatherOptics(pos, cloud, parameters, 0.0, 3u, weather, base, anvil, peak, height, minimumDetailMip, false);
	return dot(sample.extinction, 1.0);
}

float WeatherSunColumnBoundary(float3 position, VolumetricCloudData info, CloudLayer cloud)
{
	const float3 uvw = WeatherSunUVW(position, WeatherLightGrid);
	if (WeatherSunInsideGrid(uvw))
		return WeatherDecodeSunColumn(TexWeatherDirectLight.SampleLevel(TransmittanceSampler, uvw, 0u).r);
	if (uvw.z < 0.0) {
		const float2 inner = IntersectWeatherCloudBelow(position, info.dirlightDir, cloud.lowestAltitude, info.cloudCurvatureRadius);
		const float3 entry = WeatherSunUVW(position + max(inner.y, 0.0) * info.dirlightDir, WeatherLightGrid);
		if (inner.y > 0.0 && all(entry.xy >= 0.0) && all(entry.xy <= 1.0))
			return WeatherDecodeSunColumn(TexWeatherDirectLight.SampleLevel(TransmittanceSampler, float3(entry.xy, 0.0), 0u).r);
	}
	return 0.0;
}

// Each lane integrates one contiguous interval of the column. The
// exclusive prefix gives its incident optical depth from the sunward end.
groupshared float ColumnSums[2][128];
[numthreads(128, 1, 1)] void buildWeatherSunColumns(uint2 pixel : SV_GroupID, uint lane : SV_GroupIndex) {
	pixel.y = pixel.y * SunColumnRowStride + SunColumnRowPhase;
	// The near-disc columns occupy a separate strip in the same texture.
	const bool fine = pixel.x >= uint(SunColumnDimensions.x);
	const uint2 localPixel = pixel - uint2(fine ? uint(SunColumnDimensions.x) : 0u, 0u);
	if (any(localPixel >= (fine ? uint2(SunColumnFineDimensions) : uint2(SunColumnDimensions.xy))))
		return;
	const float2 across = fine ? SunColumnFineOrigin + SunColumnFineSpacing * localPixel :
	                             float2(SunColumnCross.w, SunColumnUp.w) + SunColumnSpacing * pixel;

	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	const CloudLayer cloud = GetCloudLayer(info);
	WeatherDensityParameters parameters = MakeWeatherDensityParameters(info);
	parameters.detailTexelsPerUnit = 0.0;
	const float3 ray = SunColumnDirection.xyz * GAME_UNITS_PER_METER;
	const float spacing = WeatherSunColumnDepthSpacing(SunColumnDirection.z);
	const float3 start = (SunColumnCross.xyz * across.x + SunColumnUp.xyz * across.y) * GAME_UNITS_PER_METER +
	                     ray * (SunColumnDirection.w + spacing * (SunColumnDimensions.z - 1.0));
	const float reduced = 1.0 - info.msAlbedo * (1.0 - info.lowCloudPhase.w);
	const float maxColumn = 16.0 / max(reduced * info.sunExtinction, 1e-5);
	const uint samples = fine ? 2u : 1u;
	const float stepMetres = spacing / samples;
	// Start overlapping grazing columns on a shared plane in the advected
	// lattice. Scrolling the texture can then drop or add local cells without
	// moving the handoff between cached and resolved extinction.
	uint extraSlices = 0u;
	if (abs(SunColumnDirection.z) < 0.22) {
		const uint handoffPeriod = 32u;
		const float windDepth = dot(info.noiseWindOffset, SunColumnDirection.xy) * GAME_UNIT_TO_M;
		const float lastSlice = (SunColumnDirection.w - windDepth) / spacing + SunColumnDimensions.z - 1.0;
		const int lastCell = int(round(lastSlice - 0.5));
		extraSlices = (0u - asuint(lastCell)) & (handoffPeriod - 1u);
	}
	const float boundary = min(maxColumn, WeatherSunColumnBoundary(start + (float(extraSlices) * spacing) * ray, info, cloud));
	// Grazing light adds at most 31 samples on the sunward side. The
	// first lanes handle two slices so the full ray fits in one group.
	const int upper = 127 + int(extraSlices) - int(lane + min(lane, extraSlices));
	const uint count = lane < extraSlices ? 2u : 1u;
	float local[2] = { 0.0, 0.0 };
	float total = 0.0;
	[loop] for (uint k = 0u; k < count; ++k)
	{
		local[k] = total;
		const float3 sunward = start + ((upper - int(k) + 1.0 - SunColumnDimensions.z) * spacing) * ray;
		[loop] for (uint i = 0u; i < samples; ++i)
			total += stepMetres * WeatherSunColumnExtinction(sunward - ((i + 0.5) * stepMetres) * ray, info, cloud, parameters);
	}
	ColumnSums[0][lane] = total;
	uint bank = 0u;
	[unroll] for (uint stride = 1u; stride < 128u; stride *= 2u)
	{
		GroupMemoryBarrierWithGroupSync();
		if (lane >= stride)
			total += ColumnSums[bank][lane - stride];
		bank ^= 1u;
		ColumnSums[bank][lane] = total;
	}
	GroupMemoryBarrierWithGroupSync();
	const float incident = boundary + (lane > 0u ? ColumnSums[bank][lane - 1u] : 0.0);
	[unroll] for (uint j = 0u; j < 2u; ++j)
	{
		if (j < count && upper - int(j) < 128)
			RWWeatherSunColumns[uint3(pixel, upper - int(j))] = pow(clamp(incident + local[j], 0.0, maxColumn), 1.0 / 3.0);
	}
}

float WeatherSunColumnLookup(float3 pos, out float3 uvw)
{
	const float3 metres = pos * GAME_UNIT_TO_M;
	const float3 spacing = float3(SunColumnSpacing.xx, WeatherSunColumnDepthSpacing(SunColumnDirection.z));
	const float3 grid = (float3(dot(metres, SunColumnCross.xyz), dot(metres, SunColumnUp.xyz), dot(metres, SunColumnDirection.xyz)) -
							float3(SunColumnCross.w, SunColumnUp.w, SunColumnDirection.w)) /
	                    spacing;
	uvw = (grid + 0.5) / SunColumnTextureDimensions;
	const float3 edge = min(grid, SunColumnDimensions - 1.0 - grid);
	const float grazing = 1.0 - smoothstep(0.10, 0.22, abs(SunColumnDirection.z));
	const float width = lerp(4.0, 10.0, grazing);
	return SunColumnWeight * smoothstep(0.0, width, min(min(edge.x, edge.y), edge.z));
}

float WeatherSunFineLookup(float3 pos, float diskWeight, float3 uvw, out float3 fineUVW)
{
	fineUVW = uvw;
	[branch] if (diskWeight <= 0.0) return 0.0;
	const float3 metres = pos * GAME_UNIT_TO_M;
	const float2 crossPosition = float2(dot(metres, SunColumnCross.xyz), dot(metres, SunColumnUp.xyz));
	const float2 cell = (crossPosition - SunColumnFineOrigin) / SunColumnFineSpacing;
	const float2 edge = min(cell, SunColumnFineDimensions - 1.0 - cell);
	const float blend = diskWeight * saturate(min(edge.x, edge.y) / 8.0);
	fineUVW.xy = (cell + float2(SunColumnDimensions.x + 0.5, 0.5)) / SunColumnTextureDimensions.xy;
	return blend;
}

float WeatherPreviousSunColumn(float3 handoff, float diskWeight, float column)
{
	[branch] if (PreviousSunColumnFineAndWeight.z <= 0.0) return column;

	const float3 metres = handoff * GAME_UNIT_TO_M;
	const float3 projected = float3(dot(metres, PreviousSunColumnCross.xyz), dot(metres, PreviousSunColumnUp.xyz), dot(metres, PreviousSunColumnDirection.xyz));
	const float3 origin = float3(PreviousSunColumnCross.w, PreviousSunColumnUp.w, PreviousSunColumnDirection.w);
	const float3 spacing = float3(SunColumnSpacing.xx, WeatherSunColumnDepthSpacing(PreviousSunColumnDirection.z));
	const float3 cell = (projected - origin) / spacing;
	const float3 edge = min(cell, SunColumnDimensions - 1.0 - cell);
	const float weight = PreviousSunColumnFineAndWeight.z * smoothstep(0.0, 10.0, min(edge.x, min(edge.y, edge.z)));
	[branch] if (weight > 0.0)
	{
		const float3 uvw = (cell + 0.5) / SunColumnTextureDimensions;
		float fineBlend = 0.0;
		float2 fineCell = 0.0;
		[branch] if (diskWeight > 0.0)
		{
			fineCell = (projected.xy - PreviousSunColumnFineAndWeight.xy) / SunColumnFineSpacing;
			const float2 fineEdge = min(fineCell, SunColumnFineDimensions - 1.0 - fineCell);
			fineBlend = diskWeight * saturate(min(fineEdge.x, fineEdge.y) / 8.0);
		}
		float oldColumn = 0.0;
		[branch] if (fineBlend < 1.0)
			oldColumn = WeatherDecodeSunColumn(TexPreviousWeatherSunColumns.SampleLevel(TransmittanceSampler, uvw, 0));
		[branch] if (fineBlend > 0.0)
		{
			const float2 fineUV = (fineCell + float2(SunColumnDimensions.x + 0.5, 0.5)) / SunColumnTextureDimensions.xy;
			const float fine = WeatherDecodeSunColumn(TexPreviousWeatherSunColumns.SampleLevel(TransmittanceSampler, float3(fineUV, uvw.z), 0));
			oldColumn = lerp(oldColumn, fine, fineBlend);
		}
		return lerp(column, oldColumn, weight);
	}
	return column;
}

#ifdef WEATHER_CUMULUS_MARCH
#	ifdef WEATHER_CUMULUS_REFINED
#		ifdef WEATHER_CUMULUS_FAST
static const float CumulusLocalFadeEnd = 660.0;
#		else
static const float CumulusLocalFadeEnd = 820.0;
#		endif
#	endif

bool UseCumulusViewMarch(VolumetricCloudData info)
{
#	if defined(WEATHER_CUMULUS_QUALITY) || defined(WEATHER_CUMULUS_FAST)
	// The CPU selects this permutation only for a resolved convective body.
	return true;
#	else
	return (FiniteCloudWeather & WeatherHasBody) != 0u && info.skipShapeNoise == 0u;
#	endif
}

#	ifndef WEATHER_NO_DIRECTIONAL_LIGHT
float WeatherCumulusFarWeight(float t)
{
	return smoothstep(11200.0, 16400.0, t * GAME_UNIT_TO_M);
}

#		ifdef WEATHER_CUMULUS_REFINED
// A sun sample represents tens of metres of water. Follow the same displaced
// front as the view, but integrate the wet fraction across the interface
// instead of extending one point's droplet noise over the whole segment.
float CumulusFilteredSunExtinction(float3 pos, WeatherDensityParameters parameters)
{
	const float z = (WeatherCloudAltitude(pos, parameters.curvatureRadius) - parameters.baseAltitude) *
	                    GAME_UNIT_TO_M -
	                parameters.baseOffsetsMeters.x;
	const float3 position = float3((pos.xy - parameters.windOffset) * GAME_UNIT_TO_M, z);
	const float2 uv = WeatherColumnTileUV(position.xy);
	const bool inside = z > -CumulusBaseAllowance && z < BodyHeight && all(uv > 0.0) && all(uv < 1.0);

	const float4 material = SampleCumulusMaterial(uv, z);
	const float3 eddy = CloudEddyPosition(position);
	const float development = smoothstep(0.006, 0.12, material.w);
	float4 parent;
	float reach;
	float travel = CumulusParentTravel(eddy, z, material.y, 1.0, parent, reach);
	travel = lerp(travel, CumulusLobeTravel(parent, material.z, travel, reach, 0.0), development);
	float2 wet;
	const float mixing = CumulusMixingTravel(eddy, float2(1.0, 2.6), wet);
	const float strength = parameters.skipNoise ? 0.0 : saturate(parameters.shaping.x);
	const float shell = CumulusCrownShell(material, z) * strength;
	const float displacement = shell * (travel + mixing * development);
	const float crest = shell * smoothstep(-60.0, 145.0, travel);

	const float pw = TexCloudShapeNoise.SampleLevel(TileableSampler, eddy.yzx / 940.0 + float3(0.17, 0.63, 0.42), 0.6).r;
	const float native = material.x + displacement / CumulusPWDepth + strength * (2.2 - 1.48 * development) * (pw - 0.5);
	const float surface = (material.z + displacement) / lerp(54.0, 15.0, crest);
	const float margin = lerp(clamp(native * (1.0 + CumulusCrestContrast * crest), -2.0, 1.5),
		clamp(surface, -2.0, 1.5), material.w);
	const float water = lerp(material.y, 1.0, 0.45 * crest * smoothstep(0.08, 0.55, material.y));
	const float halfWidth = 1.1;
	const float profile = smoothstep(0.25 - halfWidth, 0.25 + halfWidth, margin);
	return float(inside) * profile * water * parameters.peakExtinction.y * 0.55 * saturate((z + 60.0) / 110.0);
}
#		endif

// Resolve the receiver end of the shadow column in the same water field
// as the view. A narrow rim can enter and leave water inside one atlas slice.
float WeatherCumulusSunDepth(float3 pos, float t, float sunCosine, float density, float cutoff, VolumetricCloudData info,
	CloudLayer layer, WeatherDensityParameters parameters, out float coverage)
{
	// Join the resolved interval and the cached tail at the same world
	// position, including at the edge of the fine strip and the far grid.
#		if defined(WEATHER_CUMULUS_FAST) || defined(WEATHER_CUMULUS_QUALITY)
	// Resolve more of the path before handing off to the coarser far
	// field. The performance path fades in the second Radau node from zero.
	const float farWeight = WeatherCumulusFarWeight(t);
	const float extent = lerp(SunColumnSpacing, SunColumnSpacing + SunColumnFineSpacing, farWeight);
	const float receiver = 0.25 * extent;
	const float z = (WeatherCloudAltitude(pos, parameters.curvatureRadius) - parameters.baseAltitude) *
	                    GAME_UNIT_TO_M -
	                parameters.baseOffsetsMeters.x;
	// At the base a grazing ray can leave its feeder within one fine
	// column. The filtered crown probes overestimate water in the gap.
	// Bring the handoff closer as their integration weights shrink.
	const float aboveBase = smoothstep(250.0, 520.0, z);
#			ifdef WEATHER_CUMULUS_FAST
	const float remaining = 0.75 * extent * farWeight;
#			else
	const float baseProbe = max(aboveBase, smoothstep(0.12, 0.32, info.dirlightDir.z));
	const float remaining = 0.75 * extent * max(baseProbe, smoothstep(1600.0, 3500.0, t * GAME_UNIT_TO_M));
#			endif
	// Even at low sun a nearby backlit wisp can be much thinner than
	// the receiver segment. Shorten it together with the view spacing.
	const float crownSun = (1.0 - smoothstep(0.74, 0.847, sunCosine)) * (1.0 - smoothstep(3400.0, 6100.0, t * GAME_UNIT_TO_M)) *
	                       smoothstep(345.0, 620.0, z) * smoothstep(0.13, 0.32, info.dirlightDir.z) * float(!parameters.skipNoise);
#			ifdef WEATHER_CUMULUS_FAST
	const float forwardWeight = smoothstep(0.52, 0.77, sunCosine);
#			else
	const float forwardWeight = smoothstep(0.25, 0.72, sunCosine);
#			endif
	const float localSun = aboveBase * forwardWeight * (1.0 - smoothstep(460.0, CumulusLocalFadeEnd, t * GAME_UNIT_TO_M));
	const float nearSun = lerp(crownSun, 1.0, localSun);
	const float nearReceiver = lerp(10.0, 8.0, localSun);
	const float nearExtent = lerp(152.0, 120.0, localSun);
	const float handoffDistance = lerp(receiver + remaining, nearExtent, nearSun);
#		else
	const float extent = 3.0 * SunColumnFineSpacing;
	const float handoffDistance = extent;
#		endif
	const float3 ray = info.dirlightDir * GAME_UNITS_PER_METER;
	const float3 handoff = pos + handoffDistance * ray;
	float3 uvw, fineUVW;
	coverage = WeatherSunColumnLookup(handoff, uvw);
	float tail = 0.0;
	[branch] if (coverage > 0.0)
	{
		const float fine = WeatherSunFineLookup(handoff, 1.0, uvw, fineUVW);
		if (fine < 1.0)
			tail = WeatherDecodeSunColumn(TexWeatherSunColumns.SampleLevel(TransmittanceSampler, uvw, 0));
		if (fine > 0.0)
			tail = lerp(tail, WeatherDecodeSunColumn(TexWeatherSunColumns.SampleLevel(TransmittanceSampler, fineUVW, 0)), fine);
		tail = WeatherPreviousSunColumn(handoff, 1.0, tail);
	}
#		if defined(WEATHER_CUMULUS_QUALITY) || defined(WEATHER_CUMULUS_FAST)
	[branch] if (coverage < 1.0)
		tail = lerp(WeatherSunColumnBoundary(handoff, info, layer), tail, coverage);
	coverage = 1.0;
	// Split the rest of the near path 1:3 and sample both midpoints. Blend
	// lengths with the handoff so no segment is counted twice in transition.
	float depth = info.sunExtinction * (tail + lerp(receiver, nearReceiver, nearSun) * density);
	[branch] if (nearSun > 0.0 && depth < cutoff)
	{
		const float span = (nearExtent - nearReceiver) * 0.25;
		const float3 first = pos + (nearReceiver + 0.5 * span) * ray;
		const float3 second = pos + (nearReceiver + 2.5 * span) * ray;
#			ifdef WEATHER_CUMULUS_QUALITY
		// Resolve the first short segment in the same eroded field as the
		// receiver, bypassing the coarse tile test just as the view does.
		// The longer second segment still needs a spatial average.
		float firstDensity = 0.0;
		[branch] if (localSun > 0.0)
			firstDensity = localSun * WeatherSunColumnExtinction(first, info, layer, parameters, 0.8, false);
		[branch] if (crownSun > 0.0 && localSun < 1.0)
			firstDensity += (1.0 - localSun) * crownSun * CumulusFilteredSunExtinction(first, parameters);
#			else
		const float firstDensity = nearSun * CumulusFilteredSunExtinction(first, parameters);
#			endif
		depth += info.sunExtinction * span * (firstDensity + 3.0 * nearSun * CumulusFilteredSunExtinction(second, parameters));
	}
	[branch] if (nearSun < 1.0 && remaining > 0.0 && depth < cutoff)
	{
		const float3 probe = pos + ((2.0 / 3.0) * extent) * ray;
		depth += info.sunExtinction * (1.0 - nearSun) * remaining * CumulusFilteredSunExtinction(probe, parameters);
	}
#		else
	if (coverage <= 0.0)
		return 0.0;
	float depth = info.sunExtinction * tail;
	parameters.detailTexelsPerUnit = 0.0;
	// Five-point Gauss-Radau includes the density already fetched at the receiver.
	const float nodes[4] = { 0.13975986, 0.41640957, 0.72315699, 0.94289580 };
	const float weights[4] = { 0.22310390, 0.31182652, 0.28135602, 0.14371356 };
	const float scale = extent * info.sunExtinction;
	depth += 0.04 * scale * density;
	[loop] for (uint i = 0u; i < 4u && depth < cutoff; ++i)
		depth += scale * weights[i] * WeatherSunColumnExtinction(pos + (extent * nodes[i]) * ray, info, layer, parameters);
#		endif
	return depth;
}
#	endif
#endif

struct WeatherSunChord
{
	float depth;
	float forward;
	float fineBlend;
	bool integrate;
};

WeatherSunChord WeatherSunColumnChord(float3 pos, float3 uvw, VolumetricCloudData info, float cutoff, float diskWeight, float nearSun, bool resolveNear)
{
	float coarseColumn = 0.0;
	float3 fineUVW;
	const float blend = WeatherSunFineLookup(pos, diskWeight, uvw, fineUVW);
	[branch] if (blend < 1.0)
		coarseColumn = WeatherDecodeSunColumn(TexWeatherSunColumns.SampleLevel(TransmittanceSampler, uvw, 0u));
	float fineColumn = 0.0;
	[branch] if (blend > 0.0)
		fineColumn = WeatherDecodeSunColumn(TexWeatherSunColumns.SampleLevel(TransmittanceSampler, fineUVW, 0u));
	const float column = lerp(coarseColumn, fineColumn, blend);
	WeatherSunChord chord = (WeatherSunChord)0;
	chord.depth = WeatherPreviousSunColumn(pos + (nearSun * GAME_UNITS_PER_METER) * info.dirlightDir, diskWeight, column) * info.sunExtinction;
	chord.integrate = chord.depth < cutoff;
	if (resolveNear) {
		chord.fineBlend = chord.integrate ? 1.0 : 0.0;
		return chord;
	}
	[branch] if (chord.integrate)
	{
		const float probeDistance = SunColumnHandoff * (2.0 / 3.0);
		const float spacing = WeatherSunColumnDepthSpacing(SunColumnDirection.z);
		const float3 probeOffset = float3(0.0, 0.0, probeDistance / (spacing * SunColumnDimensions.z));
		[branch] if (blend < 1.0)
		{
			// Estimate the second node from the chord centred on that node.
			const float startColumn = WeatherDecodeSunColumn(TexWeatherSunColumns.SampleLevel(TransmittanceSampler, uvw - probeOffset, 0u));
			chord.forward = max(startColumn - coarseColumn, 0.0) / probeDistance;
		}
		chord.fineBlend = blend;
	}
	return chord;
}

#if defined(WEATHER_VIEW) && !defined(WEATHER_NO_DIRECTIONAL_LIGHT)
static const float WeatherDirectSplitTransmission = 0.58;
static const float WeatherDirectMinTransmission = 0.18;

struct WeatherDirectVisibilityMoments
{
	// Distance is measured from the first contributing stratum in this range.
	float origin;
	float end;
	float4 sum;      // distance, weight, cached visibility, extinction
	float2 squared;  // distance and cached visibility
};

void AccumulateWeatherDirectVisibility(inout WeatherDirectVisibilityMoments moments, float weight, float distance,
	float begin, float width, float visibility, float extinction)
{
	moments.origin = moments.sum.y > 0.0 ? moments.origin : begin;
	moments.end = weight > 0.0 ? begin + width : moments.end;
	const float offset = distance - moments.origin;
	moments.sum += weight * float4(offset, 1.0, visibility, extinction);
	moments.squared += weight * float2(offset * offset + width * width / 12.0, visibility * visibility);
}

float WeatherDirectVisibilityAt(float4 moments, float3 pos, VolumetricCloudData info,
	CloudLayer layer, WeatherDensityParameters parameters)
{
	const float3 ray = info.dirlightDir * GAME_UNITS_PER_METER;
	const float exit = WeatherCloudShellExit(pos, info.dirlightDir, float2(layer.lowestAltitude, layer.highestAltitude),
						   parameters.curvatureRadius, 1e30, 0.0) *
	                   GAME_UNIT_TO_M;
#	ifdef WEATHER_CUMULUS_MARCH
	const bool resolveFront = UseCumulusViewMarch(info);
#	else
	const bool resolveFront = false;
#	endif
	// Resolve the foreground over two sun-column cells. The registered volume
	// supplies the remaining optical depth from that same endpoint.
	const float extent = clamp(exit, 0.0, resolveFront ? 2.0 * SunColumnSpacing : 1200.0);
	const uint samples = resolveFront ? 4u : 7u;
	float column = 0.0;
	float confidence = 0.0;
	[loop] for (uint node = 0u; node <= samples; ++node)
	{
		if (node > 0u && column * info.sunExtinction >= 10.0)
			break;
		float3 site = pos;
		float width = 0.0;
		float mip = -2.0;
		if (resolveFront) {
			// Three-point Gauss-Radau over the first fifth includes the receiver.
			// Two Gauss-Legendre nodes integrate the remaining four fifths.
			const float depths[5] = { 0.0, 0.071010205, 0.168989795, 0.369059892, 0.830940108 };
			const float weights[5] = { 0.022222222, 0.102497165, 0.075280613, 0.4, 0.4 };
			site += (extent * depths[node]) * ray;
			width = extent * weights[node];
			mip = log2(max(0.25, width * (0.09 * 128.0 / WeatherDetailPeriod)));
		} else if (node > 0u) {
			const float2 u = float2(node - 1u, node) / float(samples);
			const float2 interval = extent * u * u;
			site += (0.5 * (interval.x + interval.y)) * ray;
			width = interval.y - interval.x;
			mip = log2(max(0.25, width * (0.25 * 128.0 / WeatherDetailPeriod)));
		}
		const float extinction = WeatherSunColumnExtinction(site, info, layer, parameters, mip);
		if (node == 0u) {
			confidence = saturate(extinction / max(0.25 * moments.w / moments.y, 0.0005));
			if (confidence <= 0.0)
				return 0.0;
			if (extent < exit) {
				const float3 handoff = pos + extent * ray;
				float3 uvw;
				const float coverage = WeatherSunColumnLookup(handoff, uvw);
				[branch] if (coverage < 1.0)
					column = WeatherSunColumnBoundary(handoff, info, layer);
				[branch] if (coverage > 0.0)
				{
					const float current = WeatherDecodeSunColumn(TexWeatherSunColumns.SampleLevel(TransmittanceSampler, uvw, 0));
					const float tail = WeatherPreviousSunColumn(handoff, 0.0, current);
					column = lerp(column, tail, coverage);
				}
			}
		}
		column += width * extinction;
	}
	const float delta = moments.y * exp(-column * info.sunExtinction) - moments.z;
	// A newly lit node can represent only a small hole in an otherwise
	// shadowed interval. Limit how much of the whole interval it can relight.
	const float limit = 2.0 * moments.z + (resolveFront ? 0.55 : 0.05) * moments.y;
	const float scaled = max(delta, 0.0) / limit;
	return confidence * delta * rsqrt(1.0 + scaled * scaled);
}

float WeatherDirectVisibilityCorrection(WeatherDirectVisibilityMoments moments, float3 eye, float3 view,
	VolumetricCloudData info, CloudLayer layer, WeatherDensityParameters parameters)
{
	if (moments.sum.y < 0.005)
		return 0.0;
	const float2 mean = moments.sum.xz / moments.sum.y;
	const float2 variance = max(0.0, moments.squared / moments.sum.y - mean * mean);
	const float2 deviation = sqrt(variance);
	const float coherence = (1.0 - smoothstep(30.0, 100.0, deviation.x)) *
	                        (1.0 - smoothstep(0.10, 0.32, deviation.y)) *
	                        smoothstep(0.005, 0.035, moments.sum.y);
	if (coherence <= 0.0)
		return 0.0;

	const float centre = moments.origin + mean.x;
	float separation = min(deviation.x, 52.0) * smoothstep(6.0, 18.0, deviation.x);
#	ifdef WEATHER_CUMULUS_MARCH
	if (UseCumulusViewMarch(info))
		separation = 0.0;
#	endif
	const uint nodes = separation > 0.0 ? 2u : 1u;
	float correction = 0.0;
	[loop] for (uint i = 0u; i < nodes; ++i)
	{
		const float distance = clamp(centre + (2.0 * float(i) - 1.0) * separation, moments.origin, moments.end);
		const float3 pos = eye + view * (distance * GAME_UNITS_PER_METER);
		correction += WeatherDirectVisibilityAt(moments.sum, pos, info, layer, parameters);
	}
	return coherence * correction / float(nodes);
}
#endif

#endif
