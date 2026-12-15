#ifndef PHYSICAL_SKY_WEATHER_BOUNDS_HLSLI
#define PHYSICAL_SKY_WEATHER_BOUNDS_HLSLI

static const uint RegionalStormTiles = 16u;
static const uint CloudWeatherTiles = 128u;
static const uint CloudWeatherSlices = 32u;
static const uint WeatherProfileMaskOffset = 2u * CloudWeatherTiles + 1u;
// The column between the tile maps already stores RegionalStormTiles masks.
// Reduce the full weather map here, independent of the camera or ray entry.
static const uint2 WeatherDeckAddress = uint2(CloudWeatherTiles, RegionalStormTiles);
static const uint WeatherDeckPresent = 1u;
static const uint WeatherOtherClouds = 2u;

bool WeatherDeckOnly(Texture2D<uint> bounds)
{
	return bounds.Load(int3(WeatherDeckAddress, 0)) == WeatherDeckPresent;
}

#ifdef BUILD_WEATHER_BOUNDS
Texture2D<float2> TexWeatherProfileBounds : register(t5);
RWTexture2D<float2> RWWeatherProfileBounds : register(u0);
RWTexture2D<uint> RWWeatherCloudBounds : register(u0);

static const uint WeatherProfileTypesPerBlock = 8u;
static const uint WeatherProfileHeightsPerBlock = 4u;
static const uint WeatherProfileHeightBlocks = 32u;

[numthreads(8, 8, 1)] void buildWeatherProfileBounds(uint2 block : SV_DispatchThreadID) {
	const uint layer = block.y / WeatherProfileHeightBlocks;
	const uint layerRow = layer * 129u;
	const uint2 origin = uint2(block.x * WeatherProfileTypesPerBlock,
		(block.y % WeatherProfileHeightBlocks) * WeatherProfileHeightsPerBlock + layerRow);
	float upper = 0.0;
	[unroll] for (uint x = 0u; x < WeatherProfileTypesPerBlock; ++x)
	{
		[unroll] for (uint y = 0u; y < WeatherProfileHeightsPerBlock; ++y)
		{
			const float coverage = TexWeatherProfiles.Load(int3(origin + uint2(x, y), 0)).r;
			upper = max(upper, isfinite(coverage) ? coverage : 65504.0);
		}
	}
	RWWeatherProfileBounds[block] = float2(upper, 0.0);
}

bool CloudWeatherLayerMayBeOccupied(float coverage, float2 type, float2 height, uint layer)
{
	if (coverage <= 0.0 || height.x > 1.0)
		return false;
	// Leave room for the arithmetic and subtexel rounding of the sampled path.
	const float threshold = 1.0 + WeatherMinimumCoverageMargin - 0.002;
	const uint2 typeBlocks = uint2(floor(WeatherProfileColumn(type.x, layer)), ceil(WeatherProfileColumn(type.y, layer))) / WeatherProfileTypesPerBlock;
	// Base softening only reduces density at these heights.
	const uint2 heightBlocks = uint2(floor(saturate(height.x) * 127.0), ceil(saturate(height.y) * 127.0)) / WeatherProfileHeightsPerBlock;
	[loop] for (uint row = heightBlocks.x; row <= heightBlocks.y; ++row)
	{
		[loop] for (uint column = typeBlocks.x; column <= typeBlocks.y; ++column)
		{
			if (coverage + TexWeatherProfileBounds.Load(int3(column, row + layer * WeatherProfileHeightBlocks, 0)).x >= threshold)
				return true;
		}
	}
	return false;
}

groupshared uint ConvectiveSupport[64];
groupshared float4 CloudWeatherMax[64];
groupshared float3 CloudWeatherMin[64];                         // two legacy types and negative maximum column depth
groupshared uint2 CloudWeatherEmptySlices[CloudWeatherSlices];  // columns, profiles

[numthreads(8, 8, 1)] void buildWeatherCloudBounds(uint lane : SV_GroupIndex, uint2 tile : SV_GroupID) {
	const bool columns = (FiniteCloudWeather & WeatherHasColumns) != 0u;
	float4 hi = float4(0.0, -1.0, 0.0, -1.0);
	float3 lo = float3(1.0, 1.0, 0.0);
	[branch] if ((FiniteCloudWeather & WeatherColumnsOnly) == 0u)
	{
		uint2 dimensions;
		TexCloudWeather.GetDimensions(dimensions.x, dimensions.y);
		const uint2 first = tile * dimensions / CloudWeatherTiles;
		const uint2 size = (tile + 1u) * dimensions / CloudWeatherTiles - first + 2u;
		for (uint i = lane; i < size.x * size.y; i += 64u) {
			const int2 texel = int2(first + uint2(i % size.x, i / size.x)) - 1;
			const int2 extent = int2(dimensions);
			const int2 wrapped = texel < 0 ? texel + extent : (texel >= extent ? texel - extent : texel);
			const float4 weather = ClampCloudWeather(TexCloudWeather.Load(int3(wrapped, 0)));
			hi = max(hi, weather);
			lo.xy = min(lo.xy, weather.yw);
		}
	}
	// The column map uses its own registration. Keep its height bounds
	// independent of the profile map at this normalized tile index.
	if (columns) {
		uint2 dimensions;
		TexCloudColumns.GetDimensions(dimensions.x, dimensions.y);
		const uint2 first = tile * dimensions / CloudWeatherTiles;
		const uint2 size = ((tile + 1u) * dimensions + CloudWeatherTiles - 1u) / CloudWeatherTiles - first + 2u * CloudColumnFilterPadding;
		for (uint k = lane; k < size.x * size.y; k += 64u) {
			const int2 p = int2(first + uint2(k % size.x, k / size.x)) - int(CloudColumnFilterPadding);
			lo.z = min(lo.z, -WeatherColumnDepth(TexCloudColumns.Load(int3(clamp(p, 0, int2(dimensions) - 1), 0)).rgb));
		}
	}
	if ((FiniteCloudWeather & WeatherHasBody) != 0u) {
		const uint width = CloudBodyWidth();
		const uint2 first = tile * width / CloudWeatherTiles;
		const uint2 size = ((tile + 1u) * width + CloudWeatherTiles - 1u) / CloudWeatherTiles - first + 2u;
		for (uint k = lane; k < size.x * size.y; k += 64u) {
			const int2 p = int2(first + uint2(k % size.x, k / size.x)) - 1;
			const int2 texel = int2(BodyTile(BodyLevels, width)) + clamp(p, 0, int(width) - 1);
			lo.z = min(lo.z, -TexCloudBody.Load(int3(texel, 0)).r);
		}
	}
	// The volume and profile share the world window, but not the resolution.
	// Include adjacent columns for hardware trilinear filtering.
	const bool convection = (FiniteCloudWeather & WeatherHasConvection) != 0u;
	uint occupied = 0u;
	[branch] if (convection)
	{
		uint2 dimensions;
		TexConvectionMask.GetDimensions(dimensions.x, dimensions.y);
		const uint2 size = dimensions / CloudWeatherTiles + 2u;
		if (lane < size.x * size.y) {
			const int2 p = int2(tile * dimensions / CloudWeatherTiles + uint2(lane % size.x, lane / size.x)) - 1;
			occupied = TexConvectionMask.Load(int3(p, 0)) & 0x00ffffffu;
		}
	}
	ConvectiveSupport[lane] = occupied;
	CloudWeatherMax[lane] = hi;
	CloudWeatherMin[lane] = lo;
	GroupMemoryBarrierWithGroupSync();
	[unroll] for (uint stride = 32u; stride > 0u; stride >>= 1)
	{
		if (lane < stride) {
			ConvectiveSupport[lane] |= ConvectiveSupport[lane + stride];
			CloudWeatherMax[lane] = max(CloudWeatherMax[lane], CloudWeatherMax[lane + stride]);
			CloudWeatherMin[lane] = min(CloudWeatherMin[lane], CloudWeatherMin[lane + stride]);
		}
		GroupMemoryBarrierWithGroupSync();
	}
	if (lane < CloudWeatherSlices) {
		const VolumetricCloudData info = VolumetricCloudBuffer[0];
		const float bottom = info.lowCloudBaseAltitude;
		const float2 h = (float(lane) + float2(0.0, 1.0)) * ((info.lowCloudTopAltitude - bottom) / CloudWeatherSlices);
		const float2 padding = float2(-0.002, 0.002);
		const float2 metres = h * GAME_UNIT_TO_M;
		const float4 coverage = CloudWeatherMax[0];
		const float3 minFields = CloudWeatherMin[0];
		const float2 type = minFields.xy;
		const float2 stormType = float2(type.y, coverage.w);
		const float2 bases = WeatherLayerBaseOffsets(info);
		const float2 anvil = (metres - bases.y) / WeatherLayerDepthMeters.y + padding;
		const float2 low = (metres - bases.x) / WeatherLayerDepthMeters.x + padding;
		const float columnBottom = (FiniteCloudWeather & WeatherHasBody) != 0u ? -CumulusBaseAllowance : 0.;
		const bool columnOccupied = minFields.z < 0.0 && low.y * WeatherLayerDepthMeters.x >= columnBottom && low.x * WeatherLayerDepthMeters.x <= -minFields.z;
		bool stormOccupied = false;
		[branch] if (convection)
		{
			// One support bit per two volume levels, plus half a voxel for interpolation.
			const uint2 band = uint2(clamp(floor(anvil * 24.0 + float2(-0.25, 0.25)), 0.0, 23.0));
			const uint mask = (2u << band.y) - (1u << band.x);
			stormOccupied = anvil.y >= 0.0 && anvil.x <= 1.0 && (ConvectiveSupport[0] & mask) != 0u;
		}
		else
		{
			stormOccupied = anvil.y >= 0.0 && CloudWeatherLayerMayBeOccupied(coverage.z, stormType, anvil, 1u);
		}
		const bool profileOccupied = stormOccupied || (low.y >= 0.0 && CloudWeatherLayerMayBeOccupied(coverage.x, float2(type.x, coverage.y), low, 0u));
		const uint bit = 1u << lane;
		CloudWeatherEmptySlices[lane] = uint2(columnOccupied ? 0u : bit, profileOccupied ? 0u : bit);
	}
	GroupMemoryBarrierWithGroupSync();
	[unroll] for (uint sliceStride = CloudWeatherSlices / 2u; sliceStride > 0u; sliceStride >>= 1)
	{
		if (lane < sliceStride)
			CloudWeatherEmptySlices[lane] |= CloudWeatherEmptySlices[lane + sliceStride];
		GroupMemoryBarrierWithGroupSync();
	}
	if (lane == 0u) {
		const uint2 empty = CloudWeatherEmptySlices[0];
		RWWeatherCloudBounds[tile] = empty.x;
		RWWeatherCloudBounds[tile + uint2(WeatherProfileMaskOffset, 0u)] = empty.y;
		// Check every source texel covered by this tile, including the
		// bilinear halo. A fully empty profile map needs only the column shader.
		const float4 coverage = CloudWeatherMax[0];
		RWWeatherCloudBounds[tile + uint2(CloudWeatherTiles + 1u, 0u)] = uint(coverage.x > 0.0 || coverage.z > 0.0);
		// Include dry texels in the type interval. Their types can still
		// affect the bilinear footprint of a neighbouring wet texel.
		const bool other = columns || coverage.z > 0.0 ||
		                   max(abs(CloudWeatherMin[0].x), abs(coverage.y)) > WeatherDeckType;
		if (other || coverage.x > 0.0)
			InterlockedOr(RWWeatherCloudBounds[WeatherDeckAddress], other ? WeatherOtherClouds : WeatherDeckPresent);
		if (RegionalViewRange > VolumetricCloudBuffer[0].rayMarchRange && CloudWeatherMax[0].z > 0.0) {
			const uint2 coarse = tile / (CloudWeatherTiles / RegionalStormTiles);
			InterlockedOr(RWWeatherCloudBounds[uint2(CloudWeatherTiles, coarse.y)], 1u << coarse.x);
		}
	}
}
#endif

#ifdef WEATHER_EMPTY_BOUNDS
Texture2D<uint> TexWeatherCloudBounds : register(t5);

#	ifdef WEATHER_VIEW_DISPATCH
RWByteAddressBuffer WeatherViewArguments : register(u7);
groupshared uint WeatherProfilesOccupied;

[numthreads(CloudWeatherTiles, 1, 1)] void selectWeatherTrace(uint lane : SV_GroupIndex) {
	if (lane == 0u)
		WeatherProfilesOccupied = 0u;
	GroupMemoryBarrierWithGroupSync();
	[loop] for (uint row = 0u; row < CloudWeatherTiles; ++row)
	{
		if (TexWeatherCloudBounds.Load(int3(CloudWeatherTiles + 1u + lane, row, 0)) != 0u) {
			InterlockedOr(WeatherProfilesOccupied, 1u);
			break;
		}
	}
	GroupMemoryBarrierWithGroupSync();
	if (lane == 0u) {
		const uint2 groups = (uint2(VolumetricCloudBuffer[0].lowFrameDim) + 7u) / 8u;
		const uint3 args = uint3(groups, 1u);
		WeatherViewArguments.Store3(0u, WeatherProfilesOccupied != 0u ? args : 0u);
		WeatherViewArguments.Store3(12u, WeatherProfilesOccupied == 0u ? args : 0u);
#		ifdef WEATHER_VIEW_GUIDE_ARGUMENTS
		const uint2 guideGroups = (uint2(VolumetricCloudBuffer[0].lowFrameDim) + 31u) / 32u;
		const uint2 guidedGroups = (uint2(VolumetricCloudBuffer[0].lowFrameDim) + uint2(15u, 7u)) / uint2(16u, 8u);
		WeatherViewArguments.Store3(24u, WeatherProfilesOccupied == 0u ? uint3(guideGroups, 32u) : 0u);
		WeatherViewArguments.Store3(36u, WeatherProfilesOccupied == 0u ? uint3(guidedGroups, 1u) : 0u);
		WeatherViewArguments.Store3(48u, WeatherProfilesOccupied != 0u ? uint3(guideGroups, 32u) : 0u);
		WeatherViewArguments.Store3(60u, WeatherProfilesOccupied != 0u ? uint3(guidedGroups, 1u) : 0u);
#		endif
	}
}
#	endif

// Test the extra view segment against conservative storm tiles. Preserve the
// ordinary march lattice for all rays that reach a potentially occupied tile.
bool RegionalStormVisible(float3 eye, float3 direction, float start, float end, VolumetricCloudData info)
{
	const float2 origin = ((eye.xy - info.noiseWindOffset) * info.weatherFrequency - ProfileOriginUV + 0.5) * RegionalStormTiles;
	const float2 ray = direction.xy * info.weatherFrequency * RegionalStormTiles;
	const float2 entry = origin + start * ray;
	const float2 exitPoint = origin + end * ray;
	const int firstRow = clamp(int(floor(min(entry.y, exitPoint.y))), 0, int(RegionalStormTiles) - 1);
	const int lastRow = clamp(int(floor(max(entry.y, exitPoint.y))), 0, int(RegionalStormTiles) - 1);
	[loop] for (int row = firstRow; row <= lastRow; ++row)
	{
		uint mask = TexWeatherCloudBounds.Load(int3(CloudWeatherTiles, row, 0));
		if (mask == 0u)
			continue;
		float2 t = float2(start, end);
		if (abs(ray.y) > 1e-16) {
			const float2 side = (float(row) + float2(0.0, 1.0) - origin.y) / ray.y;
			t = float2(max(start, min(side.x, side.y)), min(end, max(side.x, side.y)));
		}
		const float2 x = origin.x + t * ray.x;
		const int lo = clamp(int(floor(min(x.x, x.y))), 0, int(RegionalStormTiles) - 1);
		const int hi = clamp(int(floor(max(x.x, x.y))), 0, int(RegionalStormTiles) - 1);
		mask &= ((2u << hi) - 1u) & (~0u << lo);
		if (mask != 0u && t.y > t.x)
			return true;
	}
	return false;
}

float2 WeatherColumnTileUV(float2 fieldMeters)
{
	return fieldMeters * ColumnFrequency - ColumnOriginUV + 0.5;
}

uint CloudWeatherSlice(float altitude, float baseAltitude, float topAltitude)
{
	const float height = (altitude - baseAltitude) / (topAltitude - baseAltitude);
	return min(uint(saturate(height) * CloudWeatherSlices), CloudWeatherSlices - 1u);
}

#	if defined(WEATHER_COLUMNS_ONLY) && defined(WEATHER_KEEP_VIEW_PHASE)
int2 WeatherColumnSampleTile(float3 position, float2 windOffset)
{
	const float2 uv = WeatherColumnTileUV((position.xy - windOffset) * GAME_UNIT_TO_M);
	return int2(floor(uv * CloudWeatherTiles));
}

bool WeatherColumnStratumOccupied(float3 position, CloudLayer cloud, VolumetricCloudData info, WeatherDensityParameters parameters, int2 tile, uint empty)
{
	const float altitude = WeatherCloudAltitude(position, parameters.curvatureRadius);
	const uint slice = CloudWeatherSlice(altitude, parameters.baseAltitude, info.lowCloudTopAltitude);
	return all(uint2(tile) < CloudWeatherTiles) && altitude > cloud.lowestAltitude && altitude < cloud.highestAltitude && (empty & (1u << slice)) == 0u;
}

uint3 WeatherColumnStrataOccupancy(float3 front, float3 middle, float3 back, CloudLayer cloud, VolumetricCloudData info, WeatherDensityParameters parameters)
{
	const int2 frontTile = WeatherColumnSampleTile(front, parameters.windOffset);
	const int2 middleTile = WeatherColumnSampleTile(middle, parameters.windOffset);
	const int2 backTile = WeatherColumnSampleTile(back, parameters.windOffset);
	const uint middleEmpty = TexWeatherCloudBounds.Load(int3(middleTile, 0));
	uint frontEmpty = middleEmpty;
	uint backEmpty = middleEmpty;
	// Adjacent strata usually share the horizontal tile. Test the original
	// altitude bit at each of the three unchanged quadrature positions.
	[branch] if (any(frontTile != middleTile))
		frontEmpty = TexWeatherCloudBounds.Load(int3(frontTile, 0));
	[branch] if (any(backTile != middleTile))
		backEmpty = TexWeatherCloudBounds.Load(int3(backTile, 0));
	return uint3(WeatherColumnStratumOccupied(front, cloud, info, parameters, frontTile, frontEmpty),
		WeatherColumnStratumOccupied(middle, cloud, info, parameters, middleTile, middleEmpty),
		WeatherColumnStratumOccupied(back, cloud, info, parameters, backTile, backEmpty));
}
#	endif

#	ifdef WEATHER_COLUMNS_ONLY
// Visit horizontal weather tiles in ray order. Their occupied height bits
// enclose every column and transported cloud body within the tile.
float FirstWeatherColumnTile(float3 eye, float3 direction, float begin, float end, VolumetricCloudData info)
{
	const float2 origin = WeatherColumnTileUV((eye.xy - info.noiseWindOffset) * GAME_UNIT_TO_M) * CloudWeatherTiles;
	const float2 ray = direction.xy * (GAME_UNIT_TO_M * CloudWeatherTiles) * ColumnFrequency;
	if (any((ray == 0.0) && ((origin < 0.0) || (origin >= CloudWeatherTiles))))
		return end;
	const float2 inverse = 1.0 / (ray != 0.0 ? ray : 1.0);
	const float2 a = -origin * inverse, b = (CloudWeatherTiles - origin) * inverse;
	const float2 nearFace = ray != 0.0 ? min(a, b) : -1e30;
	const float2 farFace = ray != 0.0 ? max(a, b) : 1e30;
	float t = max(begin, max(nearFace.x, nearFace.y));
	const float last = min(end, min(farFace.x, farFace.y));
	if (t >= last)
		return end;
	int2 tile = clamp(int2(floor(origin + t * ray)), 0, int(CloudWeatherTiles) - 1);
	const int2 advance = int2(sign(ray));
	float2 next = ray != 0.0 ? (float2(tile) + float2(advance > 0) - origin) * inverse : 1e30;
	const float sliceHeight = (info.lowCloudTopAltitude - info.lowCloudBaseAltitude) / CloudWeatherSlices;
	const float base = info.lowCloudBaseAltitude, diameter = info.cloudCurvatureRadius;
	const float startRadiusDelta = dot(eye.xy, eye.xy) + (eye.z - base) * (diameter + eye.z + base);
	const float twiceAxis = 2.0 * dot(eye, direction) + diameter * direction.z;
	[loop] while (t < last && all(uint2(tile) < CloudWeatherTiles))
	{
		const uint occupied = ~TexWeatherCloudBounds.Load(int3(tile, 0));
		const float stop = min(last, min(next.x, next.y));
		if (occupied != 0u) {
			// Squared radius is quadratic along the ray. Its minimum may
			// lie between the two faces, including for a grazing sky ray.
			const float tangent = clamp(-0.5 * twiceAxis, t, stop);
			const float3 times = float3(t, tangent, stop);
			const float3 radiusDelta = startRadiusDelta + times * (twiceAxis + times);
			const float2 heights = float2(firstbitlow(occupied), firstbithigh(occupied) + 1) * sliceHeight + float2(-1.0, 1.0);
			const float2 limits = heights * (diameter + 2.0 * base + heights);
			if (radiusDelta.y <= limits.y && max(radiusDelta.x, radiusDelta.z) >= limits.x)
				return t;
		}
		const bool2 crossed = next <= stop;
		tile += int2(crossed) * advance;
		next += float2(crossed) * abs(inverse);
		t = stop;
	}
	return end;
}
#	endif

bool CloudWeatherEmptyAt(float3 position, CloudLayer cloud, VolumetricCloudData info, WeatherDensityParameters parameters)
{
	const float altitude = WeatherCloudAltitude(position, parameters.curvatureRadius);
	if (altitude <= cloud.lowestAltitude || altitude >= cloud.highestAltitude)
		return true;
	const uint slice = CloudWeatherSlice(altitude, parameters.baseAltitude, info.lowCloudTopAltitude);
	const float2 field = (position.xy - parameters.windOffset) * GAME_UNIT_TO_M;
#	ifdef WEATHER_COLUMNS_ONLY
	const bool columnsOnly = true;
#	else
	const bool columnsOnly = (FiniteCloudWeather & WeatherColumnsOnly) != 0u;
#	endif
	[branch] if (columnsOnly)
	{
		// Columns and their transported bodies share one finite footprint.
		const float2 columnUV = WeatherColumnTileUV(field);
		if (any(columnUV < 0.0) || any(columnUV >= 1.0))
			return true;
		const uint empty = TexWeatherCloudBounds.Load(int3(int2(columnUV * CloudWeatherTiles), 0));
		return (empty & (1u << slice)) != 0u;
	}
	const float2 uv = (field * parameters.weatherFrequency - ProfileOriginUV + 0.5);
	const int2 tile = int2(floor(frac(uv) * CloudWeatherTiles));
	uint empty = TexWeatherCloudBounds.Load(int3(tile + int2(WeatherProfileMaskOffset, 0), 0));
	if ((FiniteCloudWeather & WeatherHasColumns) != 0u) {
		const float2 columnUV = WeatherColumnTileUV(field);
		if (all(columnUV >= 0.0) && all(columnUV < 1.0))
			empty &= TexWeatherCloudBounds.Load(int3(int2(columnUV * CloudWeatherTiles), 0));
	}
	return (empty & (1u << slice)) != 0u;
}
#endif

#endif
