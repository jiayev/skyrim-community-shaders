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
bool ErodeCloudBand(inout float margin, float radius, float3 uv, float mip, float strength, bool column, inout float billow, float2 wetLimit)
#else
float ErodeCloudBand(float margin, float radius, float3 uv, float mip, float strength, bool column, inout float billow)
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
	const float displacement = strength * lerp(lobe, mixedFront, mixing);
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
	float width = 1.0, bool column = true, bool needDryEdge = true, float crownFilter = 0.0)
{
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
			if (!ErodeCloudBand(margin, width, uv * ColumnCoarseFrequency, mip + log2(ColumnCoarseFrequency), strength, true, billow, afterCoarse))
				return -1.0;
		}
		const float midWidth = column ? 0.57 * width : width;
		[branch] if (abs(margin) < midWidth)
		{
			const float2 afterMiddle = float2(-0.38 * cap, enabled);
			if (!ErodeCloudBand(margin, midWidth, uv.yzx * middleFrequency + 0.31,
					mip + log2(middleFrequency), strength, column, billow, afterMiddle))
				return -1.0;
			const float fineWidth = 0.38 * midWidth;
			[branch] if (mip < 1.0 && abs(margin) < fineWidth)
			{
				if (!ErodeCloudBand(margin, fineWidth, uv.zxy * 4.0 + 0.37, mip + 2.0, strength, column, billow, float2(0.0, enabled)))
					return -1.0;
			}
		}
#else
		if (column)
			margin = ErodeCloudBand(margin, width, uv * ColumnCoarseFrequency, mip + log2(ColumnCoarseFrequency), strength, true, billow);
		const float midWidth = column ? 0.57 * width : width;
		[branch] if (abs(margin) < midWidth)
		{
			margin = ErodeCloudBand(margin, midWidth, uv.yzx * middleFrequency + 0.31,
				mip + log2(middleFrequency), strength, column, billow);
			const float fineWidth = 0.38 * midWidth;
			[branch] if (mip < 1.0 && abs(margin) < fineWidth)
			{
#	ifdef WEATHER_FILTERED_INTERFACE
				// A growing march footprint crosses mip one in the middle of
				// the cloud. Fade both the displacement and the gain it drives.
				const float fineStrength = strength * (1.0 - smoothstep(0.8, 1.0, mip));
				margin = ErodeCloudBand(margin, fineWidth, uv.zxy * 4.0 + 0.37, mip + 2.0, fineStrength, column, billow);
#	else
				margin = ErodeCloudBand(margin, fineWidth, uv.zxy * 4.0 + 0.37, mip + 2.0, strength, column, billow);
#	endif
			}
		}
#endif
		// Across a coherent liquid front condensate rises over a shorter
		// mixing distance than in the surrounding diluted parcel.
		float gain = strength * lerp(1.0, 5.0, billow);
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
		const float ramp = saturate(0.5 + 0.5 * margin / max(radius, 1e-6));
		if (abs(margin) < radius)
			margin = radius * ramp * ramp;
		gain *= 1.0 - 1.5 * radius;
#endif
		const float wet = saturate(margin);
		margin += (wet * (1.0 - wet) * gain) / (1.0 + wet * gain);
		margin = max(margin, coreFloor);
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
	return w / 8u;
}

float BodyBound(float2 map)
{
	const float2 uv = map + 0.5;
	if (any(uv < 0.0) || any(uv >= 1.0))
		return 0.0;
	const uint width = CloudBodyWidth();
	const int2 cell = (int2)floor(uv * width - 0.5);
	const int2 tile = int2(BodyTile(BodyLevels, width));
	float bound = 0.0;
	[unroll] for (int y = 0; y < 2; ++y)
		[unroll] for (int x = 0; x < 2; ++x)
			bound = max(bound, TexCloudBody.Load(int3(tile + clamp(cell + int2(x, y), 0, int(width) - 1), 0)).r);
	return bound;
}

float4 SampleCumulusMaterial(float2 uv, float z)
{
	const float layer = clamp(BodySampleIndex(z), 0., float(BodyLevels - 1u));
	return TexCumulusMaterial.SampleLevel(TransmittanceSampler, float3(uv, (layer + .5) / BodyLevels), 0);
}

float CumulusCrownShell(float4 material, float z)
{
	const float growth = smoothstep(0., .24, sqrt(saturate(material.w))) * smoothstep(10., 260., z);
	return growth * (1. - smoothstep(340., 690., abs(material.z)));
}

// Bound the geometric displacement independently of the two mixing bands.
static const float CumulusCrownReach = 215.;
// Native mean wet fraction of the B and A billows after the ramp below.
static const float2 CumulusWetMean = float2(.604, .576);
static const float CumulusPWDepth = 150.;  // metres per unit of PW moisture margin
static const float CumulusCrestContrast = 2.8;

// The density march and the wider scattering footprint share the same
// displaced parent and first generation of billows.
float CumulusParentTravel(float3 eddy, float z, float water, float mip, out float4 parent, out float reach)
{
	// Shear the air in a different direction along each axis. The
	// displacements are continuous across cell and atlas boundaries.
	const float3 shift = 245. * sin(eddy.yzx * .00168 - eddy.zxy * .00072);
	const float3 parentUV = (eddy + shift) / 2490. + float3(.19, .61, .27);
	parent = TexCloudShapeNoise.SampleLevel(TileableSampler, parentUV, max(2., mip - 2.));
	const float feed = smoothstep(.025, .36, water);
	reach = lerp(95., CumulusCrownReach, feed);
	const float recession = lerp(94., 48., feed) * smoothstep(80., 530., z);
	return lerp(-recession, .71 * reach, smoothstep(.26, .72, parent.r));
}

// Blend the different cell sizes in G and B across the wet front (R).
// Scale the finer A detail by the local growth of the larger billow.
// The head ramp preserves the mean and RMS relief at the wet front.
float2 CumulusLobeDistances(float4 parent, float front)
{
	const float growth = lerp(parent.g, parent.b, saturate(2.8 * parent.r - .88));
	const float head = .68 * front + 715. * (sqrt(growth) - .463);
	const float detail = (parent.a - .235) * lerp(130., 335., saturate(2.5 * growth));
	return float2(head, .78 * head + detail - 9.);
}

// Overlap each scale with its parent. The density and shadow probes must
// displace the same front, even when they filter the droplets differently.
float CumulusLobeTravel(float4 parent, float surface, float travel, float reach, float footprint)
{
	const float front = surface + travel;
	const float2 d = CumulusLobeDistances(parent, front);
	const float lobes = lerp(CumulusRoundUnion(d.x, d.y, 18.), d.x, smoothstep(24., 92., footprint));
	return min(CumulusRoundUnion(front - 64., lobes, 52.) - surface, reach);
}

static const float2 CumulusMixingPeriods = float2(600., 190.);

float CumulusMixingTravel(float3 eddy, float2 lod, out float2 wet)
{
	const float2 roll = NoiseVoxel.SampleLevel(TileableSampler, eddy.yzx / CumulusMixingPeriods.x + float3(.41, .28, .68), max(0., lod.x)).gb;
	const float2 fringe = NoiseVoxel.SampleLevel(TileableSampler, eddy.zxy / CumulusMixingPeriods.y + float3(.23, .47, .81), max(0., lod.y)).ga;
	const float travel = dot(CumulusRollMean - roll, CumulusRollTravel) + dot(CumulusFringeMean - fringe, CumulusFringeTravel);
	wet = saturate((.55 - float2(roll.y, fringe.y)) * 4.);
	return travel;
}

bool CumulusMaterialCanCondense(float4 material, float relief)
{
	const float reach = CumulusCrownReach + CumulusMixingReach;
	const float upper = material.z + reach * relief;
	const float nativeUpper = material.x + 1.1 + relief * (reach / CumulusPWDepth);
	const float margin = lerp(clamp(nativeUpper + CumulusCrestContrast * max(0., nativeUpper), -2., 1.5),
		clamp(upper / (upper < 0. ? 74. : 15.), -2., 1.5), material.w);
	return material.y > 0. && margin > (relief > 0. ? -1.5 : -1.);
}

float2 SampleWeatherColumnLayer(float4 column, float depth, float3 position, float4 shaping,
	float mip, float detailMip, bool skipNoise, ConvectiveEnvironment env, bool needDryEdge = true, float guideEdge = -2.,
	bool occupancyOnly = false, float crownFilter = 0.)
{
	const float z = position.z;
	const float2 uv = position.xy * env.frequency - env.originUV + .5;
	if (z <= -CumulusBaseAllowance || z >= BodyHeight || any(uv <= 0.) || any(uv >= 1.))
		return float2(0., -1.);

	const bool hasBody = (env.flags & WeatherHasBody) != 0u;
	float4 material = float4(-5., 0., -1450., 0.);
	if (hasBody)
		material = SampleCumulusMaterial(uv, z);

	// The inlet map can resolve a narrower feeder than one weather-volume
	// cell. Reconstruct its dilute parcel from the original moments until
	// the transported material carries enough of that water on its own.
	// A sub-cell feeder can supply the shallow mixing layer. Air higher
	// up must arrive with the connected front, including above a deep inlet.
	const float lift = FeederLift(column);
	const float inletDepth = hasBody ? min(depth, min(CumulusInletHeight, lift)) : depth;
	const float inletBlend = hasBody ? 1. - smoothstep(.01, .06, material.y / max(.001, column.x)) : 1.;
	[branch] if (inletBlend > 0. && column.x > 0. && z > (hasBody ? -CumulusBaseAllowance : 0.) && z < inletDepth)
	{
		if (occupancyOnly)
			return float2(1., 1.);
		const float water = column.x * saturate(1. - z / inletDepth);
		const float4 inlet = CumulusMaterial(position, column, float4(-2400., water, lift, 0.), float2(lift, column.x), false, skipNoise);
		material = lerp(material, inlet, inletBlend);
	}
	const float compact = material.w;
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
	const float development = smoothstep(.006, .12, compact);
	float crest = 0.;
	float displacement = 0.;
	float2 waterDetail = 0.;
	[branch] if (relief > 0.)
	{
		// Turrets ride the connected face. A thin or drying shoulder has
		// less room to roll out, and the incoming parcel stays intact at the LCL.
		float4 parent;
		float reach;
		float travel = CumulusParentTravel(eddy, z, material.y, detailMip, parent, reach);
		float mixingTravel = 0.;
		[branch] if (development > 0.)
		{
			const float footprint = exp2(detailMip) * (WeatherDetailPeriod / 128.);
			const float resolved = 1. - smoothstep(60., 185., footprint);
			[branch] if (resolved > 0.)
				travel = lerp(travel, CumulusLobeTravel(parent, surface, travel, reach, footprint), development * resolved);
			const float2 lod = detailMip + log2(WeatherDetailPeriod / CumulusMixingPeriods);
			float2 wet;
			mixingTravel = CumulusMixingTravel(eddy, lod, wet);
			waterDetail = relief * development * (wet - CumulusWetMean) * (1. - smoothstep(2., 4., lod));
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
	margin = ResolveWeatherInterface(margin, position, detailMip, shaping.x, active, 1., true, needDryEdge, crownFilter);
	[branch] if (margin <= 0.) return float2(0., margin);

	const float profile = saturate(margin);
	// Let the noise footprint vary continuously across the water profile.
	float4 inlet = 0., cap = 0.;
	if (compact < 1.) {
		const float fade = saturate((h - .02) * 33.3333);
		const float2 warp = TexCloudAdjustmentLUT.SampleLevel(TileableSampler, position.xy * .004, 0).gb * 2. - 1.;
		const float3 inletUV = float3(position.xy * .0043545123 + warp * .125 * (1. - fade), (z - 20. + 10. * fade) * .0034834063);
		inlet = TexCloudShapeNoise.SampleLevel(TileableSampler, inletUV, max(profile * 3. - .5, detailMip - .8));
	}
	if (compact > 0.)
		cap = TexCloudShapeNoise.SampleLevel(TileableSampler, eddy / 275., max(profile * 2.5 - .5, detailMip));
	const float4 noise = saturate(lerp(inlet, cap, compact));
	const float height = lerp(h, saturate(z / 710.), compact);
	const float type = .16 + .18 * saturate(column.z / max(.001, column.x));
	const float mixed = ReconstructCloudNoiseDensity(noise, profile, lerp(type, .46, compact), height, 2400.);
	const float lobe = ReconstructCloudNoiseDensity(noise, profile, .72, height, 2400., 0., true);
	const float water = lerp(mixed, lobe, active * compact);
	float lightDensity;
	const float shallow = ShapeCloudBaseDensity(water, h, 6.8, 6., 0., 0., lightDensity);
	const float dense = lerp(shallow, pow(saturate(water), .64), compact);
	const float thin = profile * lerp(.45, 1., noise.r) * lerp(.20, .85, smoothstep(0., .55, h));
	const float wet = lerp(thin, dense, max(compact, smoothstep(.45, .90, max(column.x, material.y))));
	const float fedHead = crest * smoothstep(.08, .55, material.y);
	// A patch of diluted air at a developed face still carries water
	// from the core. Limit redistribution so a single dry eddy cannot
	// punch a hole through the full depth of that parcel.
	float liquid = lerp(material.y, 1., .45 * fedHead);
	waterDetail *= .42;
	// Redistribute each parent's liquid among its children. The two limits
	// keep a dry parcel dry and a saturated parcel saturated at either scale.
	liquid += waterDetail.x * min(liquid / CumulusWetMean.x, (1. - liquid) / (1. - CumulusWetMean.x));
	liquid += waterDetail.y * min(liquid / CumulusWetMean.y, (1. - liquid) / (1. - CumulusWetMean.y));
	const float headWater = max(wet, profile * (.55 + .27 * noise.r));
	// Redistribution can round just below zero when an eddy removes all its water.
	return float2(.72 * saturate(liquid) * lerp(wet, headWater, .62 * fedHead), margin);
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
		float4 parent;
		float reach;
		const float travel = CumulusParentTravel(eddy, position.z, material.x, detailMip, parent, reach);
		const float front = 1480.0 * core;
		float relief = CumulusLobeTravel(parent, front, travel, reach, exp2(detailMip) * 5.0);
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
