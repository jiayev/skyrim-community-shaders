#ifndef PHYSICAL_SKY_MID_CLOUD_HLSLI
#define PHYSICAL_SKY_MID_CLOUD_HLSLI

#include "PhysicalSky/MiddleTransportCommon.hlsli"

// Unified dual-window physical middle-cloud representation (Altostratus & Altocumulus).
// Near window (48 km): 1024^2, Geo t99 and Mat t101.
// Far window (256 km): 512^2, Geo t102 and Mat t103.
// Map A (Geo) moment-weighted RGBA16F: (F, F*(zBaseOffset/4000+0.5), F*(thickness/4000), F*(thickness/4000)*opticalDensity)
// Map B (Mat) moment-weighted RGBA16F: (F*erosion, F*cumuliform, F*virgaStrength, F*glaciation)
// Map C (Virga) R16F: F*virgaDepth/2000, sampled only for columns producing virga.

Texture2D<float4> TexMiddleGeoNear : register(t99);
Texture2D<float4> TexUpperSunDepth : register(t100);
Texture2D<float4> TexMiddleMatNear : register(t101);
Texture2D<float4> TexMiddleGeoFar : register(t102);
Texture2D<float4> TexMiddleMatFar : register(t103);
Texture2D<float4> TexMiddleVirgaNear : register(t119);
Texture2D<float4> TexMiddleVirgaFar : register(t120);

static const float MidHeightScaleMeters = 4000.0;
static const float MidVirgaScaleMeters = 2000.0;
static const float MidTuftPeriod = 438.0;
static const float MidFilamentPeriod = 238.0;
static const float MidFilamentVerticalPeriod = 340.0;
static const float2 MidLiquidTilt = float2(0.39, -0.53);

float2 MiddleStrain(float2 horizontal)
{
	return horizontal - 0.69 * MiddleFilamentAxis * dot(horizontal, MiddleFilamentAxis);
}

// The third axis is perpendicular to both tilted horizontal axes. A
// vertical slice through a tuft then has roughly the same scale as a
// horizontal slice. Only the filament's along-wind axis is stretched.
float3 MiddleLiquidCoordinates(float2 xy, float z, float2 tilt)
{
	return float3(xy - tilt * z, z + dot(xy, tilt));
}

// Fixed by MidCloudMapManager::kNearSize and kFarSize in CloudWeather.h.
static const uint MidNearTextureSize = 1024u;
static const uint MidFarTextureSize = 512u;

static const uint MidFlagValid = 1u;
static const uint MidFlagFinitePaint = 2u;
static const uint MidFlagHasVirga = 4u;
static const uint MidFlagHasVoxelNoise = 8u;

float2 UpperSunGridCenter()
{
	const float spacing = VolumetricCloudBuffer[0].rayMarchRange / 128.0;
	return floor(FrameBuffer::CameraPosAdjust.xy / spacing) * spacing;
}

float CirrusSheetDistance(float3 origin, float3 direction, bool solarRay = false);
float CirrusSolarDepthAtSheet(float3 hit, float footprintWidth);

// Project both ends of a light ray onto one plane through the reference
// base. Tilt near the horizon to keep the projection well conditioned.
float3 UpperSunPlaneNormal(float3 sun)
{
	return float3(sun.xy * max(0.22 - sun.z, 0.0), 1.0);
}

float UpperSunTransmission(float3 position)
{
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	float transmission = 1.0;
	[branch] if (info.middleLayer.z > 0.0)
	{
		const float3 normal = UpperSunPlaneNormal(info.dirlightDir);
		const float3 delta = position - float3(UpperSunGridCenter(), info.middleLayer.w);
		const float distance = dot(delta, normal) / max(dot(info.dirlightDir, normal), 0.05);
		const float2 uv = (delta.xy - distance * info.dirlightDir.xy) / (2.0 * info.rayMarchRange) + 0.5;
		const float4 layer = TexUpperSunDepth.SampleLevel(TransmittanceSampler, uv, 0);
		// The centroid and width are premultiplied to keep a clear neighbor
		// from pulling a thin cloud down to the reference level.
		const float2 chord = layer.yz / max(layer.x, 1e-5);
		const float t = distance * (0.001 * GAME_UNIT_TO_M);
		const float remaining = 1.0 - smoothstep(chord.x - max(chord.y, 0.02), chord.x + max(chord.y, 0.02), t);
		const float cirrus = WeatherCloudAltitude(position, info.cloudCurvatureRadius) < info.cirrusAltitude ? layer.w : 0.0;
		const float2 edge = min(uv, 1.0 - uv);
		const float weight = saturate(32.0 * min(edge.x, edge.y));
		transmission = exp(-(remaining * layer.x * layer.x + cirrus) * weight * info.sunExtinction);
	}
	else if (info.cirrusEnabled != 0u)
	{
		// Both endpoints of a sunward path use the actual intersection with the sheet.
		// Interpolating columns from two receiver altitudes mixes different cloud banks.
		const float distance = CirrusSheetDistance(position, info.dirlightDir, true);
		[branch] if (distance > 0.0)
		{
			const float3 hit = position + distance * info.dirlightDir;
			const float2 uv = (hit.xy - UpperSunGridCenter()) / (2.0 * info.rayMarchRange) + 0.5;
			const float2 edge = min(uv, 1.0 - uv);
			const float weight = saturate(64.0 * min(edge.x, edge.y));
			float depth = 0.0;
			[branch] if (weight > 0.0)
			{
				const float encoded = TexUpperSunDepth.SampleLevel(TransmittanceSampler, uv, 0).x;
				depth = weight * encoded * encoded * encoded;
			}
			[branch] if (weight < 1.0)
				depth += (1.0 - weight) * CirrusSolarDepthAtSheet(hit, 2.0 * info.rayMarchRange / 256.0);
			transmission = exp(-depth * info.sunExtinction);
		}
	}
	return transmission;
}

struct MiddleColumn
{
	float footprint;
	float baseAlt;        // game units above atmosphere base
	float thickness;      // game units
	float extinction;     // 1/m reference extinction (already scaled by middleLayer.z)
	float erosion;        // [0, 1] 0 = laminar smooth, 1 = convective turbulent
	float cumuliform;     // [0, 1] 0 = stratiform As, 1 = cumuliform Ac
	float virgaDepth;     // game units below baseAlt
	float virgaStrength;  // [0, 1]
	float glaciation;     // [0, 1] main-layer ice fraction
};

struct MiddleSample
{
	float liquidExtinction;  // 1/m supercooled liquid droplets
	float iceExtinction;     // 1/m ice crystals (main-layer ice + sub-cloud virga)
	float totalExtinction;   // liquid + ice
	float shallowWeight;     // liquid Ac contribution to sub-grid scattering
	float rayOffset;         // centre of the occupied segment, in steps from the midpoint
};

float MidHgPhase(float cosTheta, float g)
{
	const float g2 = g * g;
	const float denom = max(1.0 + g2 - 2.0 * g * cosTheta, 1e-4);
	return (0.25 * RCP_PI) * (1.0 - g2) * rcp(denom * sqrt(denom));
}

// Broad mixed/ice-crystal phase function (g ~ 0.76) for glaciated As and ice virga.
float CloudMidIcePhase(float3 viewDir)
{
	const float cosTheta = dot(viewDir, VolumetricCloudBuffer[0].dirlightDir);
	// Normalized dual-HG fit to rough hexagonal ice aggregates (g_eff ~ 0.76).
	const float forward = MidHgPhase(cosTheta, 0.80);
	const float back = MidHgPhase(cosTheta, -0.22);
	return lerp(back, forward, 0.94);
}

struct MiddleMoments
{
	float4 geo;
	float4 mat;
	float virga;
	float3 sheet;  // Filtered As and shallow Ac extinction in map units, filter weight.
};

// Shared by the centre sample and the four projected subcolumns. Shallow
// Ac retains the top-heavy supercooled liquid profile (Carey 2008, Barrett 2020).
float4 MiddleStratiformProfile(float4 h)
{
	return smoothstep(0.0, 0.24, h) * (1.0 - smoothstep(0.72, 1.0, h));
}

float4 MiddleShallowProfile(float4 h)
{
	return smoothstep(0.0, 0.14, h) * pow(saturate(h), 0.38) * (1.0 - smoothstep(0.76, 1.0, h)) * 1.18;
}

// Keep cubic reconstruction for short steps. Long steps integrate
// geometry along the ray while sharing material, noise and lighting.
struct MiddleFilter
{
	CloudColumnFilter spline;
	float2 uv;
	float2 segment;
	float spanTexels;
	float lineWeight;
	bool farMap;
};

MiddleFilter MakeMiddleFilter(float2 uv, float2 segment, uint size)
{
	MiddleFilter f;
	f.spline = MakeCloudColumnFilter(uv, size);
	f.uv = uv;
	f.segment = segment;
	f.spanTexels = length(segment) * size;
	f.lineWeight = smoothstep(1.25, 2.5, f.spanTexels);
	f.farMap = size == MidFarTextureSize;
	return f;
}

float4 MiddleLineTap(Texture2D<float4> field, float2 uv, bool farGeometry, float diagonal)
{
	if (!farGeometry)
		return field.SampleLevel(TransmittanceSampler, uv, 0);
	// Far texels span 500 m. Alternate the diagonals of a symmetric
	// pair to soften isolated height peaks before testing overlap.
	const float2 offset = (0.33 / float(MidFarTextureSize)) * float2(1.0, diagonal);
	return 0.5 * (field.SampleLevel(TransmittanceSampler, uv - offset, 0) +
					 field.SampleLevel(TransmittanceSampler, uv + offset, 0));
}

float4 ReadMiddleLine(Texture2D<float4> field, float2 uv, float2 segment, bool geometry, bool farGeometry, float2 rayHeight, out float2 profile)
{
	profile = 0.0;
	const float2 delta = segment * 0.125;
	const float4 a = MiddleLineTap(field, uv - 3.0 * delta, farGeometry, 1.0);
	const float4 b = MiddleLineTap(field, uv - delta, farGeometry, -1.0);
	const float4 c = MiddleLineTap(field, uv + delta, farGeometry, 1.0);
	const float4 d = MiddleLineTap(field, uv + 3.0 * delta, farGeometry, -1.0);
	float4 average = 0.25 * (a + b + c + d);
	if (geometry) {
		// Concentrate the representative slab at the optically important
		// columns. Preserve mean coverage and integrated water (x and w).
		const float4 cover = float4(a.x, b.x, c.x, d.x);
		const float4 water = float4(a.w, b.w, c.w, d.w);
		const float4 w = water / max(cover, 1e-6);
		const float2 slab = w.x * a.yz + w.y * b.yz + w.z * c.yz + w.w * d.yz;
		average.yz = average.w > 1e-6 ? slab * (0.25 * average.x / max(average.w, 1e-6)) : average.yz;

		// A ray can leave and re-enter a folded sheet inside this step.
		// Evaluate the vertical profiles before averaging. All four
		// taps still share one noise and lighting evaluation.
		const float4 z = rayHeight.x + rayHeight.y * float4(-0.375, -0.125, 0.125, 0.375);
		const float4 invDepth = rcp(max(float4(a.z, b.z, c.z, d.z), 1e-6));
		const float4 h = (cover * z - float4(a.y, b.y, c.y, d.y)) * invDepth;
		const float4 extinction = 0.25 * cover * water * invDepth;
		profile = float2(dot(MiddleStratiformProfile(h), extinction), dot(MiddleShallowProfile(h), extinction));
	}
	return average;
}

float4 ReadMiddleMoment(Texture2D<float4> field, MiddleFilter f, bool reconstruct, bool geometry, float2 rayHeight, out float3 sheet)
{
	sheet = 0.0;
	if (!reconstruct)
		return field.SampleLevel(TransmittanceSampler, f.uv, 0);

	float4 value = 0.0;
	[branch] if (f.lineWeight < 1.0)
		value = SampleCloudColumnMoments(field, TransmittanceSampler, f.spline);
	[branch] if (f.lineWeight > 0.0)
	{
		float4 average = 0.0;
		float2 profiles = 0.0;
		if (geometry && !f.farMap) {
			// At a tangent even four taps can miss a whole cloud top.
			// Limit their spacing to about two near texels where possible.
			// The last group grows continuously from zero weight.
			const float groups = clamp(f.spanTexels / 8.0, 1.0, 6.0);
			const float width = rcp(groups);
			[loop] for (uint i = 0u; i < uint(ceil(groups)); ++i)
			{
				const float start = float(i) * width;
				const float weight = min(width, 1.0 - start);
				const float offset = start + 0.5 * weight - 0.5;
				const float2 heights = float2(rayHeight.x + offset * rayHeight.y, weight * rayHeight.y);
				float2 profile;
				average += weight * ReadMiddleLine(field, f.uv + offset * f.segment, weight * f.segment, true, false, heights, profile);
				profiles += weight * profile;
			}
		} else {
			average = ReadMiddleLine(field, f.uv, f.segment, geometry, geometry && f.farMap, rayHeight, profiles);
		}
		if (geometry)
			sheet = float3(profiles, 1.0) * f.lineWeight;
		value = lerp(value, average, f.lineWeight);
	}
	return value;
}

float4 ReadMiddleMoment(Texture2D<float4> field, MiddleFilter f, bool reconstruct)
{
	float3 unused;
	return ReadMiddleMoment(field, f, reconstruct, false, 0.0, unused);
}

MiddleMoments SampleMiddleMoments(float2 airMeters, bool needVirga, bool reconstruct = true, float2 segmentM = 0.0, float2 rayHeight = 0.0)
{
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	const float2 nearUV = (airMeters - info.middleNearWindow.xy) * info.middleNearWindow.zw + 0.5;
	const float2 edgeDist = min(nearUV, 1.0 - nearUV);
	const float nearWeight = smoothstep(0.0, 0.0625, min(edgeDist.x, edgeDist.y));

	MiddleMoments moments = (MiddleMoments)0;
	float3 sheet;
	if (nearWeight > 0.0) {
		const MiddleFilter filter = MakeMiddleFilter(nearUV, segmentM * info.middleNearWindow.zw, MidNearTextureSize);
		moments.geo = ReadMiddleMoment(TexMiddleGeoNear, filter, reconstruct, true, rayHeight, sheet) * nearWeight;
		moments.sheet = sheet * nearWeight;
		if (moments.geo.x > 0.0) {
			moments.mat = ReadMiddleMoment(TexMiddleMatNear, filter, reconstruct) * nearWeight;
			if (needVirga && moments.mat.z > 0.0)
				moments.virga = ReadMiddleMoment(TexMiddleVirgaNear, filter, reconstruct).r * nearWeight;
		}
	}
	if (nearWeight < 1.0) {
		const float2 farUV = (airMeters - MiddleFarWindow.xy) * MiddleFarWindow.zw + 0.5;
		const float2 farEdge = min(farUV, 1.0 - farUV);
		const float farInside = smoothstep(0.0, 0.02, min(farEdge.x, farEdge.y));
		const float farWeight = (1.0 - nearWeight) * farInside;
		if (farWeight > 0.0) {
			const MiddleFilter filter = MakeMiddleFilter(farUV, segmentM * MiddleFarWindow.zw, MidFarTextureSize);
			const float4 farGeo = ReadMiddleMoment(TexMiddleGeoFar, filter, reconstruct, true, rayHeight, sheet);
			moments.geo += farGeo * farWeight;
			moments.sheet += sheet * farWeight;
			if (farGeo.x > 0.0) {
				const float4 farMat = ReadMiddleMoment(TexMiddleMatFar, filter, reconstruct);
				moments.mat += farMat * farWeight;
				if (needVirga && farMat.z > 0.0)
					moments.virga += ReadMiddleMoment(TexMiddleVirgaFar, filter, reconstruct).r * farWeight;
			}
		}
	}
	return moments;
}

MiddleColumn DecodeMiddleColumn(MiddleMoments moments)
{
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	MiddleColumn col = (MiddleColumn)0;
	const float4 geo = moments.geo;
	const float4 mat = moments.mat;
	const float f = saturate(geo.x);
	if (f <= 1e-4)
		return col;
	const float invF = rcp(f);
	const float zBaseOffsetM = (geo.y * invF - 0.5) * MidHeightScaleMeters;
	const float thicknessM = clamp(geo.z * invF * MidHeightScaleMeters, 40.0, MidHeightScaleMeters);
	const float optDensity = clamp(geo.w / max(geo.z, 1e-8), 0.0, 4.0);

	col.footprint = f;
	col.baseAlt = info.middleLayer.w + zBaseOffsetM * GAME_UNITS_PER_METER;
	col.thickness = thicknessM * GAME_UNITS_PER_METER;
	col.extinction = optDensity * info.middleLayer.z;
	col.erosion = saturate(mat.x * invF);
	col.cumuliform = saturate(mat.y * invF);
	col.virgaStrength = saturate(mat.z * invF);
	col.virgaDepth = saturate(moments.virga * invF) * (MidVirgaScaleMeters * GAME_UNITS_PER_METER);
	col.glaciation = saturate(mat.w * invF);
	return col;
}

MiddleColumn SampleMiddleColumn(float2 worldXY)
{
	const float2 airMeters = (worldXY - MiddleWindAndFlags.xy) * GAME_UNIT_TO_M;
	const bool needVirga = (VolumetricCloudBuffer[0].useVoxelNoise & MidFlagHasVirga) != 0u;
	// Coarse analytic sunlight estimates use one bilinear read per moment.
	return DecodeMiddleColumn(SampleMiddleMoments(airMeters, needVirga, false));
}

// Vertical condensate envelope matching observed midlevel microphysics:
// - Stratiform (As): smooth symmetric profile
// - Shallow Cumuliform (Ac): top-heavy supercooled liquid layer under radiative-cooling cap (Carey 2008, Barrett 2020)
// - Tall Castellanus turrets: flat common base deck tapering upward into convective towers
float MiddleVerticalProfile(float h, float cumuliform, float thicknessMeters, float erosion, float footprint)
{
	if (h <= 0.0 || h >= 1.0)
		return 0.0;

	const float strat = MiddleStratiformProfile(h).x;
	const float shallowAc = MiddleShallowProfile(h).x;

	// Compact Ac castellanus turret profile: crisp flat common base + rounded billowy convective crown.
	const float tallCast = smoothstep(0.0, 0.08, h) * (1.0 - 0.24 * smoothstep(0.24, 0.84, h)) * (1.0 - smoothstep(0.78, 1.0, h));
	const float turretBlend = smoothstep(480.0, 880.0, thicknessMeters);
	const float cumProfile = lerp(shallowAc, tallCast, turretBlend);

	float profile = lerp(strat, cumProfile, cumuliform);

	// At the rim the upper plates taper into the main lens. The column
	// footprint bends each plate's center and narrows its thickness.
	const float stack = MiddleOptics.y * saturate(1.0 - erosion * 3.0);
	if (stack > 1e-3) {
		const float core = smoothstep(0.04, 0.94, footprint);
		const float3 centers = float3(0.235, 0.56, 0.82) - (1.0 - core) * float3(0.07, 0.12, 0.18);
		const float3 halfWidths = float3(0.235, 0.135, 0.11) * lerp(0.60, 1.0, core);
		const float3 u = (h - centers) / halfWidths;
		const float3 plates = smoothstep(-1.0, -0.48, u) * (1.0 - smoothstep(0.15, 1.0, u));
		const float middle = plates.y * smoothstep(0.14, 0.60, footprint);
		const float upper = plates.z * smoothstep(0.32, 0.86, footprint) * smoothstep(300.0, 540.0, thicknessMeters);
		const float lens = max(plates.x, max(0.92 * middle, 0.80 * upper));
		profile = lerp(profile, lens, stack);
	}
	return saturate(profile);
}

// The sun columns use the same shallow Ac blend and the mean of the
// zero-centred detail terms used by the view march.
float MiddleShallowLiquid(float liquidFraction, float thicknessM)
{
	return liquidFraction * (1.0 - smoothstep(300.0, 740.0, thicknessM));
}

float MiddleLiquidActivity(float shallowLiquid, float detailStrength)
{
	return smoothstep(0.40, 0.68, shallowLiquid) * saturate(detailStrength * 2.0);
}

float MiddleLiquidMeanWater(float mixing)
{
	return 0.78 - 0.26 * mixing;
}

// Integrate the fine liquid structure along the occupied part of a ray.
// All four positions share one weather column, curl and lighting solve.
float2 MiddleLiquidDetail(float3 uv, float3 delta, float mip)
{
	const float3 d = 0.125 * delta;
	return 0.25 * (NoiseVoxel.SampleLevel(TileableSampler, uv - 3.0 * d, mip).bg +
					  NoiseVoxel.SampleLevel(TileableSampler, uv - d, mip).bg +
					  NoiseVoxel.SampleLevel(TileableSampler, uv + d, mip).bg +
					  NoiseVoxel.SampleLevel(TileableSampler, uv + 3.0 * d, mip).bg);
}

// Evaluate mixed-phase extinction at world position using shared low-cloud 3D assets.
void EvaluateMiddleDensity(float3 position, float footprintWidth, float fineDetailWeight, out MiddleSample result,
	float filamentFootprintWidth = 0.0, float heightDelta = 0.0, float2 segmentM = 0.0, bool reconstruct = true, bool resolveLiquid = false)
{
	result = (MiddleSample)0;
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	if (info.middleLayer.z <= 0.0)
		return;

	const float altitude = WeatherCloudAltitude(position, info.cloudCurvatureRadius);
	if (altitude < info.middleLayer.x || altitude > info.middleLayer.y)
		return;

	const float2 airMeters = (position.xy - MiddleWindAndFlags.xy) * GAME_UNIT_TO_M;
	const float footprintM = max(footprintWidth * GAME_UNIT_TO_M, 1.0);

	// 1. Main generating layer evaluation.
	const bool needVirga = (info.useVoxelNoise & MidFlagHasVirga) != 0u;
	// Use signed heights in the same coordinates as the base moment. A
	// downward ray meets the same four columns in the opposite order.
	const float verticalSpan = abs(heightDelta);
	const float2 rayHeight = float2(0.5, 0.0) + float2(altitude - info.middleLayer.w, heightDelta) * (GAME_UNIT_TO_M / MidHeightScaleMeters);
	const MiddleMoments moments = SampleMiddleMoments(airMeters, needVirga, reconstruct, segmentM, rayHeight);
	const MiddleColumn col = DecodeMiddleColumn(moments);

	if (col.footprint > 0.0) {
		const float thickM = col.thickness * GAME_UNIT_TO_M;
		const float marginM = lerp(25.0, 130.0, col.erosion);
		const float margin = marginM * GAME_UNITS_PER_METER + 0.5 * verticalSpan;

		// Keep the analytic overlap for very thin slabs and the distinct
		// vertical profiles of turrets and stacked lenses.
		// Shallow Ac keeps some of the noise-displaced centre profile.
		const float turret = smoothstep(480.0, 880.0, thickM);
		const float sheetWeight = (1.0 - smoothstep(1.6, 3.6, verticalSpan / col.thickness)) *
		                          (1.0 - MiddleOptics.y) * (1.0 - col.cumuliform * (0.20 + 0.80 * turret));
		const float2 sheet = float2(lerp(moments.sheet.x, moments.sheet.y, col.cumuliform), moments.sheet.z) * sheetWeight;
		if ((altitude >= col.baseAlt - margin && altitude <= col.baseAlt + col.thickness + margin) || sheet.x > 0.0) {
			const float liquidFraction = col.cumuliform * (1.0 - col.glaciation);
			const float shallowLiquid = MiddleShallowLiquid(liquidFraction, thickM);
			const float shallow = smoothstep(0.40, 0.68, shallowLiquid);
			// A step straddling the base or cap can have its midpoint in clear
			// air. Centre the shared noise and light within the clipped slab.
			// Retain the full step for the four geometry taps and optical depth.
			float offset = 0.0;
			float occupied = 1.0;
			[branch] if (resolveLiquid && shallow > 0.0 && verticalSpan > 0.0)
			{
				const float bottom = altitude - col.baseAlt;
				const float2 outside = saturate(0.5 - float2(bottom, col.thickness - bottom) / max(verticalSpan, 1.0));
				offset = 0.5 * shallow * sign(heightDelta) * (outside.x - outside.y);
				occupied = saturate(1.0 - shallow * (outside.x + outside.y));
			}
			const float3 liquidPos = float3(airMeters + offset * segmentM, (altitude - info.middleLayer.w + offset * heightDelta) * GAME_UNIT_TO_M);
			float altShaped = altitude;
			float cloudFraction = col.footprint;
			float coarseMod = 0.0;
			float curl = 0.0;

			if (col.erosion > 0.02 && info.skipShapeNoise == 0u) {
				// The same moist patch spans many cells. Traverse two oblique
				// sections of the existing volume in the middle wind frame.
				// The longer wave bends the smaller eddies without repeating
				// their phase at the edge of a texture tile.
				const float z = liquidPos.z;
				const float2 patch = liquidPos.xy / 3270.0;
				const float3 bankUV = float3(patch, z / 4380.0 + dot(patch, float2(0.463, -0.267)));
				const float bankMip = clamp(log2(max(footprintM * (128.0 / 3270.0), 1.0)), 0.0, 7.0);
				const float bank = TexWeatherWorley.SampleLevel(TileableSampler, bankUV, bankMip) - 0.548;
				const float2 flow = mul(float2x2(0.857, -0.515, 0.515, 0.857), liquidPos.xy) / float2(514.0, 659.0);
				const float2 tilt = float2(-0.361, 0.619);
				// Use the material fraction for the coordinate frame. Filtered
				// thickness changes with the ray chord and would twist the noise.
				const float liquid = smoothstep(0.40, 0.68, liquidFraction);
				const float3 eddyUV = lerp(float3(flow, z / 1430.0 + dot(flow, tilt)), MiddleLiquidCoordinates(flow, z / 650.0, tilt), liquid) +
				                      bank * lerp(1.0, 0.44, liquid) * float3(1.12, -0.85, 1.27);
				const float eddyMip = clamp(log2(max(footprintM * (128.0 / 514.0), 1.0)), 0.0, 7.0);
				const float eddy = TexWeatherWorley.SampleLevel(TileableSampler, eddyUV, eddyMip) - 0.548;
				curl = bank * 0.78 + eddy * 0.22;

				// Keep the liquid interior coherent. Entrainment reshapes the
				// marginal columns and the upper surface of deeper towers.
				const float hRaw = saturate((altitude - col.baseAlt) / col.thickness);
				const float liftM = min(thickM * 0.38, 135.0) * col.erosion * lerp(0.60, 1.0, hRaw);
				altShaped -= clamp(0.75 * bank + 1.60 * eddy, -0.95, 0.95) * (liftM * GAME_UNITS_PER_METER);
				const float cellular = sqrt(col.erosion) * col.cumuliform;
				const float mixed = 4.0 * col.footprint * (1.0 - col.footprint);
				cloudFraction = saturate(col.footprint + mixed * cellular * (1.06 * bank + 1.05 * eddy - 0.09));
				// Convective towers have more relief than shallow cells, even
				// over a saturated column where the mixed fraction vanishes.
				const float relief = 1.09 * bank + (0.82 + 1.58 * col.erosion) * eddy;
				coarseMod = lerp(curl * 0.56 * col.erosion, max(-0.88, cellular * relief), col.cumuliform);
			}

			// At a grazing view a whole generating cell can fit inside a
			// single march step. Integrate the overlap at its own centre so
			// crossing the sample plane does not switch the cloud on and off.
			float h = (altShaped - col.baseAlt) / max(col.thickness, 1.0);
			float fill = 1.0;
			const float span = verticalSpan / col.thickness;
			if (verticalSpan > 0.001 * col.thickness) {
				const float2 limits = saturate(h + float2(-0.5, 0.5) * span);
				const float covered = limits.y - limits.x;
				h = 0.5 * (limits.x + limits.y);
				// Account for the profile taper at both ends of a full slab.
				fill = saturate(covered / max(span, 1e-6)) * (1.0 - 0.26 * covered * covered);
			}
			float centre = fill * MiddleVerticalProfile(h, col.cumuliform, thickM, col.erosion, col.footprint);
			// Resolve the steep liquid-water taper even on short horizontal
			// projections, where the geometry filter only sees one column.
			[branch] if (resolveLiquid && shallow > 0.0 && span > 0.0)
			{
				const float4 heights = (altShaped - col.baseAlt) / col.thickness + span * float4(-0.375, -0.125, 0.125, 0.375);
				const float profileWeight = shallow * (1.0 - smoothstep(0.6, 1.2, span));
				const float4 profiles = lerp(MiddleStratiformProfile(heights), MiddleShallowProfile(heights), col.cumuliform);
				centre = lerp(centre, dot(profiles, 0.25), profileWeight);
			}
			const float vert = centre * (1.0 - sheet.y) + sheet.x * info.middleLayer.z / max(col.extinction * col.footprint, 1e-8);
			if (vert > 0.0) {
				float density = cloudFraction * vert;

				// Apply coarse Worley sculpting with strict footprint gate (prevents inflating trace dust).
				const float footGate = smoothstep(0.04, 0.28, col.footprint);
				const float coreProtect = smoothstep(0.22, 0.78, density);
				const float coreResponse = lerp(0.32, 0.75, col.cumuliform);
				density = saturate(density * (1.0 + coarseMod * lerp(1.0, coreResponse, coreProtect) * footGate));

				const float detailStrength = MiddleOptics.x * col.erosion * fineDetailWeight;
				if (detailStrength > 0.0 && info.skipShapeNoise == 0u && (info.useVoxelNoise & MidFlagHasVoxelNoise) != 0u && density > 1e-4) {
					// Round updrafts supply the body. Wind draws out its liquid fringe.
					[branch] if (shallowLiquid > 0.40)
					{
						// Shear acts most strongly on the evaporating fringe.
						const float rim = 1.0 - smoothstep(0.16, 0.90, cloudFraction);
						const float mixing = smoothstep(0.52, 0.86, col.erosion);
						const bool drawn = mixing > 0.50;
						const float period = drawn ? MidFilamentPeriod : MidTuftPeriod;
						const float2 strain = (drawn ? MiddleStrain(liquidPos.xy) : liquidPos.xy) / period;
						const float verticalPeriod = drawn ? MidFilamentVerticalPeriod : MidTuftPeriod;
						const float z = liquidPos.z / verticalPeriod;
						const float3 uv = MiddleLiquidCoordinates(strain, z, MidLiquidTilt) + curl * float3(0.52, -0.38, 0.42);
						float2 liquid;
						[branch] if (resolveLiquid)
						{
							const float2 xy = (drawn ? MiddleStrain(segmentM) : segmentM) / period;
							const float3 chord = MiddleLiquidCoordinates(xy, heightDelta * GAME_UNIT_TO_M / verticalPeriod, MidLiquidTilt);
							const float3 delta = chord * occupied;
							const float width = max(filamentFootprintWidth * GAME_UNIT_TO_M / period, 0.07 * length(delta));
							liquid = MiddleLiquidDetail(uv, delta, clamp(log2(max(1.0, 128.0 * width)), 0.0, 7.0));
						}
						else
						{
							const float widthM = drawn && filamentFootprintWidth > 0.0 ? max(filamentFootprintWidth * GAME_UNIT_TO_M, 1.0) : footprintM;
							const float mip = clamp(log2(max(1.0, 128.0 * widthM / period)), 0.0, 7.0);
							liquid = NoiseVoxel.SampleLevel(TileableSampler, uv, mip).bg;
						}
						const float activity = MiddleLiquidActivity(shallowLiquid, detailStrength);
						// Fade through the common body at the coordinate switch.
						// Centre B/G about their weighted volume mean so the last
						// mip carries the average condensate without extra contrast.
						const float contrast = smoothstep(0.0, 0.46, abs(mixing - 0.50));
						const float thread = dot(liquid, float2(0.68, 0.32)) - 0.302;
						const float water = MiddleLiquidMeanWater(mixing) + 0.66 * curl + thread * (1.02 + 2.30 * rim) * contrast;
						density *= lerp(1.0, clamp(water, 0.13, 1.60), activity);
					}
					else
					{
						const float mip = clamp(log2(max(1.0, 128.0 * footprintM / 1320.0)), 0.0, 5.0);
						const float3 uv = float3(liquidPos.xy, 0.56 * liquidPos.z) / 1320.0 +
						                  curl * col.cumuliform * float3(-0.64, 0.48, 0.55);
						const float4 noise = NoiseVoxel.SampleLevel(TileableSampler, uv, mip);
						const float billowWeight = saturate(col.cumuliform * (1.0 - 0.55 * col.glaciation) * smoothstep(0.08, 0.60, density));
						const float2 thresholds = NubisErosionThresholds(noise, density);
						const float edgeActivity = (1.0 - 0.65 * smoothstep(0.35, 0.88, density)) * footGate;
						const float threshold = saturate(lerp(thresholds.x, thresholds.y, billowWeight) * lerp(1.0, 1.55, col.cumuliform));
						const float billowDetail = 1.0 - smoothstep(0.18, 0.40, shallowLiquid);
						density = ErodeVoxelSupport(density, threshold * detailStrength * edgeActivity * billowDetail);
						const float veil = (1.0 - smoothstep(0.10, 0.35, col.cumuliform)) * (1.0 - smoothstep(2.0, 7.0, col.extinction * thickM));
						density *= lerp(1.0, 0.64 + 0.60 * noise.b, veil * saturate(6.0 * detailStrength));
					}
				}

				if (density > 0.0) {
					const float ext = density * col.extinction;
					result.liquidExtinction = ext * (1.0 - col.glaciation);
					result.iceExtinction = ext * col.glaciation;
					result.shallowWeight = shallow;
					result.rayOffset = offset;
				}
			}
		}
	}

	// 2. Sub-cloud curved wind-sheared ice virga (zero cost when no virga is active).
	if (needVirga) {
		// Estimate fall distance relative to local or reference base.
		const float approxBaseAlt = col.footprint > 0.0 ? col.baseAlt : info.middleLayer.w;
		const float estFallM = (approxBaseAlt - altitude) * GAME_UNIT_TO_M;
		if (estFallM > 0.0 || altitude < col.baseAlt + 0.12 * col.thickness) {
			const float fallClampedM = clamp(estFallM, 0.0, MidVirgaScaleMeters);
			const float vApprox = saturate(fallClampedM / MidVirgaScaleMeters);
			// Quadratic wind-shear advection trajectory reproduces curved comma fallstreaks.
			const float2 shearShiftM = MiddleOptics.zw * (fallClampedM * (1.0 + 0.5 * vApprox));
			MiddleColumn vCol = col;
			if (dot(shearShiftM, shearShiftM) > 100.0) {
				vCol = DecodeMiddleColumn(SampleMiddleMoments(airMeters - shearShiftM, true, reconstruct, segmentM));
			}
			if (vCol.footprint > 0.0 && vCol.virgaStrength > 0.005) {
				const float exactFall = vCol.baseAlt + 0.12 * vCol.thickness - altitude;
				if (exactFall > 0.0 && exactFall < vCol.virgaDepth) {
					const float v = saturate(exactFall / max(vCol.virgaDepth, 1.0));
					// Smooth fade in right below liquid base, then gradual sublimation into dry air.
					const float vProfile = smoothstep(0.0, 0.12, v) * pow(1.0 - v, 1.35);
					// Two incommensurate rotated octaves eliminate any periodic vanishing-point streaks.
					float streak = 0.68;
					if ((info.useVoxelNoise & MidFlagHasVoxelNoise) != 0u) {
						const float2 vAir = airMeters - shearShiftM;
						const float vZ = (altitude - info.middleLayer.w) * GAME_UNIT_TO_M;
						const float3 sc0 = float3(vAir / 620.0, vZ / 2400.0);
						const float2 vRot = float2(0.766 * vAir.x - 0.643 * vAir.y, 0.643 * vAir.x + 0.766 * vAir.y);
						const float3 sc1 = float3(vRot / 1510.0 + float2(0.31, 0.73), vZ / 3100.0 + 0.19);
						const float mip0 = clamp(log2(max(footprintM * (128.0 / 620.0), 1.0)), 0.0, 5.0);
						const float mip1 = clamp(log2(max(footprintM * (128.0 / 1510.0), 1.0)), 0.0, 5.0);
						const float4 nv0 = NoiseVoxel.SampleLevel(TileableSampler, sc0, mip0);
						const float4 nv1 = NoiseVoxel.SampleLevel(TileableSampler, sc1, mip1);
						// The broad ice plume survives between neighbouring
						// filaments. Its source still follows the parent turret.
						const float plume = smoothstep(0.16, 0.60, nv1.b);
						const float fibres = smoothstep(0.04, 0.33, 0.65 * nv0.r + 0.35 * nv0.g);
						streak = lerp(0.52 + 0.21 * plume, (0.15 + 0.85 * plume) * (0.32 + 0.94 * fibres), vCol.cumuliform);
					}
					const float virgaExtScale = (0.26 + 0.22 * vCol.virgaStrength) * vCol.virgaStrength;
					result.iceExtinction += vCol.footprint * vProfile * streak * virgaExtScale * vCol.extinction;
				}
			}
		}
	}

	result.totalExtinction = result.liquidExtinction + result.iceExtinction;
}

// Scalar density wrapper for terrain shadow volume and cloud shadow mean consumers.
float MiddleCloudDensity(float3 position, float footprintWidth)
{
	MiddleSample s;
	EvaluateMiddleDensity(position, footprintWidth, 0.0, s);
	return s.totalExtinction;
}

// Average a compact Ac profile over the entire step, including clear air.
// The integral of MiddleShallowProfile is about 0.69. The quadratic
// 6h(1-h) has unit area and variance 0.05 in units of column thickness.
float MiddleAmbientAcProfile(float h, float heightSpan)
{
	const float2 bounds = saturate(h + float2(-0.5, 0.5) * heightSpan);
	const float center = 0.5 * (bounds.x + bounds.y);
	const float width = bounds.y - bounds.x;
	return 0.70 * (width / heightSpan) * (6.0 * center * (1.0 - center) - 0.5 * width * width);
}

// Ray and vertical optical depths, followed by the fractions of ray
// depth in Ac and in Ac without a narrow beam in MiddleSunChord.
float4 MiddleRayDepth(float3 origin, float3 direction, float maxDistance = 1e30, bool ambient = false)
{
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	if (info.middleLayer.z <= 0.0)
		return 0.0;

	const float2 outer = IntersectWeatherCloudBelow(origin, direction, info.middleLayer.y, info.cloudCurvatureRadius);
	if (outer.y <= 0.0 || outer.x >= maxDistance)
		return 0.0;
	const float2 inner = IntersectWeatherCloudBelow(origin, direction, info.middleLayer.x, info.cloudCurvatureRadius);

	float2 spans[2];
	uint count = 0u;
	if (inner.y > inner.x && inner.x > outer.x && inner.y < outer.y) {
		spans[count++] = float2(max(outer.x, 0.0), min(inner.x, maxDistance));
		spans[count++] = float2(max(inner.y, 0.0), min(outer.y, maxDistance));
	} else {
		spans[count++] = float2(max(outer.x, 0.0), min(outer.y, maxDistance));
	}

	float rayDepth = 0.0;
	float verticalDepth = 0.0;
	float2 acDepth = 0.0;
	float acVertical = 0.0;
	[unroll] for (uint s = 0u; s < 2u; ++s)
	{
		if (s >= count)
			break;
		const float2 span = spans[s];
		if (span.y <= span.x)
			continue;
		const float len = span.y - span.x;
		// Limit only long ambient chords. Keep the sun path from cirrus intact.
		const uint steps = clamp(uint(ceil(len * GAME_UNIT_TO_M / 4500.0)), 2u, ambient ? 7u : 10u);
		const float stepLen = len / float(steps);
		const float stepMeters = stepLen * GAME_UNIT_TO_M;
		[loop] for (uint i = 0u; i < steps; ++i)
		{
			const float3 p = origin + direction * (span.x + (float(i) + 0.5) * stepLen);
			const float alt = WeatherCloudAltitude(p, info.cloudCurvatureRadius);
			const MiddleColumn col = SampleMiddleColumn(p.xy);
			if (col.footprint <= 0.0)
				continue;
			const float thickM = col.thickness * GAME_UNIT_TO_M;
			const float h = (alt - col.baseAlt) / col.thickness;
			const float stack = MiddleOptics.y * saturate(1.0 - 3.0 * col.erosion);
			const float ac = ambient ? smoothstep(0.20, 0.70, col.cumuliform) * (1.0 - stack) : 0.0;
			float ext = 0.0;
			if (ac < 1.0 && h > 0.0 && h < 1.0) {
				ext = col.footprint * MiddleVerticalProfile(h, col.cumuliform, thickM, col.erosion, col.footprint) * col.extinction;
			}
			if (ac > 0.0) {
				// Both midpoints can miss a thin generating layer inside the
				// much taller weather shell. Integrate using the local radial slope.
				const float slope = abs(dot(p, direction) + 0.5 * info.cloudCurvatureRadius * direction.z) /
				                    max(0.5 * info.cloudCurvatureRadius + alt, 1.0);
				const float heightSpan = max(1e-4, stepLen * slope / col.thickness);
				const float acExt = col.footprint * MiddleAmbientAcProfile(h, heightSpan) * col.extinction;
				ext = lerp(ext, acExt, ac);
				const float shallow = MiddleShallowLiquid(col.cumuliform * (1.0 - col.glaciation), thickM);
				const float liquid = smoothstep(0.40, 0.68, shallow) * (1.0 - col.glaciation);
				const float depth = ac * acExt * stepMeters;
				acDepth += depth * float2(1.0, 1.0 - liquid);
				acVertical += depth * slope;
			}
			if (col.virgaStrength > 0.005 && alt < col.baseAlt && alt > col.baseAlt - col.virgaDepth) {
				const float v = saturate((col.baseAlt - alt) / max(col.virgaDepth, 1.0));
				ext += col.footprint * smoothstep(0.0, 0.12, v) * pow(1.0 - v, 1.35) * 0.65 * (0.26 + 0.22 * col.virgaStrength) * col.virgaStrength * col.extinction;
			}
			rayDepth += ext * stepMeters;
			// Keep the peak column estimate for stratiform clouds and virga.
			const float colVert = col.footprint * (0.58 * thickM + 0.18 * col.virgaStrength * (col.virgaDepth * GAME_UNIT_TO_M) * (0.26 + 0.22 * col.virgaStrength)) * col.extinction;
			verticalDepth = max(verticalDepth, colVert);
		}
	}
	const float2 fraction = saturate(acDepth / max(rayDepth, 1e-6));
	return float4(rayDepth, verticalDepth * (1.0 - fraction.x) + acVertical, fraction);
}

// Integrate to the same handoff used by InjectMidSolar. Three-point
// Gauss-Radau includes the view sample at zero, leaving two new probes.
// Integrate the uncovered tail separately when the solar cache fades out.
float MiddleLocalSunDepth(float3 position, float3 lightDir, float localExtinction, float fallbackWeight, float footprintWidth, float fineDetailWeight)
{
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	const float axis = dot(position, lightDir) + 0.5 * info.cloudCurvatureRadius * lightDir.z;
	const float2 delta = dot(position.xy, position.xy) + (position.z - info.middleLayer.xy) *
	                                                         (info.cloudCurvatureRadius + position.z + info.middleLayer.xy);
	const float rangeM = fallbackWeight > 0.0 ? 1650.0 : MidLocalShadowRangeMeters;
	const float3 path = MiddleSunPath(axis, delta, rangeM * GAME_UNITS_PER_METER) * GAME_UNIT_TO_M;
	const float gap = path.y - path.x;
	const float localM = min(path.x, MidLocalShadowRangeMeters) + max(0.0, min(path.z, MidLocalShadowRangeMeters) - path.y);
	const float tailM = max(0.0, path.x - MidLocalShadowRangeMeters) + max(0.0, path.z - max(path.y, MidLocalShadowRangeMeters));

	static const float nodes[4] = { 0.35505103, 0.84494897, 0.21132487, 0.78867513 };
	static const float weights[4] = { 0.51248583, 0.37640306, 0.5, 0.5 };
	float depth = localExtinction * (localM / 9.0);
	const uint count = tailM > 0.0 && fallbackWeight > 0.0 ? 4u : 2u;
	[loop] for (uint i = 0u; i < count; ++i)
	{
		const float widthM = i < 2u ? localM : tailM;
		const float along = (i < 2u ? 0.0 : localM) + nodes[i] * widthM;
		const float distM = along + (along > path.x ? gap : 0.0);
		const float3 pos = position + lightDir * (distM * GAME_UNITS_PER_METER);
		// Share the view's relief, coverage and erosion. Bilinear columns
		// keep these probes cheap. Filter at least to the view footprint.
		MiddleSample probe;
		const float width = max(footprintWidth, 0.125 * widthM * GAME_UNITS_PER_METER);
		const float detail = i < 2u && UsePerformanceCloudSteps == 0u ? fineDetailWeight : 0.0;
		EvaluateMiddleDensity(pos, width, detail, probe, 0.0, 0.0, 0.0, false);
		depth += weights[i] * widthM * probe.totalExtinction * (i < 2u ? 1.0 : fallbackWeight);
	}
	return depth;
}

float3 MiddleCloudDisplacement(float3 position)
{
	return float3(MiddleWindAndFlags.zw, 0.0);
}

#endif
