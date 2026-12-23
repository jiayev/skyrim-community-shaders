#ifndef PHYSICAL_SKY_CLOUD_SHAPE_HLSLI
#define PHYSICAL_SKY_CLOUD_SHAPE_HLSLI

#include "PhysicalSky/CloudNoise.hlsli"
#include "PhysicalSky/Cumulus.hlsli"

Texture2D<float4> TexCloudWeather : register(t6);
Texture3D<float2> TexConvection : register(t72);
Texture2D<uint> TexConvectionMask : register(t73);
Texture3D<float4> NoiseVoxel : register(t76);
Texture2D<float4> TexCloudColumns : register(t86);
#if defined(WEATHER_COLUMN_CACHE) || defined(WEATHER_MIXED_VIEW_GUIDED)
Texture2D<float4> TexFilteredCloudColumns : register(t118);
#endif
Texture3D<float4> TexWeatherCurl : register(t104);
Texture3D<float> TexWeatherWorley : register(t107);
Texture2D<float4> TexWeatherProfiles : register(t108);
Texture3D<float4> TexConvectiveTransport : register(t116);
Texture2D<float4> TexCloudBody : register(t117);
Texture3D<float4> TexCumulusMaterial : register(t74);

// This lattice uses a local tangent plane for Skyrim world positions.
static const float2 WeatherLayerDepthMeters = float2(5700.0, 9700.0);
static const float WeatherNoiseSphereRadius = 600000.0;
static const float WeatherNoiseBaseHeight = 1750.0;
static const float WeatherErosionDepth = 0.65;
static const float WeatherDetailPeriod = 575.0;
// The column envelope already supplies the large eddies. These NVDF tiles
// repeat every 1.80 km and 460 m in unwarped, cloud-relative metres.
static const float ColumnCoarseFrequency = 0.32;
static const float ColumnMiddleFrequency = 1.25;
static const float WeatherMinimumCoverageMargin = 0.01;
static const float WeatherDeckType = 0.08;  // Includes the open-cell preset at full spread.
static const float WeatherDeckCeiling = 576.0;
static const float WeatherBaseRiseFraction = 0.09;
static const uint WeatherHasColumns = 4u;
static const uint WeatherColumnsOnly = 16u;
static const uint WeatherHasConvection = 32u;

// R is footprint. G, B and A are its moments of mean depth, billow
// strength and additional possible rise. Heights use ordinary-shell units.
float WeatherColumnDepth(float3 column)
{
	return saturate(column.y / max(column.x, 1e-8)) * WeatherLayerDepthMeters.x;
}

float WeatherColumnCeiling(float4 column)
{
	return saturate((column.y + column.w) / max(column.x, 1e-8)) * WeatherLayerDepthMeters.x;
}

float4 SampleCloudColumnMap(float2 mapPosition, uint flags, bool useColumnCache = false)
{
	const float2 uv = mapPosition + 0.5;
	float4 column = 0.0;
	[branch] if ((flags & WeatherHasColumns) != 0u && all(uv >= 0.0) && all(uv < 1.0))
	{
#if defined(WEATHER_COLUMN_CACHE) || defined(WEATHER_MIXED_VIEW_GUIDED)
#	ifdef WEATHER_MIXED_VIEW_GUIDED
		[branch] if (useColumnCache)
		{
#	endif
			uint2 size;
			TexCloudColumns.GetDimensions(size.x, size.y);
			const float2 fade = saturate(min(uv, 1.0 - uv) * (2.0 * size));
			column = TexFilteredCloudColumns.SampleLevel(TransmittanceSampler, uv + 0.25 / size, 0) * (fade.x * fade.y);
#	ifdef WEATHER_MIXED_VIEW_GUIDED
		}
		else
		{
			column = ReadCloudSource(TexCloudColumns, TransmittanceSampler, uv);
		}
#	endif
#else
		column = ReadCloudSource(TexCloudColumns, TransmittanceSampler, uv);
#endif
	}
	return column;
}

struct ConvectiveEnvironment
{
	float2 frequency;
	float2 originUV;
	float phase;
	uint flags;
};

// Subgrid stirring redistributes the wet fraction of a mixed sample. Pure
// air of either kind stays pure, and finer variation is bounded by its parent.
float RefineCloudMixture(float parent, float worley)
{
	const float fluctuation = clamp((worley - 0.548) / 0.322, -1.0, 1.0);
	return parent + parent * (1.0 - parent) * fluctuation;
}

// Remap the mixed part of a parcel around a noise-defined saturation point.
// The signed interval [-1, 1] keeps both endpoints. The noise moves its
// zero, and the next band works on the resulting interface.
#if defined(WEATHER_VIEW_GUIDED)
#	define WEATHER_DRY_BAND_REJECTION
bool ErodeCloudBand(inout float margin, float radius, float3 uv, float mip, float strength, bool column, inout float billow, float2 wetLimit, float basal)
#else
float ErodeCloudBand(float margin, float radius, float3 uv, float mip, float strength, bool column, inout float billow, float basal)
#endif
{
	const float x = margin / radius;
	const float profile = 0.5 + 0.5 * x;
	const float4 noise = NoiseVoxel.SampleLevel(TileableSampler, uv, mip);
	const float wisp = lerp(noise.r, noise.g, profile);
	const float lobe = 1.44 * (0.39 - lerp(noise.b, noise.a, profile));
	// On column flanks, keep a narrow contour where the two tracers overlap.
	// Their intersection breaks up long wet sheets into shorter strands.
	const float tracerDistance = abs(wisp - 0.12);
	const float sheet = column ?
	                        1.0 - smoothstep(0.008, 0.055, max(tracerDistance, 0.26 * abs(noise.r - noise.g))) :
	                        1.0 - smoothstep(0.015, 0.10, tracerDistance);
	const float filament = (0.78 * sheet - 0.29) * (1.0 - smoothstep(1.5, 4.0, mip));
	const float mixing = 1.0 - smoothstep(0.20, 0.85, billow);
	// Mixed air retains a recessed part of the lobe and the folded wet
	// sheet. Either can reach the surface within the parent mixing band.
	const float mixedFront = max(lobe - 0.50, filament);
	// In the mixed base, use the full NVDF tracer instead of extracting
	// a narrow filament. Both endpoints stay inside the .562 dry bound.
	const float tracer = 0.55 * (0.071 - wisp) / (0.071 + wisp);
	const float displacement = strength * lerp(lerp(lobe, mixedFront, mixing), tracer, basal);
#ifdef WEATHER_DRY_BAND_REJECTION
	const float numerator = x + displacement;
	const float denominator = 1.0 + displacement * x;
	// With a positive denominator, test whether the remaining bands can
	// reach saturation before dividing or updating their billow state.
	if (wetLimit.y > 0.0 && (numerator + 2e-5) * wetLimit.y < wetLimit.x * denominator)
		return false;
#endif
	// Taper the state passed to the next band at both support endpoints.
	billow = saturate(billow + strength * 1.75 * (1.0 - x * x) * lobe);
#ifdef WEATHER_DRY_BAND_REJECTION
	margin = radius * numerator / denominator;
	return true;
#else
	return radius * (x + displacement) / (1.0 + displacement * x);
#endif
}

// Filtering admits some water on the dry side of the interface. The
// guided march instead uses early rejection against zero condensate.
#if defined(WEATHER_CUMULUS_FAST) || defined(WEATHER_CUMULUS_QUALITY) || (defined(WEATHER_MIXED_SUN_MARCH) && !defined(WEATHER_MIXED_VIEW_GUIDED))
#	define WEATHER_FILTERED_INTERFACE
#endif

float ResolveWeatherInterface(float margin, float3 position, float mip, float strength, float billow,
	float width = 1.0, bool column = true, bool needDryEdge = true, float crownFilter = 0.0, float basal = 0.,
	float developedFilter = 0.)
{
	float erodedMargin = margin;
#ifndef CLOUD_MAIN_DISPATCH
	[branch] if (mip < 2.2 && strength > 0.0 && margin < 1.0 && margin > -width)
	{
#else
	[branch] if (strength > 0.0 && margin < 1.0 && margin > -width)
	{
#endif
		const float coreFloor = 2.0 * margin - 1.0;
		// Each band filters its own world period against the same ray footprint.
		const float middleFrequency = column ? ColumnMiddleFrequency : 0.75;
		const float3 uv = position / WeatherDetailPeriod;
#ifdef WEATHER_DRY_BAND_REJECTION
		// Invert the remaining bands at zero using their largest possible
		// positive displacement. Keep the thresholds as ratios of two floats.
		const float cap = 0.562 * strength;
		const float enabled = !needDryEdge && strength <= 1.0 && coreFloor <= 0.0 ? 1.0 : 0.0;
		const float2 afterCoarse = float2(-0.57 * 1.38 * cap, enabled * (1.0 + 0.38 * cap * cap));
		if (column) {
			if (!ErodeCloudBand(margin, width, uv * ColumnCoarseFrequency, mip + log2(ColumnCoarseFrequency), strength, true, billow, afterCoarse, basal))
				return -1.0;
		}
		const float midWidth = column ? 0.57 * width : width;
		[branch] if (abs(margin) < midWidth)
		{
			const float2 afterMiddle = float2(-0.38 * cap, enabled);
			if (!ErodeCloudBand(margin, midWidth, uv.yzx * middleFrequency + 0.31,
					mip + log2(middleFrequency), strength, column, billow, afterMiddle, basal))
				return -1.0;
			const float fineWidth = 0.38 * midWidth;
			[branch] if (mip < 1.0 && abs(margin) < fineWidth)
			{
				if (!ErodeCloudBand(margin, fineWidth, uv.zxy * 4.0 + 0.37, mip + 2.0, strength, column, billow, float2(0.0, enabled), basal))
					return -1.0;
			}
		}
#else
		if (column)
			margin = ErodeCloudBand(margin, width, uv * ColumnCoarseFrequency, mip + log2(ColumnCoarseFrequency), strength, true, billow, basal);
		const float midWidth = column ? 0.57 * width : width;
		[branch] if (abs(margin) < midWidth)
		{
			margin = ErodeCloudBand(margin, midWidth, uv.yzx * middleFrequency + 0.31,
				mip + log2(middleFrequency), strength, column, billow, basal);
			const float fineWidth = 0.38 * midWidth;
			[branch] if (mip < 1.0 && abs(margin) < fineWidth)
			{
#	ifdef WEATHER_FILTERED_INTERFACE
				// A growing march footprint crosses mip one in the middle of
				// the cloud. Fade both the displacement and the gain it drives.
				const float fineStrength = strength * (1.0 - smoothstep(0.8, 1.0, mip));
				margin = ErodeCloudBand(margin, fineWidth, uv.zxy * 4.0 + 0.37, mip + 2.0, fineStrength, column, billow, basal);
#	else
				margin = ErodeCloudBand(margin, fineWidth, uv.zxy * 4.0 + 0.37, mip + 2.0, strength, column, billow, basal);
#	endif
			}
		}
#endif
		// Across a coherent liquid front condensate rises over a shorter
		// mixing distance than in the surrounding diluted parcel.
		float gain = strength * lerp(lerp(1.0, 5.0, billow), 1.95, basal);
#ifdef WEATHER_FILTERED_INTERFACE
		// Box average of max(margin, 0) across the saturation boundary.
		// A displaced crown crosses it in a fraction of a stride. Widen the
		// footprint there and keep the gain from sharpening it back to a step.
#	ifdef WEATHER_CUMULUS_FAST
		const float halfWidth = lerp(0.24, 0.54, crownFilter);
#	elif defined(WEATHER_CUMULUS_QUALITY)
		const float halfWidth = lerp(0.16, 0.44, crownFilter);
#	elif defined(WEATHER_MIXED_SUN_MARCH)
		const float halfWidth = 0.22;
#	else
		const float halfWidth = 0.16;
#	endif
		const float radius = halfWidth * saturate(2.0 * VolumetricCloudBuffer[0].marchStepScale);
		erodedMargin = margin;
		const float ramp = saturate(0.5 + 0.5 * margin / max(radius, 1e-6));
		if (abs(margin) < radius)
			margin = radius * ramp * ramp;
		gain *= 1.0 - 1.5 * radius;
#endif
		const float wet = saturate(margin);
		margin += (wet * (1.0 - wet) * gain) / (1.0 + wet * gain);
		margin = max(margin, coreFloor);
	}
	// Integrate a parabolic footprint on the eroded front before the
	// condensate gain. Its dry limit stays inside the -1 rejection bound.
	// The old ramp returns signed distance outside its support. Blend
	// only its positive part with coverage to avoid a jump at -radius.
	if (developedFilter > 0.) {
		const float radius = lerp(.45, 1.17, developedFilter);
		const float coverage = smoothstep(0.44 - radius, 0.44 + radius, erodedMargin);
		margin = lerp(max(0., margin), coverage, developedFilter);
	}
	return margin;
}
#undef WEATHER_DRY_BAND_REJECTION

float WeatherDryThreshold(float displacement, float width)
{
	// Compose the inverse remaps at zero for radii width, 0.57 * width
	// and 0.38 * 0.57 * width. Keep a small guard against rounding.
	const float d2 = displacement * displacement;
	return -width * displacement * (1.7866 + 0.38 * d2) / (1.0 + 1.1666 * d2) - 1e-5;
}

bool WeatherInterfaceCanCondense(float margin, float strength, float width)
{
	if (margin >= 0.0)
		return true;
	if (strength <= 0.0)
		return false;
	if (strength > 1.0 || width <= 0.0)
		return true;
	// UNORM lobe noise raises the interface by at most 1.44 * 0.39.
	// The folded sheet's maximum is 0.49. Invert the three bounded remaps
	// from the saturation point to find the earliest possible wet margin.
	return margin >= WeatherDryThreshold(0.562 * strength, width);
}

uint CloudBodyWidth()
{
	uint w, h;
	TexCloudBody.GetDimensions(w, h);
	return w;
}

float BodyBound(float2 map)
{
	const float2 uv = map + 0.5;
	if (any(uv < 0.0) || any(uv >= 1.0))
		return 0.0;
	const uint width = CloudBodyWidth();
	const int2 cell = (int2)floor(uv * width - 0.5);
	float bound = 0.0;
	[unroll] for (int y = 0; y < 2; ++y)
		[unroll] for (int x = 0; x < 2; ++x)
			bound = max(bound, TexCloudBody.Load(int3(clamp(cell + int2(x, y), 0, int(width) - 1), 0)).r);
	return bound;
}

#if defined(WEATHER_VIEW) && defined(WEATHER_CUMULUS_QUALITY) && !defined(WEATHER_NO_DIRECTIONAL_LIGHT) && !defined(WEATHER_VIEW_GUIDED)
static const bool CumulusPreciseView = true;
#else
static const bool CumulusPreciseView = false;
#endif

float4 SampleCumulusMaterial(float2 uv, float z, bool preciseFilter = false)
{
	const float layer = clamp(BodySampleIndex(z), 0., float(BodyLevels - 1u));
	const float h = (layer + .5) / BodyLevels;
	float4 material;
	uint width, height, levels;
	TexCumulusMaterial.GetDimensions(width, height, levels);
	const float3 f = frac(float3(uv * float2(width, height) - .5, layer));
	if (preciseFilter) {
		// Quantized sampler weights move the steep moisture front in visible
		// steps. Match the FP32 weights on view rays and their sun probes.
		const int3 cell = int3(floor(float3(uv * float2(width, height) - .5, layer)));
		const int3 last = int3(width, height, levels) - 1;
		const int3 lo = clamp(cell, 0, last);
		const int3 hi = clamp(cell + 1, 0, last);
		const float4 c000 = TexCumulusMaterial.Load(int4(lo, 0));
		const float4 c100 = TexCumulusMaterial.Load(int4(hi.x, lo.yz, 0));
		const float4 c010 = TexCumulusMaterial.Load(int4(lo.x, hi.y, lo.z, 0));
		const float4 c110 = TexCumulusMaterial.Load(int4(hi.xy, lo.z, 0));
		const float4 c001 = TexCumulusMaterial.Load(int4(lo.xy, hi.z, 0));
		const float4 c101 = TexCumulusMaterial.Load(int4(hi.x, lo.y, hi.z, 0));
		const float4 c011 = TexCumulusMaterial.Load(int4(lo.x, hi.yz, 0));
		const float4 c111 = TexCumulusMaterial.Load(int4(hi, 0));
		const float4 lower = lerp(lerp(c000, c100, f.x), lerp(c010, c110, f.x), f.y);
		const float4 upper = lerp(lerp(c001, c101, f.x), lerp(c011, c111, f.x), f.y);
		material = lerp(lower, upper, f.z);
	} else {
		material = TexCumulusMaterial.SampleLevel(TransmittanceSampler, float3(uv, h), 0.);
	}
	// For (r^2 - |p-c|^2) / (2R), the difference from a chord over
	// each axis is h^2 f(1-f) / (2R), independent of the sphere centre.
	// Only the rolling solve stores convexity above full development.
	const float dz = min(537., 81. + 48. * floor(layer));  // Difference of adjacent BodySampleHeight values.
	const float3 step = float3(CumulusCellSize, CumulusCellSize, dz);
	const float chord = dot(f * (1. - f), step * step) * (.5 / CumulusReferenceRadius);
	const float shift = chord * saturate(material.w - 1.);
	material.w = saturate(material.w);
	material.z += shift;
	material.x += shift / 175.;
	return material;
}

float CumulusCrownShell(float4 material, float z)
{
	const float growth = smoothstep(0., .24, sqrt(saturate(material.w))) * smoothstep(10., 260., z);
	return growth * (1. - smoothstep(340., 690., abs(material.z)));
}

// Bound the geometric displacement independently of the two mixing bands.
static const float CumulusCrownReach = 210.;
static const float CumulusTowerExpansion = 1.42;
static const float CumulusPWDepth = 150.;  // metres per unit of PW moisture margin
static const float CumulusCrestContrast = 2.8;
static const float CumulusTowerFull = .74;

// The wet front starts rolling before it has enough lift to sustain a
// full tower. Keep the inlet flat and hand the crown back to the tower
// as the same parcel deepens.
float CumulusDevelopingHead(float compact, float z)
{
	return smoothstep(.008, .094, compact) * (1. - smoothstep(.38, .64, compact)) * smoothstep(140., 575., z);
}

float CumulusLobeWeight(float compact)
{
	return smoothstep(.003, .076, compact);
}

float CumulusHeadMaturity(float compact, float z)
{
	return smoothstep(CumulusTowerFull, 1., compact) * saturate((z - CumulusInletHeight) / 620.);
}

// Follow the local material surface from the stem into the crown.
// A tetrahedral stencil estimates the inward gradient in world metres.
// Sample the smooth parcel here, before the per-cell chord correction.
float3 CumulusBranchAxis(float2 uv, float2 frequency, float z, float compact)
{
	const float maturity = max(CumulusHeadMaturity(compact, z), .34 * CumulusDevelopingHead(compact, z));
	[branch] if (maturity <= 0.) return 0.;

	const float radius = 135.;
	const float3 corners[4] = {
		float3(-1., -1., 1.), float3(1., -1., -1.),
		float3(-1., 1., -1.), float3(1., 1., 1.)
	};
	float3 gradient = 0.;
	[unroll] for (uint i = 0u; i < 4u; ++i)
	{
		const float3 offset = corners[i] * radius;
		const float layer = (BodySampleIndex(z + offset.z) + .5) / BodyLevels;
		const float3 site = float3(uv + offset.xy * frequency, layer);
		gradient += corners[i] * TexCumulusMaterial.SampleLevel(TransmittanceSampler, site, 0.).z;
	}
	gradient = CloudEddyPosition(gradient) / (4. * radius);
	// Dampen the inverse gradient where two updrafts meet or the
	// material is nearly flat. The axis vanishes in a uniform core.
	return gradient * (maturity / (.34 + .78 * dot(gradient, gradient)));
}

// Project partway towards the supporting surface. Bound the shift
// smoothly so a distant root cannot pull a bud across another branch.
float3 CumulusBranchPosition(float3 eddy, float3 axis, float margin, float weight, float limit)
{
	return eddy - axis * (weight * margin * rsqrt(1. + margin * margin / (limit * limit)));
}

struct CumulusFront
{
	float3 eddy;
	float3 source;
	float3 axis;
	float3 shear;
	float4 noise;
	float travel;
	float reach;
	float dilution;
	float height;
};

CumulusFront SampleCumulusFront(float3 eddy, float z, float water, float mip)
{
	CumulusFront front;
	front.eddy = eddy;
	front.source = eddy;
	front.axis = 0.;
	front.height = z;
	front.shear = 210. * sin(eddy.yzx * .00168 - eddy.zxy * .00072);
	const float3 parentUV = (eddy + front.shear) / 3410. + float3(.19, .61, .27);
	front.noise = TexCloudShapeNoise.SampleLevel(TileableSampler, parentUV, max(2., mip - 2.));
	const float feed = smoothstep(.025, .36, water);
	front.reach = lerp(88., CumulusCrownReach, feed);
	// Parcels can sustain the broad front before they can feed a full crown.
	front.dilution = saturate((.72 - water) * 4.);
	const float recession = lerp(112., 68., feed) * smoothstep(80., 530., z);
	front.travel = lerp(-recession, .66 * front.reach, smoothstep(.26, .72, front.noise.r));
	return front;
}

CumulusFront SampleCumulusCrown(float3 eddy, float2 uv, float2 frequency, float z, float4 material, float mip)
{
	const float3 axis = CumulusBranchAxis(uv, frequency, z, material.w);
	const float3 crown = CumulusBranchPosition(eddy, axis, material.z + 60., .95, 203.);
	CumulusFront front = SampleCumulusFront(crown, z, material.y, mip);
	front.source = eddy;
	front.axis = axis;
	return front;
}

// Blend the different cell sizes in G and B across the wet front (R).
// Scale the finer A detail by the local growth of the larger billow.
// The head ramp preserves the mean and RMS relief at the wet front.
float2 CumulusLobeDistances(float4 parent, float front)
{
	const float growth = lerp(parent.g, parent.b, saturate(2.8 * parent.r - .88));
	const float head = .61 * front + 705. * (sqrt(growth) - .457);
	const float detail = (parent.a - .235) * lerp(130., 335., saturate(2.5 * growth));
	return float2(head, .78 * head + detail - 9.);
}

// The cap field and the finer PW field rise by one and two periods
// respectively in eight phase units, at the same speed in eddy space.
float CumulusTowerTravel(CumulusFront front, float surface, float phase, float footprint, float fallback, float maturity)
{
	const float period = 3420.;
	const float3 rise = float3(0., 0., .125 * max(phase, 0.));
	const float3 warp = 180. * (front.noise.gba - .2);
	const float3 parent = front.eddy + .72 * front.shear + .30 * warp;
	const float3 uv = mul(float3x3(.8, -.6, 0., .48, .64, -.6, .36, .48, .8), parent) / period;
	const float cell = TexWeatherCurl.SampleLevel(TileableSampler, uv + float3(.32, .28, .43) - rise, 0.).a;
	// Legacy curl assets have constant alpha one. Use the native PW front.
	if (cell > .95)
		return fallback;

	// Give the connected thermal more weight in diluted air. Keep the
	// slope linear in surface distance so tips have no common cut plane.
	// Fit the whole cap into the skip bound before joining the shoulders.
	const float reach = CumulusCrownReach * CumulusTowerExpansion;
	const float bias = .149;
	const float maxCap = (.95 - .5) / .72 + bias;
	const float wet = .58 * front.travel;
	const float lift = wet + 130. * (front.noise.g + .45 * front.noise.b - .28);
	const float scale = min(346., (reach - lift) / maxCap);
	const float cap = lift + scale * ((cell - .5) / .72 + bias);
	const float primary = (1. + .20 * front.dilution) * surface + CumulusRoundUnion(wet - 127., cap, 245.);
	float head = primary;
	// A second family of caps rises from the wet parcel. Its centres
	// share the supply but inherit only part of the leading cap's relief.
	[branch] if (maturity > 0.)
	{
		const float parcel = lerp(surface + wet, primary, .24);
		const float3 rootSite = CumulusBranchPosition(front.source, front.axis, parcel, .91, 173.);
		const float3 site = rootSite + .41 * front.shear.yzx;
		// A whole tile in eddy Y and Z follows the ascent over one cycle.
		const float peak = TexWeatherCurl.SampleLevel(TileableSampler, site.yzx / 2240. + float3(.24, .54, .11) - rise.zzx, 0.).a;
		const float daughter = parcel + 396. * (peak - CumulusRollMean) + 12.;
		// Preserve the stem in the saddles and taper unsupported tips.
		const float supported = min(daughter, .36 * daughter + .64 * min(primary + 32., surface + 123.));
		const float exposed = smoothstep(-71., 97., -surface);
		head = lerp(primary, CumulusRoundUnion(primary - 82., supported, 131.), maturity * exposed);
	}

	// PW (R) and the broader B billows shape the shoulder. Let G and
	// the shoulder gate the finer A billows from the same sample.
	float rim = head;
	if (footprint < 95.) {
		const float3 stem = CumulusBranchPosition(front.source, front.axis, head, .84, 156.);
		const float3 child = stem + .84 * front.shear.zxy + lerp(.66, .37, maturity) * warp.yzx;
		const float3 fineUV = mul(float3x3(.8, 0., -.6, -.36, .8, -.48, .48, .6, .64), child) * (2. / period);
		const float4 patch = TexCloudShapeNoise.SampleLevel(TileableSampler, fineUV + float3(.43, .32, .67) - 2. * rise, 1.);
		const float shoulder = 335. * (patch.r - .507) + 124. * (patch.b - .18) + 117. * (front.noise.a - .21);
		const float cluster = saturate(3.4 * patch.g + .004 * shoulder);
		float detail = shoulder + lerp(170., 603., cluster) * (sqrt(patch.a) - .46);
		// On a mature shoulder the same PW field feeds groups of rounded
		// lobes. Evaluate them in the warped parcel frame, before the union,
		// so the valleys and the tips can both move the visible front.
		[branch] if (maturity > 0.)
		{
			const float lobe = TexWeatherCurl.SampleLevel(TileableSampler, child.zxy / 1160. + float3(.31, .62, .85), 0.).a;
			// Give exposed buds more lateral relief than sheltered roots.
			const float gain = lerp(198., 395., smoothstep(-10., 125., -surface));
			detail = lerp(detail, .82 * shoulder + gain * (lobe - CumulusRollMean), .91 * maturity);
		}
		// The support penalty steepens the outer face of a mature bud
		// from .68 to 3.08 per metre of head travel. Rescale it to 1.3 to keep the
		// supported edge firm without changing where the tip ends.
		const float fed = .68 * head + min(detail, .47 * detail + 40.);
		const float developing = fed - (1.4 + maturity) * max(0., -head - 16.);
		const float tip = (fed + 2.4 * (head + 16.)) * (1.3 / (.68 + 2.4));
		const float bud = lerp(developing, min(fed, tip), maturity);
		const float fresh = .32 + .68 * saturate(.56 + 3.8 * (front.noise.b - .18) + .0024 * front.travel);
		// Let the root follow the same supply as the bud. A fixed root
		// fills the saddles even where neither adjacent lobe is fed.
		const float root = head - 50. + maturity * (30. + 32. * clamp(detail / 84., -1., 1.));
		// Preserve a continuous bridge to the parent on exposed tips.
		const float exposed = smoothstep(36., 185., -surface);
		const float growth = lerp(fresh, 1. - .42 * exposed, .85 * maturity);
		rim = lerp(head, CumulusRoundUnion(root, bud, 21.), growth * (1. - smoothstep(29., 95., footprint)));
	}
	// Projection keeps the noise coherent along the stem, but it can
	// also flatten the head gradient. Retain a signed contribution from
	// the parcel to resist dry gaps between the root and the tip.
	rim += (surface + 67.) * (.27 * maturity);
	// Keep the upper bound used by CumulusMaterialCanCondense before NVDF.
	return min(rim + lerp(.56, .2, maturity) * clamp(rim, -60., 60.) - surface, reach);
}

// Carry the smaller caps on the same rising parcel. A tile in both
// eddy Y and Z is mostly vertical and closes at the eight-phase wrap.
float CumulusDevelopingTravel(CumulusFront parent, float surface, float phase, float shallow, float footprint)
{
	const float3 site = parent.eddy + .55 * parent.shear + 110. * (parent.noise.gba - .2);
	const float3 rise = float3(0., 1., 1.) * (.125 * max(0., phase));
	const float cap = TexWeatherCurl.SampleLevel(TileableSampler, site / 2600. + float3(.23, .67, .41) - rise, 0.).a;
	if (cap > CumulusRollPeak)
		return shallow;  // Legacy curl assets have constant alpha one.

	const float shoulder = TexWeatherCurl.SampleLevel(TileableSampler, site.zxy / 1150. + float3(.72, .32, .84) - rise.zxy, 0.).a;
	const float bud = TexWeatherCurl.SampleLevel(TileableSampler, site.yzx / 550. + float3(.54, .41, .39) - rise.yzx, 0.).a;
	const float pulse = .28 * shallow + 770. * (cap - .42) - 19. +
	                    418. * (shoulder - .43) + 233. * (bud - .41) * (1. - smoothstep(42., 95., footprint));
	// Keep a connected stem in the hollows. Taper exposed tips inside
	// the shallow displacement bound used by CumulusMaterialCanCondense.
	const float joined = CumulusRoundUnion(.30 * shallow - 110., pulse, 94.);
	const float limit = lerp(CumulusCrownReach, 132., smoothstep(15., 220., -surface));
	return min(joined, limit);
}

// The wider sky and bank probes resolve the first generation only.
float CumulusLobeTravel(CumulusFront parent, float surface, float compact, float phase, float footprint, bool broad = false)
{
	const float front = surface + parent.travel;
	const float2 d = CumulusLobeDistances(parent.noise, front);
	const float lobes = lerp(CumulusRoundUnion(d.x, d.y, 18.), d.x, smoothstep(24., 92., footprint));
	// Limit the longest excursions on developing shoulders. The separate
	// convection volume calls this with zero compactness and keeps its reach.
	const float shallowReach = parent.reach * (1. - .14 * min(parent.dilution, saturate(8. * compact)));
	const float shallow = min(CumulusRoundUnion(front - (broad ? 64. : 68.), lobes, 52.) - surface, shallowReach);
	const float tower = smoothstep(.35, CumulusTowerFull, compact);
	float travel = shallow;
	[branch] if (tower > 0.)
		travel = lerp(shallow, CumulusTowerTravel(parent, surface, phase, footprint, shallow, CumulusHeadMaturity(compact, parent.height)), tower);
	const float growing = CumulusDevelopingHead(compact, parent.height);
	[branch] if (growing > 0.)
		travel = lerp(travel, CumulusDevelopingTravel(parent, surface, phase, shallow, footprint), growing);
	return travel;
}

static const float2 CumulusMixingPeriods = float2(440., 230.);

float2 CumulusMixingLod(float detailMip)
{
	return detailMip + log2(WeatherDetailPeriod / CumulusMixingPeriods);
}

float CumulusMixingTravel(float3 eddy, float2 lod, float4 material, float z, out float roll)
{
	// The maximum of overlapping quadratic caps leaves rounded tips and
	// narrow seams. Reserve the tracer for the smaller, irregular fringe.
	const float cell = TexWeatherCurl.SampleLevel(TileableSampler, eddy.yzx / CumulusMixingPeriods.x + float3(.41, .28, .68), max(0., lod.x)).a;
	const float2 fringe = NoiseVoxel.SampleLevel(TileableSampler, eddy.zxy / CumulusMixingPeriods.y + float3(.23, .47, .81), max(0., lod.y)).ga;
	// Legacy curl textures have constant alpha one. Keep their roll neutral.
	roll = cell > CumulusRollPeak ? 0. : cell - CumulusRollMean;
	// A supported bud can extend well beyond the original parcel.
	// Its tip and root need the same fine relief at full development.
	const float support = CumulusHeadMaturity(material.w, z);
	float travel = roll * CumulusRollTravel;
	[branch] if (support > 0.)
	{
		const float period = 150.;
		// Resolve narrow seams near the eye. Restore the full footprint
		// continuously as the parent billows themselves become unresolved.
		const float bias = .68 * (1. - smoothstep(1.35, 2.45, lod.x));
		const float mip = lod.x - bias + log2(CumulusMixingPeriods.x / period);
		const float peak = TexWeatherCurl.SampleLevel(TileableSampler, eddy.yzx / period + float3(.41, .28, .68), max(0., mip)).a;
		const float child = peak > CumulusRollPeak ? 0. : peak - CumulusRollMean;
		// Spend only the parent's remaining outward reach. Even at the
		// largest child, 123 * (.95 - .389) < 70, so the dry bound holds.
		const float gain = min(47., 123. * (CumulusRollPeak - CumulusRollMean - roll));
		// Recess the seams without spending any more outward reach.
		travel += (child * gain + 13. * min(0., roll)) * support;
	}
	return travel + dot(CumulusFringeMean - fringe, CumulusFringeTravel);
}

// Relative extinction on the wet side of a mature front. The displaced
// margin is a proxy for depth, not a distance bound. Always resolve the
// interface separately, even where the interior has constant extinction.
float CumulusHeadExtinction(float4 material, float z, float surface, out float weight)
{
	weight = CumulusHeadMaturity(material.w, z) * smoothstep(.14, .58, material.y);
	// Use the resolved boundary for entry. With increasing depth,
	// blend towards the smoother parent margin, aligned to the mean
	// advance of the fed crown. Neither margin is a distance bound.
	const float entry = lerp(.95, 1., smoothstep(0., 16., surface));
	const float parent = .36 * saturate((surface + 34.) / 196.);
	const float coarse = lerp(surface, material.z + 86., parent);
	const float interior = saturate((coarse - 40.) / 154.);
	return .55 * entry * (1. - .5 * interior);
}

// The resolved interface controls where water starts. Within it, a short
// chord through a fed lobe samples fresher condensate than a long chord
// through the mixed core. Use the displaced front in metres, before the
// margin saturates. Leave dry margins and the shallow inlet unchanged.
float CumulusParcelWater(float4 material, float z, float surface, float crest, float waterDetail, out float fedHead)
{
	const float supply = smoothstep(.08, .55, material.y);
	fedHead = crest * supply;
	float liquid = lerp(material.y, 1., .45 * fedHead);
	liquid += 1.6 * waterDetail * liquid * (1. - liquid);
	// Keep grazing samples on their original dilute ramp.
	const float head = saturate(2. * material.w - 1.) * saturate((z - CumulusInletHeight) / 620.) *
	                   supply * smoothstep(10., 53., surface);
	const float interior = smoothstep(33., 220., surface);
	return lerp(saturate(liquid), lerp(1., .51, interior), .70 * head);
}

bool CumulusMaterialCanCondense(float4 material, float relief)
{
	const float reach = CumulusCrownReach * (material.w > .19 ? CumulusTowerExpansion : 1.) + CumulusMixingReach;
	const float upper = material.z + reach * relief;
	const float nativeUpper = material.x + 1.1 + relief * (reach / CumulusPWDepth);
	const float margin = lerp(clamp(nativeUpper + CumulusCrestContrast * max(0., nativeUpper), -2., 1.5),
		clamp(upper / (upper < 0. ? 74. : 15.), -2., 1.5), material.w);
	return material.y > 0. && margin > (relief > 0. ? -1.5 : -1.);
}

// Nearby wisps can have a sharp lateral edge even on a nearly horizontal
// ray. Fade the extra resolution before the developed crown takes over.
float CumulusWispWeight(float z, float compact, float metres)
{
	return (1. - smoothstep(.012, .13, compact)) * (1. - smoothstep(260., 560., z)) *
	       (1. - smoothstep(1000., 3200., metres));
}

float2 SampleWeatherColumnLayer(float4 column, float depth, float3 position, float4 shaping,
	float mip, float detailMip, bool skipNoise, ConvectiveEnvironment env, bool needDryEdge = true, float guideEdge = -2.,
	bool occupancyOnly = false, float crownFilter = 0., float2 wispFootprint = 0.)
{
	const float z = position.z;
	const float2 uv = position.xy * env.frequency - env.originUV + .5;
	if (z <= -CumulusBaseAllowance || z >= BodyHeight || any(uv <= 0.) || any(uv >= 1.))
		return float2(0., -1.);

	const bool hasBody = (env.flags & WeatherHasBody) != 0u;
	float4 material = float4(-5., 0., -1450., 0.);
	if (hasBody)
		material = SampleCumulusMaterial(uv, z, CumulusPreciseView);
	// An empty parcel can only be filled by the shallow inlet below.
	[branch] if (material.y <= 0. && ((hasBody && z >= CumulusInletHeight) || column.x <= 0. || z <= 0.)) return float2(0., -1.);

	// The inlet map can resolve a narrower feeder than one weather-volume
	// cell. Reconstruct its dilute parcel from the original moments until
	// the transported material carries enough of that water on its own.
	// A sub-cell feeder can supply the shallow mixing layer. Air higher
	// up must arrive with the connected front, including above a deep inlet.
	const float lift = FeederLift(column);
	const float inletDepth = hasBody ? min(depth, min(CumulusInletHeight, lift)) : depth;
	const float inletBlend = hasBody ? 1. - smoothstep(.01, .06, material.y / max(.001, column.x)) : 1.;
	[branch] if (inletBlend > 0. && column.x > 0. && inletDepth > 0. && z > (hasBody ? -CumulusBaseAllowance : 0.) && z < inletDepth)
	{
		if (occupancyOnly)
			return float2(1., 1.);
		const float water = column.x * saturate(1. - z / max(1e-5, inletDepth));
		const float4 inlet = CumulusMaterial(position, column, float4(-2400., water, lift, 0.), float2(lift, column.x), false, skipNoise);
		material = lerp(material, inlet, inletBlend);
	}
	const float compact = material.w;
	// Use the local parcel rather than the parent midpoint for the filter.
	// Crossing a march boundary must not change the droplet spectrum.
	if (CumulusPreciseView && wispFootprint.x > 0.)
		detailMip = lerp(detailMip, min(detailMip, wispFootprint.y), CumulusWispWeight(z, compact, wispFootprint.x));
	float surface = material.z;
	// The coarse probe and the ray sample must admit the same outer envelope.
	const float shell = skipNoise ? 0. : CumulusCrownShell(material, z);
	const float relief = shell * saturate(shaping.x);
	[branch] if (!CumulusMaterialCanCondense(material, relief)) return float2(0., -1.);
	const float3 eddy = CloudEddyPosition(position);
	float base = z;
	if (!skipNoise && z < shaping.z + .24 * shaping.y + CumulusBaseAllowance) {
		const float parent = TexCumulusParent.SampleLevel(TileableSampler, eddy / 3400., max(0., mip - 2.5));
		const float shoulder = TexCumulusParent.SampleLevel(TileableSampler, eddy / 1740. + float3(.62, .15, .34), max(0., mip - 1.6));
		base += (parent - .5) * 210. + (shoulder - .5) * 115. - compact * (25. + 55. * (1. - material.y));
	}
	base = min((base - shaping.y * (1. - saturate(column.x)) * .24) / max(12., shaping.z), (z + CumulusBaseAllowance) / 24. - 1.);
	[branch] if (base <= (relief > 0. ? -1.5 : -1.)) return float2(0., -1.);
	if (occupancyOnly)
		return float2(1., 1.);

	const float h = saturate(z / max(120., depth));
	const float development = CumulusLobeWeight(compact);
	float crest = 0.;
	float displacement = 0.;
	float waterDetail = 0.;
	[branch] if (relief > 0.)
	{
		// Turrets ride the connected face. A thin or drying shoulder has
		// less room to roll out, and the incoming parcel stays intact at the LCL.
		const CumulusFront parent = SampleCumulusCrown(eddy, uv, env.frequency, z, material, detailMip);
		float travel = parent.travel;
		float mixingTravel = 0.;
		[branch] if (development > 0.)
		{
			const float footprint = exp2(detailMip) * (WeatherDetailPeriod / 128.);
			const float resolved = 1. - smoothstep(60., 185., footprint);
			[branch] if (resolved > 0.)
				travel = lerp(travel, CumulusLobeTravel(parent, surface, compact, env.phase, footprint), development * resolved);
			const float2 lod = CumulusMixingLod(detailMip);
			float roll;
			mixingTravel = CumulusMixingTravel(eddy, lod, material, z, roll);
			waterDetail = relief * development * roll;
		}
		displacement = relief * (travel + development * mixingTravel);
		surface += displacement;
		crest = shell * smoothstep(-60., 145., travel) * smoothstep(0., .5, shaping.x);
	}
	const float active = max(.78 * crest, lerp(saturate(material.y * 1.55) * lerp(.30, .93, smoothstep(.03, .44, h)),
											  max(crest, smoothstep(.12, .74, material.y)), compact));
	const float width = lerp(lerp(74., 23., active), 15., crest);
	// Carry the native PW boundary with the heads. A wet crest crosses
	// saturation over a shorter distance than the surrounding mixed air.
	float native = material.x + displacement / CumulusPWDepth;
	if (!skipNoise && compact < 1.) {
		const float pw = TexCloudShapeNoise.SampleLevel(TileableSampler, eddy.yzx / 940. + float3(.17, .63, .42), max(0., detailMip - .71)).r;
		native += (2.2 - 1.48 * development) * (pw - .5);
	}
	native *= 1. + CumulusCrestContrast * crest;
	float margin = lerp(clamp(min(native, base), -2., 1.5), clamp(min(surface / width, base), -2., 1.5), compact);
	const float shallowCrest = crest * (1. - development);
	[branch] if (shallowCrest > 0. && abs(margin) < 1.5)
	{
		const float furrow = NoiseVoxel.SampleLevel(TileableSampler, eddy / 505. + float3(.41, .28, .68), max(1.2, detailMip)).b;
		margin += (1. - smoothstep(.74, 1.5, abs(margin))) * shallowCrest * 52. * (.39 - furrow) * shaping.x / width;
	}
	if (skipNoise)
		return float2(material.y * saturate(margin), margin);
#ifdef WEATHER_FILTERED_INTERFACE
	// Keep the dry side of the filtered ramp through all three erosion bands.
	[branch] if (margin <= -1.)
#else
	[branch] if (!needDryEdge && !WeatherInterfaceCanCondense(margin, shaping.x, 1.))
#endif
		return float2(0., margin);

	// Fade out below the head and before the local base samples stop.
	// A shallow inlet has zero compactness and keeps the original profile.
	const float baseEnd = min(min(650., CumulusInletHeight), shaping.z + .24 * shaping.y + CumulusBaseAllowance);
	const float basal = smoothstep(.012, 0.155, compact) * (1. - smoothstep(.62 * baseEnd, baseEnd, z)) * saturate(shaping.x);
	float3 site = position;
	[branch] if (basal > 0.)
	{
		// Displace the condensation height and all three Wispy bands with
		// one flow field. The finer bands follow only part of the lift.
		const float above = lerp(z - 45., base * max(12., shaping.z), 0.7);
		const float3 flow = TexWeatherCurl.SampleLevel(TileableSampler,
											  float3(position.xy, 2.5 * above) / 4100., max(0., detailMip - .9))
		                        .rgb -
		                    .5;
		const float folded = above + (1350. + 1550. * smoothstep(50., 320., above)) * flow.z;
		site = lerp(position, float3(position.xy + 2050. * flow.xy, 3.0 * (above + 870. * flow.z)), basal);
		// Removing moisture preserves the earlier dry and occupancy tests.
		margin -= basal * max(0., margin - (folded - 62.) / 330.);
	}
	const float developedFilter = CumulusPreciseView ? smoothstep(.04, 0.36, compact) * smoothstep(70., 300., z) : 0.;
	margin = ResolveWeatherInterface(margin, site, detailMip, shaping.x, active, 1., true, needDryEdge, crownFilter, basal, developedFilter);
	[branch] if (margin <= 0.) return float2(0., margin);

	const float profile = saturate(margin);
	float headWeight;
	const float headExtinction = CumulusHeadExtinction(material, z, surface, headWeight) * profile;
	// Fully supplied heads no longer need droplet noise or the inlet LUTs.
	[branch] if (headWeight >= 1.) return float2(headExtinction, margin);

	// The folded profile already carries the local condensate fraction.
	// Where it fully replaces the droplets, skip the inlet and cap reads.
	float fedHead;
	const float liquid = CumulusParcelWater(material, z, surface, crest, waterDetail, fedHead);
	const float baseWater = (.76 - .32 * liquid) * liquid * profile;
	[branch] if (basal >= 1.) return float2(baseWater, margin);

	// Let the noise footprint vary continuously across the water profile.
	float4 inlet = 0., cap = 0.;
	if (compact < 1.) {
		const float fade = saturate((h - .02) * 33.3333);
		const float2 warp = TexCloudAdjustmentLUT.SampleLevel(TileableSampler, position.xy * .004, 0).gb * 2. - 1.;
		const float3 inletUV = float3(position.xy * .0043545123 + warp * .125 * (1. - fade), (z - 20. + 10. * fade) * .0034834063);
		inlet = TexCloudShapeNoise.SampleLevel(TileableSampler, inletUV, max(profile * 3. - .5, detailMip - (CumulusPreciseView ? 0.68 : .8)));
	}
	if (compact > 0.)
		cap = TexCloudShapeNoise.SampleLevel(TileableSampler, eddy / 275., max(profile * 2.5 - .5, detailMip + (CumulusPreciseView ? 0.12 : 0.)));
	const float4 noise = saturate(lerp(inlet, cap, compact));
	const float height = lerp(h, saturate(z / 710.), compact);
	const float type = .16 + .18 * saturate(column.z / max(.001, column.x));
	const float mixed = ReconstructCloudNoiseDensity(noise, profile, lerp(type, .46, compact), height, 2400.);
	const float lobe = ReconstructCloudNoiseDensity(noise, profile, .72, height, 2400., 0., true);
	const float water = lerp(mixed, lobe, active * compact);
	float lightDensity;
	const float shallow = ShapeCloudBaseDensity(water, h, 6.8, 6., 0., 0., lightDensity);
	float dense = lerp(shallow, pow(saturate(water), .64), compact);
	if (CumulusPreciseView) {
		// Bound the slope of the fractional powers at the first droplets.
		// Match the original value and derivative at the wet end.
		const float onset = saturate(water / 0.026);
		dense *= onset * (2. - onset);
	}
	const float thin = profile * lerp(.45, 1., noise.r) * lerp(.20, .85, smoothstep(0., .55, h));
	// The coverage integral already describes the developed front.
	// Fade out the second, steep droplet remap as the parcel fills.
	const float bulk = 0.82 * developedFilter * smoothstep(.26, .68, compact);
	const float wet = lerp(thin, lerp(dense, .72 * profile, bulk),
		max(compact, smoothstep(.45, .90, max(column.x, material.y))));
	const float headWater = max(wet, profile * (.55 + .27 * noise.r));
	const float droplets = .72 * liquid * lerp(wet, headWater, .62 * fedHead);
	const float extinction = lerp(droplets, baseWater, basal);
	return float2(lerp(extinction, headExtinction, headWeight), margin);
}

#undef WEATHER_FILTERED_INTERFACE

float2 WeatherPeakExtinction(float2 bakedPeaks, float baseType, float3 peaks)
{
	// The first two low-cloud types are stratus and cumulus. The thicker
	// low-cloud types retain their density ratios relative to cumulus.
	const float base = baseType < 0.0  ? bakedPeaks.x * (peaks.x / 0.0015) :
	                   baseType <= 0.2 ? lerp(peaks.x, peaks.y, baseType * 5.0) :
	                                     bakedPeaks.x * (peaks.y / 0.012);
	return float2(base, bakedPeaks.y * (peaks.z / 0.002));
}

float4 ClampCloudWeather(float4 weather)
{
	return float4(saturate(weather.x), clamp(weather.y, -1.0, 1.0), saturate(weather.z), clamp(weather.w, -1.0, 1.0));
}

float3 WeatherNoiseDirection(float2 positionMeters)
{
	const float3 up = float3(0.6315598931, 0.4203667638, -0.6514782309);
	const float3 right = float3(0.7396875121, -0.5785074392, 0.3437899463);
	const float3 forward = float3(0.2323671359, 0.6990142536, 0.6763021421);
	return normalize(up * WeatherNoiseSphereRadius + (positionMeters.x * right + positionMeters.y * forward));
}

float4 SampleCloudWeatherMap(float2 mapPosition, uint addressFlags)
{
	const float2 uv = mapPosition + 0.5;
	float4 weather = ClampCloudWeather(TexCloudWeather.SampleLevel(TileableSampler, uv, 0));
	const bool finiteBase = (addressFlags & 2u) != 0u;
	if (any(uv < 0.0) || any(uv >= 1.0))
		return finiteBase ? 0.0 : float4(weather.xy, 0.0, 0.0);
	// Only finite channels at the outer half texel need a clamped footprint.
	if (any(min(uv, 1.0 - uv) < 0.5 / 512.0)) {
		uint width, height;
		TexCloudWeather.GetDimensions(width, height);
		const float2 halfTexel = 0.5 / float2(width, height);
		const float2 safeUV = clamp(uv, halfTexel, 1.0 - halfTexel);
		const float4 edge = ClampCloudWeather(TexCloudWeather.SampleLevel(TileableSampler, safeUV, 0));
		weather = finiteBase ? edge : float4(weather.xy, edge.zw);
	}
	return weather;
}

float3 WeatherNoiseTileOffset(int2 cell)
{
	uint3 seed = asuint(int3(cell.y, cell.x, cell.y));
	seed = (seed ^ (seed.zxy >> 8u)) * 1103515245u;
	seed = (seed ^ (seed.zxy >> 8u)) * 1103515245u;
	return float3(seed) * (1.0 / 4294967296.0);
}

struct WeatherNoiseTriangle
{
	float3 a, b, c;
	float3 weight;
};

WeatherNoiseTriangle WeatherNoiseTiles(float3 radial, float inverseTile)
{
	const float2 octahedral = radial.xy / dot(abs(radial), float3(1, 1, 1));
	const float2 grid = (0.5 * octahedral + 0.5) * floor((WeatherNoiseSphereRadius + WeatherNoiseBaseHeight) * inverseTile * 2.93);
	const float2 f = frac(grid);
	const bool upper = f.x + f.y >= 1.0;
	const int direction = upper ? -1 : 1;
	const int2 cell = int2(floor(grid)) + (upper ? 1 : 0);
	const float2 edge = upper ? 1.0 - f : f;
	float3 weight = max(float3(1.0 - edge.x - edge.y, edge.y, edge.x) - 0.15, 0.0);
	weight /= dot(weight, float3(1, 1, 1));
	WeatherNoiseTriangle tiles;
	tiles.a = WeatherNoiseTileOffset(cell);
	tiles.b = WeatherNoiseTileOffset(cell + int2(0, direction));
	tiles.c = WeatherNoiseTileOffset(cell + int2(direction, 0));
	tiles.weight = weight;
	return tiles;
}

float WeatherWorley(float3 radial, float sourceAltitude, float inverseTile, float mip, float3 displacement)
{
	const WeatherNoiseTriangle tiles = WeatherNoiseTiles(radial, inverseTile);
	const float3 uvw = (radial * (WeatherNoiseSphereRadius + sourceAltitude) + displacement) * inverseTile;
	float3 noise = 0.0;
	[branch] if (tiles.weight.x > 0.0)
		noise.x = TexWeatherWorley.SampleLevel(TileableSampler, uvw + tiles.a, mip);
	[branch] if (tiles.weight.y > 0.0)
		noise.y = TexWeatherWorley.SampleLevel(TileableSampler, uvw + tiles.b, mip);
	[branch] if (tiles.weight.z > 0.0)
		noise.z = TexWeatherWorley.SampleLevel(TileableSampler, uvw + tiles.c, mip);
	return dot(noise, tiles.weight);
}

float WeatherProfileColumn(float type, uint layer = 0u)
{
	if (layer == 1u && type < 0.0)
		return clamp(127.0 + type * 127.0, 0.0, 127.0);
	return 128.0 + type * 127.0;
}

float4 WeatherTypeProperties(float type, uint layer)
{
	// The last row of each layer stores density, height support, edge width and noise period in 100 m units.
	return TexWeatherProfiles.SampleLevel(TransmittanceSampler,
		float2((WeatherProfileColumn(type, layer) + 0.5) / 256.0, (128.5 + layer * 129.0) / 258.0), 0);
}

float ColumnVapour(float supply, float z, float depth)
{
	// A fully supplied mean column reaches the model saturation value
	// (0.33) at its supported top, with diminishing moisture above it.
	return supply * saturate(1.0 - (1.0 - 0.33) * z / max(depth, 1.0));
}

// One horizontally periodic flow carries warm, moist boundary-layer air
// through the entire weather field. RGB is the upstream displacement and A
// is the retained fraction after mixing with environmental air.
float ConvectiveWaterChange(float3 position, float depth, float coverage, ConvectiveEnvironment env)
{
	const float horizontalPeriod = 7400.0;
	const float layerDepth = WeatherLayerDepthMeters[0];
	const float2 direction = float2(0.8, 0.6);
	const float2 across = float2(-direction.y, direction.x);
	const float2 xy = float2(dot(position.xy, direction), dot(position.xy, across)) / horizontalPeriod;
	const float level = (1.5 + 27.0 * saturate(position.z / layerDepth)) / 32.0;
	const float4 flow = ReadConvectiveAir(TexConvectiveTransport, TileableSampler, xy, level, env.phase);
	const float3 travel = (flow.rgb - 0.5) / float3(1.5, 1.5, 0.85);
	const float2 upstream = position.xy + (travel.x * direction + travel.y * across) * horizontalPeriod;
	const float upstreamHeight = position.z - travel.z * layerDepth;

	const float2 feeder = SampleCloudWeatherMap(upstream * env.frequency - env.originUV, env.flags).xy;
	const float sourceDepth = layerDepth * WeatherTypeProperties(feeder.y, 0u).y;

	// The environment of a new updraft includes air already moistened by
	// its parent cloud. A filled column reaches saturation at its supported
	// top. A sparse column entrains drier air along the same trajectory.
	const float height = saturate(position.z / max(depth, 1.0));
	const float saturation = 0.21 + 0.12 * height;
	// Evaluate the same water profile at both ends of the trajectory. At
	// zero displacement, varying the tracer fraction alone cannot make cloud.
	const float localWater = ColumnVapour(coverage, position.z, depth);
	const float sourceWater = ColumnVapour(feeder.x, upstreamHeight, sourceDepth);
	// The published profile already represents mean condensation. Apply the
	// departure from that mean once, relative to the water available here.
	const float anomaly = flow.a * (sourceWater - localWater) + 0.64 * travel.z;
	return anomaly / max(localWater, saturation);
}

float StormBaseFade(float3 position, float4 shaping, bool skipNoise)
{
	float baseFade = 1.0;
	[branch] if (position.z < shaping.y + shaping.z)
	{
		const float variation = skipNoise ? 0.5 : TexWeatherWorley.SampleLevel(TileableSampler, float3(position.xy / 3500.0, 0.37), 0.0);
		const float above = position.z - shaping.y * (1.0 - variation);
		baseFade = shaping.z > 0.0 ? smoothstep(0.0, shaping.z, above) : step(0.0, above);
	}
	return baseFade;
}

// Rising air and wind-borne ice are independent in a procedural sky.
// Match the ordinary cumulus surface at the inlet. Keep the shape work
// confined to the liquid boundary and sample fine streaks only in ice.
float3 SampleConvectiveVolume(float3 position, float height, float4 shaping, float mip, float detailMip,
	bool skipNoise, ConvectiveEnvironment env, out float2 erosion)
{
	const float2 uv = position.xy * env.frequency - env.originUV + 0.5;
	const float2 material = TexConvection.SampleLevel(TransmittanceSampler, float3(uv, height), 0);
	const float margin = max(material.x, material.y) - 0.035;
	erosion = float2(-1.0, 1.0);
	[branch] if (margin <= 0.0) return 0.0;
	const float peak = 0.002;
	// A coarse probe only has to find a conservative candidate to rewind to.
	[branch] if (detailMip >= 8.0)
	{
		erosion.x = margin;
		return float3(0.1, margin, peak);
	}

	float core = material.x - 0.185;
	float ice = material.y - 0.085;
	[branch] if (!skipNoise && material.x > 0.035 && material.x < 0.66)
	{
		// Convert the mixing ramp into a local surface distance. Roll the
		// billows out from the same displaced wet front as t74.
		const float3 eddy = CloudEddyPosition(position);
		const CumulusFront parent = SampleCumulusFront(eddy, position.z, material.x, detailMip);
		const float front = 1480.0 * core;
		float relief = CumulusLobeTravel(parent, front, 0., env.phase, exp2(detailMip) * 5.0);
		[branch] if (shaping.x > 0.0)
		{
			const float2 fringe = NoiseVoxel.SampleLevel(TileableSampler, eddy.zxy / 635.0, detailMip - 0.5).ba;
			relief += shaping.x * dot(float2(0.38, 0.40) - fringe, float2(93.0, 48.0));
		}
		core += relief * (1.0 / 1480.0);
	}
	[branch] if (!skipNoise && material.y > 0.035)
	{
		const float3 warp = TexWeatherCurl.SampleLevel(TileableSampler, position / 13700.0, max(1.5, mip)).rgb - 0.5;
		// Bend the thin ice strata with the larger eddies. Preserve
		// contrast inside a sheet as well as in its translucent fringe.
		const float3 site = (float3(position.xy, position.z * 4.0) + float3(3300.0, 3300.0, 7600.0) * warp) / 3700.0;
		const float streak = TexWeatherWorley.SampleLevel(TileableSampler, site, mip) - 0.548;
		ice += material.y * clamp(5.0 * warp.z + 2.35 * streak, -0.90, 0.90);
	}
	// No turbulence in one phase can create the other phase.
	const float wet = min(core, material.x - 0.035);
	erosion.x = max(wet, ice) / 0.15;
	const float liquid = saturate(wet / 0.15) * (0.86 - 0.50 * smoothstep(0.58, 0.82, height));
	const float cirrus = saturate(ice / 0.66) * (0.010 + 0.21 * material.y * material.y);
	return float3(max(liquid, cirrus) * StormBaseFade(position, shaping, skipNoise), margin, peak);
}

// B carries available condensate. In mature cells 2*A-1 is the
// fraction still supported from below. Ice can continue past that edge.
// The LUT remains an outer envelope shared with the shadow and tile tests.
float3 SampleStormLayer(float2 weather, float feeder, float3 position, float height, float4 shaping, float mip, float detailMip,
	bool skipNoise, float margin, float2 properties, out float2 erosion)
{
	erosion = float2(-1.0, 1.0);
	if (margin < WeatherMinimumCoverageMargin)
		return 0.0;

	const bool developing = weather.y < 0.0;
	const float lift = weather.x * (developing ? 1.0 : saturate(2.0 * weather.y - 1.0));
	const float h = height / max(properties.y, 0.001);
	// Entrainment increases away from the common base. Only the strongest
	// pulses reach the equilibrium level and a small overshooting dome.
	const float mixing = 0.24 + 0.54 * smoothstep(0.06, 0.82, h);
	const float crown = smoothstep(0.72, 0.96, h);
	// Keep the base near the feeder in R. A displaced peak can overhang
	// dry air as it rises without growing a second stem underneath it.
	const float dryInlet = (1.0 - smoothstep(0.18, 0.72, feeder)) * (1.0 - smoothstep(0.02, 0.70, h));
	float core = lift - mixing - 0.38 * crown - 0.74 * dryInlet;

	// B = lift + (1 - lift) * outflow. Only the excess spreads as ice.
	// Close to saturation the liquid core already fills the junction.
	const float outflow = developing ? 0.0 : saturate((weather.x - lift) / max(0.12, 1.0 - lift));
	const float iceWeight = smoothstep(0.58, 0.82, height);
	const float level = height - (0.736 - 0.022 * outflow);
	const float vertical = level * (level > 0.0 ? 10.5 : lerp(12.0, 3.5, outflow));
	float ice = outflow - 0.21 - vertical * vertical;
	// Only the supplied interface is allowed to move. In particular
	// a detached anvil cannot seed new liquid turrets at its lower rim.
	const float strength = skipNoise ? 0.0 : saturate(shaping.x);
	const bool search = detailMip >= 8.0;
	[branch] if (!skipNoise)
	{
		// Deform several generations of rounded thermals in the moving air
		// mass. Each smaller displacement is bounded by the parent scale.
		const float3 p = CloudEddyPosition(position);
		const float3 warp = TexWeatherCurl.SampleLevel(TileableSampler, p / 15400.0, max(1.5, mip)).rgb - 0.5;
		const float3 site = p + warp * (2700.0 + 3000.0 * shaping.w);
		const float roll = TexWeatherWorley.SampleLevel(TileableSampler, site / 5300.0, mip) - 0.548;
		const float head = CumulusLobeDistance(site, 2280.0, float3(0.21, 0.64, 0.42)) / 2280.0;
		const float bud = CumulusLobeDistance(site.yzx, 970.0, float3(0.55, 0.11, 0.73)) / 970.0;
		float relief = 0.30 * roll + 0.39 * head + 0.20 * bud;
		[branch] if (!search && strength > 0.0)
		{
			const float2 fringe = NoiseVoxel.SampleLevel(TileableSampler, p.zxy / 810.0, detailMip - 0.5).ba;
			relief += strength * dot(float2(0.38, 0.40) - fringe, float2(0.086, 0.045));
		}
		core += relief * (1.0 - 0.67 * crown) * saturate(4.0 * lift);
		// Vertically compressed ice crystals streak out and fade into
		// thin layers away from the divergent updraft.
		const float3 iceUV = float3(position.xy + 2300.0 * warp.xy, position.z * 5.0) / 3700.0;
		const float streak = TexWeatherWorley.SampleLevel(TileableSampler, iceUV, mip) - 0.548;
		ice += saturate(4.0 * outflow) * (0.36 * roll + 0.30 * relief + 0.75 * warp.z + 0.67 * streak);
	}
	// Suppress mixing noise at the exact dry boundary. Search probes use
	// the same parent with room for sub-grid droplets before rewinding.
	const float support = margin - WeatherMinimumCoverageMargin;
	const float wet = min(core, support);
	const float frozen = min(ice, support);
	erosion.x = max(wet, frozen) / 0.15;
	[branch] if (search) return float3(erosion.x > -0.74 ? 0.1 : 0.0, margin, properties.x);
	const float baseFade = StormBaseFade(position, shaping, skipNoise);
	// Ice has lower optical depth and a wider, more translucent transition
	// than the liquid turrets. Avoid counting both phases at their junction.
	const float water = saturate(wet / 0.14) * (0.86 - 0.50 * iceWeight);
	const float cirrus = saturate(frozen / 0.66) * (0.014 + 0.27 * outflow * outflow);
	return float3(max(water, cirrus) * baseFade, margin, properties.x);
}

// The two boundaries of a stratiform layer move together at large scales.
// Smaller eddies displace the inversion more than the inlet, especially in
// stratocumulus. Keep the displacement constant through each vertical column.
float WeatherDeckDensity(float3 position, float coverage, float margin, float profile, float relief, float puff,
	float detail, float mip, float detailMip, out float residual)
{
	residual = margin - WeatherMinimumCoverageMargin;
	if (residual < 0.0 || position.z >= WeatherDeckCeiling)
		return 0.0;

	const float3 site = CloudEddyPosition(float3(position.xy, 0.0));
	const float lift = TexWeatherWorley.SampleLevel(TileableSampler, site / 4900.0, max(mip - 1.0, 0.0)) - 0.548;
	const float cell = TexWeatherWorley.SampleLevel(TileableSampler, site / 1560.0, mip) - 0.548;
	const float ripple = TexWeatherWorley.SampleLevel(TileableSampler, site / 612.0, mip) - 0.548;
	const float eddy = 0.65 * lift + 0.35 * cell;
	const float billow = 0.55 * cell + 0.45 * ripple;
	const float rise = 88.0 * (coverage - 0.55) + 176.0 * eddy + lerp(78.0, 172.0, puff) * billow;
	const float top = clamp(lerp(358.0, 512.0, relief) + detail * rise, 215.0, WeatherDeckCeiling);
	const float base = 79.0 + 152.0 * eddy + 83.0 * billow;
	const float inlet = lerp(1.0, smoothstep(base - 55.0, base + 55.0, position.z), detail);
	const float cap = 1.0 - smoothstep(0.68 * top, top, position.z);
	if (cap * inlet <= 0.0)
		return 0.0;

	// Keep a smooth extinction gradient at the cap even when the baked
	// profile is saturated. Only the water content varies in all three axes.
	residual -= lerp(0.022, 0.34, puff) * (0.48 - 0.6 * cell - 0.4 * ripple);
	const float wet = saturate(residual / lerp(0.40, 0.21, puff));
	const float fine = TexWeatherWorley.SampleLevel(TileableSampler, CloudEddyPosition(position) / 328.0, max(detailMip, mip)) - 0.548;
	const float retention = saturate(0.89 + detail * (0.33 * cell + 0.4 * ripple + (0.22 + 0.43 * puff) * fine));
	return lerp(wet * wet, wet, 0.72 * puff) * pow(saturate(profile), 0.44) * cap * inlet * retention;
}

float3 SampleWeatherLayer(float4 field, uint layer, float bottom, float3 radial, float3 detailPosition, float4 shaping, float mip, float detailMip, bool skipNoise, ConvectiveEnvironment env, out float2 erosion)
{
	erosion = float2(-1.0, 1.0);
	const float2 weather = layer == 0u ? field.xy : field.zw;
	detailPosition.z -= bottom;
	const float layerDepth = WeatherLayerDepthMeters[layer];
	const float height = detailPosition.z / layerDepth;
	if (height < 0.0 || height > 1.0 || weather.x <= 0.0)
		return 0.0;
	[branch] if (layer == 1u && (env.flags & WeatherHasConvection) != 0u) return SampleConvectiveVolume(detailPosition, height, shaping, mip, detailMip, skipNoise, env, erosion);
	const float4 properties = WeatherTypeProperties(weather.y, layer);
	const float altitude = WeatherNoiseBaseHeight + detailPosition.z;
	const float layerRow = 0.5 + layer * 129.0;
	const float2 uv = float2((WeatherProfileColumn(weather.y, layer) + 0.5) / 256.0, (height * 127.0 + layerRow) / 258.0);
	const float2 curve = TexWeatherProfiles.SampleLevel(TransmittanceSampler, uv, 0).rg;
	const float coverage = curve.x;
	float margin = weather.x + coverage - 1.0;

	if (layer == 1u)
		return SampleStormLayer(weather, field.x, detailPosition, height, shaping, mip, detailMip, skipNoise, margin, properties.xy, erosion);

	float baseFade = 1.0;
	// Use physical altitude for the profiles and noise. Softening only attenuates
	// condensate within the base transition, as the parcel rises from the local cloud base.
	[branch] if (margin >= WeatherMinimumCoverageMargin && detailPosition.z < shaping.y + shaping.z)
	{
		float lift = 0.0;
		[branch] if (shaping.y > 0.0)
		{
			const float variation = skipNoise ? 0.5 : TexWeatherWorley.SampleLevel(TileableSampler, float3(detailPosition.xy / 3500.0, 0.37), 0.0);
			lift = shaping.y * (1.0 - variation);
		}
		const float heightAboveBase = detailPosition.z - lift;
		baseFade = shaping.z > 0.0 ? smoothstep(0.0, shaping.z, heightAboveBase) : step(0.0, heightAboveBase);
		[branch] if (baseFade <= 0.0) return 0.0;
	}
	// The shallow end of the profile describes a sheet with variable depth.
	// Preserve its thin margins and seams through the two erosion bands.
	const float rainDeck = saturate(-weather.y) * lerp(0.74, 1.0, smoothstep(0.02, 0.16, height));
	const float shallowSheet = 1.0 - smoothstep(0.095, 0.175, abs(weather.y));
	const float sheetRelief = smoothstep(0.012, 0.092, max(0.0, weather.y));
	// Distinguish smooth Stratus (weather.y <= 0.012) from lumpy puffy Stratocumulus
	// (weather.y ~ 0.025-0.090) across both cell cores and wave rims.
	const float scPuff = shallowSheet * smoothstep(0.012, 0.042, max(0.0, weather.y));
#ifdef WEATHER_DECK_ONLY
	const float deckDensity = WeatherDeckDensity(detailPosition, weather.x, margin, curve.y, sheetRelief, scPuff, shaping.x, mip, detailMip, erosion.x);
	return float3(deckDensity * baseFade, margin, properties.x);
#else
	const float deckWeight = skipNoise ? 0.0 : 1.0 - smoothstep(WeatherDeckType, 0.115, abs(weather.y));
	float deckDensity = 0.0;
	[branch] if (deckWeight > 0.0)
	{
		deckDensity = WeatherDeckDensity(detailPosition, weather.x, margin, curve.y, sheetRelief, scPuff, shaping.x, mip, detailMip, erosion.x);
		if (deckWeight == 1.0)
			return float3(deckDensity * baseFade, margin, properties.x);
	}
	const float stratiform = max(rainDeck, shallowSheet * (1.0 - 0.86 * scPuff));
	// Keep stratus (~260-340 m) and stratocumulus (~360-560 m) in observed boundary-layer depths.
	const float sheetTop = lerp(350.0, 560.0, sheetRelief);
	// Break up the crest of a deep cell while preserving thin cloudy seams in closed decks & wave troughs.
	const float sheetCrest = sheetRelief * smoothstep(0.46 * sheetTop, 0.88 * sheetTop, detailPosition.z) * smoothstep(0.26, 0.54, weather.x);
	const float sheetErosion = lerp(0.022, 0.34, scPuff) + 0.16 * sheetCrest;
	const float heightInColumn = height / max(properties.y, 1e-4);
	// The incoming, saturated part of an updraft resists lateral erosion.
	const float stem = 0.48 * smoothstep(0.36, 0.72, weather.y);
	const float stemDepth = WeatherErosionDepth - 0.13 * stem * (1.0 - smoothstep(0.20, 0.72, heightInColumn));
	const float erosionDepth = lerp(lerp(stemDepth, 0.28, rainDeck), sheetErosion, shallowSheet);

	const float deepConvection = smoothstep(0.28, 0.60, weather.y);
	const float rising = deepConvection * smoothstep(0.24, 0.54, heightInColumn);
	[branch] if (!skipNoise && env.phase >= 0.0 && rising > 0.0 && margin >= WeatherMinimumCoverageMargin)
	{
		const float change = ConvectiveWaterChange(detailPosition, layerDepth * properties.y, weather.x, env);
		margin *= max(0.0, 1.0 + 0.56 * rising * change);
	}
	const float edgeWidth = lerp(max(properties.z, 1e-4), lerp(0.40, 0.14, scPuff), shallowSheet);
	const float dilution = deepConvection * (0.51 * (1.0 - weather.x) + 0.055) * smoothstep(0.18, 0.80, heightInColumn);
	const float condensate = margin - shallowSheet * WeatherMinimumCoverageMargin - dilution;
	erosion.y = 1.0 + shallowSheet * (1.0 - 0.72 * scPuff);
	float shape = saturate(condensate / edgeWidth);
	// The signed Worley residual still varies behind its visible contour. Give
	// moist thermals room for a lobe to cut in before the density saturates.
	const float wetThermal = smoothstep(0.035, 0.11, weather.y) * smoothstep(0.42, 0.69, weather.x);
	const float carvingBand = lerp(0.26, 0.42, wetThermal) * erosionDepth;
	const float profileWidth = lerp(edgeWidth, max(edgeWidth, carvingBand), shaping.x);
	const float activeWidth = shaping.x > 0.0 ? max(profileWidth, 0.5 * (1.0 - erosionDepth)) : edgeWidth;
	const float crown = deepConvection * smoothstep(0.22, 0.64, heightInColumn);
	const float worleyRange = lerp(erosionDepth, max(erosionDepth, 0.88), crown) + max(activeWidth, 0.25);
	erosion.x = (condensate - (skipNoise ? 0.0 : erosionDepth * 0.5)) / profileWidth;
	[branch] if (margin < WeatherMinimumCoverageMargin) return 0.0;
	erosion.x = (condensate - (skipNoise ? 0.0 : erosionDepth)) / profileWidth;
	float coreFloor = -1.0;
	const float liquid = max(smoothstep(0.022, 0.10, weather.y), 0.62 * scPuff);
	[branch] if (!skipNoise && condensate < worleyRange)
	{
		float noise = WeatherWorley(radial, altitude, 0.01 / properties.w, mip, 0.0);
		// Sample an oblique slice of the 3D tile so neighbouring rolls do not
		// carry identical erosion marks every 1050 m along the world axes.
		[branch] if (scPuff > 0.0 && detailMip < 8.0)
		{
			const float3 scUV = radial * (WeatherNoiseSphereRadius / 1050.0 + altitude / 760.0);
			const float scWorley = TexWeatherWorley.SampleLevel(TileableSampler, scUV, max(mip - 0.5, 0.0));
			noise = lerp(noise, scWorley, 0.78 * scPuff);
		}
		float parentNoise = noise;
		[branch] if (crown > 0.0 && detailMip < 8.0)
		{
			const float period = 4600.0;
			const float crownMip = max(mip + 1.2, detailMip + log2(WeatherDetailPeriod / period));
			const float thermal = TexWeatherWorley.SampleLevel(TileableSampler, CloudEddyPosition(detailPosition) / period, crownMip);
			parentNoise = lerp(noise, thermal, crown);
			noise = lerp(noise, RefineCloudMixture(thermal, noise), crown);
		}
		if (detailMip >= 8.0)
			parentNoise = noise = min(1.0, noise + 0.32 + scPuff);
		const float coarseResidual = condensate - erosionDepth * (1.0 - parentNoise);
		const float maxCut = lerp(erosionDepth, 0.65 * edgeWidth, liquid);
		coreFloor = (coarseResidual - maxCut) / profileWidth;
		const float residual = max(condensate - erosionDepth * (1.0 - noise), coarseResidual - maxCut);
		erosion.x = residual / profileWidth;
		shape = saturate(residual / edgeWidth);
	}
	// Mixing at the inversion caps the deck without moving the baked
	// profile or extending its conservative occupancy bounds.
	const float densityScale = curve.y * (1.0 - shallowSheet * smoothstep(0.64 * sheetTop, sheetTop, detailPosition.z));
	float density = pow(shape, erosion.y) * densityScale;
	if (shaping.x <= 0.0 && !skipNoise && shape <= WeatherMinimumCoverageMargin)
		density = 0.0;
	if (detailMip >= 8.0) {
		const float envStrength = shaping.x * smoothstep(WeatherMinimumCoverageMargin, max(0.05, profileWidth), margin) * (1.0 - 0.85 * stratiform);
		const float meanLoss = 0.39 * envStrength;
		const float residual = (erosion.x - meanLoss) / (1.0 - meanLoss);
		const float detailGain = lerp(0.52, 0.74, scPuff);
		if (density > 0.0 || WeatherInterfaceCanCondense(residual + 0.20, detailGain * envStrength, 1.0) || coreFloor > -0.20)
			return float3(max(density, 0.05 * (1.0 - shallowSheet)) * baseFade, margin, properties.x);
		return float3(0.0, margin, properties.x);
	}
	[branch] if (shaping.x > 0.0 && !skipNoise)
	{
		// The map supplies the parent parcel. Its wet side and its mixed flank
		// can resolve different structures within the same weather texel.
		const float fed = smoothstep(0.22, 0.70, weather.x);
		const float billow = liquid * fed;
		// Keep the front inside the authored footprint and soften its response
		// in continuous decks. Both limits vary continuously across a cell.
		const float support = smoothstep(WeatherMinimumCoverageMargin, max(0.05, profileWidth), margin);
		const float strength = shaping.x * support * (1.0 - 0.85 * stratiform);
		// The baked profile already has a Worley parent. Recenter its two
		// detail bands on the same envelope for wet lobes and mixed flanks.
		const float meanLoss = 0.39 * strength;
		const float residual = (erosion.x - meanLoss) / (1.0 - meanLoss);
		const float detailGain = lerp(0.52, 0.74, scPuff);
		erosion.x = max(coreFloor, ResolveWeatherInterface(residual, detailPosition, detailMip, detailGain * strength, billow, 1.0, false));
		// A baked profile also carries its own extinction scale. Apply the
		// scale to the resolved wet fraction, including newly exposed strands.
		const float scale = saturate(densityScale);
		const float exponent = lerp(1.0, lerp(0.3, 0.6, pow(scale, 4.0)), shaping.x);
		density = pow(saturate(erosion.x), erosion.y) * pow(scale, exponent);
	}
	return float3(lerp(density, deckDensity, deckWeight) * baseFade, margin, properties.x);
#endif
}

float3 SampleWeatherLayer(float4 field, uint layer, float bottom, float3 radial, float3 detailPosition, float4 shaping, float mip, float detailMip, bool skipNoise, ConvectiveEnvironment env)
{
	float2 erosion;
	return SampleWeatherLayer(field, layer, bottom, radial, detailPosition, shaping, mip, detailMip, skipNoise, env, erosion);
}

#endif
