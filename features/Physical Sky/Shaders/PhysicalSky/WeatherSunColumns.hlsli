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

// Pack a 64 x 63 x 64 grid into the unused 64 x 32 x 128 region below
// the solar disc strip. Snapping in coarse-grid coordinates keeps the
// 64 m samples fixed in the wind frame when the disc scrolls by 32 m.
static const float TowerColumnSpacing = 64.0;
static const float2 TowerColumnExtent = float2(63.0, 62.0);
// The 32 m grid has unit weight out to 752 m. Even including a 64 m
// filter neighbour and 32 m of snap error, the middle 20 x 21 columns
// fit inside it. Reuse those texels to extend the sides by nine cells
// each, with a duplicate edge column for hardware interpolation.
static const float2 TowerReuseRadius = float2(9.5, 10.0);
static const float TowerWrap = 0.5 * (TowerColumnExtent.x - 1.0);
static const uint TowerDepthShift = 8u;

float2 TowerColumnOrigin(float2 coarseOrigin, float2 fineOrigin)
{
	const float2 discCentre = fineOrigin + 0.5 * (SunColumnFineDimensions - 1.0) * SunColumnFineSpacing;
	// The centre is on a 32 m lattice. Resolve half cells consistently.
	const float2 centre = floor((discCentre - coarseOrigin) / TowerColumnSpacing + 0.25);
	return centre - 0.5 * TowerColumnExtent;
}

// Each lane integrates one contiguous interval of the column. The
// exclusive prefix gives its incident optical depth from the sunward end.
groupshared float ColumnSums[2][128];
[numthreads(128, 1, 1)] void buildWeatherSunColumns(uint2 pixel : SV_GroupID, uint lane : SV_GroupIndex) {
	pixel.y = pixel.y * SunColumnRowStride + SunColumnRowPhase;
	// The near-disc columns occupy a separate strip in the same texture.
	const bool fine = pixel.x >= uint(SunColumnDimensions.x);
	const uint2 localPixel = pixel - uint2(fine ? uint(SunColumnDimensions.x) : 0u, 0u);
	const bool tower = fine && localPixel.y >= 64u;
	const float2 coarseOrigin = float2(SunColumnCross.w, SunColumnUp.w);
	float2 across = fine ? SunColumnFineOrigin + SunColumnFineSpacing * localPixel :
	                       coarseOrigin + SunColumnSpacing * pixel;
	// Each half of this group stores 64 slices of a separate
	// column. Mirror the second half so the common row is built on the
	// same frame and trilinear filtering never reaches into the other half.
	const uint rayLane = tower ? (lane & 63u) : lane;
	const bool upperHalf = tower && lane >= 64u;
	if (tower) {
		const uint flags = WeatherColumnsOnly | WeatherHasBody;
		if ((FiniteCloudWeather & flags) != flags || SunColumnDirection.z <= 0.22)
			return;
		const uint row = localPixel.y - 64u;
		float2 cell = float2(localPixel.x, upperHalf ? 62u - row : row);
		const float2 offset = cell - 0.5 * TowerColumnExtent;
		if (all(abs(offset) <= TowerReuseRadius))
			cell.x += offset.x < 0.0 ? -TowerWrap : TowerWrap;
		across = coarseOrigin + TowerColumnSpacing * (TowerColumnOrigin(coarseOrigin, SunColumnFineOrigin) + cell);
	}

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
	// Keep the original sunward boundary. For the tower grid store
	// [56,119] instead of [64,127]. The first eight lanes cover two
	// upstream slices each, sharing the same two samples per lane.
	// Grazing rays only use the other grids and keep their extra slices.
	const uint shift = tower ? TowerDepthShift : 0u;
	const uint doubleSlices = shift + extraSlices;
	const int upper = 127 + int(extraSlices) - int(rayLane + min(rayLane, doubleSlices));
	// The tower rays never have grazing extensions. Widen their first
	// intervals instead of giving part of the wave another iteration.
	const bool split = rayLane < shift;
	const uint count = rayLane < extraSlices ? 2u : 1u;
	const uint samples = fine ? 2u : 1u;
	const float stepMetres = split ? spacing : spacing / samples;
	float local[2] = { 0.0, 0.0 };
	float total = 0.0;
	[loop] for (uint k = 0u; k < count; ++k)
	{
		local[k] = total;
		const float3 sunward = start + ((upper - int(k) + 1.0 - SunColumnDimensions.z) * spacing) * ray;
		[loop] for (uint i = 0u; i < samples; ++i)
		{
			total += stepMetres * WeatherSunColumnExtinction(sunward - ((i + 0.5) * stepMetres) * ray, info, cloud, parameters);
			if (split && i == 0u)
				local[1] = total;
		}
	}
	ColumnSums[0][lane] = total;
	uint bank = 0u;
	[unroll] for (uint stride = 1u; stride < 128u; stride *= 2u)
	{
		GroupMemoryBarrierWithGroupSync();
		if (rayLane >= stride)
			total += ColumnSums[bank][lane - stride];
		bank ^= 1u;
		ColumnSums[bank][lane] = total;
	}
	GroupMemoryBarrierWithGroupSync();
	const float incident = boundary + (rayLane > 0u ? ColumnSums[bank][lane - 1u] : 0.0);
	const int outputSlice = upper + int(shift) - (tower && !upperHalf ? 64 : 0);
	[unroll] for (uint j = 0u; j < 2u; ++j)
	{
		if ((j < count || split) && upper - int(j) < 128 - int(shift))
			RWWeatherSunColumns[uint3(pixel, outputSlice - int(j))] = pow(clamp(incident + local[j], 0.0, maxColumn), 1.0 / 3.0);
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

float WeatherTowerColumnLookup(float3 grid, float2 origin, float2 fineOrigin, float elevation, float weight, out float3 uvw)
{
	// Fade at the outer boundary of the union, not at the wrap. X = 0
	// and 63 share samples with X = 31 and 32 on the extended rows.
	float2 cell = grid.xy * (SunColumnSpacing / TowerColumnSpacing) - TowerColumnOrigin(origin, fineOrigin);
	const float2 offset = abs(cell - 0.5 * TowerColumnExtent);
	const float2 edge = 0.5 * TowerColumnExtent - offset;
	const float2 extended = TowerReuseRadius + float2(TowerWrap, 0.0) - offset;
	const float border = max(edge.x, min(extended.x, extended.y));
	if (edge.x < 0.0)
		cell.x += cell.x < 0.0 ? TowerWrap : -TowerWrap;
	// Both halves contain row 31. Fold Y there and select the matching
	// half of Z only after computing the distance to the depth limits.
	const float depth = grid.z + float(TowerDepthShift) - 64.0;
	const float inside = min(min(border, edge.y), min(depth, 63.0 - depth));
	uvw = (float3(128.0 + cell.x, 64.0 + edge.y, depth + (cell.y > 31.0 ? 64.0 : 0.0)) + 0.5) / SunColumnTextureDimensions;
	return weight * smoothstep(0.22, 0.34, elevation) * saturate(inside / 5.0);
}

// Use a single fetch in the interior, even for a wave spanning several
// grids. Only the overlap bands need to read a neighbouring grid.
float WeatherReadSunColumns(Texture3D<float> atlas, float3 coarseUVW, float3 towerUVW, float3 fineUVW, float tower, float fine)
{
	const float3 uvw = fine >= 1.0 ? fineUVW : (tower >= 1.0 ? towerUVW : coarseUVW);
	float column = WeatherDecodeSunColumn(atlas.SampleLevel(TransmittanceSampler, uvw, 0));
	[branch] if (fine < 1.0 && tower > 0.0 && tower < 1.0)
		column = lerp(column, WeatherDecodeSunColumn(atlas.SampleLevel(TransmittanceSampler, towerUVW, 0)), tower);
	[branch] if (fine > 0.0 && fine < 1.0)
		column = lerp(column, WeatherDecodeSunColumn(atlas.SampleLevel(TransmittanceSampler, fineUVW, 0)), fine);
	return column;
}

float WeatherPreviousSunColumn(float3 handoff, float diskWeight, float column, float towerWeight = 0.0)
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
		float3 towerUVW;
		const float towerBlend = WeatherTowerColumnLookup(cell, origin.xy, PreviousSunColumnFineAndWeight.xy,
			PreviousSunColumnDirection.z, towerWeight, towerUVW);
		const float2 fineUV = (fineCell + float2(SunColumnDimensions.x + 0.5, 0.5)) / SunColumnTextureDimensions.xy;
		const float oldColumn = WeatherReadSunColumns(TexPreviousWeatherSunColumns, uvw, towerUVW, float3(fineUV, uvw.z), towerBlend, fineBlend);
		return lerp(column, oldColumn, weight);
	}
	return column;
}

#ifdef WEATHER_CUMULUS_MARCH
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
struct CumulusSunProbe
{
	float extinction;
	float wetExtinction;
	float compact;
	float marginMetres;
	float crest;
};

// A sun sample represents tens of metres of water. Follow the same displaced
// front as the view, but integrate the wet fraction across the interface
// instead of extending one point's droplet noise over the whole segment.
CumulusSunProbe SampleCumulusSunProbe(float3 pos, WeatherDensityParameters parameters)
{
	const float z = (WeatherCloudAltitude(pos, parameters.curvatureRadius) - parameters.baseAltitude) *
	                    GAME_UNIT_TO_M -
	                parameters.baseOffsetsMeters.x;
	const float3 position = float3((pos.xy - parameters.windOffset) * GAME_UNIT_TO_M, z);
	const float2 uv = WeatherColumnTileUV(position.xy);
	const bool inside = z > -CumulusBaseAllowance && z < BodyHeight && all(uv > 0.0) && all(uv < 1.0);

	const float4 material = SampleCumulusMaterial(uv, z, CumulusPreciseView);
	const float3 eddy = CloudEddyPosition(position);
	const float development = CumulusLobeWeight(material.w);
	const float strength = parameters.skipNoise ? 0.0 : saturate(parameters.shaping.x);
	const float shell = CumulusCrownShell(material, z) * strength;
	// Outside the displaced shell both terms vanish. The native moisture
	// below still contributes, particularly in shallow clouds.
	float displacement = 0.0, crest = 0.0;
	[branch] if (shell > 0.0)
	{
		const CumulusFront parent = SampleCumulusCrown(eddy, uv, ColumnFrequency, z, material, 1.0);
		const float travel = lerp(parent.travel, CumulusLobeTravel(parent, material.z, material.w, TransportPhase, 0.0), development);
		float roll;
		const float mixing = CumulusMixingTravel(eddy, CumulusMixingLod(1.0), material, z, roll);
		displacement = shell * (travel + mixing * development);
		crest = shell * smoothstep(-60.0, 145.0, travel);
	}

	const float pw = TexCloudShapeNoise.SampleLevel(TileableSampler, eddy.yzx / 940.0 + float3(0.17, 0.63, 0.42), 0.6).r;
	const float native = material.x + displacement / CumulusPWDepth + strength * (2.2 - 1.48 * development) * (pw - 0.5);
	const float surface = (material.z + displacement) / lerp(54.0, 15.0, crest);
	const float margin = lerp(clamp(native * (1.0 + CumulusCrestContrast * crest), -2.0, 1.5),
		clamp(surface, -2.0, 1.5), material.w);
	float fedHead;
	const float water = CumulusParcelWater(material, z, material.z + displacement, crest, 0.0, fedHead);
	float headWeight;
	const float headExtinction = CumulusHeadExtinction(material, z, material.z + displacement, headWeight);
	const float wet = lerp(0.55 * water, headExtinction, headWeight);
	const float profile = smoothstep(0.25 - 1.1, 0.25 + 1.1, margin);
	CumulusSunProbe probe;
	probe.wetExtinction = float(inside) * wet * parameters.peakExtinction.y * saturate((z + 60.0) / 110.0);
	probe.extinction = profile * probe.wetExtinction;
	probe.compact = material.w;
	// Bring both moisture fields into metres before clipping either one.
	// A saturated point alone cannot tell how far the wet interval extends.
	probe.marginMetres = lerp(native * CumulusPWDepth, material.z + displacement, material.w);
	probe.crest = crest;
	return probe;
}
#		endif

// Resolve the receiver end of the shadow column in the same water field
// as the view. A narrow rim can enter and leave water inside one atlas slice.
float WeatherCumulusSunDepth(float3 pos, float t, float sunCosine, float density, float cutoff, VolumetricCloudData info,
	CloudLayer layer, WeatherDensityParameters parameters, out float coverage)
{
	// Join the resolved interval and the cached tail at the same world
	// position, including at the edge of the fine strip and the far grid.
#		ifdef WEATHER_CUMULUS_REFINED
	const float z = (WeatherCloudAltitude(pos, parameters.curvatureRadius) - parameters.baseAltitude) *
	                    GAME_UNIT_TO_M -
	                parameters.baseOffsetsMeters.x;
	// At the base a grazing ray can leave its feeder within one fine
	// column. The filtered crown probes overestimate water in the gap.
	// Bring the handoff closer as their integration weights shrink.
	const float aboveBase = smoothstep(250.0, 520.0, z);
#			ifdef WEATHER_CUMULUS_QUALITY
#				ifdef WEATHER_CUMULUS_RECEIVER
	static const float nearRange = 326.0;
#				else
	static const float nearRange = 448.0;
#				endif
	// Resolve the near field on developed flanks and at high sun.
	// At the inlet retain the short, grazing-sun handoff.
	const float reach = max(aboveBase, max(smoothstep(0.12, 0.32, info.dirlightDir.z), smoothstep(1600.0, 3500.0, t * GAME_UNIT_TO_M)));
	const float handoffDistance = lerp(SunColumnFineSpacing, nearRange, reach);
	const float receiver = lerp(SunColumnFineSpacing, 5.0, reach);
#			else
	const float farWeight = WeatherCumulusFarWeight(t);
	const float extent = lerp(SunColumnSpacing, SunColumnSpacing + SunColumnFineSpacing, farWeight);
	const float receiver = 0.25 * extent;
	const float remaining = 0.75 * extent * farWeight;
	// Even at low sun a nearby backlit wisp can be much thinner than
	// the receiver segment. Shorten it together with the view spacing.
	const float sunHeight = smoothstep(0.13, 0.32, info.dirlightDir.z) * float(!parameters.skipNoise);
	const float sideSun = (1.0 - smoothstep(0.74, 0.847, sunCosine)) * (1.0 - smoothstep(3400.0, 6100.0, t * GAME_UNIT_TO_M)) *
	                      smoothstep(345.0, 620.0, z) * sunHeight;
	const float forwardWeight = smoothstep(0.52, 0.77, sunCosine);
	const float localSun = aboveBase * forwardWeight * (1.0 - smoothstep(460.0, 660.0, t * GAME_UNIT_TO_M));
	const float nearSun = lerp(sideSun, 1.0, localSun);
	const float nearReceiver = lerp(10.0, 8.0, localSun);
	const float nearExtent = lerp(152.0, 120.0, localSun);
	const float handoffDistance = lerp(receiver + remaining, nearExtent, nearSun);
#			endif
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
#		ifdef WEATHER_CUMULUS_QUALITY
		// A low flank can project outside the disc just like the crown.
		// Select resolution by light-space coverage at the handoff.
		const float towerWeight = float(!parameters.skipNoise);
#		else
		const float towerWeight = 0.0;
#		endif
		float3 towerUVW;
		const float tower = WeatherTowerColumnLookup(uvw * SunColumnTextureDimensions - 0.5,
			float2(SunColumnCross.w, SunColumnUp.w), SunColumnFineOrigin, SunColumnDirection.z, towerWeight, towerUVW);
		tail = WeatherReadSunColumns(TexWeatherSunColumns, uvw, towerUVW, fineUVW, tower, fine);
		tail = WeatherPreviousSunColumn(handoff, 1.0, tail, towerWeight);
	}
#		if defined(WEATHER_CUMULUS_QUALITY) || defined(WEATHER_CUMULUS_FAST)
	[branch] if (coverage < 1.0)
		tail = lerp(WeatherSunColumnBoundary(handoff, info, layer), tail, coverage);
	coverage = 1.0;
#			ifdef WEATHER_CUMULUS_QUALITY
	// Resolve the steepest changes next to the receiver. Quadratic
	// boundaries cover the whole gap to the cached tail without overlap.
	float depth = info.sunExtinction * (tail + receiver * density);
	const float span = handoffDistance - receiver;
	// Increase resolution continuously up the flank. Clip the last bin
	// to the handoff so crossing an integer adds zero optical depth.
#				ifdef WEATHER_CUMULUS_RECEIVER
	static const uint maxSegments = 7u;
	const float segments = lerp(2.5, float(maxSegments), smoothstep(100.0, 530.0, z));
	static const float nearSlope = 0.18;
	static const float spreadScale = 0.44;
	static const float erosionBias = 7.0;
	static const float mixingWidth = 44.0;
#				else
	static const uint maxSegments = 10u;
	const float segments = lerp(4.0, float(maxSegments), smoothstep(100.0, 340.0, z));
	static const float nearSlope = 0.44;
	static const float spreadScale = 0.65;
	static const float erosionBias = 9.0;
	static const float mixingWidth = 46.0;
#				endif
	float previous = 0.0;
	[loop] for (uint i = 1u; i <= maxSegments && depth < cutoff && previous < span; ++i)
	{
		const float x = min(1.0, float(i) / segments);
		const float next = span * x * lerp(nearSlope, 1.0, x);
		const float width = next - previous;
		const float3 site = pos + (receiver + previous + 0.5 * width) * ray;
		const CumulusSunProbe probe = SampleCumulusSunProbe(site, parameters);
		// Estimate wet coverage before clamping the front. The residual
		// mixing width and erosion bias are in moisture-margin metres.
		const float spread = width * spreadScale * (1.0 + CumulusCrestContrast * probe.crest);
		const float wet = smoothstep(-0.75, 0.75, (probe.marginMetres - erosionBias) * rsqrt(spread * spread + mixingWidth * mixingWidth));
		const float extinction = lerp(probe.extinction, probe.wetExtinction * wet, smoothstep(0.22, 0.48, probe.compact));
		depth += info.sunExtinction * width * extinction;
		previous = next;
	}
#			else
	float depth = info.sunExtinction * (tail + lerp(receiver, nearReceiver, nearSun) * density);
	const float span = (nearExtent - nearReceiver) * 0.25;
	[branch] if (nearSun > 0.0 && depth < cutoff)
	{
		const float3 first = pos + (nearReceiver + 0.5 * span) * ray;
		const float firstDensity = nearSun * SampleCumulusSunProbe(first, parameters).extinction;
		const float3 second = pos + (nearReceiver + 2.5 * span) * ray;
		depth += info.sunExtinction * span * (firstDensity + 3.0 * nearSun * SampleCumulusSunProbe(second, parameters).extinction);
	}
	[branch] if (nearSun < 1.0 && remaining > 0.0 && depth < cutoff)
	{
		const float3 probe = pos + ((2.0 / 3.0) * extent) * ray;
		depth += info.sunExtinction * (1.0 - nearSun) * remaining * SampleCumulusSunProbe(probe, parameters).extinction;
	}
#			endif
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
