#ifndef PHYSICAL_SKY_WEATHER_LIGHT_HLSLI
#define PHYSICAL_SKY_WEATHER_LIGHT_HLSLI

// -----------------------------------------------------------------------------
// Ambient sky basis and vertical coordinate mapping
// -----------------------------------------------------------------------------

static const uint WeatherAmbientBands = 8;
static const uint WeatherAmbientPaletteStart = 6;
static const uint WeatherAmbientFallbackIndex = WeatherAmbientPaletteStart + WeatherAmbientBands;
static const uint WeatherAmbientSkyHeights = 5;
static const uint WeatherAmbientBoundaryWidth = 32;
static const uint WeatherAmbientBoundaryDepth = 8;

float WeatherAmbientHeight(float coordinate, VolumetricCloudData info, bool sky = false)
{
	const float scale = 250.0 * GAME_UNITS_PER_METER;
	const float top = sky ? max(info.highestCloudAltitude, info.lowCloudTopAltitude) : info.lowCloudTopAltitude;
	const float span = max(top - info.lowCloudBaseAltitude, 1.0);
	return info.lowCloudBaseAltitude + scale * (pow(1.0 + span / scale, coordinate) - 1.0);
}

float WeatherAmbientCoordinate(float altitude, VolumetricCloudData info, bool sky = false)
{
	const float scale = 250.0 * GAME_UNITS_PER_METER;
	const float top = sky ? max(info.highestCloudAltitude, info.lowCloudTopAltitude) : info.lowCloudTopAltitude;
	const float span = max(top - info.lowCloudBaseAltitude, 1.0);
	return saturate(log2(1.0 + max(altitude - info.lowCloudBaseAltitude, 0.0) / scale) / log2(1.0 + span / scale));
}

// Four overlapping azimuth tents cover the upper horizon. The other bands
// describe middle sky, high sky, and the lower hemisphere away from and near
// the horizon. Each hemisphere's basis functions sum to one.
float4 WeatherAmbientHorizon(float azimuth, float cosine)
{
	const float4 distance = abs(frac(azimuth + 0.5 - float4(0.0, 0.25, 0.5, 0.75)) - 0.5);
	return exp(-cosine / 0.07) * saturate(1.0 - 4.0 * distance);
}

float4 WeatherAmbientElevation(float cosine)
{
	const float low = exp(-cosine / 0.25);
	const float lowerHorizon = exp(-cosine / 0.035);
	return float4(low - exp(-cosine / 0.07), 1.0 - low, 1.0 - lowerHorizon, lowerHorizon);
}

// Moments for the 16 x 16 atmosphere quadrature, with mu = u*u and weight
// 2*u/256. The Gram matrix has separate blocks for the two hemispheres.
static const float WeatherAmbientBasisMean[8] = {
	0.017582177, 0.017582177, 0.017582177, 0.017582177, 0.175460427, 0.754210864, 0.964667926, 0.035332074
};

static const float WeatherAmbientGram[8][8] = {
	{ 0.005796668, 0.001518175, 0, 0.001518175, 0.004921274, 0.003827885, 0, 0 },
	{ 0.001518175, 0.005796668, 0.001518175, 0, 0.004921274, 0.003827885, 0, 0 },
	{ 0, 0.001518175, 0.005796668, 0.001518175, 0.004921274, 0.003827885, 0, 0 },
	{ 0.001518175, 0, 0.001518175, 0.005796668, 0.004921274, 0.003827885, 0, 0 },
	{ 0.004921274, 0.004921274, 0.004921274, 0.004921274, 0.050584727, 0.105190606, 0, 0 },
	{ 0.003827885, 0.003827885, 0.003827885, 0.003827885, 0.105190606, 0.633708717, 0, 0 },
	{ 0, 0, 0, 0, 0, 0, 0.947174904, 0.017493022 },
	{ 0, 0, 0, 0, 0, 0, 0.017493022, 0.017839052 }
};

// -----------------------------------------------------------------------------
// Direct sunlight column cache
// -----------------------------------------------------------------------------

// Store the cube root of the sunward optical column and total liquid-water extinction per metre.
// A footprint that straddles clear and dense rays otherwise averages optical
// depth linearly and over-darkens the clear part after Beer-Lambert attenuation.
// The independent middle-cloud and terrain shadow maps are applied at shading.
Texture3D<float2> TexWeatherDirectLight : register(t97);
RWTexture3D<float2> RWWeatherDirectLight : register(u0);

float WeatherDecodeSunColumn(float encoded)
{
	return encoded * encoded * encoded;
}

float3 WeatherSunUVW(float3 pos, float4 grid)
{
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	const float altitude = WeatherCloudAltitude(pos, info.cloudCurvatureRadius);
	return float3((pos.xy - grid.xy) / (2.0 * grid.w) + 0.5,
		(altitude - info.lowCloudBaseAltitude) / max(info.lowCloudTopAltitude - info.lowCloudBaseAltitude, 1.0));
}

bool WeatherSunInsideGrid(float3 uvw)
{
	return all(uvw >= 0.0) && all(uvw <= 1.0);
}

float WeatherLightBorder(float2 uv)
{
	const float2 edge = min(uv, 1.0 - uv);
	return saturate(32.0 * min(edge.x, edge.y));
}

bool WeatherSunPosition(uint3 pixel, uint3 dims, out float3 position)
{
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	const float3 uvw = (pixel + 0.5) / float3(dims);
	const float2 xy = WeatherLightGrid.xy + (uvw.xy - 0.5) * (2.0 * WeatherLightGrid.w);
	const float altitude = lerp(info.lowCloudBaseAltitude, info.lowCloudTopAltitude, uvw.z);
	const float radius = 0.5 * info.cloudCurvatureRadius + altitude;
	position = float3(xy, WeatherCloudWorldHeight(xy, altitude, info.cloudCurvatureRadius));
	return dot(xy, xy) < radius * radius;
}

float2 WeatherLightShellSegment(float3 pos, float3 direction, uint layer, VolumetricCloudData info)
{
	const float top = layer == 0u ? info.weatherBaseTopAltitude : info.weatherStormTopAltitude;
	const float2 outer = IntersectWeatherCloudBelow(pos, direction, top, info.cloudCurvatureRadius);
	const float base = info.lowCloudBaseAltitude + WeatherLayerBaseOffsets(info)[layer] * GAME_UNITS_PER_METER;
	const float2 inner = IntersectWeatherCloudBelow(pos, direction, base, info.cloudCurvatureRadius);
	float start = max(outer.x, 0.0);
	// A grid point below this layer first crosses the inner sphere on exit.
	// A point outside looking into the layer stops at the near inner crossing.
	if (inner.x <= start && inner.y > start)
		start = inner.y;
	const float end = inner.x > start ? min(outer.y, inner.x) : outer.y;
	return float2(start, max(end, start));
}

// A cache voxel and a solar march interval have physical footprints in the
// weather field. Camera resolution and eye distance do not set their noise mip.
float WeatherCacheExtinction(float3 pos, uint layers, float mip, bool useBounds = true)
{
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	WeatherDensityParameters parameters = MakeWeatherDensityParameters(info);
	const CloudLayer cloud = GetCloudLayer(info);
	float extinction = 0.0;
#ifdef WEATHER_EMPTY_BOUNDS
	[branch] if (!useBounds || !CloudWeatherEmptyAt(pos, cloud, info, parameters))
#endif
	{
		parameters.detailTexelsPerUnit = 0.0;
		float4 weather;
		float3 body, anvil;
		float2 peak, height;
		const WeatherOpticalSample s = SampleWeatherOptics(pos, cloud, parameters, mip, layers,
			weather, body, anvil, peak, height, mip > 0.0 ? mip : -2.0, false);
		extinction = dot(s.extinction, 1.0);
	}
	return extinction;
}

float WeatherSunColumn(float3 pos, uint layer, uint budget)
{
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	const float2 segment = WeatherLightShellSegment(pos, info.dirlightDir, layer, info);
	const float distance = segment.y - segment.x;
	const float step = max(distance / budget, (layer == 0u ? 75.0 : 300.0) * GAME_UNITS_PER_METER);
	const float3 start = pos + segment.x * info.dirlightDir;
	const float reduced = 1.0 - info.msAlbedo * (1.0 - info.lowCloudPhase.w);
	const float maxSum = 14.0 / max(GAME_UNIT_TO_M * info.sunExtinction * reduced, 1e-8);
	float sum = 0.0;
	[loop] for (uint i = 0u; i < budget && i * step < distance && sum < maxSum; ++i)
	{
		const float width = min(step, distance - i * step);
		sum += width * WeatherCacheExtinction(start + info.dirlightDir * (i * step + 0.5 * width), 1u << layer, 3.0);
	}
	return sum * GAME_UNIT_TO_M;
}

float2 WeatherDirectVoxel(float3 pos, uint budget)
{
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	float tau = WeatherSunColumn(pos, 0u, budget);
	[branch] if ((FiniteCloudWeather & WeatherColumnsOnly) == 0u && info.lowCloudTopAltitude >= info.weatherStormTopAltitude)
		tau += WeatherSunColumn(pos, 1u, budget);
	return float2(pow(abs(tau), 1.0 / 3.0), WeatherCacheExtinction(pos, 3u, 2.5));
}

[numthreads(8, 8, 1)] void buildWeatherDirectLight(uint3 pixel : SV_DispatchThreadID) {
	uint3 dims;
	RWWeatherDirectLight.GetDimensions(dims.x, dims.y, dims.z);
	dims.xy /= max(WeatherLightSeedStride, 1u);
	pixel.z = (pixel.z + WeatherLightFirstSlice) % dims.z;
	float3 pos;
	float2 light = 0.0;
	if (WeatherSunPosition(pixel, dims, pos))
		light = WeatherDirectVoxel(pos, WeatherLightSeedStride > 1u ? 16u : 32u);
	RWWeatherDirectLight[pixel] = light;
}

// The two groups of four response bands occupy adjacent X strips.
Texture3D<float4> TexWeatherAmbientResponse : register(t122);
Texture3D<float4> TexWeatherAmbientBoundary : register(t123);
Texture3D<float4> TexWeatherAmbientRadiance : register(t124);
RWTexture3D<float4> RWWeatherAmbientResponse : register(u1);
RWTexture3D<float4> RWWeatherAmbientRadiance : register(u1);

struct WeatherAmbientResponse
{
	float4 horizon;
	float4 elevation;
};

float3 WeatherAmbientClear(uint column, float coordinate)
{
	const float row = 1.0 + coordinate * (WeatherAmbientSkyHeights - 1u);
	const uint lower = uint(row);
	const uint upper = min(lower + 1u, WeatherAmbientSkyHeights);
	return lerp(TexCloudAmbientSH.Load(int3(column, lower, 0)).rgb,
		TexCloudAmbientSH.Load(int3(column, upper, 0)).rgb, frac(row));
}

float3 WeatherAmbientBoundaryBand(float3 uvw, uint band)
{
	const float3 halfTexel = 0.5 / float3(WeatherAmbientBoundaryWidth, WeatherAmbientBoundaryWidth, WeatherAmbientBoundaryDepth);
	const float3 clamped = clamp(uvw, halfTexel, 1.0 - halfTexel);
	return TexWeatherAmbientBoundary.SampleLevel(TransmittanceSampler,
										float3((clamped.x + band) / WeatherAmbientBands, clamped.yz), 0)
	    .rgb;
}

float2 WeatherAmbientBoundaryCenter()
{
	const float spacing = 2.0 * WeatherLightGrid.w / WeatherAmbientBoundaryWidth;
	return round(WeatherLightGrid.xy / spacing) * spacing;
}

float3 WeatherAmbientUVW(float3 pos)
{
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	return float3((pos.xy - WeatherLightGrid.xy) / (2.0 * WeatherLightGrid.w) + 0.5,
		WeatherAmbientCoordinate(WeatherCloudAltitude(pos, info.cloudCurvatureRadius), info));
}

float3 WeatherAmbientBoundaryUVW(float3 pos)
{
	float3 uvw = WeatherAmbientUVW(pos);
	uvw.xy += (WeatherLightGrid.xy - WeatherAmbientBoundaryCenter()) / (2.0 * WeatherLightGrid.w);
	return uvw;
}

WeatherAmbientResponse LoadWeatherAmbientResponse(int3 pixel, uint width)
{
	WeatherAmbientResponse result;
	result.horizon = TexWeatherAmbientResponse.Load(int4(pixel, 0));
	result.elevation = TexWeatherAmbientResponse.Load(int4(pixel + int3(width, 0, 0), 0));
	return result;
}

void StoreWeatherAmbientResponse(uint3 pixel, uint width, WeatherAmbientResponse response)
{
	RWWeatherAmbientResponse[pixel] = response.horizon;
	RWWeatherAmbientResponse[pixel + uint3(width, 0, 0)] = response.elevation;
}

// Trace opposing directions to the boundaries of the weather shell. The same
// water density drives both hemispheres, including overlapping base and anvil.
float WeatherAmbientColumn(float3 pos, float3 direction, float4 inputGrid, VolumetricCloudData info, bool useCache)
{
	const float range = 4.0 * (info.lowCloudTopAltitude - info.lowCloudBaseAltitude);
	const float distance = min(range, WeatherCloudShellExit(pos, direction,
										  float2(info.lowCloudBaseAltitude, info.lowCloudTopAltitude), info.cloudCurvatureRadius, range, range));
	const bool seed = UpdateAmbientMip == 2u;
	const uint budget = seed ? 8u : 16u;
	const uint count = clamp(uint(ceil(distance * GAME_UNIT_TO_M / 75.0)), 1u, budget);
	float2 seedMargin = 0.0;
	if (seed) {
		uint3 size;
		TexWeatherDirectLight.GetDimensions(size.x, size.y, size.z);
		seedMargin = 0.5 * WeatherLightSeedStride / float2(size.xy);
	}
	float start = 0.0;
	float column = 0.0;
	[loop] for (uint i = 0u; i < count; ++i)
	{
		const float fraction = float(i + 1u) / count;
		const float end = distance * fraction * fraction;
		const float3 site = pos + direction * (0.5 * (start + end));
		float3 uvw = WeatherSunUVW(site, inputGrid);
		// Preserve the nearby cloud face even when it fits between two solar slices.
		[branch] if (useCache && WeatherSunInsideGrid(uvw))
		{
			if (seed)
				uvw.xy = clamp(uvw.xy, seedMargin, 1.0 - seedMargin) / WeatherLightSeedStride;
			column += (end - start) * TexWeatherDirectLight.SampleLevel(TransmittanceSampler, uvw, 0).g;
		}
		else column += (end - start) * WeatherCacheExtinction(site, 3u, 2.5);
		start = end;
	}
	return column * GAME_UNIT_TO_M;
}

struct WeatherAmbientChord
{
	float3 direction;
	float azimuth;
	float cosine;
	float2 supply;
	float admittance;
};

WeatherAmbientResponse WeatherAmbientVoxel(uint3 pixel, uint3 dims, float4 inputGrid, bool accumulate, bool useCache)
{
	WeatherAmbientResponse weights = (WeatherAmbientResponse)0;
	float3 pos;
	if (!WeatherSunPosition(pixel, dims, pos)) {
		weights.horizon = 0.5 * WeatherAmbientBasisMean[0];
		weights.elevation = 0.5 * float4(WeatherAmbientBasisMean[4], WeatherAmbientBasisMean[5], WeatherAmbientBasisMean[6], WeatherAmbientBasisMean[7]);
		return weights;
	}
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	pos.z = WeatherCloudWorldHeight(pos.xy, WeatherAmbientHeight((pixel.z + 0.5) / dims.z, info), info.cloudCurvatureRadius);
	const float3 up = normalize(pos + float3(0, 0, 0.5 * info.cloudCurvatureRadius));
	const float3 tangent = normalize(float3(up.z, 0.0, -up.x));
	const float3 bitangent = cross(up, tangent);
	const uint cycle = WeatherAmbientUpdate / dims.z;
	const float2 centerCell = (WeatherLightGrid.xy - info.noiseWindOffset) * (float2(dims.xy) / (2.0 * WeatherLightGrid.w));
	const uint2 cell = uint2(int2(pixel.xy) + int2(round(centerCell)));
	uint hash = (cell.x * 1597334677u) ^ (cell.y * 3812015801u) ^ (pixel.z * 2798796415u) ^ (cycle * 2246822519u);
	hash = (hash ^ (hash >> 16u)) * 2246822519u;
	const float2 rotation = float2(hash & 65535u, hash >> 16u) / 65536.0;
	// Equal-solid-angle sampling within each stratum, with one pair always
	// reserved for the low sky. The stratum widths are the quadrature weights.
	const float3 lower = float3(0.0, 0.12, 0.35);
	const float3 widths = float3(0.12, 0.23, 0.65);
	const float absorption = sqrt((1.0 - info.msAlbedo) / info.msTransportExtinction);
	WeatherAmbientChord chords[3];
	float3 escapeMoment = 0.0;
	float escapeSum = 0.0;
	[loop] for (uint ray = 0u; ray < 3u; ++ray)
	{
		const float z = lower[ray] + widths[ray] * rotation.x;
		const float azimuth = frac(rotation.y + ray * 0.61803399);
		float sn, cs;
		sincos(6.283185307 * azimuth, sn, cs);
		const float3 dir = z * up + sqrt(1.0 - z * z) * (cs * tangent + sn * bitangent);
		const float2 column = float2(WeatherAmbientColumn(pos, dir, inputGrid, info, useCache), WeatherAmbientColumn(pos, -dir, inputGrid, info, useCache));
		// One optical depth of boundary resistance keeps the open ends finite.
		const float2 resistance = 1.0 + info.msTransportExtinction * info.viewExtinction * column;
		const float2 escape = widths[ray] * rcp(resistance);
		escapeMoment += (escape.x - escape.y) * dir;
		escapeSum += dot(escape, 1.0);

		// Diffusion along each half-chord supplies boundary radiance and
		// draws flux from the same local mean. In the conservative limit
		// the two coefficients are equal, preserving a uniform white field.
		float2 supply = escape;
		float2 admittance = escape;
		if (absorption >= 1e-5) {
			const float2 tr = exp(-absorption * resistance);
			const float2 normalization = (widths[ray] * absorption) / max(1.0 - tr * tr, 1e-9);
			supply = (2.0 * tr) * normalization;
			admittance = (1.0 + tr * tr) * normalization;
		}
		chords[ray].direction = dir;
		chords[ray].azimuth = azimuth;
		chords[ray].cosine = z;
		chords[ray].supply = supply;
		chords[ray].admittance = dot(admittance, 1.0);
	}
	// Escape anisotropy estimates a surface orientation without extra probes.
	// The cosine projection fades to uniform weighting in the interior.
	const float3 exposure = escapeMoment / escapeSum;
	const float isotropic = 1.0 - length(exposure);
	float totalAdmittance = 0.0;
	[unroll] for (uint j = 0; j < 3; ++j)
	{
		const WeatherAmbientChord chord = chords[j];
		const float area = isotropic + 2.0 * abs(dot(exposure, chord.direction));
		const float2 response = area * chord.supply;
		totalAdmittance += area * chord.admittance;
		weights.horizon += response.x * WeatherAmbientHorizon(chord.azimuth, chord.cosine);
		weights.elevation += response.xxyy * WeatherAmbientElevation(chord.cosine);
	}
	weights.horizon /= totalAdmittance;
	weights.elevation /= totalAdmittance;
	if (accumulate) {
		const WeatherAmbientResponse old = LoadWeatherAmbientResponse(pixel, dims.x);
		// The coarse seed contributes one observation to the running mean.
		const float blend = max(rcp(float(cycle + 2u)), 0.01);
		weights.horizon = lerp(old.horizon, weights.horizon, blend);
		weights.elevation = lerp(old.elevation, weights.elevation, blend);
	}
	return weights;
}

[numthreads(8, 8, 1)] void buildWeatherAmbientLight(uint3 pixel : SV_DispatchThreadID) {
	uint3 dims;
	RWWeatherAmbientResponse.GetDimensions(dims.x, dims.y, dims.z);
	dims.x /= 2u;
	const uint width = dims.x;
	const bool seed = UpdateAmbientMip == 2u;
	dims.xy /= seed ? 4u : 1u;
	if (any(pixel.xy >= dims.xy))
		return;
	pixel.z = seed ? pixel.z : WeatherAmbientUpdate % dims.z;
	StoreWeatherAmbientResponse(pixel, width, WeatherAmbientVoxel(pixel, dims, WeatherLightGrid, !seed, true));
}

int2 WeatherLightScrollOffset(uint2 dimensions)
{
	return int2(round((WeatherLightGrid.xy - WeatherPreviousLightGrid.xy) * (float2(dimensions) / (2.0 * WeatherLightGrid.w))));
}

float3 WeatherLightSeedUVW(uint3 pixel, uint3 dims, uint stride)
{
	const uint2 seedSize = dims.xy / stride;
	const float2 texel = clamp((float2(pixel.xy) + 0.5) / stride, 0.5, float2(seedSize) - 0.5);
	return float3(texel, pixel.z + 0.5) / float3(dims);
}

float2 ReprojectWeatherSunVoxel(uint3 pixel, uint3 dims)
{
	if (WeatherLightSeedStride > 1u)
		return TexWeatherDirectLight.SampleLevel(TransmittanceSampler, WeatherLightSeedUVW(pixel, dims, WeatherLightSeedStride), 0);
	const int2 source = int2(pixel.xy) + WeatherLightScrollOffset(dims.xy);
	[branch] if (all(uint2(source) < dims.xy)) return TexWeatherDirectLight.Load(int4(source, pixel.z, 0));
	float3 pos;
	if (WeatherSunPosition(pixel, dims, pos))
		return WeatherDirectVoxel(pos, 16u);
	return 0.0;
}

WeatherAmbientResponse ReprojectWeatherAmbientVoxel(uint3 pixel, uint3 dims)
{
	if (UpdateAmbientMip == 2u) {
		float3 uvw = WeatherLightSeedUVW(pixel, dims, 4u);
		uvw.x *= 0.5;
		WeatherAmbientResponse response;
		response.horizon = TexWeatherAmbientResponse.SampleLevel(TransmittanceSampler, uvw, 0);
		response.elevation = TexWeatherAmbientResponse.SampleLevel(TransmittanceSampler, uvw + float3(0.5, 0, 0), 0);
		return response;
	}
	const int2 source = int2(pixel.xy) + WeatherLightScrollOffset(dims.xy);
	[branch] if (all(uint2(source) < dims.xy)) return LoadWeatherAmbientResponse(int3(source, pixel.z), dims.x);
	// Initialize the exposed strip at its own world position.
	return WeatherAmbientVoxel(pixel, dims, WeatherPreviousLightGrid, false, WeatherLightSeedStride == 1u);
}

[numthreads(8, 8, 1)] void reprojectWeatherDirectLight(uint3 pixel : SV_DispatchThreadID) {
	uint3 dims;
	RWWeatherDirectLight.GetDimensions(dims.x, dims.y, dims.z);
	RWWeatherDirectLight[pixel] = ReprojectWeatherSunVoxel(pixel, dims);
	if (UpdateAmbientMip != 0u && all(pixel < dims / 2u))
		StoreWeatherAmbientResponse(pixel, dims.x / 2u, ReprojectWeatherAmbientVoxel(pixel, dims / 2u));
}

	[numthreads(8, 8, 1)] void resolveWeatherAmbientLight(uint3 pixel : SV_DispatchThreadID)
{
	uint3 dims;
	RWWeatherAmbientRadiance.GetDimensions(dims.x, dims.y, dims.z);
	if (any(pixel >= dims))
		return;
	const WeatherAmbientResponse response = LoadWeatherAmbientResponse(pixel, dims.x);
	float3 uvw = (pixel + 0.5) / float3(dims);
	uvw.xy += (WeatherLightGrid.xy - WeatherAmbientBoundaryCenter()) / (2.0 * WeatherLightGrid.w);
	float3 radiance = 0.0;
	[unroll] for (uint i = 0; i < 4; ++i)
	{
		radiance += response.horizon[i] * WeatherAmbientBoundaryBand(uvw, i);
		radiance += response.elevation[i] * WeatherAmbientBoundaryBand(uvw, 4u + i);
	}
	const float upperVisibility = dot(response.horizon, 1.0) + response.elevation.x + response.elevation.y;
	RWWeatherAmbientRadiance[pixel] = float4(radiance, upperVisibility);
}

void WeatherCubicCoordinates(float3 uvw, uint3 dim, out float3 lo, out float3 hi, out float3 lowWeight)
{
	const float3 coord = uvw * dim - 0.5;
	const float3 cell = floor(coord);
	const float3 f = frac(coord), g = 1.0 - f;
	const float3 w0 = g * g * g / 6.0;
	const float3 w1 = (4.0 - 3.0 * f * f * (2.0 - f)) / 6.0;
	const float3 w3 = f * f * f / 6.0;
	lowWeight = w0 + w1;
	const float3 highWeight = 1.0 - lowWeight;
	lo = (cell - 0.5 + w1 / lowWeight) / dim;
	hi = (cell + 1.5 + w3 / highWeight) / dim;
}

float WeatherStoredSunDepth(float3 pos)
{
	const float3 uvw = WeatherSunUVW(pos, WeatherLightGrid);
	if (!WeatherSunInsideGrid(uvw))
		return 0.0;
	uint3 dim;
	uint levels;
	TexWeatherDirectLight.GetDimensions(0u, dim.x, dim.y, dim.z, levels);
	// Cubic B-spline reconstruction using the eight trilinear fetches in V5.
	float3 lo, hi, a;
	WeatherCubicCoordinates(uvw, dim, lo, hi, a);
	const float3 b = 1.0 - a;
	float result = 0.0;
	[unroll] for (uint i = 0; i < 8u; ++i)
	{
		const bool3 high = (i & uint3(1, 2, 4)) != 0;
		const float3 weights = high ? b : a;
		result += weights.x * weights.y * weights.z * TexWeatherDirectLight.SampleLevel(TransmittanceSampler, high ? hi : lo, 0u).r;
	}
	return WeatherDecodeSunColumn(result);
}

float4 WeatherAmbientSample(float3 pos)
{
	const float3 uvw = WeatherAmbientUVW(pos);
	const float borderWeight = WeatherLightBorder(uvw.xy);

	uint3 dim;
	TexWeatherAmbientRadiance.GetDimensions(dim.x, dim.y, dim.z);
	float3 lo, hi, lowWeight;
	WeatherCubicCoordinates(uvw, dim, lo, hi, lowWeight);
	// Reconstruct Z cubically on the ambient grid
	// and let the sampler interpolate XY.
	const float4 low = TexWeatherAmbientRadiance.SampleLevel(TransmittanceSampler, float3(uvw.xy, lo.z), 0u);
	const float4 high = TexWeatherAmbientRadiance.SampleLevel(TransmittanceSampler, float3(uvw.xy, hi.z), 0u);
	const float4 sample = lerp(high, low, lowWeight.z);
	[branch] if (borderWeight >= 1.0) return sample;
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	const float sky = WeatherAmbientCoordinate(WeatherCloudAltitude(pos, info.cloudCurvatureRadius), info, true);
	return lerp(float4(WeatherAmbientClear(WeatherAmbientFallbackIndex, sky), 0.5), sample, borderWeight);
}

#include "PhysicalSky/WeatherTransportLookup.hlsli"

float3 WeatherSunGridOffset(float3 offset, float3 heightGradient)
{
	return float3(offset.xy / (2.0 * WeatherLightGrid.w), dot(heightGradient, offset));
}

float WeatherFilteredSunDepth(float3 uvw, float3 center)
{
	const float tail = TexWeatherDirectLight.SampleLevel(TransmittanceSampler, WeatherSunInsideGrid(uvw) ? uvw : center, 0u).r;
	return WeatherDecodeSunColumn(tail);
}

float2 WeatherSolarResponse(float depth, VolumetricCloudData info)
{
	const float reduced = 1.0 - info.msAlbedo * (1.0 - info.lowCloudPhase.w);
	return exp(-depth * float2(1.0, reduced));
}

float2 WeatherFarDiskTransmission(float3 center, float3 handoff, float offset, float tailScale,
	VolumetricCloudData info, CloudLayer cloud, WeatherDensityParameters parameters)
{
	// Linearize the volume projection at the handoff and average transmission over the disk.
	const float thickness = max(cloud.highestAltitude - cloud.lowestAltitude, 1.0);
	const float3 heightGradient = normalize(handoff + float3(0, 0, 0.5 * parameters.curvatureRadius)) / thickness;
	const float3 direction = info.dirlightDir;
	const float3 axis = abs(direction.z) < 0.9 ? float3(0, 0, 1) : float3(0, 1, 0);
	const float3 across = cross(axis, direction);
	const float3 tangent = across * (0.5 * offset * rsqrt(dot(across, across)));
	const float3 bitangent = cross(direction, tangent);
	const float3 u = WeatherSunGridOffset(tangent + bitangent, heightGradient);
	const float3 v = WeatherSunGridOffset(tangent - bitangent, heightGradient);
	const float4 tails = float4(WeatherFilteredSunDepth(center + u, center), WeatherFilteredSunDepth(center - u, center),
		WeatherFilteredSunDepth(center + v, center), WeatherFilteredSunDepth(center - v, center));
	const float4 depths = (tailScale * info.sunExtinction) * tails;
	const float reduced = 1.0 - info.msAlbedo * (1.0 - info.lowCloudPhase.w);
	return float2(dot(exp(-depths), 0.25), dot(exp(-reduced * depths), 0.25));
}

float SampleWeatherSolarColumnExtinction(float3 pos, CloudLayer cloud, WeatherDensityParameters parameters)
{
	const float altitude = WeatherCloudAltitude(pos, parameters.curvatureRadius);
	const float relativeAltitude = altitude - parameters.baseAltitude;
	if (altitude <= cloud.lowestAltitude || altitude >= cloud.highestAltitude)
		return 0.0;
	const float2 field = (pos.xy - parameters.windOffset) * GAME_UNIT_TO_M;
	float extinction = 0.0;
#ifndef WEATHER_COLUMNS_ONLY
	[branch] if ((FiniteCloudWeather & WeatherColumnsOnly) == 0u)
	{
		const float4 weather = SampleCloudWeatherMap(field * parameters.weatherFrequency - ProfileOriginUV, FiniteCloudWeather);
		const float3 detailPos = float3(field, relativeAltitude * GAME_UNIT_TO_M);
		const float3 radial = WeatherNoiseDirection(field);
		const ConvectiveEnvironment transport = { parameters.weatherFrequency, ProfileOriginUV, -1.0, FiniteCloudWeather };
		float2 unusedE;
		if (weather.x > 0.0 && relativeAltitude <= parameters.thickness.x) {
			const float3 b = SampleWeatherLayer(weather.xy, 0u, parameters.baseOffsetsMeters.x, radial, detailPos, parameters.shaping, 1.6, 1.6, parameters.skipNoise, transport, unusedE);
			extinction += b.x * WeatherPeakExtinction(float2(b.z, 0.0), weather.y, parameters.peakExtinction).x;
		}
		if (weather.z > 0.0 && relativeAltitude <= parameters.thickness.y) {
			const float3 a = SampleWeatherLayer(weather.zw, 1u, parameters.baseOffsetsMeters.y, radial, detailPos, parameters.shaping, 1.6, 1.6, parameters.skipNoise, transport, unusedE);
			extinction += a.x * WeatherPeakExtinction(float2(0.0, a.z), weather.y, parameters.peakExtinction).y;
		}
	}
#endif
	const float2 columnMap = field * ColumnFrequency - ColumnOriginUV;
	const float4 column = SampleCloudColumnMap(columnMap, FiniteCloudWeather, parameters.useColumnCache);
	const bool bodyAtlas = (FiniteCloudWeather & WeatherHasBody) != 0u && all(abs(columnMap) < 0.5);
	if (column.x <= 0.0 && !bodyAtlas)
		return extinction;
	const float z = relativeAltitude * GAME_UNIT_TO_M - parameters.baseOffsetsMeters.x;
	if (z <= 0.0 || z >= BodyHeight)
		return extinction;
	const float depth = WeatherColumnDepth(column.rgb);
	const float activity = CloudSourceActivity(column, rcp(max(column.x, 1e-8)), depth);
	float stratiform = 0.0;
	[branch] if (activity < 1.0 && column.x > 0.0 && z < depth)
	{
		const float billow = saturate(column.z / max(column.x, 1e-8));
		const float baseWidth = min(0.35 * depth, max(15.0, parameters.shaping.z));
		const float topWidth = min(0.55 * depth, lerp(115.0, 200.0 + min(1000.0, 0.32 * depth), billow));
		const float roof = (depth - z) / max(topWidth, 1e-5);
		const float base = z / max(baseWidth, 1e-5);
		float m = min(min(2.0 * column.x, roof), base);
		if (!parameters.skipNoise) {
			const float3 p = float3(field, z) / float3(3350.0, 3350.0, 2800.0);
			const float coarse = TexWeatherWorley.SampleLevel(TileableSampler, p, 1.0).r;
			const float core = smoothstep(0.28, 0.77, coarse);
			const float macroGain = lerp(0.22, 1.35, billow);
			const float ascent = smoothstep(0.12, 0.9, z / max(depth, 1e-5));
			const float flank = 2.0 * column.x - 0.82 * billow * ascent;
			m = min(base, min(flank, roof) - macroGain * (1.0 - core));
		}
		stratiform = column.x * saturate(m) * (1.0 - activity);
	}
	const float h = z / max(depth, 1.0);
	const float inlet = column.x * activity * saturate(1.0 - h * h);
	const float2 uv = columnMap + 0.5;
	float supply = inlet;
	const float3 position = float3(field, z);
	if (bodyAtlas) {
		const float2 rim = min(uv, 1.0 - uv) / ColumnFrequency;
		const float resolved = CloudBodyResolution(rcp(ColumnFrequency), CloudBodyWidth()) * smoothstep(0.0, 450.0, min(rim.x, rim.y));
		supply = lerp(inlet, BodyAirFraction(uv, z), resolved * lerp(0.36, 1.0, smoothstep(0.0, 380.0, z)));
	}
	float condensate = 0.0;
	if (supply > 0.0) {
		const float deficit = 72.0 + parameters.shaping.y + 0.28 * z;
		const float mixingDepth = z + deficit;
		float surplus = supply * mixingDepth - deficit;
		float margin = surplus / 410.0;
		if (!parameters.skipNoise) {
			const float deep = smoothstep(150.0, 1250.0, z);
			const float relativeSupply = supply * mixingDepth / deficit;
			const float mixtureSpread = sqrt(saturate(supply * (1.0 - supply)));
			const float width = 1.0 + 0.40 * mixtureSpread * mixingDepth / 410.0;
			const float strength = parameters.shaping.x * saturate(relativeSupply);
			const float3 radii = CloudLiftRadii(deep, supply, mixingDepth);
			const float3 p = float3(dot(position, float3(2, -2, 1)), dot(position, float3(1, 2, 2)),
								 dot(position, float3(-2, -1, 2))) /
			                 (3.0 * 2860.0);
			const float parent = TexWeatherWorley.SampleLevel(TileableSampler, p, 3.25);
			surplus = FoldCloudInterface(surplus, radii.x + 0.5 * radii.y, (parent - 0.548) / 0.255);
			margin = surplus / 410.0;
			if (strength > 0.0 && margin < 1.0 && margin > -width) {
				const float3 nuv = position / WeatherDetailPeriod;
				const float billow = smoothstep(0.44, 1.45, relativeSupply);
				const float4 nc = NoiseVoxel.SampleLevel(TileableSampler, nuv * 0.16, 0.0);
				const float xc = margin / width;
				const float prof = 0.5 + 0.5 * xc;
				const float lobe = 1.44 * (0.39 - lerp(nc.b, nc.a, prof));
				const float mixf = 1.0 - smoothstep(0.20, 0.85, billow);
				const float disp = strength * lerp(lobe, lobe - 0.35, mixf);
				margin = width * (xc + disp) / (1.0 + disp * xc);
				const float wet = saturate(margin);
				const float gain = strength * lerp(1.0, 5.0, billow);
				margin += (wet * (1.0 - wet) * gain) / (1.0 + wet * gain);
			}
		}
		const float water = saturate(min(z / 410.0, margin)) * smoothstep(0.0, max(1.0, parameters.shaping.z), z);
		condensate = (1.0 - stratiform) * water;
	}
	return extinction + (stratiform + condensate) * parameters.peakExtinction.y;
}

// A long sunward march can step over the first cloud bank at grazing incidence.
// Reuse cached density to estimate the optical depth of that nearby blocker.
float WeatherSolarBlockerDepth(float3 pos, VolumetricCloudData info)
{
	const float3 direction = info.dirlightDir * GAME_UNITS_PER_METER;
	const float3 offsets = float3(250.0, 1000.0, 2000.0);
	const float3 widths = float3(500.0, 1000.0, 1000.0);
	float depth = 0.0;
	[loop] for (uint i = 0u; i < 3u && depth * info.sunExtinction < 16.0; ++i)
	{
		const float3 uvw = WeatherSunUVW(pos + offsets[i] * direction, WeatherLightGrid);
		if (WeatherSunInsideGrid(uvw))
			depth += widths[i] * TexWeatherDirectLight.SampleLevel(TransmittanceSampler, uvw, 0u).g;
	}
	return depth * info.sunExtinction;
}

float2 WeatherCloudSunlightLean(float3 pos, float minimumMidpoint, float diskRadius, float diskWeight, float grazing,
	WeatherOpticalSample previous,
	VolumetricCloudData info, CloudLayer cloud, WeatherDensityParameters parameters)
{
	const float nearRange = 250.0;
	const float exit = WeatherCloudShellExit(pos, info.dirlightDir,
		float2(cloud.lowestAltitude, cloud.highestAltitude), parameters.curvatureRadius,
		nearRange * GAME_UNITS_PER_METER, minimumMidpoint);
	const float exitMetres = max(0.0, exit * GAME_UNIT_TO_M);
	const float extent = min(nearRange, exitMetres);
	const float3 sun = info.dirlightDir * GAME_UNITS_PER_METER;
	float2 farTransmission = 1.0;
	if (exitMetres > nearRange) {
		const float3 handoff = pos + extent * sun;
		const float3 center = WeatherSunUVW(handoff, WeatherLightGrid);
		if (WeatherSunInsideGrid(center)) {
			const float tailScale = saturate((exitMetres - nearRange) / nearRange);
			const float midpoint = 0.5 * (exit + extent * GAME_UNITS_PER_METER);
			[branch] if (diskWeight > 0.0 && exit < 1e30 && midpoint > minimumMidpoint)
			{
				// At grazing incidence the shell exit can be far beyond the actual blocker.
				const float blockerDistance = lerp(midpoint, min(midpoint, 2500.0 * GAME_UNITS_PER_METER), grazing);
				const float offset = diskRadius * blockerDistance * diskWeight * smoothstep(minimumMidpoint, 3.0 * minimumMidpoint, midpoint);
				farTransmission = WeatherFarDiskTransmission(center, handoff, offset, tailScale, info, cloud, parameters);
			}
			else
			{
				const float tail = TexWeatherDirectLight.SampleLevel(TransmittanceSampler, center, 0u).r;
				farTransmission = WeatherSolarResponse(tailScale * WeatherDecodeSunColumn(tail) * info.sunExtinction, info);
			}
		}
	}
	float2 result = 0.0;
	[branch] if (any(farTransmission > 0.0))
	{
		float depth = 0.0;
		if (exitMetres > 0.0) {
			// Two-point Gauss–Radau quadrature with the already sampled endpoint.
			const float offset = extent * (2.0 / 3.0);
			const float e0 = dot(previous.extinction, 1.0);
			const float e1 = SampleWeatherSolarColumnExtinction(pos + offset * sun, cloud, parameters);
			depth = extent * (0.25 * e0 + 0.75 * e1);
		}
		result = farTransmission * WeatherSolarResponse(depth * info.sunExtinction, info);
	}
	return result;
}

// Direct transmission and in-scattered sunlight share the same disk samples.
float2 WeatherCloudSunlight(float3 pos, WeatherSolarDisk disk, WeatherOpticalSample previous,
	VolumetricCloudData info, CloudLayer cloud, WeatherDensityParameters parameters)
{
#ifdef CLOUD_REFLECTION
	const float depth = WeatherStoredSunDepth(pos) * info.sunExtinction;
	return WeatherSolarResponse(depth, info);
#else
	// The near and far segments meet 250 m from the scattering point.
	const float nearRange = 250.0;
	const uint budget = 2u;
	const float exit = WeatherCloudShellExit(pos, info.dirlightDir,
		float2(cloud.lowestAltitude, cloud.highestAltitude), parameters.curvatureRadius,
		nearRange * GAME_UNITS_PER_METER, disk.minimumMidpoint);
	// With a clear sunward ray only the local source from the cloud behind
	// the collision survives. Keep its zero-depth response on the common path.
	const uint count = exit > 0.0 ? budget : 0u;
	const float exitMetres = max(0.0, exit * GAME_UNIT_TO_M);
	const float extent = min(nearRange, exitMetres);
	const float3 sun = info.dirlightDir * GAME_UNITS_PER_METER;
	// Every disk ray shares the local column. A fully extinguished far
	// beam contributes zero through any amount of local water.
	float2 farTransmission = 1.0;
	if (exitMetres > nearRange) {
		const float3 handoff = pos + extent * sun;
		const float3 center = WeatherSunUVW(handoff, WeatherLightGrid);
		if (WeatherSunInsideGrid(center)) {
			const float tailScale = saturate((exitMetres - nearRange) / nearRange);
			const float midpoint = 0.5 * (exit + extent * GAME_UNITS_PER_METER);
			[branch] if (exit < 1e30 && midpoint > disk.minimumMidpoint)
			{
				const float offset = disk.radius * midpoint * smoothstep(disk.minimumMidpoint, 3.0 * disk.minimumMidpoint, midpoint);
				farTransmission = WeatherFarDiskTransmission(center, handoff, offset, tailScale, info, cloud, parameters);
			}
			else
			{
				const float tail = TexWeatherDirectLight.SampleLevel(TransmittanceSampler, center, 0u).r;
				farTransmission = WeatherSolarResponse(tailScale * WeatherDecodeSunColumn(tail) * info.sunExtinction, info);
			}
		}
	}
	[branch] if (all(farTransmission == 0.0)) return 0.0;
	// Sun probes filter by their integration interval in the cloud, independent of the view footprint.
	parameters.detailTexelsPerUnit = 0.0;
	float distance = 0.0;
	float depth = 0.0;
	[loop] for (uint i = 0u; i < count; ++i)
	{
		// Midpoints of quadratically spaced strata retain a short first interval
		// at the cloud surface and spend the remaining probes farther up-sun.
		const float2 ends = float2(i, i + 1u) / budget;
		const float offset = extent * 0.5 * dot(ends, ends);
		float4 weather;
		float3 body, anvil;
		float2 peak;
		float2 localHeight;
		const float mip = min(2.0, log2(max(0.25, (offset - distance) * (0.25 * 128.0 / WeatherDetailPeriod))));
		const WeatherOpticalSample probe = SampleWeatherOptics(pos + offset * sun, cloud, parameters, max(mip, 0.0), 3u,
			weather, body, anvil, peak, localHeight, mip);
		float2 widths;
		const float extinction = dot(WeatherIntervalColumn(previous, probe, widths), 1.0);
		depth += extinction * (offset - distance);
		previous = probe;
		distance = offset;
	}
	depth += (extent - distance) * dot(previous.extinction, 1.0);
	return farTransmission * WeatherSolarResponse(depth * info.sunExtinction, info);
#endif
}

#endif
