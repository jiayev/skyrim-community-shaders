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

float WeatherSunColumnExtinction(float3 pos, VolumetricCloudData info, CloudLayer cloud, WeatherDensityParameters parameters, float minimumDetailMip = -2.0)
{
#ifdef WEATHER_EMPTY_BOUNDS
	[branch] if (CloudWeatherEmptyAt(pos, cloud, info, parameters)) return 0.0;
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

[numthreads(16, 2, 1)] void buildWeatherSunColumns(uint2 pixel : SV_DispatchThreadID) {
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
		extraSlices = (-asuint(lastCell)) & (handoffPeriod - 1u);
	}
	float column = min(maxColumn, WeatherSunColumnBoundary(start + (float(extraSlices) * spacing) * ray, info, cloud));
	[loop] for (int slice = int(SunColumnDimensions.z + extraSlices) - 1; slice >= 0; --slice)
	{
		// Interpolate the cube root so opaque neighbours do not close clear gaps.
		if (slice < int(SunColumnDimensions.z))
			RWWeatherSunColumns[uint3(pixel, slice)] = pow(column, 1.0 / 3.0);
		[branch] if (slice > 0 && column < maxColumn)
		{
			const float3 sunward = start + ((slice + 1.0 - SunColumnDimensions.z) * spacing) * ray;
			[loop] for (uint i = 0u; i < samples; ++i)
				column += stepMetres * WeatherSunColumnExtinction(sunward - ((i + 0.5) * stepMetres) * ray, info, cloud, parameters);
			column = min(maxColumn, column);
		}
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

float WeatherPreviousSunColumn(float3 pos, float3 light, float diskWeight, float column)
{
	[branch] if (PreviousSunColumnFineAndWeight.z <= 0.0) return column;

	const float3 metres = pos * GAME_UNIT_TO_M + SunColumnHandoff * light;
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

float2 WeatherSunColumnTransmission(float3 pos, float3 uvw, float currentExtinction, VolumetricCloudData info, CloudLayer cloud,
	WeatherDensityParameters parameters, float cutoff, float diskWeight)
{
	float coarseColumn = 0.0;
	float3 fineUVW;
	const float blend = WeatherSunFineLookup(pos, diskWeight, uvw, fineUVW);
	[branch] if (blend < 1.0)
		coarseColumn = WeatherDecodeSunColumn(TexWeatherSunColumns.SampleLevel(TransmittanceSampler, uvw, 0u));
	float column = coarseColumn;
	[branch] if (blend > 0.0)
		column = lerp(column, WeatherDecodeSunColumn(TexWeatherSunColumns.SampleLevel(TransmittanceSampler, fineUVW, 0u)), blend);
	float depth = WeatherPreviousSunColumn(pos, info.dirlightDir, diskWeight, column) * info.sunExtinction;
	[branch] if (depth < cutoff)
	{
		const float probeDistance = SunColumnHandoff * (2.0 / 3.0);
		float forwardExtinction = 0.0;
		[branch] if (blend < 1.0)
		{
			// Estimate the second node from the chord centred on that node.
			const float spacing = WeatherSunColumnDepthSpacing(SunColumnDirection.z);
			const float3 chordStart = uvw - float3(0.0, 0.0, probeDistance / (spacing * SunColumnDimensions.z));
			const float startColumn = WeatherDecodeSunColumn(TexWeatherSunColumns.SampleLevel(TransmittanceSampler, chordStart, 0u));
			forwardExtinction = max(startColumn - coarseColumn, 0.0) / probeDistance;
		}
		[branch] if (blend > 0.0)
		{
			parameters.detailTexelsPerUnit = 0.0;
			const float3 ray = info.dirlightDir * GAME_UNITS_PER_METER;
			const float fineExtinction = WeatherSunColumnExtinction(pos + probeDistance * ray, info, cloud, parameters);
			forwardExtinction = lerp(forwardExtinction, fineExtinction, blend);
		}
		depth += SunColumnHandoff * (0.25 * currentExtinction + 0.75 * forwardExtinction) * info.sunExtinction;
	}
	return WeatherSolarResponse(depth, info);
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
	const float receiver = WeatherSunColumnExtinction(pos, info, layer, parameters);
	// A dry quadrature node contributes no correction across the gap.
	const float confidence = saturate(receiver / max(0.25 * moments.w / moments.y, 0.0005));
	if (confidence <= 0.0)
		return 0.0;

	const float3 ray = info.dirlightDir * GAME_UNITS_PER_METER;
	const float exit = WeatherCloudShellExit(pos, info.dirlightDir, float2(layer.lowestAltitude, layer.highestAltitude),
						   parameters.curvatureRadius, 1e30, 0.0) *
	                   GAME_UNIT_TO_M;
	const float extent = clamp(exit, 0.0, 1200.0);
	float column = 0.0;
	[branch] if (extent < exit)
	{
		const float3 handoff = pos + extent * ray;
		float3 uvw;
		const float coverage = WeatherSunColumnLookup(handoff, uvw);
		[branch] if (coverage < 1.0)
			column = WeatherSunColumnBoundary(handoff, info, layer);
		[branch] if (coverage > 0.0)
		{
			const float current = WeatherDecodeSunColumn(TexWeatherSunColumns.SampleLevel(TransmittanceSampler, uvw, 0));
			const float tail = WeatherPreviousSunColumn(pos + (extent - SunColumnHandoff) * ray, info.dirlightDir, 0.0, current);
			column = lerp(column, tail, coverage);
		}
	}

	// Allocate the shortest intervals to the first cloud surface on the sun ray.
	static const uint samples = 7u;
	[loop] for (uint i = 0u; i < samples && column * info.sunExtinction < 10.0; ++i)
	{
		const float2 u = float2(i, i + 1u) / float(samples);
		const float2 interval = extent * u * u;
		const float3 probe = pos + (0.5 * (interval.x + interval.y)) * ray;
		const float width = interval.y - interval.x;
		const float mip = log2(max(0.25, width * (0.25 * 128.0 / WeatherDetailPeriod)));
		column += width * WeatherSunColumnExtinction(probe, info, layer, parameters, mip);
	}
	const float delta = moments.y * exp(-column * info.sunExtinction) - moments.z;
	// A newly lit node can represent only a small hole in an otherwise
	// shadowed interval. Limit how much of the whole interval it can relight.
	const float limit = 2.0 * moments.z + 0.05 * moments.y;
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
	const float separation = min(deviation.x, 52.0) * smoothstep(6.0, 18.0, deviation.x);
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
