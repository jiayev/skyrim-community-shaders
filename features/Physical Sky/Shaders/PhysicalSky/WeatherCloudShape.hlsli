#ifndef PHYSICAL_SKY_CLOUD_SHAPE_HLSLI
#define PHYSICAL_SKY_CLOUD_SHAPE_HLSLI

#include "PhysicalSky/CloudBody.hlsli"
#include "PhysicalSky/CloudNoise.hlsli"

Texture2D<float4> TexCloudWeather : register(t6);
Texture3D<float4> NoiseVoxel : register(t76);
Texture2D<float4> TexCloudColumns : register(t86);
#if defined(WEATHER_COLUMN_CACHE) || defined(WEATHER_MIXED_VIEW_GUIDED)
Texture2D<float4> TexFilteredCloudColumns : register(t118);
#endif
Texture3D<float4> TexWeatherCurl : register(t104);
Texture3D<float> TexWeatherWorley : register(t107);
Texture2D<float4> TexWeatherProfiles : register(t108);
Texture3D<float4> TexConvectiveTransport : register(t116);
Texture2D<float> TexCloudBody : register(t117);

// This lattice uses a local tangent plane for Skyrim world positions.
static const float2 WeatherLayerDepthMeters = float2(5700.0, 9700.0);
static const float WeatherNoiseSphereRadius = 600000.0;
static const float WeatherNoiseBaseHeight = 1750.0;
static const float WeatherErosionDepth = 0.65;
static const float WeatherDetailPeriod = 575.0;
static const float WeatherMinimumCoverageMargin = 0.01;
static const float WeatherBaseRiseFraction = 0.09;
static const uint WeatherHasColumns = 4u;
static const uint WeatherColumnsOnly = 16u;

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

// Source 0 uses the ordinary profile map, 1 the storm map, and 2 the column map.
float ConvectiveWaterChange(float3 position, float depth, float coverage, ConvectiveEnvironment env, uint source);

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
bool ErodeCloudBand(inout float margin, float radius, float3 uv, float mip, float strength, inout float billow, float2 wetLimit)
#else
float ErodeCloudBand(float margin, float radius, float3 uv, float mip, float strength, inout float billow)
#endif
{
	const float x = margin / radius;
	const float profile = 0.5 + 0.5 * x;
	const float4 noise = NoiseVoxel.SampleLevel(TileableSampler, uv, mip);
	const float wisp = lerp(noise.r, noise.g, profile);
	const float lobe = 1.44 * (0.39 - lerp(noise.b, noise.a, profile));
	// A narrow interval of the RG tracer leaves folded wet sheets in mixed air.
	const float sheet = 1.0 - smoothstep(0.015, 0.10, abs(wisp - 0.12));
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

float ResolveWeatherInterface(float margin, float3 position, float mip, float strength, float billow,
	float width = 1.0, bool includeCoarse = true, float middleFrequency = 0.75, bool needDryEdge = true)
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
		const float3 uv = position / WeatherDetailPeriod;
#ifdef WEATHER_DRY_BAND_REJECTION
		// Invert the remaining bands at zero using their largest possible
		// positive displacement. Keep the thresholds as ratios of two floats.
		const float cap = 0.562 * strength;
		const float enabled = !needDryEdge && strength <= 1.0 ? 1.0 : 0.0;
		const float2 afterCoarse = float2(-0.57 * 1.38 * cap, enabled * (1.0 + 0.38 * cap * cap));
		if (includeCoarse) {
			if (!ErodeCloudBand(margin, width, uv * 0.16, mip + log2(0.16), strength, billow, afterCoarse))
				return -1.0;
		}
		const float midWidth = includeCoarse ? 0.57 * width : width;
		[branch] if (abs(margin) < midWidth)
		{
			const float2 afterMiddle = float2(-0.38 * cap, enabled);
			if (!ErodeCloudBand(margin, midWidth, uv.yzx * middleFrequency + 0.31,
					mip + log2(middleFrequency), strength, billow, afterMiddle))
				return -1.0;
			const float fineWidth = 0.38 * midWidth;
			[branch] if (mip < 1.0 && abs(margin) < fineWidth)
			{
				if (!ErodeCloudBand(margin, fineWidth, uv.zxy * 4.0 + 0.37, mip + 2.0, strength, billow, float2(0.0, enabled)))
					return -1.0;
			}
		}
#else
		if (includeCoarse)
			margin = ErodeCloudBand(margin, width, uv * 0.16, mip + log2(0.16), strength, billow);
		const float midWidth = includeCoarse ? 0.57 * width : width;
		[branch] if (abs(margin) < midWidth)
		{
			margin = ErodeCloudBand(margin, midWidth, uv.yzx * middleFrequency + 0.31,
				mip + log2(middleFrequency), strength, billow);
			const float fineWidth = 0.38 * midWidth;
			[branch] if (mip < 1.0 && abs(margin) < fineWidth)
				margin = ErodeCloudBand(margin, fineWidth, uv.zxy * 4.0 + 0.37, mip + 2.0, strength, billow);
		}
#endif
		// Across a coherent liquid front condensate rises over a shorter
		// mixing distance than in the surrounding diluted parcel.
		const float wet = saturate(margin);
		const float gain = strength * lerp(1.0, 5.0, billow);
		margin += (wet * (1.0 - wet) * gain) / (1.0 + wet * gain);
		margin = max(margin, coreFloor);
	}
	return margin;
}
#undef WEATHER_DRY_BAND_REJECTION

float ErosionInputMargin(float outputMargin, float radius, float displacement)
{
	const float x = outputMargin / radius;
	return radius * (x - displacement) / (1.0 - x * displacement);
}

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

#ifdef WEATHER_VIEW_GUIDE_PASSES
float WeatherBandInputForGuide(float edge, float radius, float displacement)
{
	// A band leaves values outside its support unchanged.
	return abs(edge) < radius ? ErosionInputMargin(edge, radius, displacement) : edge;
}

bool WeatherInterfaceCanReachGuideEdge(float margin, float edge, float strength, float width)
{
	if (margin >= edge || strength > 1.0 || width <= 0.0)
		return true;
	const float displacement = 0.562 * max(strength, 0.0);
	const float midWidth = 0.57 * width;
	const float fineInput = WeatherBandInputForGuide(edge, 0.38 * midWidth, displacement);
	const float midInput = WeatherBandInputForGuide(fineInput, midWidth, displacement);
	return margin >= WeatherBandInputForGuide(midInput, width, displacement) - 1e-5;
}
#endif

float2 SampleProfileColumn(float3 column, float depth, float3 position, float4 shaping,
	float mip, float detailMip, bool skipNoise, ConvectiveEnvironment env, bool needDryEdge, float guideEdge)
{
	const float billow = saturate(column.z / max(column.x, 1e-8));
	const float height = position.z / max(depth, 1e-5);
	const float baseWidth = min(0.35 * depth, max(15.0, shaping.z));
	const float topWidth = min(0.55 * depth, lerp(115.0, 200.0 + min(1000.0, 0.32 * depth), billow));
	const float roof = (depth - position.z) / max(topWidth, 1e-5);
	const float flankAndTop = min(2.0 * column.x, roof);
	float base = position.z / max(baseWidth, 1e-5);
	float margin = min(flankAndTop, base);
	[branch] if (!skipNoise)
	{
		// Dry-air entrainment increases with ascent. A well-fed central
		// column can support a continuous trunk beneath several rising lobes.
		const float ascent = smoothstep(0.12, 0.9, height);
		const float flank = 2.0 * column.x - 0.82 * billow * ascent;
		// Shallow columns also need coherent rolls across the weather-map cells.
		const float macroGain = lerp(0.22, 1.35, billow);
		const float rising = env.phase >= 0.0 ? smoothstep(0.40, 0.83, billow) * smoothstep(400.0, 1450.0, depth) : 0.0;
		const float shoulder = depth - min(0.55 * depth, topWidth * macroGain);
		const float mixingDepth = min(0.55 * shoulder, 170.0 + shaping.y + 0.09 * depth);
		if (min(flank, roof) < 1.0 + macroGain || position.z < baseWidth + mixingDepth || rising > 0.0) {
			// The broad rising lobe bends the smaller eddies. Rotate the second
			// volume so both scales do not repeat along the same world axes.
			const float3 p = position / float3(3350.0, 3350.0, 2800.0);
			const float coarse = TexWeatherWorley.SampleLevel(TileableSampler, p, mip).r;
			const float2 rotated = float2(0.8 * p.x + 0.6 * p.y, -0.6 * p.x + 0.8 * p.y);
			const float3 eddies = 3.8 * float3(rotated, p.z) + (coarse - 0.5) * float3(0.59, -0.41, 0.23) + 0.37;
			const float smaller = TexWeatherWorley.SampleLevel(TileableSampler, eddies, mip + 1.93).r;
			const float fineWeight = lerp(0.28, 0.77, billow * (1.0 - smoothstep(350.0, 1700.0, depth)));
			const float shallowCore = smoothstep(0.28, 0.77, lerp(coarse, smaller, fineWeight));
			const float core = lerp(shallowCore, RefineCloudMixture(smoothstep(0.28, 0.77, coarse), smaller), rising);
			// Parcels condense near a common level. Dry entrained air lifts and
			// dilutes the visible underside between the well-fed lobes.
			const float dry = 1.0 - saturate(column.x);
			const float baseMix = saturate(0.46 * dry + (0.15 + 0.44 * dry + 0.30 * billow) * (1.0 - core));
			base = (position.z - mixingDepth * baseMix) / max(baseWidth, 1e-5);
			float available = min(flank, roof);
			// The column bounds the available water. Both that boundary and
			// a boundary made by transport undergo the same turbulent mixing.
			const float loss = macroGain * (1.0 - core);
			[branch] if (rising > 0.0 && base > 0.0 && available > 0.0)
			{
				const float change = ConvectiveWaterChange(position, depth, column.x, env, 2u);
				available *= max(0.0, 1.0 + rising * change);
			}
			margin = min(base, available - loss);
		}
		// Taper towards the authored ceiling and keep the condensation base.
		const float strength = shaping.x * lerp(0.48, 1.0, billow) * smoothstep(0.0, 0.15, height);
		const float supported = min(base, max(roof, margin));
#ifdef WEATHER_VIEW_GUIDE_PASSES
		if (guideEdge > -1.0 && (supported < guideEdge || !WeatherInterfaceCanReachGuideEdge(margin, guideEdge, strength, 1.0)))
			return float2(0.0, -1.0);
#endif
		[branch] if (!needDryEdge && (supported <= 0.0 || !WeatherInterfaceCanCondense(margin, strength, 1.0))) return float2(0.0, margin);
		if (detailMip >= 8.0)
			return float2(column.x, 1.0);
		margin = min(supported, ResolveWeatherInterface(margin, position, detailMip, strength, billow, 1.0, true, 0.55, needDryEdge));
	}
	// The base margin already grows linearly with ascent above condensation.
	// The footprint scales how much of that condensate survives local dilution.
	return float2(column.x * saturate(margin), margin);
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
			bound = max(bound, TexCloudBody.Load(int3(tile + clamp(cell + int2(x, y), 0, int(width) - 1), 0)));
	return bound;
}

float BodyAirFraction(float2 uv, float z)
{
	const float layer = clamp(BodySampleIndex(z), 0.0, float(BodyLevels - 1u));
	const uint lo = uint(layer);
	const uint width = CloudBodyWidth();
	const float2 texel = clamp(uv * width, 0.5, float(width) - 0.5);
	const float invSize = 1.0 / (8.0 * width);
	const float a = TexCloudBody.SampleLevel(TransmittanceSampler, (BodyTile(lo, width) + texel) * invSize, 0);
	const float b = TexCloudBody.SampleLevel(TransmittanceSampler, (BodyTile(min(lo + 1u, BodyLevels - 1u), width) + texel) * invSize, 0);
	const float lowZ = BodySampleHeight(lo + 0.5);
	const float dz = BodySampleHeight(lo + 1.5) - lowZ;
	return lerp(a, b, saturate((z - lowZ) / dz));
}

// Turbulence displaces the saturation interface at successively shorter
// wavelengths. Limit each displacement in metres of equivalent lift so that
// small folds cannot excavate a deep core as its liquid water increases.
struct CloudEddies
{
	float3 shoulderPosition;
	float parent, shoulder;
};

CloudEddies SampleCloudEddies(float3 position, float mip)
{
	const float3 p = float3(dot(position, float3(2, -2, 1)), dot(position, float3(1, 2, 2)),
						 dot(position, float3(-2, -1, 2))) /
	                 (3.0 * 2860.0);
	const float parent = TexWeatherWorley.SampleLevel(TileableSampler, p, max(mip, 3.25));
	const float3 eddies = 3.55 * p.yzx + (parent - 0.548) * float3(0.40, -0.31, 0.23) + 0.337;
#ifndef CLOUD_MAIN_DISPATCH
	const float shoulder = mip >= 2.2 ? parent : TexWeatherWorley.SampleLevel(TileableSampler, eddies, max(mip + 1.83, 2.9));
#else
	const float shoulder = TexWeatherWorley.SampleLevel(TileableSampler, eddies, max(mip + 1.83, 2.9));
#endif
	CloudEddies result = { eddies, parent, shoulder };
	return result;
}

// Successive perturbations only reach the interface left by their parent.
// The radius is expressed in metres of equivalent saturation surplus.
float FoldCloudInterface(float surplus, float radius, float signal)
{
	const float edge = 1.0 - smoothstep(radius, 3.0 * radius + 1.0, abs(surplus));
	return surplus + radius * edge * clamp(signal, -1.0, 1.0);
}

float3 CloudLiftRadii(float deep, float supply, float mixingDepth)
{
	const float strength = sqrt(supply) * (1.0 - 0.42 * supply);
	const float radius = lerp(130.0, 355.0, deep);
	const float response = 0.65 + 0.55 * deep;
	return float3(min(0.92 * mixingDepth * strength, radius * response),
		min(0.39 * mixingDepth * strength, (80.0 + 112.0 * deep) * response),
		min(0.16 * mixingDepth * strength, (25.0 + 33.0 * deep) * response));
}

float TurbulentLift(CloudEddies eddy, float deep, float3 radii, float surplus, float mip, float dryThreshold)
{
	const float parentSignal = (lerp(eddy.shoulder, eddy.parent, lerp(0.24, 0.90, deep)) - 0.548) / 0.255;
	surplus = FoldCloudInterface(surplus, radii.x, parentSignal);
	surplus = FoldCloudInterface(surplus, radii.y, (eddy.shoulder - 0.548) / 0.28);
	[branch] if (mip < 1.0 && abs(surplus) < 3.0 * radii.z && surplus + radii.z >= dryThreshold)
	{
		const float fold = TexWeatherWorley.SampleLevel(TileableSampler, 3.07 * eddy.shoulderPosition.zxy + 0.217, max(mip + 3.45, 2.2));
		surplus = FoldCloudInterface(surplus, radii.z, (fold - 0.548) / 0.28);
	}
	return surplus;
}

float2 SampleWeatherColumnLayer(float4 column, float depth, float3 position, float4 shaping,
	float mip, float detailMip, bool skipNoise, ConvectiveEnvironment env, bool needDryEdge = true, float guideEdge = -2.0)
{
	const float z = position.z;
	if (z <= 0.0 || z >= BodyHeight)
		return float2(0.0, -1.0);
	const float activity = CloudSourceActivity(column, rcp(max(column.x, 1e-8)), depth);
	float2 profile = float2(0.0, -1.0);
	[branch] if (activity < 1.0 && column.x > 0.0 && z < depth)
		profile = SampleProfileColumn(column.rgb, depth, position, shaping, mip, detailMip, skipNoise, env, needDryEdge, guideEdge);
#ifdef WEATHER_VIEW_GUIDE_PASSES
	// Either branch of the column blend retains the support of this profile.
	if (guideEdge > -1.0 && activity < 1.0 && (profile.x > 0.0 || profile.y >= guideEdge))
		return profile;
#endif

	// Resolve the inlet directly near cloud base. Blend into the transported
	// volume above it, and back to the local column for underresolved maps.
	const bool body = (env.flags & WeatherHasBody) != 0u;
	if (activity <= 0.0 && !body)
		return profile;
	const float h = z / max(depth, 1.0);
	const float inlet = column.x * activity * saturate(1.0 - h * h);
	const float2 uv = position.xy * env.frequency - env.originUV + 0.5;
	const bool inBody = body && all(uv > 0.0) && all(uv < 1.0);
	if (inlet <= 0.0) {
		if (!inBody || z >= BodyBound(uv - 0.5))
			return float2(profile.x * (1.0 - activity), profile.y);
	}
	const float deep = smoothstep(150.0, 1250.0, z);
	CloudEddies eddy = (CloudEddies)0;
	float sourceHeight = z;
	[branch] if (!skipNoise)
	{
		eddy = SampleCloudEddies(position, mip);
		// An ascending eddy carries its entire moist wake to a new height.
		// Near the condensation level the displacement vanishes with ascent.
		const float lift = clamp((lerp(eddy.shoulder, eddy.parent, 0.78) - 0.548) / 0.255, -1.0, 1.0);
		sourceHeight -= min(0.30 * z, BodyMaxLift) * lift;
	}
	float supply = inlet;
	[branch] if (inBody)
	{
		const float2 rim = min(uv, 1.0 - uv) / env.frequency;
		const float resolved = CloudBodyResolution(rcp(env.frequency), CloudBodyWidth()) * smoothstep(0.0, 450.0, min(rim.x, rim.y));
		supply = lerp(inlet, BodyAirFraction(uv, sourceHeight), resolved * lerp(0.36, 1.0, smoothstep(0.0, 380.0, z)));
	}
	if (supply <= 0.0)
		return float2(profile.x * (1.0 - activity), profile.y);

	// Linearized saturation adjustment in metres of equivalent adiabatic
	// lift. Only the cloudy part of this mixture contributes extinction.
	const float deficit = 72.0 + shaping.y + 0.28 * z;
	const float mixingDepth = z + deficit;
	float surplus = supply * mixingDepth - deficit;
	const float stratiform = profile.x * (1.0 - activity);
	float margin;
	if (!skipNoise) {
		// A rising mixture at saturation can be mostly environmental air.
		// Compare its retained moisture with the local saturation requirement
		// to initialize the coherence of the largest resolved eddy.
		const float relativeSupply = supply * mixingDepth / deficit;
		// For a mixture of fed and environmental air the variance of the binary
		// tracer is f(1-f). Convert a fraction of its spread to equivalent lift.
		const float mixtureSpread = sqrt(saturate(supply * (1.0 - supply)));
		const float width = 1.0 + 0.40 * mixtureSpread * mixingDepth / 410.0;
		const float strength = shaping.x * saturate(relativeSupply);
		const float3 radii = CloudLiftRadii(deep, supply, mixingDepth);
		// A fold can add at most the radius of its band. Convert the
		// condensation threshold back into metres of saturation surplus.
		const float maximumLift = dot(radii, 1.0);
		const float dryThreshold = !needDryEdge && deficit > 0.0 && strength <= 1.0 && width > 0.0 ?
		                               410.0 * WeatherDryThreshold(0.562 * max(strength, 0.0), width) - 0.001 :
		                               -1e30;
#ifdef WEATHER_VIEW_GUIDE_PASSES
		[branch] if (guideEdge > -1.0 && deficit > 0.0 && !WeatherInterfaceCanReachGuideEdge((surplus + maximumLift) / 410.0, guideEdge, strength, width)) return float2(0.0, -1.0);
#endif
		if (surplus + maximumLift < dryThreshold)
			return float2(stratiform, stratiform * saturate(profile.y) / max(stratiform, 1e-8));
		const float lifted = TurbulentLift(eddy, deep, radii, surplus, mip, dryThreshold);
		if (lifted < dryThreshold)
			return float2(stratiform, stratiform * saturate(profile.y) / max(stratiform, 1e-8));
		margin = lifted / 410.0;
#ifdef WEATHER_VIEW_GUIDE_PASSES
		if (guideEdge > -1.0 && !WeatherInterfaceCanReachGuideEdge(margin, guideEdge, strength, width))
			return float2(0.0, -1.0);
#endif
		if (detailMip >= 8.0)
			return float2(max(stratiform, 0.1), 1.0);
		margin = ResolveWeatherInterface(margin, position, detailMip, strength,
			smoothstep(0.44, 1.45, relativeSupply), width, true, 0.75, needDryEdge || stratiform > 0.0);
	} else
		margin = surplus / 410.0;
	const float water = saturate(min(z / 410.0, margin)) * smoothstep(0.0, max(1.0, shaping.z), z);
	const float condensate = (1.0 - stratiform) * water;
	const float total = stratiform + condensate;
	const float dryEdge = activity < 1.0 ? max(margin, profile.y) : margin;
	return float2(total, total > 0.0 ? (stratiform * saturate(profile.y) + condensate * water) / max(total, 1e-8) : dryEdge);
}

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

float StormLiquidSupply(float type)
{
	// The signed developing core and mature tower are both supplied from
	// below. The elevated ice trail at zero cannot feed a liquid updraft.
	return smoothstep(0.0, 0.18, -type) + smoothstep(0.45, 0.80, type);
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
float ConvectiveWaterChange(float3 position, float depth, float coverage, ConvectiveEnvironment env, uint source)
{
	const float horizontalPeriod = 7400.0;
	const float layerDepth = WeatherLayerDepthMeters[source == 1u ? 1u : 0u];
	const float2 direction = float2(0.8, 0.6);
	const float2 across = float2(-direction.y, direction.x);
	const float2 xy = float2(dot(position.xy, direction), dot(position.xy, across)) / horizontalPeriod;
	const float level = (1.5 + 27.0 * saturate(position.z / layerDepth)) / 32.0;
	const float4 flow = ReadConvectiveAir(TexConvectiveTransport, TileableSampler, xy, level, env.phase);
	const float3 travel = (flow.rgb - 0.5) / float3(1.5, 1.5, 0.85);
	const float2 upstream = position.xy + (travel.x * direction + travel.y * across) * horizontalPeriod;
	const float upstreamHeight = position.z - travel.z * layerDepth;

	float sourceWater, sourceDepth;
	if (source == 2u) {
		const float3 feeder = SampleCloudColumnMap(upstream * env.frequency - env.originUV, env.flags).rgb;
		sourceWater = feeder.x;
		sourceDepth = WeatherColumnDepth(feeder);
	} else {
		const float4 weather = SampleCloudWeatherMap(upstream * env.frequency - env.originUV, env.flags);
		const float2 feeder = source == 0u ? weather.xy : weather.zw;
		sourceWater = feeder.x;
		sourceDepth = layerDepth * WeatherTypeProperties(feeder.y, source).y;
		if (source == 1u)
			sourceWater *= StormLiquidSupply(feeder.y);
	}

	// The environment of a new updraft includes air already moistened by
	// its parent cloud. A filled column reaches saturation at its supported
	// top. A sparse column entrains drier air along the same trajectory.
	const float height = saturate(position.z / max(depth, 1.0));
	const float saturation = 0.21 + 0.12 * height;
	// Evaluate the same water profile at both ends of the trajectory. At
	// zero displacement, varying the tracer fraction alone cannot make cloud.
	const float localWater = ColumnVapour(coverage, position.z, depth);
	sourceWater = ColumnVapour(sourceWater, upstreamHeight, sourceDepth);
	// The published profile already represents mean condensation. Apply the
	// departure from that mean once, relative to the water available here.
	const float anomaly = flow.a * (sourceWater - localWater) + 0.64 * travel.z;
	return anomaly / max(localWater, saturation);
}

float WeatherStormWorley(float3 radial, float sourceAltitude, float type, float mip, float3 displacement)
{
	float noise = 0.0;
	[branch] if (type < 0.0)
	{
		const float period = TexWeatherProfiles.Load(int3(130, 129, 0)).b;
		noise = WeatherWorley(radial, sourceAltitude, 0.01 / period, mip, displacement);
	}
	else
	{
		const float index = type * 2.0;
		const uint first = (uint)index;
		const uint second = min(first + 1u, 2u);
		const float blend = saturate(frac(index) * 2.0 - 0.5);
		// Blend two noise samples in a transition. Interpolating their tiling
		// would also interpolate the phase of the entire planetary lattice.
		[branch] if (blend < 1.0)
		{
			const float period = TexWeatherProfiles.Load(int3(128u + first, 129, 0)).b;
			noise = (1.0 - blend) * WeatherWorley(radial, sourceAltitude, 0.01 / period, mip, displacement);
		}
		[branch] if (blend > 0.0)
		{
			const float period = TexWeatherProfiles.Load(int3(128u + second, 129, 0)).b;
			noise += blend * WeatherWorley(radial, sourceAltitude, 0.01 / period, mip, displacement);
		}
	}
	return noise;
}

float3 SampleWeatherLayer(float2 weather, uint layer, float bottom, float3 radial, float3 detailPosition, float4 shaping, float mip, float detailMip, bool skipNoise, ConvectiveEnvironment env, out float2 erosion)
{
	erosion = float2(-1.0, 1.0);
	detailPosition.z -= bottom;
	const float4 properties = WeatherTypeProperties(weather.y, layer);
	const float layerDepth = WeatherLayerDepthMeters[layer];
	const float height = detailPosition.z / layerDepth;
	if (height < 0.0 || height > 1.0 || weather.x <= 0.0)
		return 0.0;
	const float altitude = WeatherNoiseBaseHeight + detailPosition.z;
	const float layerRow = 0.5 + layer * 129.0;
	const float2 uv = float2((WeatherProfileColumn(weather.y, layer) + 0.5) / 256.0, (height * 127.0 + layerRow) / 258.0);
	const float2 curve = TexWeatherProfiles.SampleLevel(TransmittanceSampler, uv, 0).rg;
	const float coverage = curve.x;
	float margin = weather.x + coverage - 1.0;

	const float stormCore = layer == 1u ? (weather.y < 0.0 ? 1.0 : smoothstep(0.5, 0.85, weather.y)) : 0.0;
	const float stormBillow = layer == 1u ? (weather.y < 0.0 ? 1.0 : smoothstep(0.18, 0.62, weather.y)) : 0.0;
	float baseFade = 1.0;
	// Use physical altitude for the profiles and noise. Softening only attenuates
	// condensate within the base transition, including on the rising storm core.
	[branch] if (margin >= WeatherMinimumCoverageMargin && detailPosition.z < shaping.y + shaping.z)
	{
		const float baseWeight = layer == 0u ? 1.0 : stormCore;
		[branch] if (baseWeight > 0.0)
		{
			float lift = 0.0;
			[branch] if (shaping.y > 0.0)
			{
				const float variation = skipNoise ? 0.5 : TexWeatherWorley.SampleLevel(TileableSampler, float3(detailPosition.xy / 3500.0, 0.37), 0.0);
				lift = shaping.y * (1.0 - variation);
			}
			const float heightAboveBase = detailPosition.z - lift;
			const float fade = shaping.z > 0.0 ? smoothstep(0.0, shaping.z, heightAboveBase) : step(0.0, heightAboveBase);
			baseFade = lerp(1.0, fade, baseWeight);
			[branch] if (baseFade <= 0.0) return 0.0;
		}
	}
	// Continuous stratiform decks (stratus and nimbostratus) undergo weaker 3D
	// convective erosion so thin continuous layers remain intact without holes.
	const float rainDeck = layer == 0u ? saturate(-weather.y) * smoothstep(0.05, 0.18, height) : 0.0;
	const float stratusSheet = layer == 0u ? (1.0 - smoothstep(0.0, 0.022, abs(weather.y))) * smoothstep(0.20, 0.40, weather.x) : 0.0;
	const float stratiform = max(rainDeck, 0.90 * stratusSheet);
	const float erosionDepth = lerp(WeatherErosionDepth, 0.28, stratiform);

	// As the rooted tower glaciates, its high turrets lose their crisp liquid
	// outlines. Height above condensation is a proxy for cooling in this shell.
	const float heightInColumn = height / max(properties.y, 1e-4);
	const float iceCrown = stormCore * smoothstep(0.40, 0.72, height) * smoothstep(0.56, 0.84, heightInColumn);
	const float deepConvection = layer == 1u ? stormBillow * (1.0 - iceCrown) : smoothstep(0.28, 0.60, weather.y);
	// Transport limits the water that enters the existing Worley and NVDF
	// mixing calculation. The liquid part of a glaciating tower uses it too.
	const float liquidUpdraft = layer == 1u ? stormCore * (1.0 - iceCrown) : deepConvection;
	const float rising = liquidUpdraft * smoothstep(0.24, 0.54, heightInColumn);
	[branch] if (!skipNoise && env.phase >= 0.0 && rising > 0.0 && margin >= WeatherMinimumCoverageMargin)
	{
		const float supply = layer == 1u ? weather.x * StormLiquidSupply(weather.y) : weather.x;
		const float change = ConvectiveWaterChange(detailPosition, layerDepth * properties.y, supply, env, layer);
		margin *= max(0.0, 1.0 + rising * change);
	}
	const float edgeWidth = max(max(properties.z, 1e-4), 0.18 * iceCrown);
	float shape = saturate(margin / edgeWidth);
	// The signed Worley residual still varies behind its visible contour. Give
	// moist thermals room for a lobe to cut in before the density saturates.
	const float wetThermal = layer == 0u ? smoothstep(0.035, 0.11, weather.y) * smoothstep(0.42, 0.69, weather.x) : stormBillow;
	const float carvingBand = lerp(0.26, 0.42, wetThermal) * erosionDepth;
	const float profileWidth = lerp(edgeWidth, max(edgeWidth, carvingBand), shaping.x);
	const float activeWidth = shaping.x > 0.0 ? max(profileWidth, 0.5 * (1.0 - erosionDepth)) : edgeWidth;
	const float crown = deepConvection * smoothstep(0.22, 0.64, heightInColumn);
	const float worleyRange = lerp(erosionDepth, max(erosionDepth, 0.88), crown) + max(activeWidth, 0.25);
	erosion.x = (margin - (skipNoise ? 0.0 : erosionDepth * 0.5)) / profileWidth;
	[branch] if (margin < WeatherMinimumCoverageMargin) return 0.0;
	erosion.x = (margin - (skipNoise ? 0.0 : erosionDepth)) / profileWidth;
	float coreFloor = -1.0;
	const float liquid = layer == 0u ? smoothstep(0.035, 0.13, weather.y) : stormBillow;
	[branch] if (!skipNoise && margin < worleyRange)
	{
		float noise = 0.0;
		if (layer == 0u) {
			noise = WeatherWorley(radial, altitude, 0.01 / properties.w, mip, 0.0);
		} else {
			float3 displacement = 0.0;
			// Interpolate the trail's curl strength through the edge type.
			const float curlStrength = weather.y < 0.0 ? 0.0 : saturate(1.0 - 2.0 * weather.y) * shaping.w;
			[branch] if (curlStrength > 0.0)
			{
				const float3 noisePosition = radial * (WeatherNoiseSphereRadius + altitude);
				const float3 curl = TexWeatherCurl.SampleLevel(TileableSampler, noisePosition / 20000.0, mip).rgb * 2.0 - 1.0;
				displacement = curl * (10000.0 * curlStrength);
			}
			noise = WeatherStormWorley(radial, altitude, weather.y, mip, displacement);
		}
		const float coarseResidual = margin - erosionDepth * (1.0 - (detailMip >= 8.0 ? min(1.0, noise + 0.32) : noise));
		[branch] if (crown > 0.0 && detailMip < 8.0)
		{
			const float period = 880.0;
			const float crownMip = max(mip + 2.0, detailMip - log2(period / WeatherDetailPeriod));
			const float smaller = TexWeatherWorley.SampleLevel(TileableSampler, detailPosition / period, crownMip);
			noise = lerp(noise, RefineCloudMixture(noise, smaller), crown);
		}
		if (detailMip >= 8.0)
			noise = min(1.0, noise + 0.32);
		const float maxCut = lerp(erosionDepth, 0.65 * edgeWidth, liquid);
		coreFloor = (coarseResidual - maxCut) / profileWidth;
		const float residual = max(margin - erosionDepth * (1.0 - noise), coarseResidual - maxCut);
		erosion.x = residual / profileWidth;
		shape = saturate(residual / edgeWidth);
	}
	const float densityScale = curve.y;
	float density = shape * densityScale;
	if (shaping.x <= 0.0 && !skipNoise && shape <= WeatherMinimumCoverageMargin)
		density = 0.0;
	if (detailMip >= 8.0) {
		const float envStrength = shaping.x * smoothstep(WeatherMinimumCoverageMargin, max(0.05, profileWidth), margin) * (1.0 - 0.85 * stratiform);
		const float meanLoss = 0.39 * envStrength;
		const float residual = (erosion.x - meanLoss) / (1.0 - meanLoss);
		if (density > 0.0 || WeatherInterfaceCanCondense(residual + 0.20, 0.52 * envStrength, 1.0) || coreFloor > -0.20)
			return float3(max(density, 0.05) * baseFade, margin, properties.x);
		return float3(0.0, margin, properties.x);
	}
	[branch] if (shaping.x > 0.0 && !skipNoise)
	{
		// The map supplies the parent parcel. Its wet side and its mixed flank
		// can resolve different structures within the same weather texel.
		const float fed = smoothstep(0.22, 0.70, weather.x);
		const float billow = liquid * fed * (1.0 - iceCrown);
		// Keep the front inside the authored footprint and soften its response
		// in continuous decks. Both limits vary continuously across a cell.
		const float support = smoothstep(WeatherMinimumCoverageMargin, max(0.05, profileWidth), margin);
		const float strength = shaping.x * support * (1.0 - 0.85 * stratiform);
		// The baked profile already has a Worley parent. Recenter its two
		// detail bands on the same envelope for wet lobes and mixed flanks.
		const float meanLoss = 0.39 * strength;
		const float residual = (erosion.x - meanLoss) / (1.0 - meanLoss);
		erosion.x = max(coreFloor, ResolveWeatherInterface(residual, detailPosition, detailMip, 0.52 * strength, billow, 1.0, false));
		// A baked profile also carries its own extinction scale. Apply the
		// scale to the resolved wet fraction, including newly exposed strands.
		const float scale = saturate(densityScale);
		const float exponent = lerp(1.0, lerp(0.3, 0.6, pow(scale, 4.0)), shaping.x);
		density = saturate(erosion.x) * pow(scale, exponent);
	}
	return float3(density * baseFade, margin, properties.x);
}

float3 SampleWeatherLayer(float2 weather, uint layer, float bottom, float3 radial, float3 detailPosition, float4 shaping, float mip, float detailMip, bool skipNoise, ConvectiveEnvironment env)
{
	float2 erosion;
	return SampleWeatherLayer(weather, layer, bottom, radial, detailPosition, shaping, mip, detailMip, skipNoise, env, erosion);
}

#endif
