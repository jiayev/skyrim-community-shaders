// Community Shaders
// Authors: Profjack, Jiaye
//
// References: Nubis Evolved (2022), Nubis Cubed (2023).

#define PHYSICAL_SKY_VOLUMETRICS
#ifdef WEATHER_DECK_ONLY
#	define WEATHER_PROFILES_ONLY
#endif
#ifndef COMPUTESHADER
#	define COMPUTESHADER
#endif
#define PS_SKY_SAMPLERS
#define PS_PREPASS_RSRCS
#define PS_NO_RSRCS
#define OMIT_PS_NAMESPACE
#ifdef CLOUD_AP_SHADOW
#	define PS_ENABLE_DIRLIGHT_TRANSMITTANCE
#	define PS_LINEAR_SHADOW_SAMPLER
#	define AP_DIRECT_SHADOW_REGISTER t7
#	define TERRAIN_SHADOW_REGISTER t36
#	define CLOUD_SHADOW_REGISTER t37
#endif
Texture3D<float> TexShadowVolume : register(t14);
#include "Common/Spherical Harmonics/SphericalHarmonics.hlsli"
#include "PhysicalSky/CloudGeometry.hlsli"
#include "PhysicalSky/CloudNoise.hlsli"
#include "PhysicalSky/Common.hlsli"
#include "PhysicalSky/Lightning.hlsli"
#ifdef CLOUD_AP_SHADOW
#	include "PhysicalSky/ApShadow.hlsli"
#endif

static const float GAME_UNITS_PER_METER = 1.0 / GAME_UNIT_TO_M;

float EncodeCloudDepth(float gameUnitDepth)
{
	return gameUnitDepth * GAME_UNIT_TO_M * 0.001;
}

float DecodeCloudDepth(float encodedDepth)
{
	return encodedDepth * 1000.0 * GAME_UNITS_PER_METER;
}

SamplerState TileableSampler : register(s2);
SamplerState CirrusSampler : register(s5);
#define TransmittanceSampler SampTr
#define SkyViewSampler SampSv

struct CloudLayer
{
	float lowestAltitude;
	float highestAltitude;
};

#include "PhysicalSky/StormData.hlsli"

struct VolumetricCloudData
{
	float rayMarchRange;
	float shadowVolumeRange;
	float marchStepScale;
	uint cloudFrameIndex;

	float2 rcpFrameDim;
	float2 activeFrameDim;
	float2 lowFrameDim;
	float2 previousFrameDim;

	float3 dirlightDir;
	float bottomZ;
	float3 previousCamera;
	float planetRadius;

	float lowestCloudAltitude;
	float highestCloudAltitude;
	float lowCloudBaseAltitude;
	float lowCloudTopAltitude;

	float weatherBaseTopAltitude;
	float weatherStormTopAltitude;
	float cloudCurvatureRadius;
	float weatherBaseDeltaMeters;

	float shadowVolumeBottom;
	float shadowVolumeTop;
	uint historyValid;
	uint cirrusEnabled;

	float2 weatherFrequency;
	float2 noiseWindOffset;
	float2 cloudWindDelta;
	float2 cirrusWindOffset;

	float2 cirrusWindDelta;
	float cirrusAltitude;
	float cirrusUvInvSize;

	float cirrusDensityScale;
	float cirrusLightThickness;
	float phaseForwardG;
	float phaseBackwardG;

	float cumulusExtinction;
	float coverageBottomPower;
	float coverageHeightRange;
	float bottomDensityPower;

	float bottomDensityWidth;
	float topExpansion;
	float scatterDensityThreshold;
	float scatterDensityPower;

	float cloudLightingScale;
	float sunExtinction;
	float viewExtinction;
	float ambientStrength;

	float msAlbedo;
	float msStrength;
	float msBoundaryWidth;
	float msTransportExtinction;

	float4 weatherDetail;
	row_major float4x4 previousViewProj;

	float4 lowCloudPhase;
	uint stormCount;
	uint voxelCount;
	float2 voxelAltitude;
	uint skipShapeNoise;
	uint useVoxelNoise;       // Bitflags: MidFlagValid/FinitePaint/HasVirga/HasVoxelNoise
	float2 noisePadding;      // previous curvature radius, weather-history refresh weight
	float4 middleLayer;       // bottom/top (game units), extinction/metre, reference base altitude (game units)
	float4 middleNearWindow;  // near origin XY (m), inverse near span XY (1/m)
};

cbuffer VolumetricCloudConstants : register(b1)
{
	VolumetricCloudData VolumetricCloudBuffer[1];
	float4 CloudMsCalibration[49];
	float4 MiddleFarWindow;     // far origin XY (m), inverse far span XY (1/m)
	float4 MiddleWindAndFlags;  // effective mid wind offset XY (game units), mid wind frame delta XY (game units)
	float4 MiddleOptics;        // nvdfDetail, laminarStacking, virgaShearX (m/m), virgaShearY (m/m)
	uint WeatherLightingPadding;
	uint UpdateAmbientMip;
	float StormExtinction;
	float StratusExtinction;
	uint UsePerformanceCloudSteps;
	uint WeatherLightFirstSlice;
	uint WeatherLightSeedStride;
	uint WeatherAmbientUpdate;
	float4 WeatherLightGrid;  // XY lattice center and W half width, in game units
	float4 WeatherPreviousLightGrid;
	float CloudBaseHeightVariation;
	float TransportPhase;
	uint FiniteCloudWeather;
	uint CloudCascadeShadows;
	float2 UpperCloudCorona;
	float2 MiddleFilamentAxis;  // Upper wind direction, tending to zero in calm air.
	float2 ColumnOriginUV;
	float2 ColumnFrequency;  // Inverse published span in metres.
	float2 ProfileOriginUV;
	float RegionalViewRange;
};
cbuffer CloudAmbientVolumeConstants : register(b2)
{
	float4 CloudAmbientPhase;
};
Texture2D<float4> TexTransmittance : register(t1);
Texture3D<float4> TexAerialPerspective : register(t2);

Texture2D<float> TexDepth : register(t3);

#include "PhysicalSky/Cumulus.hlsli"

Texture2D<float4> TexCloudAtmosphereMs : register(t8);
Texture2D<float2> TexCirrusWeather : register(t9);
Texture2D<float4> TexCirrusPatterns : register(t10);
Texture2D<sh2> TexCloudAmbientSH : register(t13);
TextureCube<float4> TexCloudGroundReflection : register(t39);

Texture2D<float2> TexLightningTrace : register(t90);
Texture2D<float2> TexLightningHistory : register(t91);
TextureCube<float2> TexLightningCubeTrace : register(t92);
TextureCube<float2> TexLightningCubeHistory : register(t93);
RWTexture2D<float2> RWLightningMask : register(u3);
RWTexture2DArray<float2> RWLightningCubeMask : register(u3);

CloudLayer GetCloudLayer(VolumetricCloudData info)
{
	CloudLayer cloud;
	cloud.lowestAltitude = info.lowCloudBaseAltitude;
	cloud.highestAltitude = info.lowCloudTopAltitude;
	return cloud;
}

Texture2D<float> TexVolHistoryTr : register(t17);
Texture2D<float4> TexVolHistoryLum : register(t18);
Texture2D<float4> TexVolHistoryAux : register(t19);
Texture2D<float> TexVolLowTr : register(t20);
Texture2D<float4> TexVolLowLum : register(t21);
Texture2D<float4> TexVolLowAux : register(t22);
Texture2D<float4> TexVolLowStormMotion : register(t58);
TextureCube<float4> TexCubeStormMotion : register(t59);
RWTexture2D<float4> RWStormMotion : register(u6);
RWTexture2DArray<float4> RWCubeStormMotion : register(u7);
TextureCube<float> TexCubeHistoryTr : register(t23);
TextureCube<float4> TexCubeHistoryLum : register(t24);
TextureCube<float4> TexCubeHistoryAux : register(t25);
TextureCube<float> TexCubeTraceTr : register(t26);
TextureCube<float4> TexCubeTraceLum : register(t27);
TextureCube<float4> TexCubeTraceAux : register(t28);
uint CloudStormCount()
{
#ifdef NO_CLOUD_STORMS
	return 0u;
#elif defined(SINGLE_CLOUD_STORM)
	return 1u;
#else
	return VolumetricCloudBuffer[0].stormCount;
#endif
}

Texture2DArray<float4> TexStormHeight : register(t55);
Texture2DArray<float4> TexStormModeling : register(t56);
#ifdef SINGLE_CLOUD_STORM
cbuffer StormInstanceConstants : register(b0) { CloudStormData CloudStorms[1]; };
#else
StructuredBuffer<CloudStormData> CloudStorms : register(t57);
#endif

float3 GetCloudDirectionalLightColor()
{
	// Top-of-atmosphere irradiance, before ground sunset dimming or attenuation.
	if (SharedData::physSkyData.volCloudUseSun != 0)
		return SharedData::physSkyData.sunlightColor;
	return Color::Light(SharedData::DirLightColor.xyz);
}

RWTexture2D<float> RWTexTr : register(u0);
RWTexture2D<float4> RWTexLum : register(u1);
RWTexture2D<float4> RWTexAux : register(u2);

RWTexture3D<float> RWShadowVolume : register(u0);

RWTexture2DArray<float> RWTexCubeTr : register(u0);
RWTexture2DArray<float4> RWTexCubeLum : register(u1);
RWTexture2DArray<float4> RWTexCubeAux : register(u2);
RWTexture2D<sh2> RWCloudAmbientSH : register(u0);

float RayIntersectSphereCentered(float3 orig, float3 dir, float r)
{
	return RayIntersectSphere(orig, dir, 0, r);
}

float3 SampleCloudAmbientRadiance()
{
	// The upper hemisphere's first moment gives irradiance / pi.
	return max(0.0, -float3(TexCloudAmbientSH[int2(0, 0)].y,
						TexCloudAmbientSH[int2(1, 0)].y, TexCloudAmbientSH[int2(2, 0)].y) *
						(RCP_PI / 0.4886025119));
}

// The legacy lookup needs at least two slices; use 1 for the shared RGB medium.
static const uint CloudAerialSharedVolume = 1u;

struct CloudAerialRay
{
	float2 skyUv;
	uint slices;
	float2 mix;
};

CloudAerialRay MakeCloudAerialRay(float3 viewDir)
{
	CloudAerialRay air = (CloudAerialRay)0;
	[branch] if (ViewAtmosphere::Enabled())
	{
		air.slices = CloudAerialSharedVolume;
		air.skyUv = ViewAtmosphere::ProjectUv(float4(viewDir, 0.0));
	}
	else
	{
		air.mix = float2(SharedData::physSkyData.apLumMix, SharedData::physSkyData.apTrMix);
		if (any(air.mix > 0.0)) {
			uint width, height, depth;
			TexAerialPerspective.GetDimensions(width, height, depth);
			if (width > 0u && height > 0u && depth >= 2u) {
				air.skyUv = SkyViewLutUv(viewDir, height);
				air.slices = depth;
			}
		}
	}
	return air;
}

ViewAtmosphere::Medium SampleCloudAerialPerspective(CloudAerialRay air, float distance)
{
	ViewAtmosphere::Medium medium = ViewAtmosphere::Identity();
	[branch] if (air.slices == CloudAerialSharedVolume)
	{
		medium = ViewAtmosphere::Sample(air.skyUv, distance, TransmittanceSampler);
	}
	else if (air.slices >= 2u)
	{
		const float3 uvw = float3(air.skyUv, ApDepthUv(distance, air.slices));
		const float4 transfer = TexAerialPerspective.SampleLevel(SkyViewSampler, uvw, 0);
		medium.luminance = transfer.rgb * air.mix.x;
		medium.transmittance = lerp(1.0, transfer.a, air.mix.y);
	}
	return medium;
}

struct CloudRaySegments
{
	float2 nearSegment;
	float2 farSegment;
	float nearLength;
	float length;
};

CloudRaySegments ClipCloudRaySegments(float2 outer, float2 inner, float range)
{
	CloudRaySegments segments = (CloudRaySegments)0;
	const float entry = max(outer.x, 50.0 * GAME_UNITS_PER_METER);
	const float exit = min(outer.y, range);
	if (exit <= entry)
		return segments;

	segments.nearSegment = float2(entry, exit);
	// A grazing ray can cross the layer twice; skip the clear gap between crossings.
	if (inner.y > entry && inner.x < exit) {
		segments.nearSegment.y = clamp(inner.x, entry, exit);
		segments.farSegment = float2(clamp(inner.y, entry, exit), exit);
		if (segments.nearSegment.y <= entry) {
			segments.nearSegment = segments.farSegment;
			segments.farSegment = 0.0;
		}
	}
	segments.nearLength = segments.nearSegment.y - segments.nearSegment.x;
	segments.length = segments.nearLength + segments.farSegment.y - segments.farSegment.x;
	return segments;
}

CloudRaySegments GetWeatherRaySegments(float3 eye, float3 direction, VolumetricCloudData info, float extendedRange = 0.0)
{
	return ClipCloudRaySegments(
		IntersectWeatherCloudBelow(eye, direction, info.lowCloudTopAltitude, info.cloudCurvatureRadius),
		IntersectWeatherCloudBelow(eye, direction, info.lowCloudBaseAltitude, info.cloudCurvatureRadius), max(info.rayMarchRange, extendedRange));
}

CloudRaySegments GetCloudRaySegments(float3 origin, float3 dir, float bottomAltitude, float topAltitude,
	VolumetricCloudData info)
{
	if (topAltitude <= bottomAltitude)
		return (CloudRaySegments)0;
	return ClipCloudRaySegments(
		IntersectCloudBelow(origin, dir, topAltitude, info.cloudCurvatureRadius),
		IntersectCloudBelow(origin, dir, bottomAltitude, info.cloudCurvatureRadius), info.rayMarchRange);
}

// Half the smallest positive R16_FLOAT transmittance rounds to zero.
static const float CloudStoredTransmissionCutoff = 2.98023223876953125e-8;
static const float CloudScatteringCutoff = 0.001;
static const float CloudOpaqueTransmission = 1e-4;

float ResolveWeatherViewTransmission(float transmission)
{
	// A residual of this magnitude is imperceptible on the sky but can expose
	// the HDR solar disc. Fade to an exact zero over the last optical depths.
	return transmission * smoothstep(CloudOpaqueTransmission, 1e-3, transmission);
}

bool CloudViewHasSignal(float direct, float ambient)
{
	return direct > CloudStoredTransmissionCutoff || ambient > CloudScatteringCutoff;
}

bool CloudSolarReconstructionRay(float3 direction, VolumetricCloudData info)
{
	const float discRadius = SharedData::physSkyData.diskAngularRadius[CloudDiskIndex()];
	const float2 projection = abs(float2(FrameBuffer::CameraProj[0][0], FrameBuffer::CameraProj[1][1]));
	// Include the neighbouring trace and the two-pixel filter radius.
	const float2 stride = ceil(info.activeFrameDim / max(info.lowFrameDim, 1.0));
	const float discRim = length(2.0 * (stride + 2.0) / max(info.activeFrameDim * projection, 1.0));
	return dot(direction, info.dirlightDir) >= cos(discRadius + discRim);
}

float CloudViewStep(float distance, float angularFootprint)
{
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	const float stepScale = angularFootprint > 0.0 ? 2.0 : info.marchStepScale;
	const float viewStep = (3.0 + distance * GAME_UNIT_TO_M * (60.0 / 16384.0)) * stepScale * GAME_UNITS_PER_METER;
	if (angularFootprint <= 0.0)
		return viewStep;
	// Resolve the final reflection texel, independently of the checkerboard spacing.
	return max(viewStep, max(3.0 * GAME_UNITS_PER_METER, distance * angularFootprint * 0.25));
}

// Keep reconstruction independent of the density and lighting permutations.
#ifdef CLOUD_REPROJECT
#	include "PhysicalSky/CloudView.hlsli"
#	include "PhysicalSky/CloudTemporal.hlsli"
#else
float WeatherViewStep(float distance, float intervalLength, float altitude, VolumetricCloudData info)
{
	const float unit = GAME_UNITS_PER_METER;
	const float aboveBase = altitude - info.weatherBaseTopAltitude;
	const float base = (aboveBase > 0.0 ? 300.0 : 75.0) * unit;
	const float nearStep = base * lerp(0.3, 1.0, saturate(intervalLength / (10.0 * base)));
	const float step = min(nearStep + 0.006 * distance, 1500.0 * unit) * info.marchStepScale;
	return aboveBase > 0.0 ? min(step, max(75.0 * unit * info.marchStepScale, aboveBase)) : step;
}

struct CloudMaterialSample
{
	bool in_layer;
	float dimension_profile;
	float referenceExtinction;
	float coverage;
	float height_fraction;
	float2 altitude;
	bool stormVolume;
	uint stormIndex;
	float stormBlend;
#	ifdef CLOUD_VOXELS
	float voxelBlend;
	float voxelDensityScale;
#	endif
#	ifndef NO_CLOUD_STORMS
#		ifndef VOLCANIC_STORMS_ONLY
	float stormAlbedo;
	float3 stormEmission;
#		endif
#	endif
};

struct WeatherOpticalSample
{
	float2 edge;             // Unclamped erosion ramp for base and anvil
	float2 extinction;       // Inverse metres
	float2 power;            // Density exponent of the erosion ramp
	float columnExtinction;  // Part of extinction.x supplied by cumulus
};

// Replace each clipped, powered linear ramp by a slab of equal column,
// anchored at its denser end. On the rising part integrate x^power between
// the two endpoints; above saturation the integrand is constant.
float2 WeatherIntervalColumn(WeatherOpticalSample a, WeatherOpticalSample b, out float2 width)
{
	const float2 sum = a.extinction + b.extinction;
	if (all((sum == 0.0) || (min(a.edge, b.edge) >= 1.0))) {
		width = 1.0;
		return 0.5 * sum;
	}
	const float2 lo = min(a.edge, b.edge), hi = max(a.edge, b.edge);
	const float2 invRange = rcp(max(hi - lo, 1e-8));
	const float2 start = saturate(-lo * invRange), end = saturate((1.0 - lo) * invRange);
	const float2 ratio = saturate(lo) / max(saturate(hi), 1e-8);
	const float2 power = lerp(a.power, b.power, b.extinction / max(sum, 1e-12));
	const float2 relativeDensity = pow(ratio, max(power, 0.3));
	const float2 rampMean = ratio > 0.999 ? 1.0 :
	                                        (1.0 - ratio * relativeDensity) / (max(1.0 - ratio, 1e-8) * (power + 1.0));
	width = 1.0 - end + (end - start) * rampMean;
	return width * sum / (1.0 + relativeDensity);
}

struct CloudDensityContext
{
	CloudMaterialSample ndf;
	float light_density;
	WeatherOpticalSample weather;
	float weather_height_fraction;
	float3 storm_displacement;
	float4 ashFront;  // xyz from StormMaterial, w identifies a single contributing instance.
};

#	if defined(CLOUD_MAIN_DISPATCH) && defined(NO_CLOUD_STORMS) && !defined(CLOUD_VOXELS) && !defined(CLOUD_REFLECTION)
#		define WEATHER_VIEW
#	elif defined(CLOUD_MAIN_DISPATCH) && !defined(NO_CLOUD_STORMS) && !defined(CLOUD_VOXELS) && !defined(CLOUD_REFLECTION)
#		define CLOUD_STORM_VIEW
#	endif
#	if defined(WEATHER_VIEW) && defined(WEATHER_EMPTY_BOUNDS) && !defined(WEATHER_COLUMNS_ONLY) && !defined(WEATHER_PROFILES_ONLY) && !defined(WEATHER_NO_DIRECTIONAL_LIGHT) && !defined(WEATHER_VIEW_GUIDE_PASSES)
#		define WEATHER_MIXED_SUN_MARCH
#	endif
#	include "PhysicalSky/WeatherCloudShape.hlsli"

float2 WeatherFieldPosition(float2 position, VolumetricCloudData info)
{
	return (position - info.noiseWindOffset) * GAME_UNIT_TO_M;
}

float4 SampleCloudWeather(float2 fieldMeters, VolumetricCloudData info)
{
	return SampleCloudWeatherMap(fieldMeters * (info.weatherFrequency * GAME_UNITS_PER_METER) - ProfileOriginUV, FiniteCloudWeather);
}

// Offsets are relative to the traced shell, including the sub-LCL moisture.
float2 WeatherLayerBaseOffsets(VolumetricCloudData info)
{
	const float2 bases = max(float2(-info.weatherBaseDeltaMeters, info.weatherBaseDeltaMeters), 0.0);
	return bases + ((FiniteCloudWeather & WeatherHasBody) != 0u ? max(0., CumulusBaseAllowance - bases.x) : 0.);
}

float2 WeatherColumnBounds(float2 position, VolumetricCloudData info)
{
	const float2 field = WeatherFieldPosition(position, info);
	const float4 weather = SampleCloudWeather(field, info);
	const float2 map = field * ColumnFrequency;
	float columnDepth = WeatherColumnDepth(SampleCloudColumnMap(map - ColumnOriginUV, FiniteCloudWeather).rgb);
	if ((FiniteCloudWeather & WeatherHasBody) != 0u)
		columnDepth = max(columnDepth, BodyBound(map - ColumnOriginUV));
	const float base = info.lowCloudBaseAltitude;
	const float2 bases = WeatherLayerBaseOffsets(info);
	const float lowSupport = WeatherTypeProperties(weather.y, 0u).y;
	const float stormSupport = (FiniteCloudWeather & WeatherHasConvection) != 0u ? 1.0 : WeatherTypeProperties(weather.w, 1u).y;
	const float lowTop = bases.x + max(weather.x > 0.0 ? lowSupport * WeatherLayerDepthMeters.x : 0.0, columnDepth);
	const float stormTop = bases.y + stormSupport * WeatherLayerDepthMeters.y;
	const bool ordinary = weather.x > 0.0 || columnDepth > 0.0;
	const float top = max(ordinary ? lowTop : 0.0, weather.z > 0.0 ? stormTop : 0.0);
	const float lower = (FiniteCloudWeather & WeatherHasBody) != 0u && columnDepth > 0. ? bases.x - CumulusBaseAllowance : bases.x;
	const float bottom = min(ordinary ? lower : top, weather.z > 0.0 ? bases.y : top);
	return base + GAME_UNITS_PER_METER * float2(bottom, top);
}

struct WeatherDensityParameters
{
	float3 eye;
	float2 windOffset;
	float2 thickness;
	float2 baseOffsetsMeters;
	float3 peakExtinction;
	float4 shaping;
	float baseAltitude;
	float curvatureRadius;
	float2 weatherFrequency;
	float detailTexelsPerUnit;
	bool skipNoise;
	bool useColumnCache;
};

WeatherDensityParameters MakeWeatherDensityParameters(VolumetricCloudData info)
{
	WeatherDensityParameters parameters;
	parameters.baseOffsetsMeters = WeatherLayerBaseOffsets(info);
	parameters.eye = FrameBuffer::CameraPosAdjust.xyz - float3(0, 0, info.bottomZ);
	parameters.windOffset = info.noiseWindOffset.xy;
	parameters.thickness = float2(info.weatherBaseTopAltitude, info.weatherStormTopAltitude) - info.lowCloudBaseAltitude;
	parameters.peakExtinction = float3(StratusExtinction, info.cumulusExtinction, StormExtinction);
	parameters.shaping = float4(info.weatherDetail.x, CloudBaseHeightVariation, info.weatherDetail.z, info.weatherDetail.w);
	parameters.baseAltitude = info.lowCloudBaseAltitude;
	parameters.curvatureRadius = info.cloudCurvatureRadius;
	parameters.weatherFrequency = info.weatherFrequency * GAME_UNITS_PER_METER;
	// Filter the noise for the native pixel sampled by this phase.
	// CameraProj diagonal entries carry cot(FOV/2) without TAA jitter (c20 is the inverse projection).
	const float2 pixelAngle = 2.0 / max(info.activeFrameDim * abs(float2(FrameBuffer::CameraProj[0][0], FrameBuffer::CameraProj[1][1])), 1.0);
	parameters.detailTexelsPerUnit = GAME_UNIT_TO_M * (128.0 / WeatherDetailPeriod) * max(pixelAngle.x, pixelAngle.y);
	parameters.skipNoise = info.skipShapeNoise != 0u;
	parameters.useColumnCache = false;
	return parameters;
}

#	if defined(BUILD_WEATHER_BOUNDS) || defined(WEATHER_EMPTY_BOUNDS)
#		include "PhysicalSky/WeatherCloudBounds.hlsli"
#	endif

float CumulusWispSpacing(float stepScale)
{
	return 2.5 * clamp(sqrt(2.0 * stepScale), 0.5, 2.0);
}

WeatherOpticalSample SampleWeatherOptics(float3 pos, CloudLayer cloud, WeatherDensityParameters parameters, float mip, uint layers,
	out float4 weather, out float3 body, out float3 anvil, out float2 peak, out float2 height, float minimumDetailMip, bool needDryEdge = true,
	float guideEdge = -2.0, bool occupancyOnly = false)
{
	WeatherOpticalSample optical;
	optical.columnExtinction = 0.0;
	optical.edge = -1.0;
	optical.extinction = 0.0;
	optical.power = 1.0;
	weather = 0.0;
	body = 0.0;
	anvil = 0.0;
	peak = 0.0;
	height = 0.0;
	const float altitude = WeatherCloudAltitude(pos, parameters.curvatureRadius);
	const float relativeAltitude = altitude - parameters.baseAltitude;
	if (altitude <= cloud.lowestAltitude || altitude >= cloud.highestAltitude)
		return optical;

	const float2 field = (pos.xy - parameters.windOffset) * GAME_UNIT_TO_M;
#	ifndef WEATHER_COLUMNS_ONLY
	const float2 map = field * parameters.weatherFrequency;
#		ifdef WEATHER_MIXED_SUN_MARCH
	// A wet column keeps the tile active even when both profiles are dry.
	// Test the profile mask independently, including at the sun probes.
	const uint slice = CloudWeatherSlice(altitude, parameters.baseAltitude, VolumetricCloudBuffer[0].lowCloudTopAltitude);
	const int2 tile = int2(frac(map - ProfileOriginUV + 0.5) * CloudWeatherTiles);
	const uint empty = TexWeatherCloudBounds.Load(int3(tile + int2(WeatherProfileMaskOffset, 0), 0));
	[branch] if ((empty & (1u << slice)) == 0u && (FiniteCloudWeather & WeatherColumnsOnly) == 0u)
#		elif defined(WEATHER_EMPTY_BOUNDS)
	[branch] if ((FiniteCloudWeather & WeatherColumnsOnly) == 0u)
#		endif
		weather = SampleCloudWeatherMap(map - ProfileOriginUV, FiniteCloudWeather);
#	endif
	const float2 columnMap = field * ColumnFrequency - ColumnOriginUV;
#	ifdef WEATHER_PROFILES_ONLY
	const float4 column = 0.0;
#	else
#		ifdef WEATHER_MIXED_SUN_MARCH
	// The column and profile maps have different origins and spans. A
	// storm can occupy the entire upper shell above an empty column tile.
	const int2 columnTile = int2(floor((columnMap + 0.5) * CloudWeatherTiles));
	const uint columnEmpty = TexWeatherCloudBounds.Load(int3(clamp(columnTile, 0, int(CloudWeatherTiles) - 1), 0));
	const bool sampleColumn = (layers & 1u) != 0u && (FiniteCloudWeather & WeatherHasColumns) != 0u &&
	                          all(uint2(columnTile) < CloudWeatherTiles) && (columnEmpty & (1u << slice)) == 0u;
	float4 column = 0.0;
	[branch] if (sampleColumn)
		column = SampleCloudColumnMap(columnMap, FiniteCloudWeather, parameters.useColumnCache);
#		else
	const bool sampleColumn = (layers & 1u) != 0u;
	const float4 column = sampleColumn ? SampleCloudColumnMap(columnMap, FiniteCloudWeather, parameters.useColumnCache) : 0.0;
#		endif
#	endif
#	ifdef WEATHER_COLUMNS_ONLY
	// The weather producer publishes a zero profile map for this variant.
	const bool baseActive = false;
	const bool anvilActive = false;
#	else
	const bool baseActive = (layers & 1u) != 0u && weather.x > 0.0 && relativeAltitude <= parameters.thickness.x;
#		ifdef WEATHER_DECK_ONLY
	const bool anvilActive = false;
#		else
	const bool anvilActive = (layers & 2u) != 0u && weather.z > 0.0 && relativeAltitude <= parameters.thickness.y;
#		endif
#	endif
#	ifdef WEATHER_PROFILES_ONLY
	const bool bodyAtlas = false;
#	else
	const bool bodyAtlas = sampleColumn && (FiniteCloudWeather & WeatherHasBody) != 0u && all(abs(columnMap) < 0.5);
#	endif
	if (!baseActive && !anvilActive && column.x <= 0.0 && !bodyAtlas)
		return optical;

	const float3 radial = WeatherNoiseDirection(field);
	const float3 detailPosition = float3(field, relativeAltitude * GAME_UNIT_TO_M);
	// Keep the footprint in coarse-band texels until each band chooses its
	// own mip. A quarter of a coarse texel is a full fine-band texel.
	const float viewDistance = distance(pos, parameters.eye);
	const float pixelTexels = viewDistance * parameters.detailTexelsPerUnit;
	const float detailMip = max(minimumDetailMip, log2(max(0.25, pixelTexels)));
	float2 baseErosion = float2(-1.0, 1.0), anvilErosion = baseErosion;
	const ConvectiveEnvironment transport = { parameters.weatherFrequency, ProfileOriginUV, TransportPhase, FiniteCloudWeather };
	if (baseActive)
		body = SampleWeatherLayer(weather, 0u, parameters.baseOffsetsMeters.x, radial, detailPosition, parameters.shaping, mip, detailMip, parameters.skipNoise, transport, baseErosion);
	if (anvilActive)
		anvil = SampleWeatherLayer(weather, 1u, parameters.baseOffsetsMeters.y, radial, detailPosition, parameters.shaping, mip, detailMip, parameters.skipNoise, transport, anvilErosion);
	peak = WeatherPeakExtinction(float2(body.z, anvil.z), weather.y, parameters.peakExtinction);
	height = (detailPosition.z - parameters.baseOffsetsMeters) / WeatherLayerDepthMeters;
	optical.edge = float2(baseErosion.x, anvilErosion.x);
	optical.power = float2(baseErosion.y, anvilErosion.y);
	optical.extinction = float2(body.x, anvil.x) * peak;
#	ifdef WEATHER_VIEW_GUIDE_PASSES
	// The guide only asks whether any profile or column covers this sample.
	if (guideEdge > -1.0 && (any(optical.edge >= guideEdge) || any(optical.extinction > 0.0)))
		return optical;
#	endif
	[branch] if (column.x > 0.0 || bodyAtlas)
	{
		const float depth = WeatherColumnDepth(column.rgb);
		const float3 position = float3(field, detailPosition.z - parameters.baseOffsetsMeters.x);
		const ConvectiveEnvironment columns = { ColumnFrequency, ColumnOriginUV, TransportPhase, FiniteCloudWeather };
		// A dry column can still contribute to the optical edge of a wet
		// profile sample. Keep that edge whenever the stratum carries water.
		const bool keepColumnEdge = needDryEdge || any(optical.extinction > 0.0);
#	if defined(WEATHER_CUMULUS_QUALITY)
		// Filter the displaced crown consistently on both sides of the
		// old near/far transition, including when the sun moves.
		const float crownFilter = smoothstep(340.0, 680.0, position.z);
#	elif defined(WEATHER_CUMULUS_FAST) && !defined(WEATHER_NO_DIRECTIONAL_LIGHT)
		// Integrate a wider range of moisture margins where a single step
		// can cross the thin, displaced surface of a nearby tower.
		const float crownFilter = smoothstep(340.0, 680.0, position.z) * smoothstep(0.13, 0.32, VolumetricCloudBuffer[0].dirlightDir.z) *
		                          (1.0 - smoothstep(2700.0, 4700.0, distance(pos, parameters.eye) * GAME_UNIT_TO_M));
#	else
		const float crownFilter = 0.0;
#	endif
		float2 wispFootprint = 0.0;
#	if defined(WEATHER_CUMULUS_QUALITY) && defined(WEATHER_COLUMNS_ONLY)
		// The parent can be hundreds of metres wide. Filter the inlet at
		// the finer of the two march spacings, bounded by the pixel cone.
		const float wispTexels = 0.5 * CumulusWispSpacing(VolumetricCloudBuffer[0].marchStepScale) * (128.0 / WeatherDetailPeriod);
		wispFootprint = float2(viewDistance * GAME_UNIT_TO_M, log2(max(wispTexels, pixelTexels)));
#	endif
		const float2 sample = SampleWeatherColumnLayer(column, depth, position, parameters.shaping, mip, detailMip, parameters.skipNoise,
			columns, keepColumnEdge, guideEdge, occupancyOnly, crownFilter, wispFootprint);
		const float columnExtinction = sample.x * parameters.peakExtinction.y;
		const float weight = columnExtinction / max(columnExtinction + optical.extinction.x, 1e-12);
		body.y = lerp(body.y, saturate(sample.y), weight);
		peak.x = lerp(peak.x, parameters.peakExtinction.y, weight);
		height.x = lerp(height.x, saturate(position.z / max(depth, 1e-6)), weight);
		weather.xy = lerp(weather.xy, float2(max(column.x, saturate(sample.x)), saturate(column.z / max(column.x, 1e-8))), weight);
		optical.edge.x = max(optical.edge.x, sample.y);
		optical.power.x = lerp(optical.power.x, 1.0, weight);
		optical.columnExtinction = columnExtinction;
		optical.extinction.x += columnExtinction;
	}
	return optical;
}

float sampleWeatherCloudDensity(
	float3 pos, CloudLayer cloud, float mipBias, float viewDistance, float minimumMip,
	out CloudDensityContext context, uint layers = 3u, bool needDryEdge = true, bool useColumnCache = false)
{
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	WeatherDensityParameters parameters = MakeWeatherDensityParameters(info);
	parameters.useColumnCache = useColumnCache;
	context = (CloudDensityContext)0;
	if (RegionalViewRange > info.rayMarchRange && viewDistance > info.rayMarchRange * GAME_UNIT_TO_M)
		layers &= 2u;
	float4 weather;
	float3 body, anvil;
	float2 peak;
	float2 height;
	const float detailFloor = max(mipBias > 0.0 ? mipBias : -2.0, minimumMip - 2.0);
	const float shapeMip = mipBias >= 8.0 ? max(minimumMip, 1.6) : max(mipBias, minimumMip);
	context.weather = SampleWeatherOptics(pos, cloud, parameters, shapeMip, layers, weather, body, anvil, peak, height, detailFloor, needDryEdge);
	const float2 extinction = context.weather.extinction;
	const float density = extinction.x + extinction.y;
	context.ndf.dimension_profile = max(max(body.y, anvil.y), 0.0);
	context.ndf.in_layer = density > 0.0 || context.ndf.dimension_profile > 0.0;
	if (density <= 0.0)
		return 0.0;

	const float layerBlend = extinction.y / density;
	context.ndf.referenceExtinction = lerp(peak.x, peak.y, layerBlend);

	context.ndf.height_fraction = saturate(lerp(height.x, height.y, layerBlend));
	context.ndf.coverage = lerp(weather.x, weather.z, layerBlend);
	context.ndf.altitude = float2(info.lowCloudBaseAltitude + lerp(parameters.baseOffsetsMeters.x, parameters.baseOffsetsMeters.y, layerBlend) * GAME_UNITS_PER_METER,
		lerp(info.weatherBaseTopAltitude, info.weatherStormTopAltitude, layerBlend));
	context.weather_height_fraction = context.ndf.height_fraction;
	context.light_density = density;
	return context.light_density;
}

#	ifdef CLOUD_VOXELS
#		define sampleCloudDensity sampleNonVoxelCloudDensity
#	endif
#	include "PhysicalSky/CloudStorm.hlsli"
#	ifdef CLOUD_VOXELS
#		undef sampleCloudDensity
#	endif
#	include "PhysicalSky/CloudVoxel.hlsli"

#	include "PhysicalSky/MidCloud.hlsli"

// The atmosphere above a cloud uses the same worldspace datum as its shell.
// Only the path from the cloud to the observer depends on the current camera.
float3 CloudAtmospherePosition(float3 pos)
{
	return pos + float3(0, 0, VolumetricCloudBuffer[0].planetRadius);
}

float3 sampleExternalSunTransmittance(float3 pos, float3 sun_dir)
{
	return SampleAtmosphereLightTr(TexTransmittance, TransmittanceSampler, CloudAtmospherePosition(pos), sun_dir, SharedData::physSkyData.diskAngularRadius[CloudDiskIndex()]);
}

#	include "PhysicalSky/WeatherCloudLight.hlsli"

// WeatherTransportLookup defines WeatherSolarDisk for the lighting integrator.
#	include "PhysicalSky/CloudLighting.hlsli"
#	if defined(WEATHER_VIEW) && defined(WEATHER_COLUMNS_ONLY) && defined(WEATHER_EMPTY_BOUNDS) && defined(WEATHER_COLUMN_CACHE) && defined(WEATHER_KEEP_VIEW_PHASE)
#		define WEATHER_CUMULUS_MARCH
#		if defined(WEATHER_CUMULUS_FAST) || defined(WEATHER_CUMULUS_QUALITY)
#			define WEATHER_CUMULUS_REFINED
#		endif
#	endif
#	if defined(WEATHER_CUMULUS_REFINED) && defined(WEATHER_CUMULUS_QUALITY) && !defined(WEATHER_NO_DIRECTIONAL_LIGHT) && !defined(WEATHER_VIEW_GUIDED)
#		define WEATHER_CUMULUS_RECEIVER
#	endif
#	include "PhysicalSky/WeatherSunColumns.hlsli"

#	if defined(WEATHER_CUMULUS_REFINED) || defined(WEATHER_MIXED_SUN_MARCH) || defined(CLOUD_STORM_VIEW)
#		include "Common/Random.hlsli"
uint2 CloudTracePixel(uint2 tid);
#	endif

#	ifdef WEATHER_MIXED_SUN_MARCH
float MixedWeatherSampleOffset(uint2 pixel)
{
	// Keep the phase fixed across checkerboard revisits. Rotate the gradient
	// noise once per 2x2 block of traces to break up long diagonal patterns
	// while retaining the distribution within each native 4x4 footprint.
	const uint2 tile = pixel >> 3u;
	const uint bits = Random::fmix(tile.x * 0x9e3779b9u + tile.y);
	const float shift = float(bits >> 8u) * (1.0 / 16777216.0);
	return frac(Random::InterleavedGradientNoise(float2(pixel)) + shift) - 0.5;
}

// Sun distances are in metres. View spacings are in metres at unit march scale.
#		ifdef WEATHER_MIXED_VIEW_GUIDED
static const float MixedSunReach = 576.0;
static const float MixedRimStep = 84.0;
static const float MixedInletStep = 336.0;
static const float MixedSunMip = 0.5;
#		else
static const float MixedSunReach = 750.0;
static const float MixedRimStep = 66.0;
static const float MixedInletStep = 208.0;
static const float MixedSunMip = -0.5;
#		endif

// In the crowns a distance-scaled step can absorb the whole beam on
// the wrong side of a billow. Limit the step through the visible surface,
// relaxing it in dry air and once the foreground has absorbed the beam.
float MixedWeatherViewStep(float3 pos, float distance, float width, float opacityBoost, float stepsLeft, float rayZ,
	WeatherDensityParameters parameters, VolumetricCloudData info)
{
	const float metres = distance * GAME_UNIT_TO_M;
	const float pitch = GAME_UNITS_PER_METER * opacityBoost * info.marchStepScale;
	// Grow the spacing gradually after consecutive empty samples. Far
	// beyond the detailed rim, allow the original march to take over.
	const float dryGrowth = 1.0 + 0.45 * saturate(1.0 - stepsLeft / 6.0);
	const float rimWidth = max(MixedRimStep, 0.013 * (metres - 16000.0));
	const float rim = lerp(1.0, opacityBoost, 0.4) * rimWidth * dryGrowth;
	const float surfaceStep = min(width, pitch * rim);

	// Long tangents through the dilute feeder account for most of the
	// empty fine samples. Keep the original close-up spacing and blend
	// continuously in height relative to the curved cloud base.
	const float altitude = WeatherCloudAltitude(pos, parameters.curvatureRadius);
	const float z = (altitude - parameters.baseAltitude) * GAME_UNIT_TO_M - parameters.baseOffsetsMeters.x;
	const float inlet = smoothstep(1400.0, 5400.0, metres) * (1.0 - smoothstep(CumulusInletHeight, 1800.0, z));
#		ifndef WEATHER_MIXED_VIEW_GUIDED
	// Grow out of fine wisp spacing beyond the near field even when
	// the coarse probe only found a dry material envelope. Filter the
	// displaced interface with the actual step in SampleWeatherStratum.
	const float nearWidth = lerp(10.0, 46.0, smoothstep(0.0, 1600.0, metres));
	const float localStep = max(surfaceStep, pitch * nearWidth * dryGrowth);
#		else
	const float localStep = surfaceStep;
#		endif
	const float lower = lerp(localStep, max(1.6 * width, pitch * MixedInletStep), inlet);
	// Only relax the spacing after an ascending ray has cleared the
	// entire ordinary cloud shell. Keep its entry and all probes below
	// that ceiling on the original lattice, even with deep convection.
	const float high = (altitude - info.weatherBaseTopAltitude) * GAME_UNIT_TO_M;
	const float upper = (FiniteCloudWeather & WeatherHasConvection) != 0u ? smoothstep(0.0, 900.0, high) * saturate(10.0 * rayZ) : 0.0;
	// 96 m at half scale, just under half a 9700 / 48 m slice.
	return max(lower, pitch * 192.0 * upper);
}

// The regional field is much coarser than the sun-aligned columns. Extend
// the resolved part of the ray as it leaves the atlas, then look up both
// tails at that same endpoint. No segment is counted twice during a fade.
float2 MixedWeatherSunTail(float3 pos, float diskWeight, VolumetricCloudData info, CloudLayer layer, WeatherDensityParameters parameters, bool columnOnly, out float extent)
{
	const float3 ray = info.dirlightDir * GAME_UNITS_PER_METER;
	float3 uvw;
	// Match the dedicated cumulus march's outer handoff for a receiver
	// entirely in a column. Storm receivers retain the longer resolved chord.
	const float localReach = columnOnly ? SunColumnSpacing + SunColumnFineSpacing : SunColumnHandoff;
	const float nearCoverage = WeatherSunColumnLookup(pos + localReach * ray, uvw);
	extent = lerp(MixedSunReach, localReach, nearCoverage);
	const float3 boundary = pos + extent * ray;
	const float coverage = WeatherSunColumnLookup(boundary, uvw);
	float2 tail = 1.0;
	[branch] if (coverage < 1.0 && WeatherLightGrid.w > 0.0)
	{
		const float3 center = WeatherSunUVW(boundary, WeatherLightGrid);
		[branch] if (diskWeight > 0.0 && WeatherSunInsideGrid(center))
		{
			// Average the two transmissions separately across the solar disk.
			const float radius = tan(SharedData::physSkyData.diskAngularRadius[CloudDiskIndex()]);
			const float offset = diskWeight * radius * (2500.0 * GAME_UNITS_PER_METER);
			tail = WeatherFarDiskTransmission(center, boundary, offset, 1.0, info, layer, parameters);
		}
		else tail = WeatherSolarResponse(WeatherSunColumnBoundary(boundary, info, layer) * info.sunExtinction, info);
	}
	[branch] if (coverage > 0.0)
	{
		float3 fineUVW;
		const float fine = WeatherSunFineLookup(boundary, diskWeight, uvw, fineUVW);
		float column = WeatherDecodeSunColumn(TexWeatherSunColumns.SampleLevel(TransmittanceSampler, uvw, 0));
		if (fine > 0.0)
			column = lerp(column, WeatherDecodeSunColumn(TexWeatherSunColumns.SampleLevel(TransmittanceSampler, fineUVW, 0)), fine);
		column = WeatherPreviousSunColumn(boundary, diskWeight, column);
		tail = lerp(tail, WeatherSolarResponse(column * info.sunExtinction, info), coverage);
	}
	return tail;
}
#	endif

struct VolumetricCloudResult
{
	float2 lightning;
	float3 transmittance;
	float3 lum;
	float cloud_depth;
	float2 motionMetadata;
	float4 stormMotion;
#	ifdef WEATHER_VIEW
	float2 weatherSpan;
#	endif
	float layerPrefix;
#	ifdef CLOUD_REFLECTION
	float3 transportLum;
	float4 weatherTransport;
	float2 rawTransmission;
	float4 integralWeights;
#	endif
};

float CirrusSheetDistance(float3 origin, float3 direction, bool solarRay)
{
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	const float2 roots = IntersectWeatherCloudBelow(origin, direction, info.cirrusAltitude, info.cloudCurvatureRadius);
	const float hit = roots.x > 0.0 ? roots.x : roots.y;
	if (hit <= 0.0)
		return -1.0;
	// A downward ray may exit the far side of the sheet behind the ground.
	const float3 groundOrigin = solarRay ? origin : origin - float3(FrameBuffer::CameraPosAdjust.xy, 0);
	if (dot(groundOrigin, direction) + info.planetRadius * direction.z < 0.0) {
		const float2 ground = IntersectWeatherCloudBelow(groundOrigin, direction, 0.0, 2.0 * info.planetRadius);
		if (ground.y > 0.0 && max(ground.x, 0.0) <= hit)
			return -1.0;
	}
	return hit;
}

float3 CirrusNormal(float3 position)
{
	return normalize(position + float3(0, 0, 0.5 * VolumetricCloudBuffer[0].cloudCurvatureRadius));
}

// Project a circular ray footprint onto the local sheet, then into its world XY UVs.
float4 CirrusRayFootprint(float3 direction, float3 normal, float width)
{
	const float3 side = cross(normal, direction);
	const float side2 = dot(side, side);
	const float3 minor = side2 > 1e-8 ? side * rsqrt(side2) :
	                                    normalize(cross(abs(normal.z) > 0.9 ? float3(0, 1, 0) : float3(0, 0, 1), normal));
	return width * float4(minor.xy, cross(normal, minor).xy / max(abs(dot(direction, normal)), 0.001));
}

float CirrusDensity(float2 position, float4 footprint, out float profile, bool filterTransmission = false)
{
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	const float weatherScale = GAME_UNIT_TO_M / 16384.0 * info.cirrusUvInvSize;
	const float patternScale = GAME_UNIT_TO_M * 0.0002331 * info.cirrusUvInvSize;
	const float2 weather = saturate(TexCirrusWeather.SampleGrad(CirrusSampler, position * weatherScale + 0.5, footprint.xy * weatherScale, footprint.zw * weatherScale));
	const float4 moments = TexCirrusPatterns.SampleGrad(CirrusSampler, (position - info.cirrusWindOffset) * patternScale, footprint.xy * patternScale, footprint.zw * patternScale);
	const float lo = saturate(weather.y * 2.0);
	const float hi = saturate(weather.y * 2.0 - 1.0);
	const float3 weights = float3(lo * (1.0 - hi), hi, (1.0 - lo) * (1.0 - hi));
	const float mu2 = dot(weights, moments.rgb * moments.rgb);
	const float power = 1.9 - weather.x * 1.8;
	const float water = saturate(2.0 * weather.x * weather.x * weather.x);
	profile = pow(max(mu2, 1e-10), power) * water;
	if (filterTransmission && water > 0.0 && info.cirrusDensityScale > 0.0) {
		// Filtering density before Beer extinction turns unresolved clear gaps opaque.
		// Approximate the distribution with two nonnegative, moment-matched gamma
		// quadrature nodes and average their transmitted light over the footprint.
		uint width, height;
		TexCirrusPatterns.GetDimensions(width, height);
		const float4 texels = footprint * patternScale * float2(width, height).xyxy;
		const float filterWeight = saturate(max(dot(texels.xy, texels.xy), dot(texels.zw, texels.zw)) - 1.0);
		const float variance = max(moments.a - dot(moments.rgb, moments.rgb) / 3.0, 0.0) * dot(weights, weights) * filterWeight;
		[branch] if (variance > 1e-5)
		{
			const float mu = sqrt(max(mu2, 1e-10));
			const float theta = variance / mu;
			const float spread = sqrt(variance + theta * theta);
			const float2 samples = saturate(mu + theta + float2(-spread, spread));
			const float depthScale = 20.0 * info.cirrusDensityScale;
			const float2 tau = depthScale * water * pow(max(samples, 1e-10), 2.0 * power);
			// Factor out exp(-tau.x) so optically thick footprints remain well conditioned.
			profile = (tau.x - log(lerp(1.0, exp(tau.x - tau.y), 0.5 - 0.5 * theta / spread))) / depthScale;
		}
	}
	return (profile * 2.0) * info.cirrusDensityScale;
}

float CirrusSolarDepthAtSheet(float3 hit, float footprintWidth)
{
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	float profile;
	const float3 normal = CirrusNormal(hit);
	const float4 footprint = CirrusRayFootprint(info.dirlightDir, normal, footprintWidth);
	const float depth = CirrusDensity(hit.xy, footprint, profile) * 10.0;
	const float cosine = abs(dot(normal, info.dirlightDir));
	return depth / max(cosine, 0.1);
}

float CirrusSunDepth(float3 position, float footprintWidth)
{
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	if (info.cirrusEnabled == 0u)
		return 0.0;
	const float distance = CirrusSheetDistance(position, info.dirlightDir, true);
	return distance > 0.0 ? CirrusSolarDepthAtSheet(position + distance * info.dirlightDir, footprintWidth) : 0.0;
}

float IntegrateCirrus(float3 position, float3 direction, float distance, float angularFootprint, float phase, CloudAmbient cloudAmbient,
	inout float3 radiance, inout float transmittance, inout float ambientTransmittance,
	inout float depthSum, inout float weightSum, inout float cirrusWeight, CloudAerialRay air = (CloudAerialRay)0)
{
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	const bool ambientEnabled = info.ambientStrength > 0.0 && (info.msAlbedo > 0.0 || CloudStormCount() > 0u);
	float profile;
	const float3 normal = CirrusNormal(position);
	const float4 footprint = CirrusRayFootprint(direction, normal, distance * angularFootprint);
	const float density = CirrusDensity(position.xy, footprint, profile, true);
	if (density <= 1e-10)
		return 0.0;
	const float viewDepth = density * 10.0;
	const float stepTransmittance = exp(-viewDepth);
	if (max(transmittance, ambientEnabled ? ambientTransmittance : 0.0) <= 0.1) {
		transmittance *= stepTransmittance;
		ambientTransmittance *= stepTransmittance;
		return viewDepth;
	}
	const float lightCosine = dot(normal, info.dirlightDir);
	const float viewCosine = dot(normal, direction);
	const float lightStep = CloudCirrusLightDistance(lightCosine) * 0.25;
	float lightDepth = 0.0;
	[unroll] for (uint i = 0u; i < 4u; ++i)
	{
		float unusedProfile;
		const float shadowDistance = (float(i) + 0.5) * lightStep;
		lightDepth += CirrusDensity(position.xy + info.dirlightDir.xy * (shadowDistance * GAME_UNITS_PER_METER), footprint, unusedProfile);
	}
	// The center-to-boundary samples estimate half of the layer's light optical depth.
	lightDepth *= 2.0 * lightStep * 10.0 / info.cirrusLightThickness * info.sunExtinction;
	// A capped grazing light path samples only part of the layer's vertical extent.
	const float lightSpan = clamp(lightCosine * (8.0 * lightStep / info.cirrusLightThickness), -1.0, 1.0);
	const float tangentCosine = sqrt(info.cirrusLightThickness / ((0.5 * info.cloudCurvatureRadius + info.cirrusAltitude) * GAME_UNIT_TO_M));
	const float viewSpan = clamp(viewCosine / tangentCosine, -1.0, 1.0);
	const float nearFraction = 0.5 * (1.0 + viewSpan * lightSpan);
	const float transmission = CloudCirrusTransmission(viewDepth, lightDepth, nearFraction);
	const float sun = transmission * phase;
	const float3 sunlight = sampleExternalSunTransmittance(position, info.dirlightDir) * GetCloudDirectionalLightColor();
	const float ambientResponse = info.ambientStrength * (direction.z + 1.0) * pow(saturate(1.0 - profile * 0.3), 0.2);
	const float3 ambientRadiance = CloudAmbientRadiance(CloudAtmospherePosition(position), cloudAmbient) * ambientResponse;
	const float weight = transmittance * (1.0 - stepTransmittance);
	const ViewAtmosphere::Medium perspective = SampleCloudAerialPerspective(air, distance);
	radiance += weight * (perspective.transmittance * info.cloudLightingScale * (sun * sunlight + ambientRadiance) + perspective.luminance);
	depthSum += weight * distance;
	weightSum += weight;
	cirrusWeight += weight;
	transmittance *= stepTransmittance;
	ambientTransmittance *= stepTransmittance;
	return viewDepth;
}

#	ifdef CLOUD_REFLECTION
// Resolve the sheet once with unit incident transmission, then retain the two
// transport terms separately until the ray segments have been composed.
float IntegrateReflectionCirrus(float3 position, float3 direction, float distance, float angularFootprint, float phase, CloudAmbient ambient,
	inout VolumetricCloudResult result, inout float transmission, inout float transportTransmission,
	inout float depthSum, inout float weightSum, inout float cirrusWeight)
{
	float3 source = 0.0;
	float sheetTransmission = 1.0, sheetTransport = 1.0;
	float sheetDepth = 0.0, sheetWeight = 0.0, sheetCirrusWeight = 0.0;
	const float viewDepth = IntegrateCirrus(position, direction, distance, angularFootprint, phase, ambient, source, sheetTransmission, sheetTransport,
		sheetDepth, sheetWeight, sheetCirrusWeight);
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	const bool ambientEnabled = info.ambientStrength > 0.0 && (info.msAlbedo > 0.0 || CloudStormCount() > 0u);
	const float forwardWeight = ambientEnabled ? saturate(info.ambientStrength * info.cloudLightingScale) : 0.0;
	result.lum += (1.0 - forwardWeight) * transmission * source;
	result.transportLum += forwardWeight * transportTransmission * source;
	depthSum += transmission * sheetDepth;
	weightSum += transmission * sheetWeight;
	cirrusWeight += transmission * sheetCirrusWeight;
	transmission *= sheetTransmission;
	transportTransmission *= sheetTransport;
	return viewDepth;
}
#	endif

bool CloudIntervalContains(CloudRaySegments segments, float distance)
{
	return (distance >= segments.nearSegment.x && distance < segments.nearSegment.y) ||
	       (distance >= segments.farSegment.x && distance < segments.farSegment.y);
}

#	include "PhysicalSky/CloudAmbient.hlsli"

#	ifdef WEATHER_VIEW_GUIDED
#		include "PhysicalSky/WeatherViewGuide.hlsli"
#	endif

#	ifdef WEATHER_VIEW
// Advance whole geometric intervals across an empty span while preserving the
// original distance-dependent stepping phase.
float WeatherGeometricAdvance(float gap, float step, float rate)
{
	const float growth = log2(1.0 + rate);
	const float count = max(0.0, floor(log2(1.0 + gap * rate / step) / growth) - 1.0);
	return step * (exp2(count * growth) - 1.0) / rate;
}

#		if defined(WEATHER_CUMULUS_REFINED) || defined(WEATHER_NO_DIRECTIONAL_LIGHT)
// Approximate the clear fraction of a cone cross section in wind space.
// Convert the native moisture margin to metres before blending the fronts.
// Beyond the local bank the footprint already covers the displaced heads.
float CumulusSkyOpening(float3 p, float width, float strength, bool local)
{
	const float2 uv = WeatherColumnTileUV(p.xy);
	const float4 material = SampleCumulusMaterial(uv, p.z);
	float moisture = material.x * CumulusPWDepth;
	float surface = material.z;
	if (local) {
		const float3 eddy = CloudEddyPosition(p);
		const CumulusFront parent = SampleCumulusCrown(eddy, uv, ColumnFrequency, p.z, material, 0.0);
		const float relief = strength * CumulusCrownShell(material, p.z);
		surface += relief * CumulusLobeTravel(parent, material.z, material.w, TransportPhase, 102., true);
		const float pw = TexCloudShapeNoise.SampleLevel(TileableSampler, eddy.yzx / 940.0 + float3(0.17, 0.63, 0.42), 2.0).r;
		moisture += relief * parent.travel + (1.75 * CumulusPWDepth) * strength * (pw - 0.5);
	}
	return 1.0 - smoothstep(-width, width, lerp(moisture, surface, material.w));
}

// The broad transport cells cannot resolve the open sky between nearby
// billows. Estimate the missing angular contrast once per ray. All distances
// below are in metres relative to the collision, independent of the camera.
float3 CumulusAmbientCorrection(float3 receiver, float3 view, float3 diffuse, float scale, WeatherDensityParameters parameters)
{
	const float3 normal = normalize(receiver + float3(0.0, 0.0, 0.5 * parameters.curvatureRadius));
	const float elevation = dot(view, normal);
	const float altitude = WeatherCloudAltitude(receiver, parameters.curvatureRadius);
	const float z = (altitude - parameters.baseAltitude) * GAME_UNIT_TO_M - parameters.baseOffsetsMeters.x;
	const float3 site = float3((receiver.xy - parameters.windOffset) * GAME_UNIT_TO_M, z);
	const float strength = parameters.skipNoise ? 0.0 : saturate(parameters.shaping.x);

	// Widen the forward cone towards the low sky. Two lateral samples keep
	// a single hole along its axis from exposing the whole face.
	const float3 axis = float3(view.xy, 0.08 + 0.25 * elevation);
	const float3 side = float3(-view.y, view.x, 0.0);
	const float nearAir = CumulusSkyOpening(site + 152.0 * axis, 105.0, strength, true);
	const float farAir = CumulusSkyOpening(site + 444.0 * axis, 210.0, strength, true);
	const float left = CumulusSkyOpening(site + 244.0 * axis - 120.0 * side, 150.0, strength, true);
	const float right = CumulusSkyOpening(site + 244.0 * axis + 120.0 * side, 150.0, strength, true);
	const float opening = 0.24 * nearAir + 0.38 * farAir + 0.19 * (left + right);

	// Broad scattering can return from a second bank. The brighter, narrow
	// horizon contribution needs an open path all the way past that bank.
	const float3 bearing = float3(view.xy, 0.08);
	const float reach = 3600.0;
	const float inner = CumulusSkyOpening(site + 880.0 * bearing, 300.0, strength, false);
	const float outer = CumulusSkyOpening(site + 2000.0 * bearing, 450.0, strength, false);
	const float distant = CumulusSkyOpening(site + reach * bearing, 600.0, strength, false);
	const float escape = opening * (0.24 + 0.38 * (inner + outer));
	const float window = inner * outer * distant;

	// Compare the forward sky with the transported radiance in the same
	// exposure. A uniform boundary in a conservative medium gives zero.
	const float3 uvw = WeatherAmbientBoundaryUVW(receiver);
	const float azimuth = 4.0 * frac(atan2(view.y, view.x) * (0.5 * RCP_PI));
	const uint sector = uint(azimuth) & 3u;
	const float3 horizon = scale * lerp(WeatherAmbientBoundaryBand(uvw, sector),
									   WeatherAmbientBoundaryBand(uvw, (sector + 1u) & 3u), frac(azimuth));
	const float3 low = scale * WeatherAmbientBoundaryBand(uvw, 4u);
	const float3 high = scale * WeatherAmbientBoundaryBand(uvw, 5u);
	const float3 grazing = 0.22 * horizon + 0.32 * low + 0.46 * high;
	const float inverse = rcp(max(1e-6, dot(diffuse, TransportLumaWeights)));
	const float contrast = clamp(dot(grazing - diffuse, TransportLumaWeights) * inverse, -1.0, 3.0);
	const float brightHorizon = smoothstep(4.0, 11.0, dot(horizon, TransportLumaWeights) * inverse);
	const float inlet = 1.0 - smoothstep(310.0, 650.0, z);
	const float up = smoothstep(-0.22, 0.22, elevation);
	const float grazingTop = 1.0 - smoothstep(0.09, 0.38, -elevation);
	// A shallow top can see the horizon at grazing incidence. On a deep
	// crown require both the local cone and the distant path to be open.
	const float inletRim = 0.47 * brightHorizon * (1.0 - up) * grazingTop;
	const float crownRim = 0.11 * saturate(0.5 * contrast) * escape;
	const float rim = lerp(crownRim, inletRim, inlet) * window * window;
	const float edgeLight = contrast * 0.065 * (escape - 0.11) + rim * escape;

	// On a tall bank, use the upper-hemisphere visibility above the
	// receiver to distinguish a sheltered face from an exposed crown.
	const float above = WeatherAmbientSample(receiver + float3(0.0, 0.0, 480.0 * GAME_UNITS_PER_METER)).a;
	const float face = (1.0 - inlet) * (1.0 - smoothstep(0.0, 0.28, abs(elevation)));
	const float broad = lerp(-0.078, 0.093, up) + face * (0.10 - 0.20 * smoothstep(0.62, 0.73, above));
	const float lateral = (1.0 - smoothstep(0.30, 0.84, elevation)) * (1.0 - smoothstep(0.60, 1.0, -elevation));
	const float zenith = 0.21 * smoothstep(0.65, 1.0, elevation);
	const float3 tint = high - diffuse * (dot(high, TransportLumaWeights) * inverse);
	const float3 change = lateral * (diffuse * edgeLight - saturate(0.65 * contrast) * (high - diffuse) * broad) +
	                      zenith * (high - diffuse) + (0.25 - 0.21 * inlet * (1.0 - up)) * tint;

	// Fall back to the original transport before the probes leave the atlas.
	const float2 uv = WeatherColumnTileUV(site.xy);
	const float2 border = min(uv, 1.0 - uv) - reach * ColumnFrequency;
	const float coverage = saturate(128.0 * min(border.x, border.y)) * smoothstep(0.0, 512.0, BodyHeight - z);
	return coverage * clamp(change, -0.22 * diffuse, 0.65 * diffuse);
}
#		endif

#		ifndef WEATHER_NO_DIRECTIONAL_LIGHT
// A projection through two banks can put the mean receiver in clear air.
// Keep the mean and the unnormalised second and third central moments.
// Updating about the moving mean retains precision for distant thin clouds.
void AccumulateWeatherCollisions(float depth, float probability, inout float mass, inout float3 moments)
{
	const float delta = depth - moments.x;
	const float previous = mass;
	mass += probability;
	const float fraction = probability / max(mass, 1e-20);
	const float shift = fraction * delta;
	const float spread = (previous * fraction) * delta * delta;
	moments.z += spread * (delta - 2.0 * shift) - 3.0 * shift * moments.y;
	moments.y += spread;
	moments.x += shift;
}

// Two-node Gaussian quadrature of the collision distribution recovers
// two separated thin layers exactly. Put the heavier node first so a
// vanishing second weight just collapses the integral to one lookup.
void WeatherCollisionNodes(float mass, float3 moments, out float2 weights, out float2 depths)
{
	const float variance = moments.y / max(mass, 1e-20);
	const float offset = 0.5 * moments.z / max(moments.y, 1e-20);
	const float radius = sqrt(max(0.0, variance + offset * offset));
	const float separation = radius + abs(offset);
	const float side = offset < 0.0 ? -1.0 : 1.0;
	const float small = variance / max(separation, 1e-20);
	const float fraction = saturate(small / max(2.0 * radius, 1e-20));
	weights = mass * float2(1.0 - fraction, fraction);
	depths = max(0.0, moments.x + side * float2(-small, separation));
}

#			if defined(WEATHER_MIXED_SUN_MARCH) || defined(WEATHER_CUMULUS_REFINED)
// Signed distance in metres, positive in water. At this scale the smaller
// buds, mixing filaments and droplet noise are below the footprint.
float WeatherBankDistance(float3 p, float lobeWeight, float relief)
{
	const float2 uv = WeatherColumnTileUV(p.xy);
	const float4 material = SampleCumulusMaterial(uv, p.z);
	const float3 eddy = CloudEddyPosition(p);
	const CumulusFront parent = SampleCumulusCrown(eddy, uv, ColumnFrequency, p.z, material, 0.0);
	const float headTravel = CumulusLobeTravel(parent, material.z, material.w, TransportPhase, 102., true);
	const float development = smoothstep(0.006, 0.12, material.w);
	const float offset = lerp(parent.travel, headTravel, lobeWeight * development);
	return material.z + relief * CumulusCrownShell(material, p.z) * offset;
}

// Estimate the broad return at one collision node. All offsets are in the
// wind frame with the local tangent to the curved altitude coordinate.
// Returns reflected source, valid coverage and the fraction removed from
// the coarse angular field, all premultiplied by coverage.
float3 WeatherBankReturn(float3 receiver, float3 view, float frontLight, float extinction, VolumetricCloudData info, WeatherDensityParameters parameters)
{
	const float radius = 180.0;
	const float3 normal = normalize(receiver + float3(0.0, 0.0, 0.5 * info.cloudCurvatureRadius));
	const float altitude = WeatherCloudAltitude(receiver, info.cloudCurvatureRadius);
	const float z = (altitude - parameters.baseAltitude) * GAME_UNIT_TO_M - parameters.baseOffsetsMeters.x;
	const float3 site = float3(WeatherFieldPosition(receiver.xy, info), z);
	const float3 eyeRay = float3(view.xy, dot(view, normal));
	const float3 sunRay = float3(info.dirlightDir.xy, dot(info.dirlightDir, normal));

	// Across the whole bank, estimate projected area facing the sun, with
	// a smaller correction for the distance to escape back toward the eye.
	const float3 span = (2.0 * radius) * (sunRay + eyeRay / 3.0);
	const float2 uv = WeatherColumnTileUV(site.xy);
	const float2 delta = span.xy * ColumnFrequency;
	const float inner = SampleCumulusMaterial(uv - delta, z - span.z).z;
	const float outer = SampleCumulusMaterial(uv + delta, z + span.z).z;
	const float incidence = (inner - outer) / (4.0 * radius);

	// A protruding lobe loses light into air where a recessed front can
	// receive it from adjacent water. Estimate that difference over half
	// the span. The regional extinction limits coupling across dense water.
	const float relief = parameters.skipNoise ? 0.0 : saturate(parameters.shaping.x);
	const float rim = WeatherBankDistance(site - radius * eyeRay, 0.5, relief);
	const float core = WeatherBankDistance(site - radius * sunRay, 1.0, relief);
	const float3 grid = WeatherSunUVW(receiver, WeatherLightGrid);
	const float2 field = TexWeatherDirectLight.SampleLevel(TransmittanceSampler, grid, 0);
	const float visibility = exp(-extinction * WeatherDecodeSunColumn(field.r));
	const float coupling = exp(-(2.0 / 3.0) * radius * field.g * extinction);
	const float support = 0.76 * coupling * (saturate(1.0 + rim / radius) - 0.5) +
	                      0.35 * frontLight * (saturate(core / radius) - 0.5);
	const float source = visibility * clamp(0.575 + incidence + support, 0.0, 1.35);

	// Fade to the original solution before any sample crosses the atlas.
	const float2 edge = min(uv, 1.0 - uv) - max(abs(delta), radius * ColumnFrequency);
	const float weight = smoothstep(0.0, CumulusInletHeight, z) * smoothstep(0.0, 512.0, BodyHeight - z) *
	                     saturate(128.0 * min(edge.x, edge.y)) * WeatherLightBorder(grid.xy);
	return weight * float3(source, 1.0, 0.2 - 0.14 * visibility);
}
#			endif

float WeatherDiffuseFluxLoss(float3 pos, float density, float transport, float extinction, float gridWeight, VolumetricCloudData info)
{
	// At grazing incidence the coarse volume mixes long paths through
	// separate banks. Estimate the loss over one local sun cell there.
	float loss = transport * CloudOpacity(SunColumnSpacing * density * extinction);
	[branch] if (gridWeight > 0.0)
	{
		const float3 start = WeatherSunUVW(pos, WeatherLightGrid);
		const float3 end = WeatherSunUVW(pos - (512.0 * GAME_UNITS_PER_METER) * info.dirlightDir, WeatherLightGrid);
		const float a = TexWeatherDirectLight.SampleLevel(TransmittanceSampler, saturate(start), 0).r;
		const float b = TexWeatherDirectLight.SampleLevel(TransmittanceSampler, saturate(end), 0).r;
		const float2 flux = exp(-extinction * float2(WeatherDecodeSunColumn(a), WeatherDecodeSunColumn(b)));
		loss = lerp(loss, clamp(flux.x - flux.y, 0.0, transport), gridWeight);
	}
	return loss;
}
#		endif

#		ifdef WEATHER_CUMULUS_REFINED
// Distances in metres. The projected pixel can still resolve a sharp wet
// front long after the geometric march starts stepping over the whole rim.
#			ifdef WEATHER_CUMULUS_FAST
static const float2 CumulusRefineRange = float2(7200.0, 12200.0);
static const float CumulusRimStep = 26.0 * GAME_UNITS_PER_METER;
static const float CumulusFarGrowth = 0.022;
static const float2 CumulusLocalSpacing = float2(37.0, 60.0);
static const float CumulusLocalGrowth = 0.180;
#			else
static const float2 CumulusRefineRange = float2(8400.0, 14900.0);
static const float CumulusFarGrowth = 0.014;
static const float2 CumulusLocalSpacing = float2(20.8, 34.0);
static const float CumulusLocalGrowth = 0.096;
#			endif
static const float CumulusTailTransmission = 0.10;
#			ifdef WEATHER_CUMULUS_RECEIVER
static const float CumulusParentScale = 4.0;
static const float CumulusFarScale = 1.35;
#			else
static const float CumulusParentScale = 1.0;
static const float CumulusFarScale = 1.0;
#			endif

float CumulusSampleOffset(uint2 pixel, float scrambleWeight = 0.48)
{
	// Keep the offset independent of frame number. Break up the diagonal
	// pattern of interleaved gradient noise with a stable spatial hash.
	const uint bits = Random::fmix(pixel.x * 0x9e3779b9u + pixel.y);
	const float scramble = float(bits >> 8u) * (1.0 / 16777216.0) - 0.5;
	return frac(Random::InterleavedGradientNoise(float2(pixel)) + scrambleWeight * scramble) - 0.5;
}

float CumulusLocalStep(float t, float stride, float growthStart, float growth)
{
	return stride + max(0.0, t - growthStart) * growth;
}

float CumulusViewRefinement(float t)
{
	return smoothstep(CumulusRefineRange.x, CumulusRefineRange.y, t * GAME_UNIT_TO_M);
}

#			if defined(WEATHER_CUMULUS_FAST) && !defined(WEATHER_NO_DIRECTIONAL_LIGHT)
static const float CumulusNearFade = 2600.0 * GAME_UNITS_PER_METER;
static const float CumulusNearLimit = 3450.0 * GAME_UNITS_PER_METER;
static const float CumulusNearTransmission = 0.065;
static const float CumulusCrownSpacing = 58.0;

float CumulusNearRefinement(float3 midpoint, float t, float transmission, float crownLight,
	float3 sunDirection, WeatherDensityParameters parameters)
{
	const float z = (WeatherCloudAltitude(midpoint, parameters.curvatureRadius) - parameters.baseAltitude) *
	                    GAME_UNIT_TO_M -
	                parameters.baseOffsetsMeters.x;
	const float fade = smoothstep(CumulusNearFade, CumulusNearLimit, t);
	const float crown = crownLight * smoothstep(490.0, 810.0, z) * smoothstep(CumulusNearTransmission, 0.23, transmission) * (1.0 - fade);
	// Use the transported front before fine erosion. A point sample of
	// the eroded density can be dry even when both sides contain water.
	const float minWeight = 0.065;
	if (crown <= minWeight)
		return 0.0;

	const float2 uv = WeatherColumnTileUV((midpoint.xy - parameters.windOffset) * GAME_UNIT_TO_M);
	const float4 material = SampleCumulusMaterial(uv, z);
	const float wet = smoothstep(-425.0, -295.0, material.z) * smoothstep(0.045, 0.22, material.y) *
	                  smoothstep(0.009, 0.08, material.w);
	float3 uvw;
	const float coverage = WeatherSunColumnLookup(midpoint + sunDirection * (SunColumnSpacing * GAME_UNITS_PER_METER), uvw);
	const float shadow = TexWeatherSunColumns.SampleLevel(TransmittanceSampler, saturate(uvw), 0);
	const float weight = crown * smoothstep(0.12, 0.95, wet) * (1.0 - coverage * smoothstep(0.85, 1.67, shadow));
	return smoothstep(minWeight, 1.0, weight);
}
#			endif

#			ifdef WEATHER_CUMULUS_QUALITY
#				ifdef WEATHER_CUMULUS_RECEIVER
// Integrate extinction at every view node. Only the solar solve is
// shared, over a short contiguous span of the same ray.
static const uint CumulusReceiverNodes = 5u;
struct CumulusReceiver
{
	float weight;
	float distanceMoment;
	float densityMoment;
	float opticalMoment;
	float direct;
	float reduced;
	float2 transportMoment;  // reduced collision weight times distance, weight
};
#				else
// Non-receiver variants subdivide a single geometric interval.
static const float CumulusTargetMetres = 8.5;
static const float CumulusSplitTransmission = 0.034;
static const float CumulusFullTransmission = 0.125;

float CumulusIntervalStep(float3 midpoint, float width, float t, float transmission, float grouping,
	float targetMetres, float verticalSlope, WeatherDensityParameters parameters)
{
	const float span = width * GAME_UNIT_TO_M;
	const float z = (WeatherCloudAltitude(midpoint, parameters.curvatureRadius) - parameters.baseAltitude) *
	                    GAME_UNIT_TO_M -
	                parameters.baseOffsetsMeters.x;
	const float2 uv = WeatherColumnTileUV((midpoint.xy - parameters.windOffset) * GAME_UNIT_TO_M);
	const float4 material = SampleCumulusMaterial(uv, z, CumulusPreciseView);

	// Estimate support before erosion. Include displaced lobes even below
	// the crown, where a single geometric step can span several optical depths.
	const float reach = CumulusCrownReach * CumulusTowerExpansion + CumulusMixingReach;
	const float front = smoothstep(18.0 - reach, 198.0 - reach, material.z) * smoothstep(0.002, 0.032, material.w);
	const float wet = smoothstep(-1.7, -0.4, material.x);
	const float supply = smoothstep(0.015, 0.32, material.y);
	// Keep the original ratio between distant and local spacing.
	const float stride = targetMetres * lerp(1.0, 11.5 / 8.5, smoothstep(13000.0, 28000.0, t * GAME_UNIT_TO_M));
	const float rate = max(front / stride, wet / 36.0) * supply;

	// A grouped interval can cross an inlet supplied by the column alone.
	// Keep fractional counts. The last segment grows from zero length.
	const float feeder = (grouping - 1.0) * (1.0 - smoothstep(CumulusInletHeight, 1150.0, z)) * smoothstep(21.0, 42.0, span);
	const float fade = smoothstep(CumulusSplitTransmission, CumulusFullTransmission, transmission);
	const float count = max(1.0 + fade * feeder, span * fade * rate);
	// The column footprint is at most one. Above the inlet or past
	// its 0.06 supply blend a single midpoint needs no feeder lookup.
	if (count <= 1.0 && (z >= CumulusInletHeight || (CumulusPreciseView && material.y >= 0.061)) &&
		!CumulusMaterialCanCondense(material, CumulusCrownShell(material, z)))
		return 0.0;
	return width / count;
}
#				endif
#			else
float CumulusIntervalStep(float3 midpoint, float width, float refinement, WeatherDensityParameters parameters)
{
	const float z = (WeatherCloudAltitude(midpoint, parameters.curvatureRadius) - parameters.baseAltitude) *
	                    GAME_UNIT_TO_M -
	                parameters.baseOffsetsMeters.x;
	const float crown = refinement * smoothstep(280.0, 930.0, z);
	if (crown <= 0.0)
		return width;

	const float2 uv = WeatherColumnTileUV((midpoint.xy - parameters.windOffset) * GAME_UNIT_TO_M);
	const float4 material = SampleCumulusMaterial(uv, z);
	// Only reject the original midpoint above the entire inlet. Use the
	// same displacement envelope as the fully shaded density sample.
	if (z > CumulusInletHeight + 0.5 * width * GAME_UNIT_TO_M && !CumulusMaterialCanCondense(material, CumulusCrownShell(material, z)))
		return 0.0;

	// Either the moisture margin or the connected front can supply water.
	// Near the base the narrower inlet map can supply it independently.
	const float margin = max(material.x, material.z / CumulusPWDepth);
	const float aboveInlet = smoothstep(CumulusInletHeight, CumulusInletHeight + 300.0, z);
	const float wet = lerp(1.0, smoothstep(-2.2, -0.65, margin), aboveInlet);
	return lerp(width, CumulusRimStep, crown * wet);
}
#			endif
#		endif

struct WeatherViewSample
{
	WeatherOpticalSample weather;
	float profile;
	float height;
	float columnWeight;
	float2 columnSun;
};

float SampleWeatherStratum(float3 pos, float t, float filterWidth, CloudLayer layer, VolumetricCloudData info, WeatherDensityParameters parameters,
	bool searching, bool lit, float cutoff, float diskWeight, float sunCosine, bool deck, out WeatherViewSample sample)
{
	sample = (WeatherViewSample)0;
	float3 site = pos;
	float density = 0.0;
	// Beyond the local march only the regional storm profile can contribute.
	const bool regionalOnly = RegionalViewRange > info.rayMarchRange && t * GAME_UNIT_TO_M > info.rayMarchRange * GAME_UNIT_TO_M;
#		ifdef WEATHER_CUMULUS_MARCH
	if (regionalOnly) {
		sample.weather.edge = -1.0;
		return 0.0;
	}
	uint layers = 3u;
#		else
	uint layers = regionalOnly ? 2u : 3u;
#		endif
	WeatherDensityParameters probe = parameters;
#		if defined(WEATHER_COLUMNS_ONLY) && defined(WEATHER_KEEP_VIEW_PHASE)
	probe.useColumnCache = false;
#		endif
	// The dedicated body march already clips both ends to occupied tiles.
	// Sample the material directly inside that span to retain its dry margin.
	// Mixed rays test each map in SampleWeatherOptics, including sun nodes.
#		if defined(WEATHER_EMPTY_BOUNDS) && !defined(WEATHER_CUMULUS_FAST) && !defined(WEATHER_CUMULUS_QUALITY) && !defined(WEATHER_MIXED_SUN_MARCH)
	if (CloudWeatherEmptyAt(site, layer, info, parameters)) {
		sample.weather.edge = -2.0;
		return 0.0;
	}
#		endif
	// Match the footprint to the 612 m band that displaces the deck
	// interfaces. Limit filtering so the two surfaces keep their relief.
	const float viewMip = deck ? min(1.6, log2(max(1.0, filterWidth * GAME_UNIT_TO_M * (128.0 / 612.0)))) : 0.0;
	float shapeMip = searching ? 1.6 : viewMip;
#		if defined(WEATHER_CUMULUS_FAST) || defined(WEATHER_CUMULUS_QUALITY)
	// Filter along the march as well as across the pixel footprint.
	const float footprint = filterWidth * GAME_UNIT_TO_M * (128.0 / WeatherDetailPeriod);
	float detailFloor = searching ? 8.0 : max(0.8, log2(max(1.0, footprint)));
#		elif defined(WEATHER_MIXED_SUN_MARCH)
	const float footprint = filterWidth * GAME_UNIT_TO_M * (128.0 / WeatherDetailPeriod);
	float detailFloor = searching ? 8.0 : log2(max(0.25, footprint));
#		else
	float detailFloor = searching ? 8.0 : -2.0;
#		endif
#		ifdef WEATHER_MIXED_SUN_MARCH
	float2 sunTail = 1.0;
	float sunDepth = 0.0;
	float firstWidth = 0.0;
	float probeWidth = 0.0;
#		else
	WeatherSunChord chord = (WeatherSunChord)0;
	// A coarse sun column can span both interfaces of a shallow deck.
	// Integrate farther in the native density before sampling the tail.
	// Limit the rise of the quadrature to roughly one cap transition.
	const float nearSun = deck ? min(4.0 * SunColumnSpacing, 108.0 / max(abs(info.dirlightDir.z), 0.1)) : SunColumnHandoff;
	float forward = 0.0;
#		endif
	// Share the density evaluation between the view and the sun ray.
	uint last = 0u;
#		ifdef WEATHER_CUMULUS_MARCH
	// Specialize the view and sun samples so the sun node only evaluates extinction.
	[unroll(2)]
#		else
	[loop]
#		endif
		for (uint node = 0u; node <= last; ++node)
	{
		float4 weather;
		float3 base, anvil;
		float2 peak, height;
#		ifdef WEATHER_CUMULUS_MARCH
		const bool occupancyOnly = node == 0u && searching;
#		else
		const bool occupancyOnly = searching;
#		endif
		const bool keepDryEdge = false;
		WeatherOpticalSample optical = SampleWeatherOptics(site, layer, probe, shapeMip, layers, weather, base, anvil, peak, height, detailFloor, keepDryEdge, -2.0, occupancyOnly);
		if (node > 0u) {
#		ifdef WEATHER_MIXED_SUN_MARCH
			sunDepth += probeWidth * info.sunExtinction * dot(optical.extinction, 1.0);
			if (node == last || sunDepth >= cutoff)
				break;
			// Quadratic endpoints keep the narrowest intervals at the receiver.
			const float2 ends = float2(node, node + 1u);
			const float2 bounds = firstWidth * ends * ends;
			probeWidth = bounds.y - bounds.x;
			site = pos + (0.5 * (bounds.x + bounds.y) * GAME_UNITS_PER_METER) * info.dirlightDir;
			continue;
#		else
			if (deck && node == 1u) {
				// Radau on the first quarter reuses the receiver. The
				// remaining three quarters have their own midpoint.
				chord.depth += (nearSun * info.sunExtinction / 16.0) * (density + 3.0 * dot(optical.extinction, 1.0));
				if (chord.depth >= cutoff)
					break;
				site = pos + (nearSun * 0.625 * GAME_UNITS_PER_METER) * info.dirlightDir;
				continue;
			}
			forward = lerp(chord.forward, dot(optical.extinction, 1.0), chord.fineBlend);
			break;
#		endif
		}
		density = optical.extinction.x + optical.extinction.y;
		sample.weather = optical;
		sample.profile = max(max(base.y, anvil.y), 0.0);
		if (density <= 0.0)
			break;
		sample.height = saturate(lerp(height.x, height.y, optical.extinction.y / density));
#		ifndef WEATHER_NO_DIRECTIONAL_LIGHT
		[branch] if (lit)
		{
#			ifdef WEATHER_MIXED_SUN_MARCH
			float extent;
			const bool columnOnly = optical.columnExtinction == density;
			sunTail = MixedWeatherSunTail(pos, diskWeight, info, layer, parameters, columnOnly, extent);
			// Spend the saved column probe on resolving the low inlet along
			// the view ray. All sun probes still test both weather maps.
			const uint intervals = columnOnly ? 2u : 3u;
			// Two-node Radau on the first interval reuses the view density.
			firstWidth = extent / (intervals * intervals);
			sunDepth = 0.25 * firstWidth * density * info.sunExtinction;
			if (sunDepth >= cutoff || sunTail.y <= 1e-9)
				break;
			last = intervals;
			probeWidth = 0.75 * firstWidth;
			site = pos + ((2.0 / 3.0) * firstWidth * GAME_UNITS_PER_METER) * info.dirlightDir;
			probe.detailTexelsPerUnit = 0.0;
			layers = 3u;
			shapeMip = 0.0;
			detailFloor = MixedSunMip;
#			else
#				if defined(WEATHER_CUMULUS_MARCH)
			if (UseCumulusViewMarch(info)) {
				chord.depth = WeatherCumulusSunDepth(pos, t, sunCosine, density, cutoff, info, layer, parameters, sample.columnWeight);
				break;
			}
#				endif
			if (!deck && SunColumnWeight <= 0.0)
				break;
			float3 uvw;
			const float3 handoff = pos + (nearSun * GAME_UNITS_PER_METER) * info.dirlightDir;
			sample.columnWeight = WeatherSunColumnLookup(handoff, uvw);
			[branch] if (sample.columnWeight > 0.0)
				chord = WeatherSunColumnChord(pos, uvw, info, cutoff, diskWeight, nearSun, deck);
			[branch] if (deck && sample.columnWeight < 1.0)
			{
				// Both caches start at the same endpoint. Keep the near
				// integral intact when crossing the sun-column footprint.
				const float tail = WeatherLightGrid.w > 0.0 ? WeatherSunColumnBoundary(handoff, info, layer) * info.sunExtinction : 0.0;
				chord.depth = lerp(tail, chord.depth, sample.columnWeight);
				chord.integrate = chord.depth < cutoff;
				chord.fineBlend = chord.integrate ? 1.0 : 0.0;
				sample.columnWeight = 1.0;
			}
			if (sample.columnWeight > 0.0) {
				forward = chord.forward;
				if (chord.fineBlend > 0.0) {
					site = pos + (nearSun * (deck ? 1.0 / 6.0 : 2.0 / 3.0)) * (info.dirlightDir * GAME_UNITS_PER_METER);
					probe = parameters;
					probe.detailTexelsPerUnit = 0.0;
					layers = 3u;
					// Both sun nodes cover a wider interval than the view sample.
					shapeMip = deck ? 1.6 : 0.0;
					detailFloor = -2.0;
#				ifdef WEATHER_EMPTY_BOUNDS
					if (!deck && CloudWeatherEmptyAt(site, layer, info, probe))
						forward = lerp(chord.forward, 0.0, chord.fineBlend);
					else
#				endif
						last = deck ? 2u : 1u;
				}
			}
#			endif
		}
#		endif
	}
#		ifdef WEATHER_MIXED_SUN_MARCH
	sample.columnSun = sunTail * WeatherSolarResponse(sunDepth, info);
#		elif !defined(WEATHER_NO_DIRECTIONAL_LIGHT)
	if (sample.columnWeight > 0.0) {
		if (chord.integrate) {
			const float extinction = (deck ? 0.0 : 0.25 * density) + 0.75 * forward;
			chord.depth += nearSun * extinction * info.sunExtinction;
		}
		sample.columnSun = WeatherSolarResponse(chord.depth, info);
	}
#		endif
	return density;
}

void AccumulateWeatherLightning(inout float2 lightning, float3 direction, float3 pos, float bottomZ,
	float t, float height, float profile, float weight, float transmission)
{
	[branch] if (Lightning::HasAnySource())
	{
		const CloudAerialRay air = MakeCloudAerialRay(direction);
		const float airTransmission = air.slices == CloudAerialSharedVolume ? 1.0 : SampleCloudAerialPerspective(air, t).transmittance.r;
		lightning += weight * transmission * airTransmission *
		             Lightning::CloudMask(pos + float3(0, 0, bottomZ), height, profile);
	}
}
#	endif

VolumetricCloudResult RenderVolumetricCloudRay(float3 direction, float3 eye, float sceneDistance, float apShadow, float angularFootprint,
	float2 raySegment = float2(0.0, 1.0), uint2 tracePixel = 0u)
{
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	VolumetricCloudResult result;
	result.lightning = 0.0;
	result.transmittance = 1.0;
	result.lum = 0.0;
#	ifdef CLOUD_REFLECTION
	result.transportLum = 0.0;
	result.weatherTransport = float4(0, 0, 0, 1);
	result.rawTransmission = 1.0;
	result.integralWeights = 0.0;
#	endif
	result.motionMetadata = 0.0;
	result.stormMotion = 0.0;
#	ifdef WEATHER_VIEW
	result.weatherSpan = float2(1e30, 0.0);
#	endif
	result.layerPrefix = 0.0;
	bool sceneLimited = sceneDistance > 0.0;
	const float3 planetEye = eye + float3(-FrameBuffer::CameraPosAdjust.xy, info.planetRadius);
	const float2 ground = IntersectSpherePair(planetEye, direction, info.planetRadius);
	if (dot(planetEye, direction) < 0.0 && ground.y > 0.0) {
		sceneDistance = sceneLimited ? min(sceneDistance, max(ground.x, 0.0)) : max(ground.x, 0.0);
		sceneLimited = true;
	}
#	if defined(WEATHER_VIEW) && defined(WEATHER_EMPTY_BOUNDS) && (defined(WEATHER_PROFILES_ONLY) || defined(WEATHER_NO_DIRECTIONAL_LIGHT))
#		ifdef WEATHER_DECK_ONLY
	const bool deck = true;
#		else
	const bool deck = info.skipShapeNoise == 0u && WeatherDeckOnly(TexWeatherCloudBounds);
#		endif
	// Enter at the inversion. Starting at the storm ceiling shifts the
	// first wet sample by whole dry steps as the view tilts.
	VolumetricCloudData shell = info;
	if (deck) {
		const float height = WeatherLayerBaseOffsets(info).x + WeatherDeckCeiling;
		shell.lowCloudTopAltitude = min(info.lowCloudTopAltitude, info.lowCloudBaseAltitude + height * GAME_UNITS_PER_METER);
	}
	CloudRaySegments bounds = GetWeatherRaySegments(eye, direction, shell);
#	else
	const bool deck = false;
	CloudRaySegments bounds = GetWeatherRaySegments(eye, direction, info);
#	endif
	[branch] if (RegionalViewRange > info.rayMarchRange)
	{
		const float2 far = float2(info.rayMarchRange, sceneLimited ? min(RegionalViewRange, sceneDistance) : RegionalViewRange);
		bool traceFar = far.y > far.x;
#	ifdef WEATHER_EMPTY_BOUNDS
		if (traceFar)
			traceFar = RegionalStormVisible(eye, direction, far.x, far.y, info);
#	endif
		if (traceFar) {
			const CloudRaySegments extended = GetWeatherRaySegments(eye, direction, info, RegionalViewRange);
			// Preserve the near march phase. Starting exactly at the first distant
			// tile would shift the sample lattice when culling is toggled.
			bounds = extended;
		}
	}
	CloudRaySegments low = bounds;
	float2 stormInterval = CloudStormRayInterval(eye, direction);
	const float2 voxelInterval = CloudVoxelInterval(eye, direction, 0.0, false);
	const bool voxelRay = voxelInterval.y > voxelInterval.x;
	if (voxelRay)
		stormInterval = stormInterval.y > stormInterval.x ? float2(min(stormInterval.x, voxelInterval.x), max(stormInterval.y, voxelInterval.y)) : voxelInterval;
	const bool stormRay = stormInterval.y > stormInterval.x;
	const CloudRaySegments weatherSegments = bounds;
	if (stormRay) {
		// The world-anchored storm is not represented by the curved weather boundary mesh.
		float start = stormInterval.x;
		if (low.nearSegment.y > low.nearSegment.x)
			start = min(start, low.nearSegment.x);
		if (low.farSegment.y > low.farSegment.x)
			start = min(start, low.farSegment.x);
#	ifdef CLOUD_STORM_VIEW
		// Foreground water attenuates local light. All background water
		// has already been shaded by the ordinary weather dispatch.
		const float end = stormInterval.y;
		// The weather pass can certify that the approach to this volume is dry.
		if (TexVolLowStormMotion[tracePixel].w < 0.0 || TexVolLowTr[tracePixel] == 1.0)
			start = stormInterval.x;
#	else
		const float end = max(stormInterval.y, max(low.nearSegment.y, low.farSegment.y));
#	endif
		low.nearSegment = float2(start, end);
		low.farSegment = 0.0;
	}
	if (sceneLimited) {
		low.nearSegment.y = max(low.nearSegment.x, min(low.nearSegment.y, sceneDistance));
		low.farSegment.y = max(low.farSegment.x, min(low.farSegment.y, sceneDistance));
	}
#	ifdef CLOUD_REFLECTION
	// Allocate reflection samples over occupied ray intervals. The logarithmic
	// coordinate follows the distance-based march spacing without serial steps.
	const float offset = (3.0 / (60.0 / 16384.0)) * GAME_UNITS_PER_METER;
	const float4 arc = log2(1.0 + max(float4(low.nearSegment, low.farSegment), 0.0) / offset);
	const float nearArc = max(arc.y - arc.x, 0.0);
	const float farArc = max(arc.w - arc.z, 0.0);
	const float2 coordinate = raySegment * (nearArc + farArc);
	const float2 mapped = (exp2(coordinate <= nearArc ? arc.xx + coordinate : arc.zz + coordinate - nearArc) - 1.0) * offset;
	// Include a cirrus sheet outside the finite low-cloud intervals in the first
	// or last segment, without integrating an infinite volume step.
	raySegment = float2(raySegment.x == 0.0 ? 0.0 : mapped.x, raySegment.y == 1.0 ? 1e30 : mapped.y);
	low.nearSegment = float2(max(low.nearSegment.x, raySegment.x), min(low.nearSegment.y, raySegment.y));
	low.farSegment = float2(max(low.farSegment.x, raySegment.x), min(low.farSegment.y, raySegment.y));
	low.nearSegment.y = max(low.nearSegment.y, low.nearSegment.x);
	low.farSegment.y = max(low.farSegment.y, low.farSegment.x);
#	endif
	low.nearLength = low.nearSegment.y - low.nearSegment.x;
	low.length = low.nearLength + (low.farSegment.y - low.farSegment.x);
	result.cloud_depth = info.rayMarchRange;
	if (bounds.length > 0.0)
		result.cloud_depth = bounds.nearSegment.x > 50.0 * GAME_UNITS_PER_METER ? bounds.nearSegment.x : bounds.nearSegment.y;
	if (stormRay)
		result.cloud_depth = min(result.cloud_depth, stormInterval.x);

#	ifdef CLOUD_STORM_VIEW
	if (!stormRay || (sceneLimited && sceneDistance <= stormInterval.x))
		return result;
#	endif
	if (low.length <= 0.0)
		return result;

	const float phase = CloudLowPhase(direction);
	const bool ambientEnabled = info.ambientStrength > 0.0 && (info.msAlbedo > 0.0 || CloudStormCount() > 0u);
	float ambientTransmittance = 1.0;
	const CloudLayer layer = GetCloudLayer(info);
#	ifdef WEATHER_VIEW
#		ifndef WEATHER_NO_DIRECTIONAL_LIGHT
	const float sunCosine = clamp(dot(direction, info.dirlightDir), -1.0, 1.0);
	// Concentrate finite-disk sampling around the forward-scattering peak.
	const float diskWeight = smoothstep(0.977, 0.998, sunCosine);
	const float grazing = 1.0 - smoothstep(0.02, 0.10, abs(info.dirlightDir.z));
	const float broadPhase = Phase::Draine(sunCosine, info.lowCloudPhase.y, info.lowCloudPhase.z);
	const float diskEdge = 0.5 * sqrt(sqrt(1.0 - abs(sunCosine)));
	const float diskAngle = ((sunCosine >= 0.0 ? diskEdge : 1.0 - diskEdge) * 2047.0 + 0.5) / 2048.0;
	const float diskRadius = tan(SharedData::physSkyData.diskAngularRadius[CloudDiskIndex()]);
	uint dlW, dlH, dlD, dlM;
	TexWeatherDirectLight.GetDimensions(0u, dlW, dlH, dlD, dlM);
	const float diskMinMid = 0.25 * max(layer.highestAltitude - layer.lowestAltitude, 1.0) / max(diskRadius * dlD, 1e-8);
#		endif
#	else
	const WeatherSolarDisk solarDisk = MakeWeatherSolarDisk(layer, direction);
#	endif
	float waterViewDepth = 0.0;
#	ifndef WEATHER_VIEW
	float otherViewDepth = 0.0;
	float scatteringDepth = 0.0;
	float reducedViewDepth = 0.0;
#	endif
	float noiseTexelsPerMeter = 0.0;
	float maximumNoiseMip = 0.0;
	if (angularFootprint > 0.0) {
		uint width, height, depth, levels;
		TexWeatherWorley.GetDimensions(0, width, height, depth, levels);
		noiseTexelsPerMeter = width / 2300.0;
		maximumNoiseMip = float(levels - 1u);
	}
	float depthSum = 0.0;
	float weightSum = 0.0;
	float heightSum = 0.0;
	float transmittance = 1.0;
#	if defined(WEATHER_VIEW) || defined(CLOUD_REFLECTION)
	float3 weatherEnvironment = 0.0;
#	endif
#	ifndef CLOUD_REFLECTION
#		ifndef WEATHER_VIEW
	const CloudAerialRay air = MakeCloudAerialRay(direction);
#		endif
	float3 foregroundAir = 0.0;
#		ifdef WEATHER_VIEW
	float3 weatherRadiance = 0.0;
	float2 airOcclusion = 0.0;
	float2 airRadiance = 0.0;
#			ifndef WEATHER_NO_DIRECTIONAL_LIGHT
	float2 localScatterAccum = 0.0;
	float earlyBroadScatter = 0.0;
#				if defined(WEATHER_CUMULUS_QUALITY) || defined(WEATHER_MIXED_SUN_MARCH)
	float2 directChord = 0.0;  // scattering-weighted depth and sampled single scatter
	float firstWater = 1e30, lastWater = 0.0;
#				endif
	// Refine two ranges of foreground opacity after the view march, with the
	// original per-stratum source retained for thin fragments and at low sun.
#				if defined(WEATHER_CUMULUS_FAST) || defined(WEATHER_CUMULUS_QUALITY) || defined(WEATHER_MIXED_SUN_MARCH)
	const float directRefinement = 0.0;
#				else
	const float directRefinement = deck ? 0.0 : smoothstep(0.22, 0.38, info.dirlightDir.z) * (1.0 - diskWeight);
#				endif
	WeatherDirectVisibilityMoments directFront = (WeatherDirectVisibilityMoments)0;
	WeatherDirectVisibilityMoments directBack = (WeatherDirectVisibilityMoments)0;
	float solarMass = 0.0;
#				ifdef WEATHER_MIXED_SUN_MARCH
	float columnMass = 0.0;
#				endif
	float3 solarMoments = 0.0;
#				ifdef WEATHER_CUMULUS_RECEIVER
	float3 solarIntegral = 0.0;
	float solarDepthMoment = 0.0;
	WeatherSolarDisk weatherDisk = (WeatherSolarDisk)0;
	weatherDisk.view = direction;
	FillWeatherSolarDiskPhase(weatherDisk);
#				endif
	float2 diffuseBeam = 0.0;
	const float broad = info.lowCloudPhase.w;
	const float reduced = max(1.0 - info.msAlbedo * (1.0 - broad), 1e-5);
	const float broadAlbedo = info.msAlbedo * broad / reduced;
	// Reduced extinction removes the narrow lobe. Transport extinction
	// also accounts for the mean forward scattering of the broad lobe.
	const float transportRatio = max(1.0 - broadAlbedo * WeatherSkyBroadMean, 1e-3);
	const float reflection = 1.0 - smoothstep(-0.20, 0.45, sunCosine);
	const float fluxGridWeight = !deck && reflection > 0.0 && WeatherLightGrid.w > 0.0 ? smoothstep(0.11, 0.22, abs(info.dirlightDir.z)) : 0.0;
#			endif
#		endif
#	endif
#	ifndef WEATHER_VIEW
	float localLightDepth = 0.0;
#	endif
#	ifdef WEATHER_VIEW
	WeatherDensityParameters weatherParameters = MakeWeatherDensityParameters(info);
	const float sheetDistance = info.cirrusEnabled != 0u && info.middleLayer.z <= 0.0 && info.voxelCount == 0u && info.stormCount == 0u ?
	                                CirrusSheetDistance(eye, direction) :
	                                -1.0;
	float foregroundOpacity = 0.0;
#		if defined(WEATHER_VIEW_GUIDED)
	WeatherGuideCursor guide = { ~0u, ~0u, 0.0, 0.0 };
#		endif
#		ifdef WEATHER_MIXED_VIEW_GUIDED
	weatherParameters.useColumnCache = true;
	// Clipped edge tiles have no neighboring rays beyond the viewport.
	const bool allowGuide = all(tracePixel >= WeatherGuideTile) &&
	                        all(tracePixel + WeatherGuideTile < uint2(info.lowFrameDim));
#		endif
	// Both modes march in metres. The checkerboard changes the traced
	// pixel, never the sample lattice or the world density used by that ray.
	const float stepScale = UsePerformanceCloudSteps != 0u ? 4.0 : 1.8;
	const float minWispSpacing = UsePerformanceCloudSteps != 0u ? 0.7 : 0.5;
	const float columnDetail = (FiniteCloudWeather & WeatherHasColumns) != 0u && !weatherParameters.skipNoise ? saturate(weatherParameters.shaping.x) : 0.0;
	const float stepGrowthRate = stepScale * info.marchStepScale * (60.0 / 16384.0);
#	endif
	[loop] for (uint interval = 0u; interval < 2u && CloudViewHasSignal(transmittance, ambientEnabled ? ambientTransmittance : 0.0); ++interval)
	{
		const float2 segment = interval == 0u ? low.nearSegment : low.farSegment;
		const float begin = segment.x;
		float end = segment.y;
		if (end <= begin)
			continue;
#	ifdef WEATHER_VIEW
		float distance = begin;
#		if defined(WEATHER_COLUMNS_ONLY) && defined(WEATHER_EMPTY_BOUNDS) && !defined(WEATHER_KEEP_VIEW_PHASE)
		const float first = FirstWeatherColumnTile(eye, direction, begin, end, info);
		if (first >= end)
			continue;
		const float firstStep = stepScale * CloudViewStep(begin, 0.0);
		if (first > begin + firstStep)
			distance += WeatherGeometricAdvance(first - begin, firstStep, stepGrowthRate);
#		endif
#		ifdef WEATHER_CUMULUS_MARCH
		const bool traceCumulus = UseCumulusViewMarch(info);
		// Rays along the dilute inlet can spend kilometres in the mixing
		// layer. Set a spacing floor there, leaving the far lattice intact.
		// Keep the visible front on a common lattice in water and air.
		const float eyeHeight = (WeatherCloudAltitude(eye, weatherParameters.curvatureRadius) - weatherParameters.baseAltitude) *
		                            GAME_UNIT_TO_M -
		                        weatherParameters.baseOffsetsMeters.x;
		// Hold both spacings fixed through the cloud base. Even a small
		// change here moves distant samples by many metres as the eye rises.
		const float inletWeight = 1.0 - smoothstep(CumulusBaseAllowance, CumulusInletHeight, abs(eyeHeight));
		// Initial spacing, inlet spacing (metres) and growth (metres/km).
#			ifdef WEATHER_CUMULUS_FAST
#				ifdef WEATHER_NO_DIRECTIONAL_LIGHT
		const float3 cumulusStep = float3(32.0, 288.0, lerp(29.0, 34.0, inletWeight));
		const float dryStepLimit = 148.0 * GAME_UNITS_PER_METER;
#				else
		const float3 cumulusStep = float3(26.0, 205.0, lerp(22.0, 26.0, inletWeight));
		const float dryStepLimit = 172.0 * GAME_UNITS_PER_METER;
#				endif
		const float beamLimit = traceCumulus ? 0.044 : 0.012;
#			else
#				if defined(WEATHER_CUMULUS_QUALITY) && !defined(WEATHER_NO_DIRECTIONAL_LIGHT)
		// Group short intervals into larger parents so
		// the front can get several nodes while clear air gets one.
		// The parent sequence must be shared across the view. A projected
		// height along each ray would move every later point with elevation.
		const float grouping = CumulusParentScale * (1.0 + smoothstep(1150.0, 1800.0, eyeHeight));
		const float3 cumulusStep = float3(21.0 * grouping, 141.0 * CumulusParentScale, lerp(16.0, 15.0, inletWeight) * grouping);
#				elif defined(WEATHER_CUMULUS_QUALITY)
		const float grouping = 1.0;
		const float3 cumulusStep = float3(15.0, 121.0, lerp(11.0, 15.0, inletWeight));
#				else
		const float3 cumulusStep = float3(15.0, 15.0, 11.0);
#				endif
#				ifndef WEATHER_CUMULUS_QUALITY
		const float dryStepLimit = SunColumnSpacing * GAME_UNITS_PER_METER;
#				endif
		const float beamLimit = traceCumulus ? 0.034 : 0.012;
#			endif
		// The light volume can miss the entire remainder of a narrow cloud.
		// Keep integrating its native density after the last shadow lookup.
		const float storedTransmissionCutoff = traceCumulus ? CloudOpaqueTransmission : beamLimit;
		const float relativeHeight = max(0.0, abs(eyeHeight) - CumulusBaseAllowance) / CumulusInletHeight;
		const float inletSpacing = cumulusStep.y / (1.0 + relativeHeight * relativeHeight);
		const float cumInitialStep = cumulusStep.x * GAME_UNITS_PER_METER * info.marchStepScale;
		const float cumMinimumStep = max(cumulusStep.x, inletSpacing) * GAME_UNITS_PER_METER * info.marchStepScale;
		const float cumGrowthRate = cumulusStep.z * 0.001 * info.marchStepScale;
#			ifdef WEATHER_CUMULUS_REFINED
		// Start the far sequence at a fixed distance. Otherwise a small
		// change in inlet spacing can shift a distant ray by a whole step.
		const float farStart = CumulusRefineRange.x * GAME_UNITS_PER_METER;
		const float farGrowthRate = CumulusFarGrowth * info.marchStepScale * CumulusFarScale;
#				if defined(WEATHER_CUMULUS_QUALITY) && !defined(WEATHER_NO_DIRECTIONAL_LIGHT)
		const float farInitialStep = 21.0 * CumulusFarScale * GAME_UNITS_PER_METER * info.marchStepScale;
#				else
		const float farInitialStep = cumInitialStep;
#				endif
		// Grow to the inlet spacing using ray geometry alone. Selecting
		// a stride from one moisture sample would make every subsequent
		// interval follow its contours.
		const float growthStart = lerp(420.0, 376.0, inletWeight) * GAME_UNITS_PER_METER;
		const float localSpacing = lerp(CumulusLocalSpacing.x, CumulusLocalSpacing.y, inletWeight);
		const float localStride = min(cumMinimumStep, localSpacing * GAME_UNITS_PER_METER * info.marchStepScale * CumulusParentScale);
		const float localGrowth = CumulusLocalGrowth * info.marchStepScale * CumulusParentScale;
		const float localEnd = min(farStart, growthStart + (cumMinimumStep - localStride) / localGrowth);
#				ifdef WEATHER_CUMULUS_QUALITY
#					ifdef WEATHER_CUMULUS_RECEIVER
		const float stepFactor = clamp(sqrt(2.0 * info.marchStepScale), 0.5, 2.0);
		static const float VisibleFrontTransmission = 0.08;
		// Dither the initial boundary by roughly one fine step. Keep all
		// subsequent segments contiguous and sample their midpoints.
		const float phaseOffset = 0.145 * CumulusSampleOffset(CloudTracePixel(tracePixel), 0.18);
		float refineEnd = 0.0;
		float dryOverlap = 0.0;
#					else
		const float targetMetres = CumulusTargetMetres * clamp(sqrt(2.0 * info.marchStepScale), 0.5, 2.0);
		const float splitStart = targetMetres * GAME_UNITS_PER_METER;
#					endif
#				else
		// Keep the sample near the midpoint of the refined interval.
		// Wide per-pixel offsets break the continuity of thin cloud rims.
		const float sampleOffset = 0.22 * CumulusSampleOffset(CloudTracePixel(tracePixel));
#					ifndef WEATHER_NO_DIRECTIONAL_LIGHT
		const float crownLight = (1.0 - smoothstep(0.82, 0.94, sunCosine)) * smoothstep(0.12, 0.32, info.dirlightDir.z);
#					endif
#				endif
#				ifndef WEATHER_CUMULUS_RECEIVER
		float intervalEnd = 0.0, intervalWidth = 0.0, substep = 0.0;
#				endif
#			endif
#			ifndef WEATHER_CUMULUS_QUALITY
		float skippedBegin = 0.0;
		bool revisiting = false;
#			endif
		if (traceCumulus) {
			// Skip only whole intervals of the sequence used by the march.
			const float first = FirstWeatherColumnTile(eye, direction, begin, end, info);
			if (first >= end)
				continue;
#			ifdef WEATHER_CUMULUS_REFINED
			if (first >= farStart) {
				const float firstStep = farInitialStep + farStart * farGrowthRate;
				distance = max(begin, farStart + WeatherGeometricAdvance(first - farStart, firstStep, farGrowthRate));
			} else if (first < growthStart) {
				distance = max(begin, localStride * max(0.0, floor(first / localStride) - 1.0));
			} else if (first < localEnd) {
				distance = max(begin, growthStart + WeatherGeometricAdvance(first - growthStart, localStride, localGrowth));
			} else
#			endif
			{
#			ifdef WEATHER_CUMULUS_REFINED
				distance = localEnd;
#			endif
				const float transition = (cumMinimumStep - cumInitialStep) / cumGrowthRate;
				const float fixedSteps = ceil((transition - distance) / cumMinimumStep);
				distance += max(0.0, min(fixedSteps, floor((first - distance) / cumMinimumStep) - 1.0)) * cumMinimumStep;
				const float firstStep = cumInitialStep + distance * cumGrowthRate;
				if (distance >= transition && first > distance + firstStep)
					distance += WeatherGeometricAdvance(first - distance, firstStep, cumGrowthRate);
#			ifdef WEATHER_CUMULUS_REFINED
				distance = max(begin, distance);
#			endif
			}
			// The radial bounds also enclose the far side. Pad the reversed ray
			// against roundoff at the tile and shell boundaries.
			const float emptyTail = FirstWeatherColumnTile(eye + end * direction, -direction, 0.0, end - distance, info);
			end -= max(0.0, emptyTail - 2.0 * GAME_UNITS_PER_METER);
		}
#		elif defined(WEATHER_MIXED_SUN_MARCH)
		const float sampleOffset = MixedWeatherSampleOffset(CloudTracePixel(tracePixel));
#			ifdef WEATHER_MIXED_VIEW_GUIDED
		// The guided pass integrates the remaining water in its coarse tail.
		const float storedTransmissionCutoff = 0.012;
#			else
		const float storedTransmissionCutoff = CloudOpaqueTransmission;
#			endif
		const float beamLimit = 0.034;
#		elif defined(WEATHER_COLUMN_CACHE) || defined(WEATHER_MIXED_VIEW_GUIDED)
		const float storedTransmissionCutoff = 0.012;
		const float beamLimit = storedTransmissionCutoff;
#		else
		const float storedTransmissionCutoff = deck ? CloudOpaqueTransmission : CloudStoredTransmissionCutoff;
		const float beamLimit = CloudScatteringCutoff;
#		endif
#		if defined(WEATHER_VIEW_GUIDED)
		// Keep native samples near the viewer and at both shell intersections.
		const float nearRim = max(250.0 * GAME_UNITS_PER_METER, WeatherGuideDistance(WeatherGuideBin(begin) + WeatherGuideRim));
		const float farRim = WeatherGuideDistance(uint(max(int(WeatherGuideBin(min(end, info.rayMarchRange))) - int(WeatherGuideRim), 0)));
#		endif
		float cloudStepsLeft = 0.0;
#		ifndef WEATHER_NO_DIRECTIONAL_LIGHT
		const float firstBroad = broad * broadPhase;
		const float reducedBeamLimit = pow(beamLimit, reduced);
		const bool wantSolar = info.msStrength > 0.0 && info.msAlbedo > 0.0;
#			if defined(WEATHER_COLUMN_CACHE) || defined(WEATHER_MIXED_VIEW_GUIDED)
		// Broad solar scattering attenuates in reduced optical depth. Its view
		// integral includes the coarse tail down to the stored opacity limit.
		const float worldLightingDepth = -log(CloudOpaqueTransmission);
#			else
		const float worldLightingDepth = -log(storedTransmissionCutoff);
#			endif
#		endif
		[loop] while (distance < end && transmittance > storedTransmissionCutoff)
		{
			float stepBegin = distance;
			const float marchEnd = RegionalViewRange > info.rayMarchRange && distance < info.rayMarchRange ? min(end, info.rayMarchRange) : end;
			const float rawStep = stepScale * CloudViewStep(stepBegin, 0.0);
			const float distBoost = 1.0 + 0.45 * saturate(stepBegin * (GAME_UNIT_TO_M / 18000.0));
			const float opacityBoost = 1.0 + 1.5 * saturate(1.0 - 2.0 * transmittance);
			const float fineStep = rawStep * (0.76 * distBoost * opacityBoost);
#		if defined(WEATHER_MIXED_SUN_MARCH) && !defined(WEATHER_MIXED_VIEW_GUIDED)
			// Grow the dry search from shell entry. The first occupied probe
			// rewinds the entire interval before taking any lighting samples.
			const float searchWidth = min(272.0 * GAME_UNITS_PER_METER, 48.0 * GAME_UNITS_PER_METER + 0.07 * (stepBegin - begin));
			const float coarseStep = max(rawStep * 3.4, searchWidth);
#		elif defined(WEATHER_PROFILES_ONLY)
			// Keep the original shallow-cloud spacing. Higher up, the
			// kilometre-scale thermals and the ice sheet have wider edges.
			const float altitude = WeatherCloudAltitude(eye + direction * stepBegin, weatherParameters.curvatureRadius);
			const float z = (altitude - info.weatherBaseTopAltitude) * GAME_UNIT_TO_M;
			const float deep = smoothstep(-4900.0, -3580.0, z);
			const float ice = smoothstep(-3100.0, -400.0, z);
			const float coarseStep = max(rawStep * 3.4, deep * lerp(226.0, 302.0, ice) * GAME_UNITS_PER_METER);
#		else
			const float coarseStep = rawStep * 3.4;
#		endif
			bool searching = cloudStepsLeft <= 0.0;
			// Resolve thin strands while the pixel still resolves the fine noise band.
			const float footprint = stepBegin * weatherParameters.detailTexelsPerUnit;
			const float wispWeight = columnDetail * (1.0 - smoothstep(0.5, 2.0, footprint)) * smoothstep(0.08, 0.45, transmittance);
			float spacing = lerp(1.0, clamp((3.0 * GAME_UNITS_PER_METER) / fineStep, minWispSpacing, 1.0), wispWeight);
			float integrationStep = fineStep * spacing;
#		ifdef WEATHER_PROFILES_ONLY
			const float floorStep = deep * lerp(96.0, 165.0, ice) * info.marchStepScale * opacityBoost * GAME_UNITS_PER_METER;
			integrationStep = max(integrationStep, floorStep);
#		elif defined(WEATHER_MIXED_SUN_MARCH)
			integrationStep = MixedWeatherViewStep(eye + direction * stepBegin, stepBegin, integrationStep, opacityBoost, cloudStepsLeft, direction.z, weatherParameters, info);
#		endif
#		if defined(WEATHER_CUMULUS_MARCH) && !defined(WEATHER_CUMULUS_RECEIVER)
			if (traceCumulus) {
				searching = false;
#			ifdef WEATHER_CUMULUS_REFINED
				if (stepBegin >= intervalEnd) {
					const bool farInterval = stepBegin >= farStart;
					const bool localInterval = stepBegin < localEnd;
					intervalWidth = localInterval ? CumulusLocalStep(stepBegin, localStride, growthStart, localGrowth) :
					                farInterval   ? farInitialStep + stepBegin * farGrowthRate :
					                                max(cumMinimumStep, cumInitialStep + stepBegin * cumGrowthRate);
					const float limit = stepBegin < growthStart ? growthStart :
					                    localInterval           ? localEnd :
					                    farInterval             ? marchEnd :
					                                              farStart;
					// Gradually widen the last tenth of the view integral. Still
					// integrate native density to the original opacity cutoff.
					if (!farInterval)
						intervalWidth *= 1.0 + 1.5 * saturate(1.0 - transmittance / CumulusTailTransmission);
					intervalEnd = min(stepBegin + intervalWidth, min(limit, marchEnd));
					substep = intervalWidth;
#				ifdef WEATHER_CUMULUS_QUALITY
					const float width = intervalEnd - stepBegin;
					[branch] if (width > splitStart && transmittance > CumulusSplitTransmission)
					{
						const float3 midpoint = eye + direction * (stepBegin + 0.5 * width);
						substep = CumulusIntervalStep(midpoint, width, stepBegin, transmittance,
							farInterval ? 1.0 : grouping, targetMetres, abs(direction.z), weatherParameters);
						if (substep <= 0.0) {
							distance = intervalEnd;
							continue;
						}
					}
#				else
#					ifndef WEATHER_NO_DIRECTIONAL_LIGHT
					// Refine within the original interval. Changing the inlet stride
					// itself would move every later sample as the view tilts.
					const float spacing = localInterval ? intervalWidth * GAME_UNIT_TO_M / info.marchStepScale : inletSpacing;
					[branch] if (crownLight > 0.0 && spacing > CumulusCrownSpacing && stepBegin < CumulusNearLimit && transmittance > CumulusNearTransmission)
					{
						const float3 midpoint = eye + direction * (stepBegin + 0.5 * intervalWidth);
						const float refine = CumulusNearRefinement(midpoint, stepBegin, transmittance, crownLight, info.dirlightDir, weatherParameters);
						// Compensate only for the inlet spacing floor. Interpolate
						// the sample count continuously and clip the last substep.
						const float count = spacing / CumulusCrownSpacing;
						substep = intervalWidth / lerp(1.0, count, refine);
						// A dry lookahead is only valid for a single midpoint. Rewind
						// before entering a split interval, even if its centre is dry.
						if (skippedBegin > 0.0 && substep < intervalWidth) {
							distance = skippedBegin;
							intervalEnd = 0.0;
							skippedBegin = 0.0;
							revisiting = true;
							continue;
						}
					}
#					endif
					[branch] if (farInterval && intervalWidth > CumulusRimStep)
					{
						const float3 midpoint = eye + direction * (0.5 * (stepBegin + intervalEnd));
						substep = CumulusIntervalStep(midpoint, intervalWidth, CumulusViewRefinement(stepBegin), weatherParameters);
						if (substep <= 0.0) {
							distance = intervalEnd;
							skippedBegin = 0.0;
							revisiting = false;
							continue;
						}
					}
#				endif
				}
#				ifdef WEATHER_CUMULUS_QUALITY
				// Absorb the residual of repeated fp32 position additions.
				const float remaining = intervalEnd - stepBegin;
				integrationStep = remaining <= substep + 1.0 ? remaining : substep;
#				else
				integrationStep = min(substep, intervalEnd - stepBegin);
#				endif
#			else
				integrationStep = max(cumMinimumStep, cumInitialStep + stepBegin * cumGrowthRate);
#			endif
			}
#		endif
#		ifdef WEATHER_CUMULUS_RECEIVER
			CumulusReceiver receiver = (CumulusReceiver)0;
			const float cutoff = wantSolar ? max(9.21, 5.52 / (reduced * transportRatio)) : 9.21;
			[loop] for (uint node = 0u; node < CumulusReceiverNodes && distance < marchEnd && transmittance > storedTransmissionCutoff; ++node)
			{
				stepBegin = distance;
				const float metres = stepBegin * GAME_UNIT_TO_M;
				const float altitude = WeatherCloudAltitude(eye + stepBegin * direction, weatherParameters.curvatureRadius);
				const float z = (altitude - weatherParameters.baseAltitude) * GAME_UNIT_TO_M - weatherParameters.baseOffsetsMeters.x;
				const float inlet = 1.0 - smoothstep(150.0, 500.0, z);
				// Keep the erosion footprint independent of wet/dry decisions.
				const float filterWidth = 0.25 * max(cumMinimumStep, cumInitialStep + stepBegin * cumGrowthRate) / CumulusParentScale;
				const float scale = stepFactor * GAME_UNITS_PER_METER;
				const float detail = lerp(1.0, 2.55, inlet) * (1.0 + 0.5 * smoothstep(1800.0, 6000.0, metres));
				const float fine = scale * detail * (4.8 + min(0.0011 * metres, 14.0));
				const float coarse = scale * (1.0 + inlet) * (26.0 + min(0.009 * metres, 130.0));
				// Only resolve the visible front. Once the beam is mostly
				// absorbed, use the same stride as the dry search.
				const bool refining = stepBegin < refineEnd && transmittance > VisibleFrontTransmission;
				const float tail = 1.0 + 3.0 * saturate(1.0 - transmittance / 0.38);
				const float stride = refining ? min(coarse, fine * tail) : coarse;
				const float curStep = min(marchEnd - stepBegin, stride * (stepBegin == begin ? 0.5 + phaseOffset : 1.0));
				const float t = stepBegin + 0.5 * curStep;
				WeatherViewSample sample;
				const float density = SampleWeatherStratum(eye + direction * t, t, filterWidth, layer, info,
					weatherParameters, false, false, cutoff, diskWeight, sunCosine, deck, sample);
				// A search midpoint can be just behind the lit surface. Retest
				// the dry half-step before it, without integrating the probe.
				// Never rewind an interval that has already scattered light.
				if (transmittance > VisibleFrontTransmission && (density > 0.0 || sample.weather.edge.x > -0.09)) {
					refineEnd = max(refineEnd, stepBegin + curStep + 6.0 * GAME_UNITS_PER_METER);
					if (!refining && curStep > 1.1 * fine) {
						distance = stepBegin - dryOverlap;
						dryOverlap = 0.0;
						continue;
					}
				}
				dryOverlap = density <= 0.0 ? 0.5 * curStep : 0.0;
#		else
			float stride = searching ? coarseStep : integrationStep;
			if (deck) {
				// Limit the vertical advance through the cap, including dry
				// probes. The distance limit also handles tangent rays.
				const float scale = UsePerformanceCloudSteps != 0u ? 1.7 : 1.0;
				const float stepM = min(34.0 / max(abs(direction.z), 0.10), 32.0 + stepBegin * (0.006 * GAME_UNIT_TO_M));
				stride = scale * info.marchStepScale * stepM * opacityBoost * GAME_UNITS_PER_METER * (searching ? 2.0 : 1.0);
			}
			const float curStep = min(marchEnd - stepBegin, stride);
			// Inside the cumulus span, guide bins come from tile-center rays.
			// Skipping their gaps drops neighboring wisps and restarts quadrature
			// at tile-specific depths. March those gaps with the ray's own dry steps.
#			if defined(WEATHER_VIEW_GUIDED)
			if (stepBegin >= nearRim && stepBegin + curStep < farRim &&
#				ifdef WEATHER_CUMULUS_MARCH
				!traceCumulus &&
#				endif
#				ifdef WEATHER_MIXED_VIEW_GUIDED
				allowGuide &&
#				endif
				WeatherGuideClear(tracePixel, stepBegin, stepBegin + curStep, guide)) {
				distance = min(marchEnd, max(stepBegin + 1.0, min(guide.clearEnd, farRim)));
				cloudStepsLeft = 0.0;
				continue;
			}
#			endif
			// Offset only the evaluation point, keeping clipped intervals fully covered.
#			if defined(WEATHER_CUMULUS_MARCH) && defined(WEATHER_CUMULUS_QUALITY)
			// Integrate each segment at its own centroid, including the short tail.
			const float offset = 0.0;
#			elif defined(WEATHER_CUMULUS_REFINED)
			const float offset = sampleOffset * lerp(1.0, 0.52, smoothstep(720.0, 3200.0, stepBegin * GAME_UNIT_TO_M));
#			elif defined(WEATHER_MIXED_SUN_MARCH)
			// A dry probe only decides whether to rewind. Keep its coverage
			// coherent and decorrelate the density integral after the rewind.
			const float offset = searching ? 0.0 : sampleOffset;
#			else
			// Probe the second of the two covered midpoints. On a hit we
			// rewind both intervals, keeping the first wet edge in the sum.
			const float offset = deck && searching ? 0.25 : 0.0;
#			endif
			const float t = stepBegin + (0.5 + offset) * curStep;
			WeatherViewSample sample;
#			ifndef WEATHER_NO_DIRECTIONAL_LIGHT
			// Keep resolving the solar path until the transport lobe is dark.
			const float cutoff = wantSolar ? max(9.21, 5.52 / (reduced * transportRatio)) : 9.21;
			bool columnLit = !searching && transmittance > beamLimit;
#				if defined(WEATHER_CUMULUS_MARCH) && !defined(WEATHER_CUMULUS_QUALITY)
			// A probe beyond an omitted interval can only reject or rewind.
			columnLit = columnLit && skippedBegin == 0.0;
#				endif
			const float columnDisk = diskWeight;
#			else
			const float cutoff = 0.0, columnDisk = 0.0, sunCosine = 0.0;
			const bool columnLit = false;
#			endif
			// Keep the erosion footprint independent of a clipped last step.
#			if defined(WEATHER_CUMULUS_MARCH) && defined(WEATHER_CUMULUS_FAST)
			const float nearWidth = stepBegin < farStart ? min(cumMinimumStep, substep) : cumMinimumStep;
			const float baseWidth = stepBegin < localEnd ? intervalWidth : cumMinimumStep;
			const float filterWidth = lerp(0.15 * lerp(baseWidth, nearWidth, 0.48), 0.10 * intervalWidth, CumulusViewRefinement(t));
#			elif defined(WEATHER_CUMULUS_MARCH) && defined(WEATHER_CUMULUS_QUALITY)
			const float filterWidth = 0.20 * intervalWidth;
#			elif defined(WEATHER_MIXED_SUN_MARCH)
			// Resolve the displaced surface across the staggered rays. A
			// footprint spanning the full inlet stride erases narrow billows.
			const float filterWidth = min(14.0 * GAME_UNITS_PER_METER * opacityBoost, 0.155 * curStep);
#			else
			const float filterWidth = 0.20 * curStep;
#			endif
			const float density = SampleWeatherStratum(eye + direction * t, t, filterWidth, layer, info, weatherParameters,
				searching, columnLit, cutoff, columnDisk, sunCosine, deck, sample);
#			if defined(WEATHER_CUMULUS_MARCH) && !defined(WEATHER_CUMULUS_QUALITY)
			if (traceCumulus) {
				// Probe every other interval only in dry air. At the first rim,
				// revisit the omitted interval before accumulating any light.
				const bool dry = density <= 0.0 && sample.weather.edge.x <= -1.0;
				if (skippedBegin > 0.0 && !dry) {
#				ifdef WEATHER_CUMULUS_REFINED
					intervalEnd = 0.0;
#				endif
					distance = skippedBegin;
					skippedBegin = 0.0;
					revisiting = true;
					continue;
				}
				skippedBegin = 0.0;
				const float next = stepBegin + curStep;
				float nextWidth = max(cumMinimumStep, cumInitialStep + next * cumGrowthRate);
#				ifdef WEATHER_CUMULUS_REFINED
				if (next < localEnd)
					nextWidth = CumulusLocalStep(next, localStride, growthStart, localGrowth);
#				endif
				const float afterNext = next + nextWidth;
				// At long strides even a whole crown can fit between two probes.
				bool canSkip = curStep < dryStepLimit && afterNext < marchEnd;
#				ifdef WEATHER_CUMULUS_REFINED
				// A dry substep cannot exclude a rim in the next full interval.
				const float skipLimit = stepBegin < growthStart ? growthStart : stepBegin < localEnd ? localEnd :
				                                                                                       farStart;
				canSkip = canSkip && transmittance >= CumulusTailTransmission && afterNext < skipLimit && next >= intervalEnd && substep >= intervalWidth;
#				endif
				if (dry && !revisiting && canSkip) {
					skippedBegin = next;
					distance = afterNext;
					continue;
				}
				revisiting = false;
			}
#			endif
			if (searching) {
				if (density > 0.0) {
					cloudStepsLeft = 6.0;
					distance = stepBegin;
					continue;
				}
				distance = stepBegin + curStep;
				continue;
			}
#		endif
				distance = stepBegin + curStep;
				if (density <= 0.0) {
					cloudStepsLeft -= spacing;
					continue;
				}
				cloudStepsLeft = 6.0;
				const float3 pos = eye + direction * t;
				const float tau = density * (info.viewExtinction * curStep * GAME_UNIT_TO_M);
				const float transmission = exp(-tau);
				const float opacity = CloudOpacity(tau);
				const float weight = transmittance * opacity;
				if (stepBegin < sheetDistance) {
					const float frontFraction = (sheetDistance - stepBegin) / curStep;
					foregroundOpacity += frontFraction >= 1.0 ? weight : transmittance * CloudOpacity(tau * frontFraction);
				}
				const float height = sample.height;
				airOcclusion += weight * float2(t, 1.0);
				result.weatherSpan = float2(min(result.weatherSpan.x, t), t);
				weightSum += weight;
				depthSum += weight * t;
				heightSum += weight * height;
#		ifndef WEATHER_NO_DIRECTIONAL_LIGHT
				float reducedWeight = 0.0;
				float reducedTrans = 0.0;
				[branch] if (wantSolar)
				{
					reducedTrans = exp(-reduced * waterViewDepth);
					reducedWeight = reducedTrans * CloudOpacity(reduced * tau);
					// Clip transported light at its optical-depth budget. Giving the
					// last stratum its full weight exposes the march steps as bands.
					const float worldWeight = min(reducedWeight, max(0.0, reducedTrans - exp(-reduced * worldLightingDepth)));
					AccumulateWeatherCollisions(t, worldWeight, solarMass, solarMoments);
#			ifdef WEATHER_CUMULUS_RECEIVER
					receiver.transportMoment += worldWeight * float2(t, 1.0);
#			endif
#			ifdef WEATHER_MIXED_SUN_MARCH
					columnMass += worldWeight * (sample.weather.columnExtinction / density);
#			endif
				}
#		endif
				if (transmittance <= beamLimit) {
#		ifndef WEATHER_NO_DIRECTIONAL_LIGHT
					waterViewDepth += tau;
#		endif
					transmittance *= transmission;
					continue;
				}
#		ifdef WEATHER_CUMULUS_RECEIVER
				AccumulateWeatherLightning(result.lightning, direction, pos, info.bottomZ, t, height, sample.profile, weight, transmission);
				// A clipped last segment contributes only the remaining opacity.
				// Keep direct and reduced light weights separate across the group.
				const float directWeight = WeatherDirectScatterWeight(density, tau, opacity);
				const float visible = min(weight, max(0.0, transmittance - beamLimit));
				receiver.weight += visible;
				receiver.distanceMoment += visible * t;
				receiver.densityMoment += visible * density;
				receiver.direct += visible * directWeight;
				firstWater = min(firstWater, t);
				lastWater = t;
				directChord.x += tau * directWeight;
				if (wantSolar) {
					receiver.reduced += min(reducedWeight, max(0.0, reducedTrans - reducedBeamLimit));
					receiver.opticalMoment += visible * (waterViewDepth + tau * WeatherAbsorptionCentroid(tau, transmission, max(opacity, 1e-20)));
				}
				waterViewDepth += tau;
				transmittance *= transmission;
			}
			// A faint third layer can move both global quadrature nodes into
			// clear air. Resolve the high-contrast solar field within this
			// group, including the reduced-scattering tail past the beam cutoff.
			[branch] if (receiver.transportMoment.y > 0.0)
			{
				const float depth = receiver.transportMoment.x / receiver.transportMoment.y;
				const float3 incident = SampleTransportedSunlight(eye + direction * depth, weatherDisk);
				solarIntegral += receiver.transportMoment.y * incident;
				solarDepthMoment += receiver.transportMoment.x * Color::RGBToLuminance(incident);
			}
			if (receiver.weight <= 0.0)
				continue;
			const float beamWeight = receiver.weight;
			// Evaluate the shadow once at the visible scattering centroid.
			// No shadow state persists into the next group or across pixels.
			const float t = receiver.distanceMoment / beamWeight;
			const float density = receiver.densityMoment / beamWeight;
			const float3 pos = eye + direction * t;
			float coverage;
			const float sunDepth = WeatherCumulusSunDepth(pos, t, sunCosine, density, cutoff, info, layer, weatherParameters, coverage);
			const float2 sun = WeatherSolarResponse(sunDepth, info);
			float stepScalar = receiver.direct * phase * sun.x;
			directChord.y += stepScalar;
#		elif !defined(WEATHER_NO_DIRECTIONAL_LIGHT)
#			if defined(WEATHER_CUMULUS_FAST) || defined(WEATHER_CUMULUS_QUALITY) || defined(WEATHER_MIXED_SUN_MARCH)
			const float2 sun = sample.columnSun;
#			else
			float2 sun = 0.0;
			[branch] if (sample.columnWeight < 1.0)
			{
				[branch] if (transmittance <= 0.18)
				{
					const float3 uvw = WeatherSunUVW(pos, WeatherLightGrid);
					const float tail = WeatherSunInsideGrid(uvw) ? WeatherDecodeSunColumn(TexWeatherDirectLight.SampleLevel(TransmittanceSampler, uvw, 0u).r) : 0.0;
					sun = WeatherSolarResponse(tail * info.sunExtinction, info);
				}
				else sun = WeatherCloudSunlightLean(pos, diskMinMid, diskRadius, diskWeight, grazing, sample.weather, info, layer, weatherParameters);
				[branch] if (grazing > 0.0 && sun.y > 0.004)
				{
					const float blockerDepth = WeatherSolarBlockerDepth(pos, info);
					const float2 nearby = WeatherSolarResponse(blockerDepth, info);
					sun = lerp(sun, min(sun, nearby), grazing);
				}
			}
			if (sample.columnWeight > 0.0)
				sun = lerp(sun, sample.columnSun, sample.columnWeight);
#			endif
			const float directWeight = WeatherDirectScatterWeight(density, tau, opacity);
			// Stop both beam integrals inside the last stratum. The full
			// interval still contributes to occlusion and transported light.
			const float beamWeight = min(weight, max(0.0, transmittance - beamLimit));
			float stepScalar = beamWeight * directWeight * phase * sun.x;
#			if defined(WEATHER_CUMULUS_QUALITY) || defined(WEATHER_MIXED_SUN_MARCH)
			firstWater = min(firstWater, t);
			lastWater = t;
			directChord += float2(tau * directWeight, stepScalar);
#			endif
			[branch] if (directRefinement > 0.0 && transmittance > WeatherDirectMinTransmission)
			{
				// A march step spanning the split has a different absorption
				// centroid on each side. Clip it in camera optical depth.
				const float after = transmittance * transmission;
				const float2 startTr = float2(transmittance, min(transmittance, WeatherDirectSplitTransmission));
				const float2 endTr = max(after, float2(WeatherDirectSplitTransmission, WeatherDirectMinTransmission));
				const float2 opacityTr = max(startTr - endTr, 0.0);
				const float2 cut = clamp(-log(float2(WeatherDirectSplitTransmission, WeatherDirectMinTransmission)) -
											 waterViewDepth,
					0.0, tau);
				const float2 offset = float2(0.0, cut.x);
				const float2 depth = cut - offset;
				const float2 localOpacity = opacityTr / startTr;
				const float2 absorption = float2(
					WeatherAbsorptionCentroid(depth.x, endTr.x / startTr.x, localOpacity.x),
					WeatherAbsorptionCentroid(depth.y, endTr.y / startTr.y, localOpacity.y));
				const float scale = curStep * GAME_UNIT_TO_M / max(tau, 1e-9);
				const float2 width = scale * depth;
				const float2 start = stepBegin * GAME_UNIT_TO_M + scale * offset;
				const float2 centre = start + width * absorption;
				AccumulateWeatherDirectVisibility(directFront, directWeight * opacityTr.x, centre.x, start.x, width.x, sun.x, density);
				AccumulateWeatherDirectVisibility(directBack, directWeight * opacityTr.y, centre.y, start.y, width.y, sun.x, density);
			}
#		endif
#		ifndef WEATHER_NO_DIRECTIONAL_LIGHT
			[branch] if (wantSolar)
			{
#			ifdef WEATHER_CUMULUS_RECEIVER
				const float msDist = -log(max(sun.x, 1e-30)) + receiver.opticalMoment / beamWeight;
				const float reducedBeamWeight = receiver.reduced;
#			else
				const float msDist = -log(max(sun.x, 1e-30)) + waterViewDepth + tau * WeatherAbsorptionCentroid(tau, transmission, max(opacity, 1e-20));
#			endif
				const float narrow = WeatherNarrowPhase.SampleLevel(TransmittanceSampler, float2(diskAngle, (0.5 + min(80.0, msDist)) / 81.0), 0);
				const float nativeBeam = beamWeight * info.msStrength * sun.x;
#			ifndef WEATHER_CUMULUS_RECEIVER
				const float reducedBeamWeight = min(reducedWeight, max(0.0, reducedTrans - reducedBeamLimit));
#			endif
				const float reducedBeam = reducedBeamWeight * (info.msStrength / reduced) * sun.y;
				earlyBroadScatter += max(0.0, reducedBeam - nativeBeam) * firstBroad;
				// Integrate the return at each illuminated receiver. Subtract
				// the early orders already included in the resolved beam.
				const float transport = pow(max(sun.y, 1e-30), transportRatio);
				const float loss = WeatherDiffuseFluxLoss(pos, density, transport, info.sunExtinction * reduced * transportRatio, fluxGridWeight, info);
				float diffuse = transport - (2.0 / 3.0) * sun.y + 0.6 * reflection * loss;
#			ifdef WEATHER_MIXED_SUN_MARCH
				// At grazing incidence a single density sample gives a sharp
				// contour to the reflected flux. Give the resolved, reduced
				// beam more of that return while the flux grid fades out.
				const float grazingReturn = sun.y + 0.2 * loss + 0.1 * transport;
				diffuse = lerp(diffuse, grazingReturn, 0.4 * reflection * (1.0 - fluxGridWeight));
#			endif
				const float returnWeight = deck ? reducedBeamWeight * sun.y : beamWeight * diffuse / max(1.0 - beamLimit, 1e-5);
				diffuseBeam += returnWeight * float2(t, 1.0);
				stepScalar -= nativeBeam * firstBroad;
				stepScalar += reducedBeam * (firstBroad + narrow);
			}
			localScatterAccum += max(stepScalar, 0.0) * float2(t, 1.0);
#		endif
#		ifndef WEATHER_CUMULUS_RECEIVER
#			ifndef WEATHER_NO_DIRECTIONAL_LIGHT
			waterViewDepth += tau;
#			endif
			AccumulateWeatherLightning(result.lightning, direction, pos, info.bottomZ, t, height, sample.profile, weight, transmission);
			transmittance *= transmission;
#		endif
		}
#		if (defined(WEATHER_COLUMN_CACHE) || defined(WEATHER_MIXED_VIEW_GUIDED)) && !defined(WEATHER_CUMULUS_FAST) && !defined(WEATHER_CUMULUS_QUALITY)
		// Continue the view and diffuse solar integrals with the wider density footprint.
		[branch] if (distance < end && transmittance <= storedTransmissionCutoff)
		{
			[loop] for (uint i = 0u; i < 128u && distance < end && transmittance > CloudOpaqueTransmission; ++i)
			{
				const float tailEnd = RegionalViewRange > info.rayMarchRange && distance < info.rayMarchRange ? min(end, info.rayMarchRange) : end;
				const float width = min(tailEnd - distance, max(60.0 * GAME_UNITS_PER_METER, 3.5 * stepScale * CloudViewStep(distance, 0.0)));
#			if defined(WEATHER_VIEW_GUIDED)
				if (distance >= nearRim && distance + width < farRim &&
#				ifdef WEATHER_CUMULUS_MARCH
					!traceCumulus &&
#				endif
#				ifdef WEATHER_MIXED_VIEW_GUIDED
					allowGuide &&
#				endif
					WeatherGuideClear(tracePixel, distance, distance + width, guide)) {
					distance = min(tailEnd, max(distance + 1.0, min(guide.clearEnd, farRim)));
					continue;
				}
#			endif
				const float tailDistance = distance + 0.5 * width;
				const float3 site = eye + direction * tailDistance;
				const float3 uvw = WeatherSunUVW(site, WeatherLightGrid);
				float extinction;
				[branch] if (WeatherSunInsideGrid(uvw))
					extinction = TexWeatherDirectLight.SampleLevel(TransmittanceSampler, uvw, 0u).g;
				else extinction = SampleWeatherSolarColumnExtinction(site, layer, weatherParameters);
				if (extinction > 0.0) {
					const float depth = extinction * (info.viewExtinction * width * GAME_UNIT_TO_M);
					const float tailTransmission = transmittance * exp(-depth);
#			ifndef WEATHER_NO_DIRECTIONAL_LIGHT
					if (wantSolar && waterViewDepth < worldLightingDepth) {
						const float interval = min(depth, worldLightingDepth - waterViewDepth);
						const float tau = reduced * interval;
						const float through = exp(-tau);
						const float opacity = CloudOpacity(tau);
						const float weight = exp(-reduced * waterViewDepth) * opacity;
						const float centre = distance + width * (interval / max(depth, 1e-20)) * WeatherAbsorptionCentroid(tau, through, max(opacity, 1e-20));
						AccumulateWeatherCollisions(centre, weight, solarMass, solarMoments);
					}
					waterViewDepth += depth;
#			endif
					if (distance < sheetDistance) {
						const float frontFraction = (sheetDistance - distance) / width;
						foregroundOpacity += frontFraction >= 1.0 ? transmittance - tailTransmission : transmittance * CloudOpacity(depth * frontFraction);
					}
					airOcclusion += (transmittance - tailTransmission) * float2(tailDistance, 1.0);
					result.weatherSpan.y = tailDistance;
					transmittance = tailTransmission;
				}
				distance += width;
			}
		}
#		endif
		ambientTransmittance = transmittance;
#	else
		float distance = begin;
#		ifndef CLOUD_REFLECTION
		float2 stormPiece = 0.0;
		float2 voxelPiece = 0.0;
#			if defined(CLOUD_STORM_VIEW) && defined(VOLCANIC_STORMS_ONLY)
		// Only shift the first boundary. Later intervals stay contiguous,
		// including on rays that revisit the dry side of a front.
		const float initialPhase = 0.72 + 0.5 * (Random::InterleavedGradientNoise(float2(tracePixel)) - 0.5);
		float skippedBegin = -1.0;
		float refineUntil = 0.0;
#			endif
#			ifdef CLOUD_STORM_VIEW
		// Bound the residual HDR weather radiance, including the forward
		// scattering halo outside the disc. The disc itself is added later.
		const float3 background = TexVolLowLum[tracePixel].rgb;
		const float peak = max(background.r, max(background.g, background.b));
		const float transmissionLimit = CloudSolarReconstructionRay(direction, info) ? CloudStoredTransmissionCutoff :
		                                                                               max(CloudStoredTransmissionCutoff, CloudScatteringCutoff / max(1.0, peak));
		[loop] while (distance < end && transmittance > transmissionLimit)
#			else
		[loop] while (distance < end && CloudViewHasSignal(transmittance, ambientEnabled ? ambientTransmittance : 0.0))
#			endif
#		endif
		{
#		ifdef CLOUD_REFLECTION
			// A stratum represents its complete finite interval. Use the same
			// extinction and material blend as the view, with footprint-filtered
			// noise and the coarse voxel field supplied by CLOUD_VOXEL_COARSE.
			const float step = end - distance;
			const float sampleDistance = distance + 0.5 * step;
			const float3 pos = eye + direction * sampleDistance;
			const float viewDistance = sampleDistance * GAME_UNIT_TO_M;
			const float minimumMip = min(log2(max(viewDistance * angularFootprint * noiseTexelsPerMeter, 1.0)), maximumNoiseMip);
			CloudDensityContext densityContext;
			const float extinction = SampleCloudViewAndLight(pos, layer, viewDistance, minimumMip,
				transmittance > CloudScatteringCutoff, true, uint2(~0u, ~0u), minimumMip, localLightDepth, densityContext);
			distance = end;
#		else
			if (voxelRay && distance >= voxelPiece.y)
				voxelPiece = CloudVoxelInterval(eye, direction, distance, true);
			if (stormRay && !CloudIntervalContains(weatherSegments, distance)) {
				if (distance >= stormPiece.y)
					stormPiece = CloudStormNextInterval(eye, direction, distance);
				if (!(distance >= stormPiece.x && distance < stormPiece.y) && !(distance >= voxelPiece.x && distance < voxelPiece.y)) {
					float next = end;
					if (weatherSegments.nearSegment.y > weatherSegments.nearSegment.x && weatherSegments.nearSegment.x > distance)
						next = min(next, weatherSegments.nearSegment.x);
					if (weatherSegments.farSegment.y > weatherSegments.farSegment.x && weatherSegments.farSegment.x > distance)
						next = min(next, weatherSegments.farSegment.x);
					if (stormPiece.x > distance)
						next = min(next, stormPiece.x);
#			ifdef CLOUD_VOXELS
					if (voxelPiece.x > distance)
						next = min(next, voxelPiece.x);
#			endif
					distance = next;
					if (distance >= end)
						break;
				}
			}

			const float marchEnd = RegionalViewRange > info.rayMarchRange && distance < info.rayMarchRange ? min(end, info.rayMarchRange) : end;
			const bool localStep = stormRay && distance >= stormInterval.x && distance < stormInterval.y;
#			ifdef CLOUD_STORM_VIEW
			// Only transmission is needed on the way to the first local
			// volume. Resolve the front at or below the 8 m PT probe step.
			// Widen the step only after most of the beam is absorbed.
#				ifdef VOLCANIC_STORMS_ONLY
			const float localMetres = 8.0 + 32.0 * saturate(1.0 - transmittance / 0.36);
			float step = (localStep ? localMetres : 24.0) * GAME_UNITS_PER_METER;
			if (distance == begin)
				step *= initialPhase;
#				else
			float step = localStep ? min(CloudViewStep(distance, angularFootprint), 8.0 * GAME_UNITS_PER_METER) :
			                         24.0 * GAME_UNITS_PER_METER;
#				endif
#			else
			const bool useWeatherStep = UsePerformanceCloudSteps != 0u && !localStep && !voxelRay;
			float step = CloudViewStep(distance, angularFootprint);
			if (useWeatherStep) {
				const float altitude = WeatherCloudAltitude(eye + direction * distance, info.cloudCurvatureRadius);
				step = WeatherViewStep(distance, end - begin, altitude, info);
			}
#			endif

			// A long weather step must not jump across a thin wall cloud or vent.
			if (stormRay && distance < stormInterval.x)
				step = min(step, stormInterval.x - distance);
			step = min(step, marchEnd - distance);
#			ifdef CLOUD_VOXELS
			const bool inVoxel = distance >= voxelPiece.x && distance < voxelPiece.y;
			uint2 occupiedVoxels = 0u;
			const bool ndfOccupied = CloudIntervalContains(weatherSegments, distance) || (distance >= stormPiece.x && distance < stormPiece.y);
			if (inVoxel) {
				const float voxelStep = CloudVoxelStep(eye + direction * distance, distance, angularFootprint, occupiedVoxels);
				step = min(ndfOccupied ? min(step, voxelStep) : voxelStep, min(marchEnd, voxelPiece.y) - distance);
				// A positive voxel SDF says nothing about weather or storm density.
				// End an empty-space jump before entering either of those media.
				if (!ndfOccupied) {
					if (weatherSegments.nearSegment.y > weatherSegments.nearSegment.x && weatherSegments.nearSegment.x > distance)
						step = min(step, weatherSegments.nearSegment.x - distance);
					if (weatherSegments.farSegment.y > weatherSegments.farSegment.x && weatherSegments.farSegment.x > distance)
						step = min(step, weatherSegments.farSegment.x - distance);
					if (stormPiece.x > distance)
						step = min(step, stormPiece.x - distance);
				}
			} else if (voxelPiece.x > distance)
				step = min(step, voxelPiece.x - distance);
#			endif
			const float sampleDistance = distance + 0.5 * step;
			const float3 pos = eye + direction * sampleDistance;
			CloudDensityContext densityContext = (CloudDensityContext)0;
			const float viewDistance = distance * GAME_UNIT_TO_M;
			const float minimumMip = min(log2(max(viewDistance * angularFootprint * noiseTexelsPerMeter, 1.0)), maximumNoiseMip);
#			ifndef CLOUD_VOXELS
			const bool ndfOccupied = true;
			const uint2 occupiedVoxels = 0u;
#			endif
			bool resolveLight = transmittance > CloudScatteringCutoff;
#			if defined(CLOUD_STORM_VIEW) && defined(VOLCANIC_STORMS_ONLY)
			resolveLight = resolveLight && skippedBegin < 0.0;
#			endif
			const float extinction = SampleCloudViewAndLight(pos, layer, viewDistance, minimumMip,
				resolveLight, ndfOccupied, occupiedVoxels, 0.0, localLightDepth, densityContext);
#			if defined(CLOUD_STORM_VIEW) && defined(VOLCANIC_STORMS_ONLY)
			// Search clear gaps with the signed ash margin. A probe which
			// finds a front is discarded and revisited at normal spacing.
			const bool nearFront = extinction > 0.0 || (densityContext.ashFront.z > 0.0 && densityContext.ashFront.x > -0.9);
			if (skippedBegin >= 0.0 && nearFront) {
				refineUntil = distance + step;
				distance = skippedBegin;
				skippedBegin = -1.0;
				continue;
			}
			distance += step;
			skippedBegin = -1.0;
			if (localStep && !nearFront && distance >= refineUntil) {
				// Leave a final probe before crossing the end of this piece.
				const float limit = stormPiece.y > distance ? min(stormPiece.y, marchEnd) : marchEnd;
				const float advance = min(48.0 * GAME_UNITS_PER_METER, limit - distance - step);
				if (advance >= step) {
					skippedBegin = distance;
					distance += advance;
				}
			}
#			elif defined(CLOUD_STORM_VIEW)
			distance += step;
#			else
			// Never double a wet step or cross a local entry with a dry jump.
			const bool dry = extinction <= 0.0 && densityContext.ndf.dimension_profile <= 0.05;
			const bool canSkip = !useWeatherStep && !voxelRay && (!stormRay || distance >= stormInterval.x);
			distance += step * (dry && canSkip ? 2.0 : 1.0);
#			endif
#		endif
			if (extinction <= 0.0)
				continue;
			const float viewDepth = extinction * info.viewExtinction * step * GAME_UNIT_TO_M;
			const float stepTransmittance = exp(-viewDepth);
			const float opacity = viewDepth < 0.001 ? CloudOpacity(viewDepth) : 1.0 - stepTransmittance;
#		ifdef CLOUD_STORM_VIEW
			// Partition the interval source by extinction. Water in front of
			// the storm only contributes optical depth in this pass.
			const float sourceShare = densityContext.ndf.stormBlend;
			if (transmittance <= CloudScatteringCutoff) {
				// The weather pass supplies its own transmission. Keep the
				// local optical depth and motion weights without shading the tail.
				const float tailWeight = transmittance * opacity;
				otherViewDepth += sourceShare * viewDepth;
				result.stormMotion += tailWeight * float4(densityContext.storm_displacement, sourceShare);
				depthSum += sourceShare * tailWeight * sampleDistance;
				weightSum += sourceShare * tailWeight;
				transmittance *= stepTransmittance;
				continue;
			}
			if (sourceShare <= 0.0) {
				scatteringDepth += info.msAlbedo * viewDepth;
				reducedViewDepth += (1.0 - (1.0 - info.lowCloudPhase.w) * info.msAlbedo) * viewDepth;
				transmittance *= stepTransmittance;
				ambientTransmittance = transmittance;
				continue;
			}
#		else
			const float sourceShare = 1.0;
#		endif
#		ifdef CLOUD_REFLECTION
			const ViewAtmosphere::Medium perspective = ViewAtmosphere::Identity();
#		else
			const ViewAtmosphere::Medium perspective = SampleCloudAerialPerspective(air, sampleDistance);
#		endif
#		ifndef CLOUD_REFLECTION
			const float backgroundBefore = transmittance;
#		endif
			const float albedo = CloudMaterialAlbedo(densityContext.ndf);
			const float blend = densityContext.ndf.stormBlend;
			const float thickness = saturate(extinction * info.msBoundaryWidth);
			const bool lit = transmittance > CloudScatteringCutoff;
			bool voxel = false;
#		ifdef CLOUD_VOXELS
			voxel = densityContext.ndf.voxelBlend > 0.0 && !densityContext.ndf.stormVolume;
#		endif
			const bool wantWorld = lit && !voxel && blend < 1.0 && info.msStrength > 0.0 && albedo > 0.0;
			float3 solarWorld = 0.0, skyWorld = 0.0;
			[branch] if (wantWorld || (ambientEnabled && !voxel))
				SampleTransportedLight(pos, solarDisk, wantWorld, ambientEnabled, solarWorld, skyWorld);
			if (lit) {
				float3 source;
#		ifdef CLOUD_VOXELS
				[branch] if (voxel)
				{
					source = ShadeCloudLighting(pos, densityContext.ndf, extinction, viewDepth, opacity, phase, localLightDepth);
				}
				else
#		endif
				{
					const float3 incident = CloudIncidentSunlight(pos) * CloudExternalSunTransmission(pos);
					float2 sun;
					// The local pass already continued past pure weather at
					// sourceShare == 0. Only mixed and local samples reach here.
#		ifndef CLOUD_STORM_VIEW
					[branch] if (densityContext.ndf.stormVolume)
#		endif
					{
#		ifdef CLOUD_STORM_VIEW
						// Both endpoints include the same distant water, even
						// below cloud base. Subtract it once to isolate this chord.
						const float3 tip = pos + info.dirlightDir * (LocalSunDistance * GAME_UNITS_PER_METER);
						const float water = WeatherSunColumnBoundary(pos, info, layer) - WeatherSunColumnBoundary(tip, info, layer);
						localLightDepth += info.sunExtinction * max(0.0, water);
#		endif
						sun = CloudSolarResponse(localLightDepth, albedo, info.lowCloudPhase.w);
						const float local = LocalBroadRadiance(albedo, thickness, localLightDepth, dot(direction, info.dirlightDir));
						solarWorld = lerp(solarWorld, incident * local, blend);
					}
#		ifndef CLOUD_STORM_VIEW
					else sun = WeatherCloudSunlight(pos, solarDisk, densityContext.weather, info, layer, MakeWeatherDensityParameters(info));
#		endif
					const float directWeight = WeatherDirectScatterWeight(extinction, viewDepth, opacity);
					float3 transported;
					EvaluateCloudSolarInterval(solarDisk, albedo, incident, directWeight, phase, sun,
						scatteringDepth, viewDepth, opacity, solarWorld, source, transported);
#		ifdef CLOUD_REFLECTION
					result.weatherTransport.rgb += exp(-reducedViewDepth) * transported;
#		else
					result.lum += sourceShare * exp(-reducedViewDepth) * perspective.transmittance * transported;
#		endif
				}
				result.lum += (sourceShare * transmittance * perspective.transmittance) * source;
				if (densityContext.ndf.stormVolume) {
#		if !defined(NO_CLOUD_STORMS) && !defined(VOLCANIC_STORMS_ONLY)
					const float3 emission = densityContext.ndf.stormEmission;
#		else
					const float height = densityContext.ndf.height_fraction;
					const float glow = exp(-height / CloudStorms[densityContext.ndf.stormIndex].emission.w) * saturate(densityContext.ndf.coverage);
					const float3 emission = CloudStorms[densityContext.ndf.stormIndex].emission.rgb * glow;
#		endif
					result.lum += (transmittance * opacity * perspective.transmittance) * emission * densityContext.ndf.stormBlend;
				}
			}
			[branch] if (ambientEnabled)
			{
				// Use the weather sky field and native view opacity throughout.
				// Local absorption accounts for ash missing from the water grid.
				const float escape = albedo / (1.0 + 15.0 * (1.0 - albedo) * thickness);
				const float skyWeight = lerp(CloudAmbientPhase.y, escape, blend);
#		ifdef CLOUD_VOXELS
				if (voxel)
					skyWorld = CloudAmbientLight::SkySource(pos);
#		endif
				const float3 ambientRadiance = transmittance * opacity * skyWeight * info.ambientStrength * info.cloudLightingScale * skyWorld;
#		ifdef CLOUD_REFLECTION
				result.transportLum += ambientRadiance;
				if (IsWeatherMaterial(densityContext.ndf))
					weatherEnvironment += ambientRadiance;
#		else
				result.lum += sourceShare * perspective.transmittance * ambientRadiance;
#		endif
			}

			if (Lightning::HasAnySource()) {
#		ifdef CLOUD_REFLECTION
				const float airTransmission = 1.0;
#		else
				// Shared RGB attenuation is applied when resolving the scalar mask.
				const float airTransmission = air.slices == CloudAerialSharedVolume ? 1.0 : perspective.transmittance.r;
#		endif
				result.lightning += sourceShare * transmittance * opacity * stepTransmittance * airTransmission *
				                    Lightning::CloudMask(pos + float3(0, 0, info.bottomZ), densityContext.ndf.height_fraction, densityContext.ndf.dimension_profile);
			}

			const float depthWeight = transmittance * opacity;
			depthSum += sourceShare * depthWeight * sampleDistance;
			weightSum += sourceShare * depthWeight;
			if (densityContext.ndf.stormVolume) {
				result.stormMotion.xyz += depthWeight * densityContext.storm_displacement;
				result.stormMotion.w += depthWeight * densityContext.ndf.stormBlend;
			}
#		ifdef CLOUD_VOXELS
			// The authored field is stationary. Only its detail noise follows wind;
			// do not apply the weather's height shear to this local volume.
			result.stormMotion.xy += depthWeight * densityContext.ndf.voxelBlend * info.cloudWindDelta;
			result.stormMotion.w += depthWeight * densityContext.ndf.voxelBlend;
#		endif
#		if defined(NO_CLOUD_STORMS) && !defined(CLOUD_VOXELS)
			const float weatherWeight = 1.0;
			heightSum += depthWeight * densityContext.ndf.height_fraction;
#		else
			float weatherWeight = 1.0 - densityContext.ndf.stormBlend;
#			ifdef CLOUD_VOXELS
			weatherWeight -= densityContext.ndf.voxelBlend;
#			endif
			heightSum += depthWeight * weatherWeight * densityContext.weather_height_fraction;
#		endif
			waterViewDepth += weatherWeight * viewDepth;
			otherViewDepth += (1.0 - weatherWeight) * viewDepth;
			const float scatter = voxel ? 0.0 : albedo * viewDepth;
			scatteringDepth += scatter;
			reducedViewDepth += viewDepth - (1.0 - info.lowCloudPhase.w) * scatter;
			transmittance *= stepTransmittance;
			ambientTransmittance = transmittance;
#		ifndef CLOUD_REFLECTION
			const float backgroundAfter = transmittance;
			// Only the interval's lost background transmission exposes foreground air.
			foregroundAir += sourceShare * (backgroundBefore - backgroundAfter) * perspective.luminance;
#		endif
		}
#	endif
	}
#	ifdef CLOUD_REFLECTION
	if (ambientEnabled && weightSum > 0.0) {
		const float3 position = eye + direction * (depthSum / weightSum);
		result.transportLum += CloudAmbientLight::ForwardWeatherCorrection(weatherEnvironment, position, direction, exp(-waterViewDepth), exp(-otherViewDepth), angularFootprint, info);
	}
	result.weatherTransport.w = exp(-reducedViewDepth);
	result.rawTransmission = float2(transmittance, ambientEnabled ? ambientTransmittance : transmittance);
	result.integralWeights = float4(depthSum, weightSum, 0.0, heightSum);
#	else
#		ifdef WEATHER_VIEW
	const float resolvedTransmission = ResolveWeatherViewTransmission(transmittance);
	// Estimate the normal optical thickness of a sheet. A grazing ray
	// spans several columns, so limit the projection to the depth budget.
	const float deckTop = 1.0 - smoothstep(-0.12, 0.12, direction.z);
	const float deckDepth = -log(max(transmittance, CloudOpaqueTransmission)) * max(abs(direction.z), 0.24);
	const float deckOpacity = CloudOpacity(deckDepth * (1.0 - info.msAlbedo * (1.0 - info.lowCloudPhase.w)));
	// Custom maps retain the full shell. Its coarse cells mix much more
	// upper and lower light than the compact procedural shell.
	const bool resolvedDeck = deck && WeatherTransportGrid.Load(int3(3, 0, 0)).x < 64.0;
	const float skyLoss = (resolvedDeck ? 0.32 : 0.50) + 0.22 * (1.0 - smoothstep(0.05, 0.4, abs(direction.z)));
	const float skyEscape = deck ? lerp(1.22 - skyLoss * deckOpacity, 1.07, deckTop) : 1.0;
	if (sheetDistance > 0.0)
		result.layerPrefix = -1.0 - saturate(foregroundOpacity);
	const CloudAerialRay air = MakeCloudAerialRay(direction);
#			ifdef WEATHER_CUMULUS_REFINED
	// Along the shallow inlet a long chord can be opaque to the eye
	// while sunlight still escapes vertically through a thin layer.
	const float3 inletCentre = eye + direction * (airOcclusion.x / max(airOcclusion.y, 1e-20));
	const float inletAltitude = WeatherCloudAltitude(inletCentre, weatherParameters.curvatureRadius);
	const float heightM = (inletAltitude - weatherParameters.baseAltitude) * GAME_UNIT_TO_M - weatherParameters.baseOffsetsMeters.x;
	const float inletWeight = (FiniteCloudWeather & WeatherHasBody) != 0u ? 1.0 - smoothstep(0.0, CumulusInletHeight, heightM) : 0.0;
#			endif
#			ifndef WEATHER_NO_DIRECTIONAL_LIGHT
	if (airOcclusion.y > 0.0 || solarMass > 0.0 || localScatterAccum.y > 0.0) {
		const float occDepth = airOcclusion.x / max(airOcclusion.y, 1e-20);
		const float2 directWeight = float2(directFront.sum.y, directBack.sum.y);
		// Redistribute a small share of the diffuse field to nearby, resolved
		// sun paths. Thin rims keep their independently fitted response.
#				ifdef WEATHER_CUMULUS_REFINED
		const float farReturn = 0.08 * WeatherCumulusFarWeight(occDepth);
#				else
		const float farReturn = 0.0;
#				endif
		const float sideWeight = smoothstep(-0.25, 0.05, sunCosine) * (1.0 - smoothstep(0.32 + farReturn, 0.55 + farReturn, sunCosine));
		const float faceWeight = smoothstep(-0.986, -0.93, sunCosine) * (1.0 - smoothstep(-0.77, -0.56, sunCosine));
		const float thickWeight = exp(-30.0 * resolvedTransmission);
#				ifdef WEATHER_CUMULUS_REFINED
		// Use the intercepted reduced beam for the local multiple-scattering
		// estimate at the base. Keep the transported field for the balance.
		// Side and back views see less of the early forward orders.
		const float inletReturn = 0.10 + 0.38 * smoothstep(0.15, 0.55, sunCosine);
		const float localWeight = lerp(thickWeight, inletReturn * saturate(solarMass), inletWeight);
#				else
		const float localWeight = thickWeight;
#				endif
		const float diffuseCoverage = float(max(WeatherPublishedLevels, WeatherPreviousLevels) > 0u) * localWeight;
		const float localGain = deck ? 0.0 : diffuseCoverage * (4.0 * sideWeight + 0.95 * faceWeight);
		const float transportLoss = deck ? 0.0 : diffuseCoverage * (0.072 * sideWeight + 0.036 * faceWeight);

		// Blend out the unresolved part of the angular field as its footprint
		// grows. The six-collision HG moment is a broad approximation to the
		// local return. Retain over half of the swept field even on the
		// far lattice and preserve the full solution at thin rims.
		const float coarseWeight = smoothstep(3200.0, 11000.0, occDepth * GAME_UNIT_TO_M);
		// Long grazing paths cross multiple cells. Rely less on the
		// receiver's own sun visibility for their diffuse return.
		const float lowSun = 1.0 - smoothstep(0.08, 0.35, abs(info.dirlightDir.z));
		const float localShare = float(!deck && WeatherPublishedLevels > 0u) * (0.15 + 0.25 * coarseWeight + farReturn) *
		                         localWeight * (1.0 - 0.16 * lowSun * coarseWeight);
		const float g3 = WeatherSkyBroadMean * WeatherSkyBroadMean * WeatherSkyBroadMean;
		const float localPhase = Phase::HG(sunCosine, min(g3 * g3, 0.25));
		const float localScale = localShare * info.msStrength * broadAlbedo;
		const float forwardReturn = (1.0 - coarseWeight) * smoothstep(0.35, 0.75, sunCosine);
		const float diffuseScale = (3.0 + forwardReturn) * localPhase * localScale;
		const float2 lightingMoment = localScatterAccum + diffuseScale * diffuseBeam;
		const bool needSolar = solarMass > 0.0;
		const float frontLight = smoothstep(0.35, 0.85, -sunCosine);
		float2 bins = float2(1.0, 0.0);
		float2 depths = occDepth;
		if (needSolar)
			WeatherCollisionNodes(solarMass, solarMoments, bins, depths);

		float bankLoss = 0.0;
		float diffuseReturn = diffuseBeam.y;
#				if defined(WEATHER_MIXED_SUN_MARCH) || defined(WEATHER_CUMULUS_REFINED)
		// At low sun the per-step flux estimate uses only the receiver's
		// density. Replace part of that estimate at the sky receivers.
		// Keep the direct beam's lighting depth intact.
#					ifdef WEATHER_MIXED_SUN_MARCH
		const float columnShare = saturate(columnMass / max(solarMass, 1e-20));
#					else
		const float columnShare = 1.0;
#					endif
		const float bankBlend = columnShare * reflection * thickWeight * (0.5 + 0.5 * coarseWeight) * lowSun;
		[branch] if (bankBlend > 0.0 && needSolar && localScale > 0.0 && WeatherLightGrid.w > 0.0 && (FiniteCloudWeather & WeatherHasBody) != 0u)
		{
			const float extinction = info.sunExtinction * reduced * lerp(transportRatio, 1.0, 0.6);
			const float3 a = WeatherBankReturn(eye + direction * depths.x, direction, frontLight, extinction, info, weatherParameters);
			const float3 b = WeatherBankReturn(eye + direction * depths.y, direction, frontLight, extinction, info, weatherParameters);
			const float3 bank = (bins.x * a + bins.y * b) * (bankBlend / solarMass);
			diffuseReturn = diffuseBeam.y + 0.8 * (bank.x - bank.y * diffuseBeam.y);
			bankLoss = bank.z;
		}
#				endif

		const float directRefinedWeight = directWeight.x + directWeight.y;
		float directAmount = localScatterAccum.y + diffuseScale * diffuseReturn;
		if (directAmount > 0.0 || directRefinedWeight > 0.0) {
			float dirDepth = occDepth;
			if (lightingMoment.y > 0.0)
				dirDepth = lightingMoment.x / lightingMoment.y;
			else if (directRefinedWeight > 0.0)
				dirDepth = (dot(directWeight, float2(directFront.origin, directBack.origin)) + directFront.sum.x + directBack.sum.x) *
				           GAME_UNITS_PER_METER / max(directRefinedWeight, 1e-20);
			const float3 dirPos = eye + direction * dirDepth;
			const float3 localSun = info.msAlbedo * info.cloudLightingScale * CloudIncidentSunlight(dirPos) * CloudExternalSunTransmission(dirPos);
#				if defined(WEATHER_CUMULUS_QUALITY) || defined(WEATHER_MIXED_SUN_MARCH)
			// For a complete, collinear chord with equal extinction scales, the
			// product of camera and solar transmission is constant along the ray.
			// Limit the substitution to single scattering in transmissive water.
			const bool completeChord = !sceneLimited && max(weatherSegments.nearSegment.y, weatherSegments.farSegment.y) < info.rayMarchRange;
			const bool matchedExtinction = info.viewExtinction > 0.0 && info.viewExtinction == info.sunExtinction;
			[branch] if (diskWeight > 0.0 && completeChord && matchedExtinction && resolvedTransmission > 0.035 && lastWater >= firstWater)
			{
				const float separation = (lastWater - firstWater) * GAME_UNIT_TO_M * sqrt(saturate(1.0 - sunCosine * sunCosine));
				const float alignment = diskWeight * (1.0 - smoothstep(0.25 * SunColumnFineSpacing, SunColumnFineSpacing, separation)) *
				                        smoothstep(0.035, 0.10, resolvedTransmission);
				directAmount = max(0.0, directAmount + alignment * (phase * resolvedTransmission * directChord.x - directChord.y));
			}
#				endif
			[branch] if (directRefinement > 0.0)
			{
				float directCorrection = 0.0;
				WeatherDirectVisibilityMoments moments = directFront;
				[loop] for (uint i = 0u; i < 2u; ++i)
				{
					directCorrection += WeatherDirectVisibilityCorrection(moments, eye, direction, info, layer, weatherParameters);
					moments = directBack;
				}
				directAmount = max(0.0, directAmount + (directRefinement * phase) * directCorrection);
			}
			const float3 directAdd = (directAmount + localGain * earlyBroadScatter) * localSun;
			weatherRadiance += directAdd;
			airRadiance += Color::RGBToLuminance(max(directAdd, 0.0)) * float2(dirDepth, 1.0);
		}
		const bool needSky = airOcclusion.y > 0.0 && info.ambientStrength > 0.0 && info.msAlbedo > 0.0;
		[branch] if (needSolar || needSky)
		{
#				ifndef WEATHER_CUMULUS_RECEIVER
			WeatherSolarDisk weatherDisk = (WeatherSolarDisk)0;
			weatherDisk.view = direction;
			FillWeatherSolarDiskPhase(weatherDisk);
			float3 solarIntegral = 0.0;
			float solarDepthMoment = 0.0;
#				endif
			float3 skyIntegral = 0.0;
			float skyDepthMoment = 0.0;
			// Recover local sky visibility lost to the wide transport cells.
			// Retain the directional solution on transmissive edges and sample
			// each bank separately, before the forward lobe is restored.
#				ifdef WEATHER_MIXED_SUN_MARCH
			const float farSkyBlend = 0.84;
#				else
			const float farSkyBlend = 0.66;
#				endif
			const float skyBlend = !deck && needSky && WeatherSkyPublishedLevels > 0u && WeatherLightGrid.w > 0.0 ?
			                           thickWeight * lerp(0.4, farSkyBlend, coarseWeight) :
			                           0.0;
			[loop] for (uint block = 0u; block < 2u && bins.x > 0.0; ++block)
			{
				const float blockDepth = depths.x;
				const float3 receiver = eye + direction * blockDepth;
				float3 incidentSun, incidentSky;
#				ifdef WEATHER_CUMULUS_RECEIVER
				SampleTransportedLight(receiver, weatherDisk, false, needSky, incidentSun, incidentSky);
#				else
				SampleTransportedLight(receiver, weatherDisk, needSolar, needSky, incidentSun, incidentSky);
				solarIntegral += bins.x * incidentSun;
				solarDepthMoment += Color::RGBToLuminance(incidentSun) * (bins.x * blockDepth);
#				endif
				[branch] if (skyBlend > 0.0)
					incidentSky = lerp(incidentSky, WeatherAmbientSample(receiver).rgb, skyBlend);
				skyIntegral += bins.x * incidentSky;
				skyDepthMoment += Color::RGBToLuminance(incidentSky) * (bins.x * blockDepth);
				depths = depths.yx;
				bins = bins.yx;
			}
			if (needSolar) {
				const float rimTransmission = sqrt(sqrt(resolvedTransmission));
				const float sideEscape = 0.25 * (1.0 - frontLight) * (1.0 - smoothstep(0.25, 0.75, sunCosine));
				const float diffuseWeight = 1.0 - 0.53 * frontLight * rimTransmission -
				                            sideEscape * smoothstep(0.01, 0.25, resolvedTransmission);
				// Estimate how much of the broad field can escape on this side
				// of the cloud. At grazing incidence a single coarse cell can
				// include both the illuminated face and the shadow behind it.
				// Normalize by incident irradiance so exposure and tint changes
				// do not move the transition. Leave the resolved orders intact.
				const float irradiance = dot(GetCloudDirectionalLightColor(), TransportLumaWeights);
				const float returnRatio = (4.0 / RCP_PI) * dot(solarIntegral, TransportLumaWeights) / max(irradiance * solarMass, 1e-8);
				const float litFace = smoothstep(0.30, 0.73, returnRatio);
				const float shadow = 1.0 - smoothstep(0.0, 0.6, diffuseReturn);
				const float grazingReturn = coarseWeight * reflection *
				                            (litFace * lerp(0.24, 0.78, frontLight) - 0.43 - 0.075 * shadow);
				const float broadReturn = coarseWeight * 0.06 * (0.25 - shadow) + frontLight * (0.09 * coarseWeight - 0.215 * shadow);
				const float escape = 1.0 + thickWeight * lerp(broadReturn, grazingReturn, lowSun);
				const float incidentScale = info.msStrength * broadAlbedo * info.cloudLightingScale;
				float diffuseResponse = diffuseWeight * (1.0 - transportLoss) * (1.0 - localShare) * escape * (1.0 - bankLoss);
				if (deck) {
					// The shallow grid already resolves the lit side. Modulate
					// its angular return by the resolved reduced beam instead
					// of adding the local bank response a second time.
					const float forwardView = smoothstep(0.05, 0.9, sunCosine);
					const float exposed = smoothstep(0.04, 0.28, diffuseReturn);
					const float transmitted = 0.52 * forwardView;
					const float reflected = forwardView * (0.60 * (exposed - 0.55) + 0.45 * pow(saturate(sunCosine), 4.0));
					const float angular = 0.37 + lerp(transmitted, reflected, deckTop);
					// The cap intercepts a wider range of projected area as
					// the light rises. Reduce the grazing-angle escape loss.
					const float elevation = smoothstep(0.16, 0.70, abs(info.dirlightDir.z));
					const float overhead = lerp(0.14 * (1.0 - forwardView), 0.23, deckTop);
					diffuseResponse = 0.36 + deckOpacity * (angular + elevation * overhead);
					// When both rays graze the cap, the angular grid loses
					// lateral scattering between the forward and backward
					// lobes. Restore it only on the opaque, upper surface.
					const float grazingTop = smoothstep(0.0, 0.18, -direction.z) * (1.0 - smoothstep(0.22, 0.54, -direction.z));
					const float lateral = 1.0 - smoothstep(0.30, 0.90, abs(sunCosine));
					diffuseResponse *= 1.0 + 0.70 * thickWeight * (1.0 - elevation) * grazingTop * lateral;
					if (!resolvedDeck)
						diffuseResponse *= lerp(0.65, 1.55, deckTop);
				}
				const float lightScale = incidentScale * diffuseResponse;
				const float3 solarAdd = lightScale * solarIntegral;
				weatherRadiance += solarAdd;
				airRadiance += lightScale * float2(solarDepthMoment, Color::RGBToLuminance(solarIntegral));
			}
			if (needSky) {
				const float skyScale = skyEscape * airOcclusion.y * CloudAmbientPhase.y * info.ambientStrength * info.cloudLightingScale /
				                       (needSolar ? max(solarMass, 1e-20) : 1.0);
				weatherEnvironment = skyScale * skyIntegral;
				weatherRadiance += weatherEnvironment;
				airRadiance += skyScale * float2(skyDepthMoment, Color::RGBToLuminance(skyIntegral));
			}
		}
	}
#			else
	if (airOcclusion.y > 0.0 && info.ambientStrength > 0.0 && info.msAlbedo > 0.0) {
		const float occDepth = airOcclusion.x / airOcclusion.y;
		WeatherSolarDisk solarDisk = (WeatherSolarDisk)0;
		solarDisk.view = direction;
		FillWeatherSolarDiskPhase(solarDisk);
		float3 unusedSolar, skyWorld;
		SampleTransportedLightAt(eye + direction * occDepth, eye + direction * occDepth, solarDisk, false, true, unusedSolar, skyWorld);
		weatherEnvironment = (skyEscape * airOcclusion.y) * (CloudAmbientPhase.y * info.ambientStrength * info.cloudLightingScale * skyWorld);
		weatherRadiance += weatherEnvironment;
		airRadiance += Color::RGBToLuminance(max(weatherEnvironment, 0.0)) * float2(occDepth, 1.0);
	}
#			endif
	if (ambientEnabled && airOcclusion.y > 0.0) {
		const float3 position = eye + direction * (airOcclusion.x / airOcclusion.y);
#			if defined(WEATHER_CUMULUS_REFINED) || defined(WEATHER_NO_DIRECTIONAL_LIGHT)
		// Resolve only the broad ambient term. Give thin edges back to the
		// narrow forward lobe continuously as the ray becomes transmissive.
		const uint bodyFlags = WeatherColumnsOnly | WeatherHasBody;
#				ifdef WEATHER_CUMULUS_FAST
		// Longer march intervals give a less precise receiver at overlapping rims.
		const float confidence = 0.8;
#				else
		const float confidence = 1.0;
#				endif
		const float weight = confidence * (1.0 - smoothstep(0.0, 0.16, resolvedTransmission));
		[branch] if (weight > 0.0 && (FiniteCloudWeather & bodyFlags) == bodyFlags && WeatherLightGrid.w > 0.0 && info.msAlbedo > 0.0)
		{
			const float scale = airOcclusion.y * CloudAmbientPhase.y * info.ambientStrength * info.cloudLightingScale;
			const float3 change = weight * CumulusAmbientCorrection(position, direction, weatherEnvironment, scale, weatherParameters);
			weatherEnvironment += change;
			weatherRadiance += change;
			airRadiance += Color::RGBToLuminance(change) * float2(airOcclusion.x / airOcclusion.y, 1.0);
		}
#			endif
		float3 forward = CloudAmbientLight::ForwardWeatherCorrection(weatherEnvironment, position, direction, transmittance, 1.0, angularFootprint, info);
#			ifdef WEATHER_CUMULUS_REFINED
		// The broad sky field misses part of the bright horizon in a
		// shallow layer. Limit the return by the available diffuse light.
		forward += inletWeight * min(0.34 * max(forward, 0.0), 0.25 * max(weatherEnvironment, 0.0));
#			endif
		weatherRadiance += forward;
		airRadiance += Color::RGBToLuminance(forward) * float2(airOcclusion.x / max(airOcclusion.y, 1e-20), 1.0);
	}
	// Foreground air weights the background the cloud occludes. Air extinction
	// weights the light the cloud emits. Sample each at its own weighted depth.
	if (air.slices > 0u && airOcclusion.y > 0.0) {
		const float occlusionDepth = airOcclusion.x / airOcclusion.y;
		const float radianceDepth = airRadiance.y > 0.0 ? airRadiance.x / airRadiance.y : occlusionDepth;
		foregroundAir = airOcclusion.y * SampleCloudAerialPerspective(air, occlusionDepth).luminance;
		weatherRadiance *= SampleCloudAerialPerspective(air, radianceDepth).transmittance;
	}
	result.lum += weatherRadiance;
#		endif
#		ifdef WEATHER_VIEW
	result.transmittance = resolvedTransmission;
	if (deck) {
		// An opaque deck can otherwise form a hard disc at the trace limit.
		// Fade its coverage and all premultiplied contributions together.
		const float depth = depthSum / max(weightSum, 1e-8);
		const float coverage = 1.0 - smoothstep(0.72 * info.rayMarchRange, info.rayMarchRange, depth);
		result.transmittance = lerp(1.0, resolvedTransmission, coverage);
		result.lum *= coverage;
		result.lightning *= coverage;
		foregroundAir *= coverage;
		if (sheetDistance > 0.0)
			result.layerPrefix = -1.0 - saturate(foregroundOpacity * coverage);
	}
#		elif defined(CLOUD_STORM_VIEW)
	// Preserve both unoccluded transmission and the actual visible opacity
	// in stormMotion.w. The latter includes intervening weather.
	result.transmittance = exp(-otherViewDepth);
#		else
	result.transmittance = transmittance;
#		endif
	if (weightSum > 0.0) {
		result.cloud_depth = depthSum / weightSum;
#		ifndef CLOUD_STORM_VIEW
		result.stormMotion *= (1.0 - result.transmittance.x) / weightSum;
		result.motionMetadata = float2(0.0, saturate(heightSum / weightSum));
#		endif
#		ifdef CLOUD_AP_SHADOW
		// Preserve the legacy shadow estimate for the foreground air integral.
		if (air.slices > CloudAerialSharedVolume && air.mix.x > 0.0)
			apShadow = AtmosphereShadow::TraceShadow(direction, result.cloud_depth, 0.5);
#		endif
		result.lum += foregroundAir * (air.slices == CloudAerialSharedVolume ? 1.0 : 1.0 - saturate(apShadow));
	}
#	endif
	return result;
}

// clang-format off
#ifdef CLOUD_MAIN_DISPATCH
#	include "PhysicalSky/CloudView.hlsli"
#	ifdef WEATHER_VIEW_GUIDE_PASSES
#		include "PhysicalSky/WeatherViewGuide.hlsli"
#	endif
#else
#include "PhysicalSky/UpperCloud.hlsli"
#include "PhysicalSky/CloudBlur.hlsli"
#include "PhysicalSky/CloudView.hlsli"
#include "PhysicalSky/CloudVoxelView.hlsli"
#include "PhysicalSky/LightningView.hlsli"
// clang-format on

float SampleCloudShadowExtinction(float3 position, CloudLayer layer, float mipBias, float viewDistance)
{
	float extinction = 0.0;
#		ifdef WEATHER_EMPTY_BOUNDS
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	[branch] if (!CloudWeatherEmptyAt(position, layer, info, MakeWeatherDensityParameters(info)))
#		endif
	{
		CloudDensityContext context;
		extinction = sampleCloudDensity(position, layer, mipBias, viewDistance, 0.0, context);
	}
	return extinction;
}

float SampleShadowColumnExtinction(float3 position, CloudLayer layer, float mipBias, float viewDistance, float middleFootprint)
{
	return SampleCloudShadowExtinction(position, layer, mipBias, viewDistance) +
	       MiddleCloudDensity(position, middleFootprint);
}

// Match the largest shadow-volume dimension (kShadowVolW/H in PhysicalSky.h).
#		define NTHREADS 256
groupshared float g_density[2 * NTHREADS];
groupshared uint g_density_segment[NTHREADS];

// Accumulate the low-cloud extinction column along the light direction into the
// camera-centred shadow volume. Each thread group walks one light ray through the
// volume with a parallel prefix sum.
[numthreads(NTHREADS, 1, 1)] void renderShadowVolume(const uint gtid : SV_GroupThreadID, const uint2 gid : SV_GroupID) {
	const VolumetricCloudData info = VolumetricCloudBuffer[0];

	uint3 dims;
	RWShadowVolume.GetDimensions(dims.x, dims.y, dims.z);
	const float3 rcp_dims = 1.0 / float3(dims);
	const float shadow_thickness = max(info.shadowVolumeTop - info.shadowVolumeBottom, 1.0);
	const float3 scale = float3(info.shadowVolumeRange.xx, shadow_thickness);
	const float3 rcp_scale = 1.0 / scale;

	const float3 ray_dir = -info.dirlightDir;  // from sun

	float3 ray_px_increment = ray_dir * rcp_scale * dims;
	const float dir_max_component = max(max(abs(ray_px_increment.x), abs(ray_px_increment.y)), abs(ray_px_increment.z));

	uint3 start_px;
	bool3 component_mask = false;
	uint ray_step = gtid;
	uint ray_steps = NTHREADS;
	uint column = 0;
	if (abs(ray_px_increment.x) == dir_max_component) {
		start_px = uint3(ray_px_increment.x > 0 ? 0 : dims.x - 1, gid);
		component_mask.x = true;
	} else if (abs(ray_px_increment.y) == dir_max_component) {
		start_px = uint3(gid.x, ray_px_increment.y > 0 ? 0 : dims.y - 1, gid.y);
		component_mask.y = true;
	} else {
		// Pack four 64-voxel columns into the 256-lane group instead of
		// launching 192 inactive lanes for every vertical column.
		ray_steps = dims.z;
		column = gtid / ray_steps;
		ray_step = gtid % ray_steps;
		start_px = uint3(gid.x * (NTHREADS / ray_steps) + column, gid.y, ray_px_increment.z > 0 ? 0 : dims.z - 1);
		component_mask.z = true;
	}
	ray_px_increment /= dir_max_component;
	const float3 ray_uv_increment = ray_px_increment * rcp_dims;
	const float3 start_uv = (start_px + 0.5) * rcp_dims;
	const float3 raw_thread_uv = start_uv + ray_step * ray_uv_increment;

	const bool is_valid_x = component_mask.x && raw_thread_uv.x > 0 && raw_thread_uv.x < 1;
	const bool is_valid_y = component_mask.y && raw_thread_uv.y > 0 && raw_thread_uv.y < 1;
	const bool is_valid_z = component_mask.z && raw_thread_uv.z > 0 && raw_thread_uv.z < 1;
	const bool is_valid = is_valid_x || is_valid_y || is_valid_z;

	const float3 thread_uv = raw_thread_uv - floor(raw_thread_uv);  // wraparound
	const uint3 thread_px_coord = thread_uv * dims;

	float density = 0.0;
	float localExtinction = 0.0;
	float accumulated_density = 0.0;
	if (is_valid) {
		const float2 center = CloudShadowVolume::GridCenter(FrameBuffer::CameraPosAdjust.xy, info.shadowVolumeRange, dims.xy);
		const float3 pos = float3(center + (thread_uv.xy - 0.5) * info.shadowVolumeRange, info.shadowVolumeBottom + shadow_thickness * thread_uv.z);

		// Fetch only density represented inside this finite shadow volume. Prefixes
		// start with zero extinction at the boundary instead of assuming a uniform
		// cloud shell outside the represented domain.
		localExtinction = SampleShadowColumnExtinction(pos, GetCloudLayer(info), 2.0, 2000.0, info.shadowVolumeRange / min(dims.x, dims.y));
		density = localExtinction * length(ray_uv_increment * scale);

		accumulated_density = density;
	}
	// At 256 x 256 x 64 the ray wraps at most four times per axis.
	// Pack the exact segment identity into one shared word instead of int4.
	const uint3 wrap = asuint(int3(floor(raw_thread_uv))) & 255u;
	const uint segment = wrap.x | (wrap.y << 8u) | (wrap.z << 16u) | (column << 24u);
	g_density_segment[gtid] = segment;

	// Ping-pong scan storage lets each step publish its input with one barrier.
	// The next step writes the other bank, so it cannot overwrite pending reads.
	uint read_base = 0;
	[unroll] for (uint offset = 1; offset < NTHREADS; offset <<= 1)
	{
		// Uniform across the group; vertical columns need only six scan steps.
		if (offset >= ray_steps)
			continue;
		g_density[read_base + gtid] = accumulated_density;
		GroupMemoryBarrierWithGroupSync();
		if (is_valid && gtid >= offset) {
			if (g_density_segment[gtid - offset] == segment)  // no wraparound happened
			{
				accumulated_density += g_density[read_base + gtid - offset];
			}
		}
		read_base = NTHREADS - read_base;
	}

	// save
	if (is_valid) {
		// Every voxel is rebuilt deterministically. The camera-centred grid moves,
		// so blending the same index from the previous frame would trail shadows.
		RWShadowVolume[thread_px_coord] = exp(-max(accumulated_density - 0.5 * density, 0.0) * info.sunExtinction * GAME_UNIT_TO_M);
	}
}

// Evaluate consecutive depths together. The XY lanes sample adjacent
// columns, then each depth lane consumes the same short prefix in order.
groupshared float ShadowTileExtinction[256];
groupshared uint ShadowTileSegment[256];
[numthreads(8, 4, 8)] void renderShadowColumns(uint3 tid : SV_DispatchThreadID, uint index : SV_GroupIndex, uint3 group : SV_GroupID) {
	const uint2 ray = tid.xy;
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	uint3 dims;
	RWShadowVolume.GetDimensions(dims.x, dims.y, dims.z);
	const float3 rcpDims = 1.0 / float3(dims);
	const float thickness = max(info.shadowVolumeTop - info.shadowVolumeBottom, 1.0);
	const float3 scale = float3(info.shadowVolumeRange.xx, thickness);
	float3 increment = -info.dirlightDir * (1.0 / scale) * dims;
	const float maximum = max(max(abs(increment.x), abs(increment.y)), abs(increment.z));
	const uint axis = abs(increment.x) == maximum ? 0u : (abs(increment.y) == maximum ? 1u : 2u);
	const uint2 columns = axis == 0u ? dims.yz : (axis == 1u ? dims.xz : dims.xy);
	if (any(group.xy * uint2(8, 4) >= columns))
		return;
	uint3 start;
	if (axis == 0u)
		start = uint3(increment.x > 0.0 ? 0u : dims.x - 1u, ray);
	else if (axis == 1u)
		start = uint3(ray.x, increment.y > 0.0 ? 0u : dims.y - 1u, ray.y);
	else
		start = uint3(ray, increment.z > 0.0 ? 0u : dims.z - 1u);
	increment /= maximum;
	const float3 uvIncrement = increment * rcpDims;
	const float stepLength = length(uvIncrement * scale);
	const float2 center = CloudShadowVolume::GridCenter(FrameBuffer::CameraPosAdjust.xy, info.shadowVolumeRange, dims.xy);
	const CloudLayer layer = GetCloudLayer(info);
	const float optScale = info.sunExtinction * GAME_UNIT_TO_M;
	float accumulated = 0.0;
	uint previousSegment = 0u;
	[loop] for (uint first = 0; first < dims[axis]; first += 8u)
	{
		const uint step = first + tid.z;
		// Round the shift before adding the integer column. A half-texel
		// tie must choose the same side for every ray in the slice.
		const float3 offset = 0.5 + step * increment;
		const int3 cell = int3(start) + int3(floor(offset));
		const uint3 pixel = asuint(cell) & (dims - 1u);
		// Match the original light-ray sample including its floating-point
		// rounding. Resolve ties on a wrap in the cell selected above.
		const float3 rawUv = (start + 0.5) * rcpDims + step * uvIncrement;
		const float3 uv = clamp(rawUv - floor(float3(cell) * rcpDims), pixel * rcpDims, (pixel + 1u) * rcpDims);
		const uint3 wrap = asuint(int3(floor(float3(cell) * rcpDims))) & 255u;
		const uint segment = wrap.x | (wrap.y << 8u) | (wrap.z << 16u);
		const float3 position = float3(center + (uv.xy - 0.5) * info.shadowVolumeRange, info.shadowVolumeBottom + thickness * uv.z);
		const float extinction = SampleShadowColumnExtinction(position, layer, 2.5, 2000.0, info.shadowVolumeRange / min(dims.x, dims.y));
		const float density = extinction * stepLength;
		ShadowTileSegment[index] = segment;
		ShadowTileExtinction[index] = extinction;
		GroupMemoryBarrierWithGroupSync();
		// Accumulate in ray order and reset at each wrap of the finite grid.
		[unroll] for (uint i = 0u; i < 8u; ++i)
		{
			const uint j = (index % 32u) + i * 32u;
			const uint key = ShadowTileSegment[j];
			if (previousSegment != key)
				accumulated = 0.0;
			previousSegment = key;
			const bool opaque = accumulated * optScale >= 12.0;
			accumulated += ShadowTileExtinction[j] * stepLength;
			if (i == tid.z)
				RWShadowVolume[pixel] = opaque ? 0.0 : exp(-max(accumulated - 0.5 * density, 0.0) * optScale);
		}
		GroupMemoryBarrierWithGroupSync();
	}
}

	[numthreads(8, 8, 4)] void resampleShadowVolume(uint3 pixel : SV_DispatchThreadID)
{
	uint3 dims;
	RWShadowVolume.GetDimensions(dims.x, dims.y, dims.z);
	if (any(pixel >= dims))
		return;
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	const float3 scale = float3(info.shadowVolumeRange.xx, max(info.shadowVolumeTop - info.shadowVolumeBottom, 1.0));
	float3 increment = -info.dirlightDir * rcp(scale) * float3(dims);
	const float maximum = max(max(abs(increment.x), abs(increment.y)), abs(increment.z));
	const uint axis = abs(increment.x) == maximum ? 0u : (abs(increment.y) == maximum ? 1u : 2u);
	increment /= maximum;
	const float rayStep = increment[axis] > 0.0 ? float(pixel[axis]) : float(dims[axis] - 1u - pixel[axis]);
	float3 offset = frac(0.5 + rayStep * increment) - 0.5;
	offset = float3(axis == 0u ? 0.0 : offset.x, axis == 1u ? 0.0 : offset.y, axis == 2u ? 0.0 : offset.z);
	RWShadowVolume[pixel] = TexShadowVolume.SampleLevel(TransmittanceSampler, (float3(pixel) + 0.5 - offset) / float3(dims), 0);
}

RWTexture2D<float4> RWCloudShadowMean : register(u0);
// Each AP column stores step count, first boundary along the light, step length,
// then optical depth from each boundary toward the light.
RWTexture3D<float> RWProjectedAPShadow : register(u1);
groupshared float ShadowMeanSamples[64];

void IncludeShadowInterval(float2 interval, float range, inout float2 extent)
{
	interval = clamp(interval, 0.0, range);
	if (interval.y > interval.x)
		extent = float2(min(extent.x, interval.x), max(extent.y, interval.y));
}

static const uint ProjectedShadowMaxSteps = 96u;

struct ProjectedShadowRay
{
	float3 origin;
	float start;
	float stepLength;
	float footprint;
	float opticalStep;
	float boxExit;
	uint steps;
	bool hasTail;
};

ProjectedShadowRay MakeProjectedShadowRay(uint2 column, uint2 dimensions, float2 boxCenter, VolumetricCloudData info)
{
	ProjectedShadowRay ray = (ProjectedShadowRay)0;
	const float3 direction = info.dirlightDir;
	if (direction.z <= 0.0)
		return ray;
	const float3 camera = FrameBuffer::CameraPosAdjust.xyz - float3(0, 0, info.bottomZ);
	float3 across, up;
	float2 size;
	CloudShadowVolume::LightPlane(direction, info.shadowVolumeRange, across, up, size);
	const float2 uv = (float2(column) + 0.5) / dimensions;
	const float2 offset = CloudShadowVolume::ProjectedGridCenter(camera, across, up, size, dimensions) + (uv - 0.5) * size;
	const float back = 2.0 * info.shadowVolumeRange;
	float3 pos = across * offset.x + up * offset.y + direction * (dot(camera, direction) - back);
	const float groundExit = max(0.0, IntersectWeatherCloudBelow(pos, direction, 0.0, 2.0 * info.planetRadius).y);
	pos += groundExit * direction;
	const float range = back + info.rayMarchRange - groundExit;
	if (range <= 0.0)
		return ray;

	const float2 outer = IntersectWeatherCloudBelow(pos, direction, info.lowCloudTopAltitude, info.cloudCurvatureRadius);
	const float2 inner = IntersectWeatherCloudBelow(pos, direction, info.lowCloudBaseAltitude, info.cloudCurvatureRadius);
	// Receivers using this projection lie below the inner shell. Only the
	// outward crossing is in front of them.
	float2 extent = float2(range, 0.0);
	IncludeShadowInterval(float2(max(outer.x, inner.y), outer.y), range, extent);
	IncludeShadowInterval(CloudStormRayInterval(pos, direction), range, extent);
	IncludeShadowInterval(CloudVoxelInterval(pos, direction, 0.0, false), range, extent);
	if (info.middleLayer.z > 0.0) {
		const float2 middleOuter = IntersectWeatherCloudBelow(pos, direction, info.middleLayer.y, info.cloudCurvatureRadius);
		const float2 middleInner = IntersectWeatherCloudBelow(pos, direction, info.middleLayer.x, info.cloudCurvatureRadius);
		IncludeShadowInterval(float2(max(middleOuter.x, middleInner.y), middleOuter.y), range, extent);
	}
	const float pathLength = extent.y - extent.x;
	if (pathLength <= 0.0)
		return ray;

	const float halfRange = 0.5 * info.shadowVolumeRange;
	const float2 box = CloudShadowVolume::RayBoxInterval(pos, direction, float3(boxCenter - halfRange, info.shadowVolumeBottom),
		float3(boxCenter + halfRange, info.shadowVolumeTop));
	ray.origin = pos;
	ray.start = extent.x;
	ray.boxExit = box.y > box.x ? box.y : extent.y;
	ray.hasTail = ray.boxExit < extent.y;
	ray.steps = clamp(uint(ceil(pathLength * (GAME_UNIT_TO_M / 40.0))), 1u, ProjectedShadowMaxSteps);
	ray.stepLength = pathLength / float(ray.steps);
	ray.footprint = max(ray.stepLength, info.shadowVolumeRange / 128.0);
	ray.opticalStep = ray.stepLength * info.sunExtinction * GAME_UNIT_TO_M;
	return ray;
}

float SampleProjectedShadowExtinction(ProjectedShadowRay ray, float3 direction, CloudLayer layer, float end)
{
	const float distance = end - 0.5 * ray.stepLength;
	return SampleShadowColumnExtinction(ray.origin + distance * direction, layer, 2.5, distance, ray.footprint);
}

float3 TraceProjectedCloudShadow(ProjectedShadowRay ray, float3 direction, CloudLayer layer)
{
	if (ray.steps == 0u)
		return float3(1.0, 1.0, 1e30);
	float depth = 0.0;
	float tailDepth = 0.0;
	float firstCloud = 1e30;
#		ifdef NO_CLOUD_STORMS
	[loop]
#		else
	[fastopt]
#		endif
		for (uint step = 0u; step < ray.steps && (ray.hasTail ? min(depth, tailDepth) : depth) < 16.0; ++step)
	{
		// March from the receiver so an opaque column can exit early.
		const float end = ray.start + (step + 1.0) * ray.stepLength;
		const float tailFraction = saturate((end - ray.boxExit) / ray.stepLength);
		if (depth >= 16.0 && tailFraction <= 0.0)
			continue;
		const float extinction = SampleProjectedShadowExtinction(ray, direction, layer, end);
		const float opticalDepth = extinction * ray.opticalStep;
		if (extinction > 1e-5)
			firstCloud = min(firstCloud, end - ray.stepLength);
		depth += opticalDepth;
		tailDepth += opticalDepth * tailFraction;
	}
	return float3(exp(-depth), exp(-tailDepth), firstCloud + dot(ray.origin, direction));
}

#		ifdef NO_CLOUD_STORMS
// Four adjacent columns per group, with sixteen lanes evaluating each
// column's density. Leave the sun-to-receiver accumulation in its original
// order so every boundary has the same quadrature.
static const uint ProjectedAPColumnsPerGroup = 4u;
static const uint ProjectedAPSamplesPerColumn = 64u / ProjectedAPColumnsPerGroup;
groupshared ProjectedShadowRay ProjectedAPColumns[ProjectedAPColumnsPerGroup];
groupshared float ProjectedAPExtinction[ProjectedShadowMaxSteps][ProjectedAPColumnsPerGroup];

void BuildProjectedAPColumn(uint lane, uint2 tile, uint2 dimensions, float2 center, VolumetricCloudData info)
{
	const uint localColumn = lane % ProjectedAPColumnsPerGroup;
	const uint localStep = lane / ProjectedAPColumnsPerGroup;
	const uint2 column = uint2(tile.x * ProjectedAPColumnsPerGroup + localColumn, tile.y);
	if (localStep == 0u)
		ProjectedAPColumns[localColumn] = MakeProjectedShadowRay(column, dimensions, center, info);
	GroupMemoryBarrierWithGroupSync();

	const ProjectedShadowRay ray = ProjectedAPColumns[localColumn];
	const float3 direction = info.dirlightDir;
	const CloudLayer layer = GetCloudLayer(info);
	[loop] for (uint step = localStep; step < ray.steps; step += ProjectedAPSamplesPerColumn)
	{
		const float end = ray.start + (step + 1.0) * ray.stepLength;
		ProjectedAPExtinction[step][localColumn] = SampleProjectedShadowExtinction(ray, direction, layer, end);
	}
	GroupMemoryBarrierWithGroupSync();

	if (localStep != 0u)
		return;
	RWProjectedAPShadow[uint3(column, 0)] = float(ray.steps);
	if (ray.steps == 0u) {
		RWCloudShadowMean[column + 1u] = float4(1.0, 1.0, 1e30, 0.0);
		return;
	}
	const float origin = dot(ray.origin, direction);
	RWProjectedAPShadow[uint3(column, 1)] = origin + ray.start;
	RWProjectedAPShadow[uint3(column, 2)] = ray.stepLength;
	RWProjectedAPShadow[uint3(column, ray.steps + 3u)] = 0.0;
	float depth = 0.0;
	float tailDepth = 0.0;
	float firstCloud = 1e30;
	[loop] for (uint i = 0u; i < ray.steps; ++i)
	{
		const uint step = ray.steps - 1u - i;
		const float end = ray.start + (step + 1.0) * ray.stepLength;
		const float extinction = ProjectedAPExtinction[step][localColumn];
		const float opticalDepth = extinction * ray.opticalStep;
		if (extinction > 1e-5)
			firstCloud = min(firstCloud, end - ray.stepLength);
		depth += opticalDepth;
		tailDepth += opticalDepth * saturate((end - ray.boxExit) / ray.stepLength);
		RWProjectedAPShadow[uint3(column, step + 3u)] = depth;
	}
	RWCloudShadowMean[column + 1u] = float4(exp(-depth), exp(-tailDepth), firstCloud + origin, 0.0);
}
#		endif

// One 8x8 spatial quadrature per height. Reuse complete local prefixes; where
// the finite box truncates a ray, integrate the actual curved cloud layer.
// Averaging exp(-tau), rather than tau, preserves clear gaps between clouds.
[numthreads(64, 1, 1)] void buildCloudShadowMean(uint lane : SV_GroupIndex, uint3 group : SV_GroupID) {
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	uint width, height;
	RWCloudShadowMean.GetDimensions(width, height);
	uint3 dims;
	TexShadowVolume.GetDimensions(dims.x, dims.y, dims.z);
	const float2 center = CloudShadowVolume::GridCenter(FrameBuffer::CameraPosAdjust.xy, info.shadowVolumeRange, dims.xy);
	// The other groups project the finite box's missing sun columns.
	if (group.x > 0u) {
		const uint2 dimensions = uint2(width - 1u, height - 1u);
#		ifdef NO_CLOUD_STORMS
		uint apWidth, apHeight, apDepth;
		RWProjectedAPShadow.GetDimensions(apWidth, apHeight, apDepth);
		if (apDepth >= ProjectedShadowMaxSteps + 4u && all(uint2(apWidth, apHeight) == dimensions)) {
			BuildProjectedAPColumn(lane, group.xy - uint2(1u, 0u), dimensions, center, info);
			return;
		}
#		endif
		const uint2 column = uint2((group.x - 1u) * 64u + lane, group.y);
		const ProjectedShadowRay ray = MakeProjectedShadowRay(column, dimensions, center, info);
		RWCloudShadowMean[column + 1u] = float4(TraceProjectedCloudShadow(ray, info.dirlightDir, GetCloudLayer(info)), 0.0);
		return;
	}
	const float2 uv = (float2(lane % 8u, lane / 8u) + 0.5) / 8.0;
	const float altitude = lerp(info.shadowVolumeBottom, info.shadowVolumeTop, float(group.y) / (height - 2u));
	const float3 pos = float3(center + (uv - 0.5) * info.shadowVolumeRange, altitude);
	const float3 direction = info.dirlightDir;
	const float2 outer = IntersectWeatherCloudBelow(pos, direction, info.shadowVolumeTop, info.cloudCurvatureRadius);
	const float2 inner = IntersectWeatherCloudBelow(pos, direction, info.shadowVolumeBottom, info.cloudCurvatureRadius);
	const float start = max(outer.x, 0.0);
	const float nearEnd = min(outer.y, max(inner.x, 0.0));
	const float farStart = max(start, inner.y);
	const float nearLength = max(nearEnd - start, 0.0);
	const float farLength = max(outer.y - farStart, 0.0);
	const float pathLength = nearLength + farLength;
	float transmittance = 1.0;
	if (pathLength > 0.0) {
		const float3 exitPosition = pos + direction * (farLength > 0.0 ? outer.y : nearEnd);
		const float2 exitUv = (exitPosition.xy - center) / info.shadowVolumeRange + 0.5;
		const float z = (pos.z - info.shadowVolumeBottom) / max(info.shadowVolumeTop - info.shadowVolumeBottom, 1.0);
		// Keep the linear-filter footprint off incomplete side prefixes too.
		const float2 margin = 2.0 / float2(dims.xy);
		if (z >= 0.0 && z <= 1.0 && exitPosition.z >= info.shadowVolumeBottom && exitPosition.z <= info.shadowVolumeTop + 1.0 && all(exitUv >= margin) && all(exitUv <= 1.0 - margin)) {
			transmittance = TexShadowVolume.SampleLevel(TransmittanceSampler, float3(uv, z), 0);
		} else {
			const float stepLength = pathLength / 32.0;
			float opticalDepth = 0.0;
			// FXC's loop analysis is expensive for storm/voxel density bodies.
			// fastopt preserves their DXBC while avoiding speculative loop work.
#		ifdef NO_CLOUD_STORMS
			[loop]
#		else
			[fastopt]
#		endif
				for (uint step = 0u; step < 32u; ++step)
			{
				const float distanceInCloud = (step + 0.5) * stepLength;
				const float distanceAlongRay = distanceInCloud < nearLength ? start + distanceInCloud : farStart + distanceInCloud - nearLength;
				const float density = SampleShadowColumnExtinction(pos + direction * distanceAlongRay, GetCloudLayer(info), 2.0, 2000.0,
					max(stepLength * length(direction.xy), info.shadowVolumeRange / min(dims.x, dims.y)));
				opticalDepth += density * stepLength * info.sunExtinction * GAME_UNIT_TO_M;
			}
			transmittance = exp(-max(opticalDepth, 0.0));
		}
	}
	ShadowMeanSamples[lane] = transmittance;
	GroupMemoryBarrierWithGroupSync();
	[unroll] for (uint stride = 32u; stride > 0u; stride >>= 1u)
	{
		if (lane < stride)
			ShadowMeanSamples[lane] += ShadowMeanSamples[lane + stride];
		GroupMemoryBarrierWithGroupSync();
	}
	if (lane == 0u) {
		RWCloudShadowMean[uint2(0, group.y + 1u)] = float4(saturate(ShadowMeanSamples[0] / 64.0), 0, 0, 0);
		if (group.y == 0u) {
			float3 across, up;
			float2 size;
			CloudShadowVolume::LightPlane(direction, info.shadowVolumeRange, across, up, size);
			const float3 camera = FrameBuffer::CameraPosAdjust.xyz - float3(0, 0, info.bottomZ);
			const float2 projection = CloudShadowVolume::ProjectedGridCenter(camera, across, up, size, uint2(width - 1u, height - 1u));
			RWCloudShadowMean[uint2(0, 0)] = float4(info.shadowVolumeBottom, info.shadowVolumeTop, info.cloudCurvatureRadius, 2);
			RWCloudShadowMean[uint2(1, 0)] = float4(direction, info.lowestCloudAltitude);
			RWCloudShadowMean[uint2(2, 0)] = float4(center, info.shadowVolumeRange, 0);
			RWCloudShadowMean[uint2(3, 0)] = float4(projection, 0, 0);
		}
	}
}
#	endif  // CLOUD_MAIN_DISPATCH
#endif      // CLOUD_REPROJECT
