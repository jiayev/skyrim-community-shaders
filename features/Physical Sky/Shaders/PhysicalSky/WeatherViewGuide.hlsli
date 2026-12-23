#ifndef PHYSICAL_SKY_WEATHER_VIEW_GUIDE
#define PHYSICAL_SKY_WEATHER_VIEW_GUIDE

static const uint WeatherGuideTile = 4u;
static const uint WeatherGuideBinStride = 2u;
static const uint WeatherGuideSamples = 1u;
static const uint WeatherGuideHalo = 2u;
static const float WeatherGuideRate = 0.011;
static const float WeatherGuideOffset = (3.0 / (60.0 / 16384.0)) / GAME_UNIT_TO_M;
static const uint WeatherGuideWords = 32u;
static const uint WeatherGuideRim = 8u;
static const uint WeatherGuideBuildHalo = 6u;

uint2 WeatherGuideSize()
{
	return (uint2(VolumetricCloudBuffer[0].lowFrameDim) + WeatherGuideTile - 1u) / WeatherGuideTile;
}

uint WeatherGuideBin(float distance)
{
	return min(uint(max(log2(1.0 + distance / WeatherGuideOffset) / WeatherGuideRate, 0.0)), 32u * WeatherGuideWords - 1u);
}

float WeatherGuideDistance(uint bin)
{
	return (exp2(float(bin) * WeatherGuideRate) - 1.0) * WeatherGuideOffset;
}

#if defined(WEATHER_VIEW_GUIDED)
Texture3D<uint> WeatherViewGuide : register(t121);

struct WeatherGuideCursor
{
	uint word, bits;
	float runEnd, clearEnd;
};

bool WeatherGuideClear(uint2 pixel, float begin, float end, inout WeatherGuideCursor cursor)
{
	if (begin >= WeatherGuideDistance(32u * WeatherGuideWords - 1u))
		return false;
	if (end < cursor.clearEnd)
		return true;
	if (begin < cursor.runEnd)
		return false;

	const uint first = WeatherGuideBin(begin);
	const uint last = WeatherGuideBin(end);
	const uint word = first >> 5u;
	if (word != cursor.word) {
		cursor.word = word;
		cursor.bits = WeatherViewGuide.Load(int4(pixel / WeatherGuideTile, word, 0));
	}
	const uint shift = first & 31u;
	const uint remainder = cursor.bits >> shift;
	const bool occupied = (remainder & 1u) != 0u;
	const uint change = min(uint(firstbitlow(occupied ? ~remainder : remainder)), 32u - shift);
	cursor.runEnd = WeatherGuideDistance(first + change);
	if (!occupied) {
		if (word == (last >> 5u)) {
			const uint range = ((2u << (last & 31u)) - 1u) & (~0u << shift);
			if ((cursor.bits & range) == 0u) {
				cursor.clearEnd = cursor.runEnd;
				return true;
			}
		} else if (cursor.runEnd > begin) {
			cursor.clearEnd = cursor.runEnd;
			return true;
		}
	}
	return false;
}
#endif

#if defined(WEATHER_VIEW_GUIDE_PASSES)
Texture3D<uint> RawWeatherViewGuide : register(t121);
RWTexture3D<uint> RWWeatherViewGuide : register(u7);

// Each group covers one mask word. Horizon tiles with longer intervals can
// run their words concurrently instead of serializing the entire column.
[numthreads(8, 8, 1)] void buildWeatherViewGuide(uint3 id : SV_DispatchThreadID) {
	if (any(id.xy >= WeatherGuideSize()))
		return;
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	const uint tileWidth = CloudTraceStride() * WeatherGuideTile;
	const uint2 native = min(id.xy * tileWidth + tileWidth / 2u,
		uint2(info.activeFrameDim) - 1u);
	const float3 ray = CloudScreenRay(native);
	const float3 eye = FrameBuffer::CameraPosAdjust.xyz - float3(0, 0, info.bottomZ);
	const CloudLayer layer = GetCloudLayer(info);
	const WeatherDensityParameters parameters = MakeWeatherDensityParameters(info);
	const CloudRaySegments segments = GetWeatherRaySegments(eye, ray, info);
	const uint first = id.z * 32u;
	const uint last = first + 31u;
	const uint2 nearBins = uint2(max(int(WeatherGuideBin(max(segments.nearSegment.x, 0.0))) - int(WeatherGuideBuildHalo), 0),
		min(WeatherGuideBin(max(segments.nearSegment.y, 0.0)) + WeatherGuideBuildHalo, 32u * WeatherGuideWords - 1u));
	const uint2 farBins = uint2(max(int(WeatherGuideBin(max(segments.farSegment.x, 0.0))) - int(WeatherGuideBuildHalo), 0),
		min(WeatherGuideBin(max(segments.farSegment.y, 0.0)) + WeatherGuideBuildHalo, 32u * WeatherGuideWords - 1u));
	const bool nearHit = segments.nearSegment.y > segments.nearSegment.x && nearBins.y >= first && nearBins.x <= last;
	const bool farHit = segments.farSegment.y > segments.farSegment.x && farBins.y >= first && farBins.x <= last;
	uint bits = 0u;
	if (nearHit || farHit) {
		const uint lo = max(first, nearHit ? nearBins.x : farBins.x);
		const uint hi = min(last, farHit ? farBins.y : nearBins.y);
		[loop] for (uint bin = lo; bin <= hi; bin += WeatherGuideBinStride)
		{
			[loop] for (uint sub = 0u; sub < WeatherGuideSamples; ++sub)
			{
				const float node = float(bin) + (float(sub) + 0.5) * (float(WeatherGuideBinStride) / WeatherGuideSamples);
				const float distance = (exp2(node * WeatherGuideRate) - 1.0) * WeatherGuideOffset;
				const float3 pos = eye + distance * ray;
				[branch] if (!CloudWeatherEmptyAt(pos, layer, info, parameters))
				{
					float4 weather;
					float3 body, anvil;
					float2 peak, height;
					const float margin = min(0.32, 0.04 + distance * GAME_UNIT_TO_M * 0.000005 * WeatherGuideTile);
					const WeatherOpticalSample sample = SampleWeatherOptics(pos, layer, parameters, 1.6, 3u,
						weather, body, anvil, peak, height, 8.0, true, -margin, true);
#	ifdef WEATHER_COLUMNS_ONLY
					if (sample.extinction.x > 0.0 || sample.edge.x >= -margin)
#	else
					if (any(sample.extinction > 0.0) || any(sample.edge >= -margin))
#	endif
					{
						bits |= ((1u << WeatherGuideBinStride) - 1u) << (bin - first);
						break;
					}
				}
			}
		}
	}
	RWWeatherViewGuide[id] = bits;
}

static const uint WeatherGuideGroupWidth = 8u;
static const uint WeatherGuideSharedWidth = WeatherGuideGroupWidth + 2u * WeatherGuideHalo;
groupshared uint WeatherGuideShared[WeatherGuideSharedWidth * WeatherGuideSharedWidth];

// Expand the sampled support into neighbouring trace tiles and distance bins,
// including the partial word at either end of the current segment.
[numthreads(8, 8, 1)] void dilateWeatherViewGuide(uint3 id : SV_DispatchThreadID, uint2 local : SV_GroupThreadID, uint lane : SV_GroupIndex) {
	const uint2 size = WeatherGuideSize();
	const int2 origin = int2(id.xy - local) - int(WeatherGuideHalo);
	[unroll] for (uint load = 0u; load < (WeatherGuideSharedWidth * WeatherGuideSharedWidth + 63u) / 64u; ++load)
	{
		const uint index = lane + 64u * load;
		if (index < WeatherGuideSharedWidth * WeatherGuideSharedWidth) {
			const int2 pixel = clamp(origin + int2(index % WeatherGuideSharedWidth, index / WeatherGuideSharedWidth), 0, int2(size) - 1);
			const uint bits = RawWeatherViewGuide.Load(int4(pixel, id.z, 0));
			const uint before = RawWeatherViewGuide.Load(int4(pixel, int(id.z) - 1, 0));
			const uint after = RawWeatherViewGuide.Load(int4(pixel, id.z + 1u, 0));
			WeatherGuideShared[index] = bits | (bits << 1u) | (bits >> 1u) | (bits << 2u) | (bits >> 2u) |
			                            (before >> 31u) | (before >> 30u) | (after << 31u) | (after << 30u);
		}
	}
	GroupMemoryBarrierWithGroupSync();
	if (any(id.xy >= size))
		return;
	uint result = 0u;
	[unroll] for (uint y = 0u; y <= 2u * WeatherGuideHalo; ++y)
		[unroll] for (uint x = 0u; x <= 2u * WeatherGuideHalo; ++x)
			result |= WeatherGuideShared[(local.y + y) * WeatherGuideSharedWidth + local.x + x];
	RWWeatherViewGuide[id] = result;
}
#endif

#endif
