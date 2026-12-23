#ifndef PHYSICAL_SKY_CLOUD_BODY_HLSLI
#define PHYSICAL_SKY_CLOUD_BODY_HLSLI

// The cubic spline reaches up to two adjacent texels across a bounds-tile face.
static const uint CloudColumnFilterPadding = 2u;

struct CloudColumnFilter
{
	float2 lowUV;
	float2 highUV;
	float2 highWeight;
};

CloudColumnFilter MakeCloudColumnFilter(float2 uv, uint2 size)
{
	const float2 inverseSize = rcp(max(float2(size), 1.0));
	const float2 texel = uv * size - 0.5;
	const float2 f = frac(texel);
	const float2 t = 1.0 - f;
	const float2 outerLow = t * t * t * (1.0 / 6.0);
	const float2 outerHigh = f * f * f * (1.0 / 6.0);
	const float2 innerLow = 2.0 / 3.0 - f * f * (1.0 - 0.5 * f);
	const float2 lowWeight = outerLow + innerLow;
	const float2 highWeight = 1.0 - lowWeight;

	// Pair adjacent spline weights so four hardware bilinear samples
	// reconstruct the sixteen texels. Clamp the pairs at finite map edges.
	const float2 center = floor(texel) + 0.5;
	const float2 first = 0.5 * inverseSize;
	CloudColumnFilter filter;
	filter.lowUV = clamp((center - outerLow / lowWeight) * inverseSize, first, 1.0 - first);
	filter.highUV = clamp((center + 1.0 + outerHigh / highWeight) * inverseSize, first, 1.0 - first);
	filter.highWeight = highWeight;
	return filter;
}

float4 SampleCloudColumnMoments(Texture2D<float4> field, SamplerState state, CloudColumnFilter filter)
{
	const float4 low = lerp(field.SampleLevel(state, filter.lowUV, 0),
		field.SampleLevel(state, float2(filter.highUV.x, filter.lowUV.y), 0), filter.highWeight.x);
	const float4 high = lerp(field.SampleLevel(state, float2(filter.lowUV.x, filter.highUV.y), 0),
		field.SampleLevel(state, filter.highUV, 0), filter.highWeight.x);
	return lerp(low, high, filter.highWeight.y);
}

// Sixteen samples of retained updraft air and a conservative height bound.
static const uint BodyLevels = 16u;
static const float BodyHeight = 5700.0;
static const float BodyMaxLift = 520.0;
static const float BodyFeederSpacing = 1320.0;
static const uint WeatherHasBody = 8u;

uint2 BodyTile(uint level, uint width) { return uint2(level & 7u, level >> 3u) * width; }

// Concentrate vertical samples near the condensation level, where shallow
// clouds can occupy just a few hundred metres.
float BodySampleHeight(float index)
{
	// Continue along the tangent above 2992.5 m. This keeps the
	// uppermost sample within 23 m of the top of the layer.
	return index < 10.5 ? index * (33. + 24. * index) : 2992.5 + 537. * (index - 10.5);
}

float BodySampleIndex(float z)
{
	return z < 2992.5 ? (sqrt(1089. + 96. * max(z, 0.)) - 33.) / 48. - .5 : 10. + (z - 2992.5) / 537.;
}

float SampleBodyAir(Texture2D<float> atlas, SamplerState state, uint width, float2 uv, float z)
{
	const float layer = clamp(BodySampleIndex(z), 0.0, float(BodyLevels - 1u));
	const uint lo = uint(layer);
	const float2 texel = clamp(uv * width, 0.5, float(width) - 0.5);
	const float invSize = 1.0 / (8.0 * width);
	const float a = atlas.SampleLevel(state, (BodyTile(lo, width) + texel) * invSize, 0);
	const float b = atlas.SampleLevel(state, (BodyTile(min(lo + 1u, BodyLevels - 1u), width) + texel) * invSize, 0);
	const float lowZ = BodySampleHeight(lo + 0.5);
	const float dz = BodySampleHeight(lo + 1.5) - lowZ;
	return lerp(a, b, saturate((z - lowZ) / dz));
}

// Zero extension across the half-texel rim of the published inlet.
float4 ReadCloudSource(Texture2D<float4> field, SamplerState state, float2 uv)
{
	uint2 size;
	field.GetDimensions(size.x, size.y);
	const float2 fade = saturate(min(uv, 1.0 - uv) * (2.0 * size));
	return SampleCloudColumnMoments(field, state, MakeCloudColumnFilter(uv, size)) * (fade.x * fade.y);
}

// RGB encodes upstream displacement in units of the periodic simulation
// domain. Interpolate time separately from the 32 vertical slices per frame.
float4 ReadConvectiveAir(Texture3D<float4> air, SamplerState wrapSampler, float2 xy, float level, float phase)
{
	const float frame = 24.0 * frac(phase);
	const float4 a = air.SampleLevel(wrapSampler, float3(xy, (floor(frame) + level) / 24.0), 0);
	const float4 b = air.SampleLevel(wrapSampler, float3(xy, (fmod(floor(frame) + 1.0, 24.0) + level) / 24.0), 0);
	return lerp(a, b, frac(frame));
}

#endif
