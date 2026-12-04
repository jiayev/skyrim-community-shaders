#ifndef PHYSICAL_SKY_MID_CLOUD_HLSLI
#define PHYSICAL_SKY_MID_CLOUD_HLSLI

// Unified dual-window physical middle-cloud representation (Altostratus & Altocumulus).
// Near window (48 km): 1024^2, Geo t99 and Mat t101.
// Far window (256 km): 512^2, Geo t102 and Mat t103.
// Map A (Geo) moment-weighted RGBA16F: (F, F*(zBaseOffset/4000+0.5), F*(thickness/4000), F*(thickness/4000)*opticalDensity)
// Map B (Mat) moment-weighted RGBA16F: (F*erosion, F*cumuliform, F*virgaStrength, F*glaciation)
// Map C (Virga) R16F: F*virgaDepth/2000, sampled only for columns producing virga.

Texture2D<float4> TexMiddleGeoNear : register(t99);
Texture2D<float2> TexUpperSunDepth : register(t100);
Texture2D<float4> TexMiddleMatNear : register(t101);
Texture2D<float4> TexMiddleGeoFar : register(t102);
Texture2D<float4> TexMiddleMatFar : register(t103);
Texture2D<float4> TexMiddleVirgaNear : register(t119);
Texture2D<float4> TexMiddleVirgaFar : register(t120);

static const float MidHeightScaleMeters = 4000.0;
static const float MidVirgaScaleMeters = 2000.0;
static const float MidFilamentPeriod = 112.0;
static const float MidFilamentVerticalPeriod = 2400.0;

float2 MiddleStrain(float2 horizontal)
{
	return horizontal - 0.86 * MiddleFilamentAxis * dot(horizontal, MiddleFilamentAxis);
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

float UpperSunTransmission(float3 position)
{
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	float transmission = 1.0;
	[branch] if (info.middleLayer.z > 0.0)
	{
		const float2 uv = (position.xy - UpperSunGridCenter()) / (2.0 * info.rayMarchRange) + 0.5;
		const float2 depth = TexUpperSunDepth.SampleLevel(TransmittanceSampler, uv, 0);
		const float altitude = WeatherCloudAltitude(position, info.cloudCurvatureRadius);
		const float height = saturate((altitude - info.lowCloudBaseAltitude) / max(info.lowCloudTopAltitude - info.lowCloudBaseAltitude, 1.0));
		transmission = exp(-lerp(depth.x, depth.y, height) * info.sunExtinction);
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
	float heightFraction;    // normalized [0, 1] height inside generating layer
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
};

float4 ReadMiddleMoment(Texture2D<float4> field, float2 uv, CloudColumnFilter filter, bool reconstruct)
{
	if (reconstruct)
		return SampleCloudColumnMoments(field, TransmittanceSampler, filter);
	return field.SampleLevel(TransmittanceSampler, uv, 0);
}

MiddleMoments SampleMiddleMoments(float2 airMeters, bool needVirga, bool reconstruct = true)
{
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	const float2 nearUV = (airMeters - info.middleNearWindow.xy) * info.middleNearWindow.zw + 0.5;
	const float2 edgeDist = min(nearUV, 1.0 - nearUV);
	const float nearWeight = smoothstep(0.0, 0.0625, min(edgeDist.x, edgeDist.y));

	MiddleMoments moments = (MiddleMoments)0;
	if (nearWeight > 0.0) {
		const CloudColumnFilter filter = MakeCloudColumnFilter(nearUV, MidNearTextureSize);
		moments.geo = ReadMiddleMoment(TexMiddleGeoNear, nearUV, filter, reconstruct) * nearWeight;
		if (moments.geo.x > 0.0) {
			moments.mat = ReadMiddleMoment(TexMiddleMatNear, nearUV, filter, reconstruct) * nearWeight;
			if (needVirga && moments.mat.z > 0.0)
				moments.virga = ReadMiddleMoment(TexMiddleVirgaNear, nearUV, filter, reconstruct).r * nearWeight;
		}
	}
	if (nearWeight < 1.0) {
		const float2 farUV = (airMeters - MiddleFarWindow.xy) * MiddleFarWindow.zw + 0.5;
		const float2 farEdge = min(farUV, 1.0 - farUV);
		const float farInside = smoothstep(0.0, 0.02, min(farEdge.x, farEdge.y));
		const float farWeight = (1.0 - nearWeight) * farInside;
		if (farWeight > 0.0) {
			const CloudColumnFilter filter = MakeCloudColumnFilter(farUV, MidFarTextureSize);
			const float4 farGeo = ReadMiddleMoment(TexMiddleGeoFar, farUV, filter, reconstruct);
			moments.geo += farGeo * farWeight;
			if (farGeo.x > 0.0) {
				const float4 farMat = ReadMiddleMoment(TexMiddleMatFar, farUV, filter, reconstruct);
				moments.mat += farMat * farWeight;
				if (needVirga && farMat.z > 0.0)
					moments.virga += ReadMiddleMoment(TexMiddleVirgaFar, farUV, filter, reconstruct).r * farWeight;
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

	// Stratiform smooth dome (As translucidus / opacus).
	const float strat = smoothstep(0.0, 0.24, h) * (1.0 - smoothstep(0.72, 1.0, h));

	// Shallow Ac supercooled liquid generating top (peaking at h ~ 0.68-0.74, Carey 2008 / Barrett 2020).
	const float shallowAc = smoothstep(0.0, 0.14, h) * pow(saturate(h), 0.38) * (1.0 - smoothstep(0.76, 1.0, h)) * 1.18;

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

// Evaluate mixed-phase extinction at world position using shared low-cloud 3D assets
// (TexWeatherWorley + NoiseVoxel) with proper pixel-footprint mip filtering.
void EvaluateMiddleDensity(float3 position, float footprintWidth, float fineDetailWeight, out MiddleSample result, float filamentFootprintWidth = 0.0)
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
	const MiddleColumn col = DecodeMiddleColumn(SampleMiddleMoments(airMeters, needVirga));

	if (col.footprint > 0.0) {
		const float thickM = col.thickness * GAME_UNIT_TO_M;
		const float marginM = lerp(25.0, 130.0, col.erosion);
		const float margin = marginM * GAME_UNITS_PER_METER;

		if (altitude >= col.baseAlt - margin && altitude <= col.baseAlt + col.thickness + margin) {
			float altShaped = altitude;
			float cloudFraction = col.footprint;
			float coarseMod = 0.0;
			float curl = 0.0;

			if (col.erosion > 0.02 && info.skipShapeNoise == 0u) {
				const float turretFactor = smoothstep(480.0, 880.0, thickM);
				// A shallow cloudlet stays coherent through the liquid slab.
				// Shorter vertical correlation lets deeper turrets develop rising lobes.
				const float3 worleyPeriod = float3(980.0, 980.0, lerp(3200.0, 1500.0, turretFactor));
				const float3 worleyCoord = float3(airMeters, (altitude - col.baseAlt) * GAME_UNIT_TO_M) / worleyPeriod;
				const float worleyMip = clamp(log2(max(footprintM * (128.0 / worleyPeriod.x), 1.0)), 0.0, 5.0);
				// Traverse oblique slices of the tile so successive cloudlets do
				// not repeat the same 2D cross-section of the volume.
				const float w0 = TexWeatherWorley.SampleLevel(TileableSampler,
					float3(worleyCoord.xy, worleyCoord.z + dot(worleyCoord.xy, float2(0.37, -0.29))), worleyMip);
				const float2 wRot = float2(0.80 * worleyCoord.x - 0.60 * worleyCoord.y, 0.60 * worleyCoord.x + 0.80 * worleyCoord.y);
				const float3 eddyUV = float3(wRot * float2(3.8, 5.6), worleyCoord.z * 3.8) +
				                      float3(0.37, 0.19, 0.61 + dot(wRot, float2(2.14, 1.77))) + (w0 - 0.55) * float3(1.63, -1.18, 0.87);
				const float eddyMip = clamp(log2(max(footprintM * (128.0 * 5.6 / worleyPeriod.x), 1.0)), 0.0, 7.0);
				const float w1 = TexWeatherWorley.SampleLevel(TileableSampler, eddyUV, eddyMip);
				const float w = lerp(w0, w1, 0.38);
				curl = 0.77 * (w0 - 0.55) + 0.23 * (w1 - 0.55);
				const float hRaw = saturate((altitude - col.baseAlt) / max(col.thickness, 1.0));
				const float liftAmpM = min(thickM * 0.34, 135.0) * col.erosion * lerp(0.25, 1.0, hRaw);
				altShaped += (w - 0.50) * (2.0 * liftAmpM * GAME_UNITS_PER_METER);

				// Redistribute the mixed fraction of a column into cloudlets.
				// Keep a zero footprint empty and a fully covered footprint filled.
				const float cellular = sqrt(col.erosion);
				const float mixed = 4.0 * col.footprint * (1.0 - col.footprint);
				// Entrainment changes the local wet fraction through the entire fringe.
				// Smaller eddies vary around the larger lobe, including inside its rim.
				const float cells = clamp(1.85 * (w0 - 0.55) + 2.65 * (w1 - 0.55), -0.84, 0.84);
				cloudFraction = saturate(col.footprint + mixed * cellular * col.cumuliform * cells);
				const float relief = 3.8 * (w1 - 0.55);
				coarseMod = lerp((w - 0.49) * 0.50 * col.erosion, relief * cellular, col.cumuliform);
			}

			const float h = (altShaped - col.baseAlt) / max(col.thickness, 1.0);
			const float vert = MiddleVerticalProfile(h, col.cumuliform, thickM, col.erosion, col.footprint);
			if (vert > 0.0) {
				float density = cloudFraction * vert;

				// Apply coarse Worley sculpting with strict footprint gate (prevents inflating trace dust).
				const float footGate = smoothstep(0.04, 0.28, col.footprint);
				const float coreProtect = smoothstep(0.22, 0.78, density);
				const float coreResponse = lerp(0.32, 0.75, col.cumuliform);
				density = saturate(density * (1.0 + coarseMod * lerp(1.0, coreResponse, coreProtect) * footGate));

				const float detailStrength = MiddleOptics.x * col.erosion * fineDetailWeight;
				if (detailStrength > 0.0 && info.skipShapeNoise == 0u && (info.useVoxelNoise & MidFlagHasVoxelNoise) != 0u && density > 1e-4) {
					const float3 posM = float3(airMeters, (altitude - info.middleLayer.w) * GAME_UNIT_TO_M);
					// Round updrafts supply the body. Wind draws out its liquid fringe.
					const float shallowLiquid = col.cumuliform * (1.0 - col.glaciation) * (1.0 - smoothstep(300.0, 740.0, thickM));
					[branch] if (shallowLiquid > 0.40)
					{
						// Oblique slices desynchronise the strands along each crest.
						const float mixing = smoothstep(0.47, 0.80, col.erosion);
						const bool drawn = mixing > 0.32;
						const float2 strain = drawn ? MiddleStrain(airMeters) / MidFilamentPeriod : airMeters / 260.0;
						const float3 uv = float3(strain, posM.z / (drawn ? MidFilamentVerticalPeriod : 620.0) + dot(strain, float2(0.39, -0.53))) +
						                  curl * float3(0.72, -0.90, 0.47);
						const float widthM = drawn && filamentFootprintWidth > 0.0 ? max(filamentFootprintWidth * GAME_UNIT_TO_M, 1.0) : footprintM;
						const float mip = clamp(log2(max(1.0, 128.0 * widthM / (drawn ? MidFilamentPeriod : 260.0))), 0.0, 7.0);
						const float2 liquid = NoiseVoxel.SampleLevel(TileableSampler, uv, mip).rg;
						const float rim = 1.0 - smoothstep(0.23, 0.94, col.footprint);
						const float activity = smoothstep(0.40, 0.68, shallowLiquid) * saturate(detailStrength * 2.0);
						// Let the common cellular condensate carry the transition
						// between isotropic tufts and the advected liquid coordinate.
						const float textureWeight = drawn ? smoothstep(0.32, 0.73, mixing) : 1.0 - smoothstep(0.02, 0.32, mixing);
						const float feather = drawn ? 0.68 + 0.32 * rim : 0.36 + 0.44 * rim;
						const float thread = smoothstep(0.025, 0.30, 0.68 * liquid.y + 0.32 * liquid.x);
						const float cellWater = lerp(0.44, 1.0, smoothstep(-0.14, 0.11, curl));
						density *= lerp(1.0, lerp(cellWater, 0.055 + 0.945 * thread, feather * textureWeight), activity);
					}
					else
					{
						const float mip = clamp(log2(max(1.0, 128.0 * footprintM / 1320.0)), 0.0, 5.0);
						const float4 noise = NoiseVoxel.SampleLevel(TileableSampler, float3(posM.xy, 0.56 * posM.z) / 1320.0, mip);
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
					result.heightFraction = saturate(h);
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
				vCol = DecodeMiddleColumn(SampleMiddleMoments(airMeters - shearShiftM, true));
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
						const float rawStreak = smoothstep(0.24, 0.84, 0.45 * nv0.r + 0.25 * nv0.g + 0.30 * nv1.r);
						// Broad soft rain-curtain sheets under stratiform As; distinct fibrous commas under Ac floccus.
						streak = lerp(lerp(0.55, 0.88, rawStreak), rawStreak, vCol.cumuliform);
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

// Fast analytic ray optical depth through the curved middle-cloud shell (for UpperSunDepth & WeatherAmbientBoundary).
// Returns float2(rayOpticalDepth, meanVerticalOpticalDepth).
float2 MiddleRayDepth(float3 origin, float3 direction, float maxDistance = 1e30)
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
	[unroll] for (uint s = 0u; s < 2u; ++s)
	{
		if (s >= count)
			break;
		const float2 span = spans[s];
		if (span.y <= span.x)
			continue;
		const float len = span.y - span.x;
		const uint steps = clamp(uint(ceil(len * GAME_UNIT_TO_M / 4500.0)), 2u, 10u);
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
			const float h = (alt - col.baseAlt) / max(col.thickness, 1.0);
			float ext = 0.0;
			if (h > 0.0 && h < 1.0) {
				ext += col.footprint * MiddleVerticalProfile(h, col.cumuliform, thickM, col.erosion, col.footprint) * col.extinction;
			}
			if (col.virgaStrength > 0.005 && alt < col.baseAlt && alt > col.baseAlt - col.virgaDepth) {
				const float v = saturate((col.baseAlt - alt) / max(col.virgaDepth, 1.0));
				ext += col.footprint * smoothstep(0.0, 0.12, v) * pow(1.0 - v, 1.35) * 0.65 * (0.26 + 0.22 * col.virgaStrength) * col.virgaStrength * col.extinction;
			}
			rayDepth += ext * stepMeters;
			// Estimate vertical column depth contribution cleanly.
			const float colVert = col.footprint * (0.58 * thickM + 0.18 * col.virgaStrength * (col.virgaDepth * GAME_UNIT_TO_M) * (0.26 + 0.22 * col.virgaStrength)) * col.extinction;
			verticalDepth = max(verticalDepth, colVert);
		}
	}
	return float2(rayDepth, verticalDepth);
}

// Unified local solar relief probe:
//   - farFallback == false: ultra-lean 2-tap probe strictly inside [0, 300 m], paired with MiddleSolarDepth (> 300 m)
//   - farFallback == true: 4-tap cold-start fallback over [0, 1650 m] on frame 1 before MiddleTransport publishes
float MiddleLocalSunDepth(float3 position, float3 lightDir, float localExtinction, float fallbackWeight)
{
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	static const float reliefDists[4] = { 80.0, 240.0, 620.0, 1650.0 };
	const uint count = fallbackWeight > 0.0 ? 4u : 2u;
	float opticalDepth = 0.0;
	float prevDistM = 0.0;
	float prevExt = localExtinction;

	[loop] for (uint i = 0u; i < count; ++i)
	{
		const float distM = reliefDists[i];
		const float weight = i < 2u ? 1.0 : fallbackWeight;
		const float3 samplePos = position + lightDir * (distM * GAME_UNITS_PER_METER);
		const float alt = WeatherCloudAltitude(samplePos, info.cloudCurvatureRadius);
		if (alt > info.middleLayer.y || alt < info.middleLayer.x) {
			const float edgeAlt = alt > info.middleLayer.y ? info.middleLayer.y : info.middleLayer.x;
			const float prevAlt = WeatherCloudAltitude(position + lightDir * (prevDistM * GAME_UNITS_PER_METER), info.cloudCurvatureRadius);
			const float remainM = clamp(abs(edgeAlt - prevAlt) * GAME_UNIT_TO_M / max(abs(lightDir.z), 0.08), 0.0, distM - prevDistM);
			opticalDepth += weight * (0.5 * prevExt * remainM);
			break;
		}
		const MiddleColumn col = SampleMiddleColumn(samplePos.xy);
		float ext = 0.0;
		if (col.footprint > 0.0) {
			const float thickM = col.thickness * GAME_UNIT_TO_M;
			const float h = (alt - col.baseAlt) / max(col.thickness, 1.0);
			if (h > 0.0 && h < 1.0)
				ext += col.footprint * MiddleVerticalProfile(h, col.cumuliform, thickM, col.erosion, col.footprint) * col.extinction;
			if (col.virgaStrength > 0.005 && alt < col.baseAlt && alt > col.baseAlt - col.virgaDepth) {
				const float v = saturate((col.baseAlt - alt) / max(col.virgaDepth, 1.0));
				ext += col.footprint * smoothstep(0.0, 0.12, v) * pow(1.0 - v, 1.35) * 0.55 * (0.26 + 0.22 * col.virgaStrength) * col.virgaStrength * col.extinction;
			}
		}
		opticalDepth += weight * (0.5 * (prevExt + ext) * (distM - prevDistM));
		prevDistM = distM;
		prevExt = ext;
	}
	return opticalDepth;
}

float3 MiddleCloudDisplacement(float3 position)
{
	return float3(MiddleWindAndFlags.zw, 0.0);
}

#endif
