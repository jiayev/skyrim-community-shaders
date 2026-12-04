// Community Shaders
// Authors: Profjack, Jiaye
//
// References: Nubis Evolved (2022), Nubis Cubed (2023).

#define PHYSICAL_SKY_VOLUMETRICS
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

Texture3D<unorm float4> TexCloudShapeNoise : register(t4);

Texture2D<float4> TexCloudAtmosphereMs : register(t8);
Texture2D<float2> TexCirrusWeather : register(t9);
Texture2D<float4> TexCirrusPatterns : register(t10);
Texture2D<unorm float2> TexCloudProfileLUT : register(t11);
Texture2D<unorm float3> TexCloudAdjustmentLUT : register(t12);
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

bool CloudViewHasSignal(float direct, float ambient)
{
	return direct > CloudStoredTransmissionCutoff || ambient > CloudScatteringCutoff;
}

bool CloudSolarReconstructionRay(float3 direction, VolumetricCloudData info)
{
	const float discRadius = SharedData::physSkyData.diskAngularRadius[CloudDiskIndex()];
	const float2 projection = abs(float2(FrameBuffer::CameraProj[0][0], FrameBuffer::CameraProj[1][1]));
	// One four-pixel trace stride plus up to two pixels of filtering.
	const float discRim = length(12.0 / max(info.activeFrameDim * projection, 1.0));
	return dot(direction, info.dirlightDir) >= cos(discRadius + discRim);
}

float WeatherCloudTailTransmissionLimit(VolumetricCloudData info)
{
	const float reduced = 1.0 - info.msAlbedo * (1.0 - info.lowCloudPhase.w);
	return exp(-max(-log(1e-4), -log(0.004) / max(reduced, 1e-5)));
}

float CloudTemporalMarchHash(float2 pixel, float frame)
{
	const float3 seed = frac(float3(pixel, frame) * 0.1031);
	const float scramble = dot(seed, seed.zyx + 31.32);
	return frac((seed.y + seed.x + scramble * 2.0) * (scramble + seed.z));
}

float CloudSpatialMarchHash(float2 position)
{
	const float2 seed = frac(position * 0.1031);
	const float scramble = dot(seed.xyx, seed.yxx + 19.19);
	return frac((seed.y + seed.x + scramble * 2.0) * (scramble + seed.x));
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
	float shaping_start;
	float2 altitude;
	float top_type;
	float bottom_type;
	float storm;
	float rawStorm;
	bool stormVolume;
	uint stormIndex;
	float stormBlend;
	float replacement;
#ifdef CLOUD_VOXELS
	float voxelBlend;
	float voxelDensityScale;
#endif
#ifndef NO_CLOUD_STORMS
	float stormActivation;
	float plumeCoordinate;
	float plumeDensity;
	float2 plumeEnvelope;
#	ifndef VOLCANIC_STORMS_ONLY
	float stormDensity;
	float stormAlbedo;
	float2 stormAmbientPhase;
	float3 stormEmission;
	uint stormSecondaryIndex;
	float stormSecondaryBlend;
#	endif
#endif
};

void initCloudMaterialSample(out CloudMaterialSample ndf)
{
	ndf = (CloudMaterialSample)0;
#ifndef NO_CLOUD_STORMS
	ndf.plumeDensity = 1.0;
#endif
}

bool IsVolcanic(CloudStormData storm);

float CloudNdfProfile(inout CloudMaterialSample ndf)
{
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	const float top = TexCloudProfileLUT.SampleLevel(TransmittanceSampler, float2(ndf.top_type, ndf.height_fraction), 0).g;
	float expandedTop = top;
	[branch] if (info.topExpansion > 0.0)
		expandedTop = TexCloudAdjustmentLUT.SampleLevel(TransmittanceSampler, float2(ndf.top_type, ndf.height_fraction), 0).r;
	const float bottom = TexCloudProfileLUT.SampleLevel(TransmittanceSampler, float2(ndf.bottom_type, ndf.height_fraction), 0).r;
	// The eruption's authored top types must not inherit the weather's anvil
	// expansion, which otherwise turns low type values into full-height columns.
	float topProfile = ndf.stormVolume && IsVolcanic(CloudStorms[ndf.stormIndex]) ? top : lerp(top, max(top, expandedTop), info.topExpansion);
	[branch] if (ndf.storm > 0.15 && (!ndf.stormVolume || !IsVolcanic(CloudStorms[ndf.stormIndex])))
		topProfile = max(top, TexCloudProfileLUT.SampleLevel(TransmittanceSampler, float2(ndf.top_type, 1.0 - ndf.height_fraction), 0).g);
	const float verticalProfile = max(topProfile * bottom, 0.0);
	const float heightFade = saturate(ndf.height_fraction / info.coverageHeightRange);
	const float exponent = lerp(lerp(lerp(info.coverageBottomPower, 1.0, heightFade), 1.0, saturate((ndf.storm - 0.15) * 20.0)), 1.0, heightFade);
	const float coverageProfile = pow(ndf.coverage, exponent);
	return verticalProfile * coverageProfile;
}

struct WeatherOpticalSample
{
	float2 edge;        // Unclamped erosion ramp for base and anvil
	float2 extinction;  // Inverse metres
	float2 power;       // Density exponent of the erosion ramp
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
	float3 noise_coordinates;
	float eye_distance;
	float light_density;
	WeatherOpticalSample weather;
	float weather_height_fraction;
	float3 storm_displacement;
};

#include "PhysicalSky/WeatherCloudShape.hlsli"

float4 SampleCloudStormNoise(float3 positionMeters, float height, float mip, uint index, CloudMaterialSample ndf);

float2 WeatherFieldPosition(float2 position, VolumetricCloudData info)
{
	return (position - info.noiseWindOffset) * GAME_UNIT_TO_M;
}

float4 SampleCloudWeather(float2 fieldMeters, VolumetricCloudData info)
{
	return SampleCloudWeatherMap(fieldMeters * (info.weatherFrequency * GAME_UNITS_PER_METER) - ProfileOriginUV, FiniteCloudWeather);
}

// Both offsets are measured from the lower of the two configured layer bases.
float2 WeatherLayerBaseOffsets(VolumetricCloudData info)
{
	return max(float2(-info.weatherBaseDeltaMeters, info.weatherBaseDeltaMeters), 0.0);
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
	const float stormSupport = WeatherTypeProperties(weather.w, 1u).y;
	const float lowTop = bases.x + max(weather.x > 0.0 ? lowSupport * WeatherLayerDepthMeters.x : 0.0, columnDepth);
	const float stormTop = bases.y + stormSupport * WeatherLayerDepthMeters.y;
	const bool ordinary = weather.x > 0.0 || columnDepth > 0.0;
	const float top = max(ordinary ? lowTop : 0.0, weather.z > 0.0 ? stormTop : 0.0);
	const float bottom = min(ordinary ? bases.x : top, weather.z > 0.0 ? bases.y : top);
	return base + GAME_UNITS_PER_METER * float2(bottom, top);
}

#ifndef NO_CLOUD_STORMS
float sampleCloudDensityFromContext(
	inout CloudDensityContext density_context, float mipBias, float minimumMip)
{
	density_context.light_density = 0.0;
	const CloudMaterialSample ndf = density_context.ndf;
	if (!ndf.in_layer || ndf.dimension_profile <= 1e-10)
		return 0.0;

	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	const bool risingBillows = IsVolcanic(CloudStorms[ndf.stormIndex]);
	const float biasedMip = risingBillows ? mipBias : floor(ndf.dimension_profile * 3.0 + mipBias);
	const float mip = max(biasedMip, min(minimumMip, biasedMip + 1.0));
	float4 noise = 0.0;
	[branch] if (info.skipShapeNoise == 0u)
		noise = SampleCloudStormNoise(density_context.noise_coordinates, ndf.height_fraction, mip, ndf.stormIndex, ndf);
	float profile = ndf.dimension_profile;
#	ifndef NO_CLOUD_STORMS
	if (risingBillows) {
		// G is generated by the local Alligator kernel. Use its large cells to
		// displace the carrier surface in both directions, before fine erosion.
		// A clipped gain makes every value above .4 the same displacement,
		// flattening the lobe tips onto an offset copy of the carrier surface.
		// Keep the full Alligator range; sqrt also matches the rounded noise mix.
		const float lobe = info.skipShapeNoise != 0u ? 0.0 : ndf.plumeEnvelope.y * (sqrt(noise.g) - .35);
		profile *= saturate((lobe - ndf.plumeEnvelope.x) / 90.0 + .5);
		density_context.ndf.dimension_profile = profile;
	}
#	endif
	const float eroded = info.skipShapeNoise != 0u ? saturate(profile) :
	                                                 ReconstructCloudNoiseDensity(noise, profile, ndf.top_type, ndf.height_fraction, density_context.eye_distance, ndf.storm, risingBillows);
#	ifdef VOLCANIC_STORMS_ONLY
	const float densityScale = CloudStorms[ndf.stormIndex].driftDensity.z * ndf.plumeDensity;
#	else
	const float densityScale = ndf.stormDensity * ndf.plumeDensity;
#	endif
	float lightDensity;
	const float density = ShapeCloudBaseDensity(eroded, ndf.height_fraction, info.bottomDensityWidth, info.bottomDensityPower,
							  ndf.shaping_start, ndf.rawStorm, lightDensity, risingBillows) *
	                      densityScale;
	density_context.light_density = risingBillows ? density : lerp(density, lightDensity * densityScale, ndf.stormActivation);
	return density;
}
#endif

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

WeatherOpticalSample SampleWeatherOptics(float3 pos, CloudLayer cloud, WeatherDensityParameters parameters, float mip, uint layers,
	out float4 weather, out float3 body, out float3 anvil, out float2 peak, out float2 height, float minimumDetailMip, bool needDryEdge = true,
	float guideEdge = -2.0)
{
	WeatherOpticalSample optical;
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
#ifndef WEATHER_COLUMNS_ONLY
	const float2 map = field * parameters.weatherFrequency;
#	ifdef WEATHER_EMPTY_BOUNDS
	[branch] if ((FiniteCloudWeather & WeatherColumnsOnly) == 0u)
#	endif
		weather = SampleCloudWeatherMap(map - ProfileOriginUV, FiniteCloudWeather);
#endif
	const float2 columnMap = field * ColumnFrequency - ColumnOriginUV;
#ifdef WEATHER_PROFILES_ONLY
	const float4 column = 0.0;
#else
	const float4 column = (layers & 1u) != 0u ? SampleCloudColumnMap(columnMap, FiniteCloudWeather, parameters.useColumnCache) : 0.0;
#endif
#ifdef WEATHER_COLUMNS_ONLY
	// The weather producer publishes a zero profile map for this variant.
	const bool baseActive = false;
	const bool anvilActive = false;
#else
	const bool baseActive = (layers & 1u) != 0u && weather.x > 0.0 && relativeAltitude <= parameters.thickness.x;
	const bool anvilActive = (layers & 2u) != 0u && weather.z > 0.0 && relativeAltitude <= parameters.thickness.y;
#endif
#ifdef WEATHER_PROFILES_ONLY
	const bool bodyAtlas = false;
#else
	const bool bodyAtlas = (layers & 1u) != 0u && (FiniteCloudWeather & WeatherHasBody) != 0u && all(abs(columnMap) < 0.5);
#endif
	if (!baseActive && !anvilActive && column.x <= 0.0 && !bodyAtlas)
		return optical;

	const float3 radial = WeatherNoiseDirection(field);
	const float3 detailPosition = float3(field, relativeAltitude * GAME_UNIT_TO_M);
	// Keep the footprint in coarse-band texels until each band chooses its
	// own mip. A quarter of a coarse texel is a full fine-band texel.
	const float detailMip = max(minimumDetailMip, log2(max(0.25, distance(pos, parameters.eye) * parameters.detailTexelsPerUnit)));
	float2 baseErosion = float2(-1.0, 1.0), anvilErosion = baseErosion;
	const ConvectiveEnvironment transport = { parameters.weatherFrequency, ProfileOriginUV, TransportPhase, FiniteCloudWeather };
	if (baseActive)
		body = SampleWeatherLayer(weather.xy, 0u, parameters.baseOffsetsMeters.x, radial, detailPosition, parameters.shaping, mip, detailMip, parameters.skipNoise, transport, baseErosion);
	if (anvilActive)
		anvil = SampleWeatherLayer(weather.zw, 1u, parameters.baseOffsetsMeters.y, radial, detailPosition, parameters.shaping, mip, detailMip, parameters.skipNoise, transport, anvilErosion);
	peak = WeatherPeakExtinction(float2(body.z, anvil.z), weather.y, parameters.peakExtinction);
	height = (detailPosition.z - parameters.baseOffsetsMeters) / WeatherLayerDepthMeters;
	optical.edge = float2(baseErosion.x, anvilErosion.x);
	optical.power = float2(baseErosion.y, anvilErosion.y);
	optical.extinction = float2(body.x, anvil.x) * peak;
#ifdef WEATHER_VIEW_GUIDE_PASSES
	// The guide only asks whether any profile or column covers this sample.
	if (guideEdge > -1.0 && (any(optical.edge >= guideEdge) || any(optical.extinction > 0.0)))
		return optical;
#endif
	[branch] if (column.x > 0.0 || bodyAtlas)
	{
		const float depth = WeatherColumnDepth(column.rgb);
		const float3 position = float3(field, detailPosition.z - parameters.baseOffsetsMeters.x);
		const ConvectiveEnvironment columns = { ColumnFrequency, ColumnOriginUV, TransportPhase, FiniteCloudWeather };
		// A dry column can still contribute to the optical edge of a wet
		// profile sample. Keep that edge whenever the stratum carries water.
		const bool keepColumnEdge = needDryEdge || any(optical.extinction > 0.0);
		const float2 sample = SampleWeatherColumnLayer(column, depth, position, parameters.shaping, mip, detailMip, parameters.skipNoise, columns, keepColumnEdge, guideEdge);
		const float columnExtinction = sample.x * parameters.peakExtinction.y;
		const float weight = columnExtinction / max(columnExtinction + optical.extinction.x, 1e-12);
		body.y = lerp(body.y, saturate(sample.y), weight);
		peak.x = lerp(peak.x, parameters.peakExtinction.y, weight);
		height.x = lerp(height.x, saturate(position.z / max(depth, 1e-6)), weight);
		weather.xy = lerp(weather.xy, float2(max(column.x, saturate(sample.x)), saturate(column.z / max(column.x, 1e-8))), weight);
		optical.edge.x = max(optical.edge.x, sample.y);
		optical.power.x = lerp(optical.power.x, 1.0, weight);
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
	context.ndf.top_type = lerp(weather.y, weather.w, layerBlend);
	context.ndf.altitude = float2(info.lowCloudBaseAltitude + lerp(parameters.baseOffsetsMeters.x, parameters.baseOffsetsMeters.y, layerBlend) * GAME_UNITS_PER_METER,
		lerp(info.weatherBaseTopAltitude, info.weatherStormTopAltitude, layerBlend));
	context.weather_height_fraction = context.ndf.height_fraction;
	context.light_density = density;
	return context.light_density;
}

#if defined(BUILD_WEATHER_BOUNDS) || defined(WEATHER_EMPTY_BOUNDS)
#	include "PhysicalSky/WeatherCloudBounds.hlsli"
#endif

#ifdef CLOUD_VOXELS
#	define sampleCloudDensity sampleNonVoxelCloudDensity
#endif
#include "PhysicalSky/CloudStorm.hlsli"
#ifdef CLOUD_VOXELS
#	undef sampleCloudDensity
#endif
#include "PhysicalSky/CloudVoxel.hlsli"

#include "PhysicalSky/MidCloud.hlsli"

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

#include "PhysicalSky/WeatherCloudLight.hlsli"
#if defined(CLOUD_MAIN_DISPATCH) && defined(NO_CLOUD_STORMS) && !defined(CLOUD_VOXELS) && !defined(CLOUD_REFLECTION)
#	define WEATHER_VIEW
#endif
#include "PhysicalSky/CloudLighting.hlsli"
#include "PhysicalSky/WeatherSunColumns.hlsli"

struct VolumetricCloudResult
{
	float2 lightning;
	float3 transmittance;
	float3 lum;
	float cloud_depth;
	float2 motionMetadata;
	float4 stormMotion;
	float layerPrefix;
#ifdef CLOUD_REFLECTION
	float3 transportLum;
	float4 weatherTransport;
	float2 rawTransmission;
	float4 integralWeights;
#endif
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

#ifdef CLOUD_REFLECTION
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
#endif

bool CloudIntervalContains(CloudRaySegments segments, float distance)
{
	return (distance >= segments.nearSegment.x && distance < segments.nearSegment.y) ||
	       (distance >= segments.farSegment.x && distance < segments.farSegment.y);
}

#include "PhysicalSky/CloudAmbient.hlsli"

#ifdef WEATHER_VIEW_GUIDED
#	include "PhysicalSky/WeatherViewGuide.hlsli"
#endif

#ifdef WEATHER_VIEW
// Advance whole geometric intervals across an empty span while preserving the
// original distance-dependent stepping phase.
float WeatherGeometricAdvance(float gap, float step, float rate)
{
	const float growth = log2(1.0 + rate);
	const float count = max(0.0, floor(log2(1.0 + gap * rate / step) / growth) - 1.0);
	return step * (exp2(count * growth) - 1.0) / rate;
}

float SampleWeatherStratum(float3 eye, float3 direction, float t, CloudLayer layer, VolumetricCloudData info,
	WeatherDensityParameters parameters, out CloudDensityContext sample, bool occupied = true, float mipBias = 0.0)
{
	const float3 pos = eye + direction * t;
	float density = 0.0;
	sample = (CloudDensityContext)0;
#	if defined(WEATHER_COLUMNS_ONLY) && defined(WEATHER_KEEP_VIEW_PHASE)
	[branch] if (occupied)
		density = sampleWeatherCloudDensity(pos, layer, mipBias, t * GAME_UNIT_TO_M, 0.0, sample, 3u, false);
#	else
#		if defined(WEATHER_EMPTY_BOUNDS)
	[branch] if (!CloudWeatherEmptyAt(pos, layer, info, parameters))
#		endif
		density = sampleWeatherCloudDensity(pos, layer, mipBias, t * GAME_UNIT_TO_M, 0.0, sample, 3u, false, parameters.useColumnCache);
#	endif
	return density;
}
#endif

VolumetricCloudResult RenderVolumetricCloudRay(float3 direction, float3 eye, float sceneDistance, float apShadow, float angularFootprint,
	float2 raySegment = float2(0.0, 1.0), float2 marchJitter = 0.5, uint2 tracePixel = 0u)
{
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	VolumetricCloudResult result;
	result.lightning = 0.0;
	result.transmittance = 1.0;
	result.lum = 0.0;
#ifdef CLOUD_REFLECTION
	result.transportLum = 0.0;
	result.weatherTransport = float4(0, 0, 0, 1);
	result.rawTransmission = 1.0;
	result.integralWeights = 0.0;
#endif
	result.motionMetadata = 0.0;
	result.stormMotion = 0.0;
	result.layerPrefix = 0.0;
	bool sceneLimited = sceneDistance > 0.0;
	const float3 planetEye = eye + float3(-FrameBuffer::CameraPosAdjust.xy, info.planetRadius);
	const float2 ground = IntersectSpherePair(planetEye, direction, info.planetRadius);
	if (dot(planetEye, direction) < 0.0 && ground.y > 0.0) {
		sceneDistance = sceneLimited ? min(sceneDistance, max(ground.x, 0.0)) : max(ground.x, 0.0);
		sceneLimited = true;
	}
	CloudRaySegments bounds = GetWeatherRaySegments(eye, direction, info);
	[branch] if (RegionalViewRange > info.rayMarchRange)
	{
		const float2 far = float2(info.rayMarchRange, sceneLimited ? min(RegionalViewRange, sceneDistance) : RegionalViewRange);
		bool traceFar = far.y > far.x;
#ifdef WEATHER_EMPTY_BOUNDS
		if (traceFar)
			traceFar = RegionalStormVisible(eye, direction, far.x, far.y, info);
#endif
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
		const float end = max(stormInterval.y, max(low.nearSegment.y, low.farSegment.y));
		low.nearSegment = float2(start, end);
		low.farSegment = 0.0;
	}
	if (sceneLimited) {
		low.nearSegment.y = max(low.nearSegment.x, min(low.nearSegment.y, sceneDistance));
		low.farSegment.y = max(low.farSegment.x, min(low.farSegment.y, sceneDistance));
	}
#ifdef CLOUD_REFLECTION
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
#endif
	low.nearLength = low.nearSegment.y - low.nearSegment.x;
	low.length = low.nearLength + (low.farSegment.y - low.farSegment.x);
	result.cloud_depth = info.rayMarchRange;
	if (bounds.length > 0.0)
		result.cloud_depth = bounds.nearSegment.x > 50.0 * GAME_UNITS_PER_METER ? bounds.nearSegment.x : bounds.nearSegment.y;
	if (stormRay)
		result.cloud_depth = min(result.cloud_depth, stormInterval.x);

	if (low.length <= 0.0)
		return result;

	const float phase = CloudLowPhase(direction);
	const bool ambientEnabled = info.ambientStrength > 0.0 && (info.msAlbedo > 0.0 || CloudStormCount() > 0u);
	float ambientTransmittance = 1.0;
	const CloudLayer layer = GetCloudLayer(info);
#ifdef WEATHER_VIEW
	float2 weatherJitter = marchJitter;
#	ifndef WEATHER_NO_DIRECTIONAL_LIGHT
	const float sunCosine = clamp(dot(direction, info.dirlightDir), -1.0, 1.0);
	// Forward scattering magnifies changes in the march phase when a fixed
	// world ray moves between screen pixels. Use midpoint strata near the sun.
	weatherJitter = lerp(weatherJitter, 0.5, smoothstep(0.990, 0.9945, sunCosine));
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
#	endif
#else
	const WeatherSolarDisk solarDisk = MakeWeatherSolarDisk(layer, direction);
#endif
	float waterViewDepth = 0.0;
#ifndef WEATHER_VIEW
	float otherViewDepth = 0.0;
	const float reducedWeather = 1.0 - info.msAlbedo * (1.0 - info.lowCloudPhase.w);
#endif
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
#if defined(WEATHER_VIEW) || defined(CLOUD_REFLECTION)
	float3 weatherEnvironment = 0.0;
#endif
#ifndef CLOUD_REFLECTION
#	ifndef WEATHER_VIEW
	const CloudAerialRay air = MakeCloudAerialRay(direction);
#	endif
	float3 foregroundAir = 0.0;
#	ifdef WEATHER_VIEW
	float3 weatherRadiance = 0.0;
	float2 airOcclusion = 0.0;
	float2 airRadiance = 0.0;
#		ifndef WEATHER_NO_DIRECTIONAL_LIGHT
	float2 directScatterAccum = 0.0;
	// Refine two ranges of foreground opacity after the view march, with the
	// original per-stratum source retained for thin fragments and at low sun.
	const float directRefinement = smoothstep(0.22, 0.38, info.dirlightDir.z) * (1.0 - diskWeight);
	WeatherDirectVisibilityMoments directFront = (WeatherDirectVisibilityMoments)0;
	WeatherDirectVisibilityMoments directBack = (WeatherDirectVisibilityMoments)0;
	const uint maxSolarBlocks = 6u;
	float2 solarBlocks[maxSolarBlocks];
	uint solarBlockCount = 0u;
	float2 solarBlock = 0.0;
	float blockBegin = 0.0;
#		endif
#	endif
#endif
#if defined(CLOUD_MAIN_DISPATCH) && !defined(CLOUD_VOXELS) && !defined(WEATHER_VIEW)
	float lightDepth = 0.0;
	float lightDepthEnd = -1.0;
	uint lightMaterial = 0xffffffffu;
#endif
#ifdef WEATHER_VIEW
	WeatherDensityParameters weatherParameters = MakeWeatherDensityParameters(info);
	const float sheetDistance = info.cirrusEnabled != 0u && info.middleLayer.z <= 0.0 && info.voxelCount == 0u && info.stormCount == 0u ?
	                                CirrusSheetDistance(eye, direction) :
	                                -1.0;
	float foregroundOpacity = 0.0;
#	ifdef WEATHER_VIEW_GUIDED
	WeatherGuideCursor guide = { ~0u, ~0u, 0.0, 0.0 };
#	endif
#	ifdef WEATHER_MIXED_VIEW_GUIDED
	weatherParameters.useColumnCache = true;
	// Clipped edge tiles have no neighboring rays beyond the viewport.
	const bool allowGuide = all(tracePixel >= WeatherGuideTile) &&
	                        all(tracePixel + WeatherGuideTile < uint2(info.lowFrameDim));
#	endif
#	if defined(WEATHER_COLUMN_CACHE) || defined(WEATHER_MIXED_VIEW_GUIDED)
	// Even subnormal transmission is visible against a solar disc.
	const float tailLimit = CloudSolarReconstructionRay(direction, info) ?
	                            CloudStoredTransmissionCutoff :
	                            WeatherCloudTailTransmissionLimit(info);
#	endif
	// Both modes march in metres. The checkerboard changes the traced
	// pixel, never the sample lattice or the world density used by that ray.
	const float stepScale = UsePerformanceCloudSteps != 0u ? 4.0 : 1.8;
	const float stepGrowthRate = stepScale * info.marchStepScale * (60.0 / 16384.0);
#endif
	[loop] for (uint interval = 0u; interval < 2u && CloudViewHasSignal(transmittance, ambientEnabled ? ambientTransmittance : 0.0); ++interval)
	{
		const float2 segment = interval == 0u ? low.nearSegment : low.farSegment;
		const float begin = segment.x;
		const float end = segment.y;
		if (end <= begin)
			continue;
#ifdef WEATHER_VIEW
		float distance = begin;
#	if defined(WEATHER_COLUMNS_ONLY) && defined(WEATHER_EMPTY_BOUNDS) && !defined(WEATHER_KEEP_VIEW_PHASE)
		const float first = FirstWeatherColumnTile(eye, direction, begin, end, info);
		if (first >= end)
			continue;
		const float firstStep = stepScale * CloudViewStep(begin, 0.0);
		if (first > begin + firstStep)
			distance += WeatherGeometricAdvance(first - begin, firstStep, stepGrowthRate);
#	endif
#	if defined(WEATHER_COLUMN_CACHE) || defined(WEATHER_MIXED_VIEW_GUIDED)
		const float storedTransmissionCutoff = 0.012;
#	else
		const float storedTransmissionCutoff = CloudStoredTransmissionCutoff;
#	endif
#	ifdef WEATHER_VIEW_GUIDED
		// Keep native samples near the viewer and at both shell intersections.
		const float nearRim = max(250.0 * GAME_UNITS_PER_METER, WeatherGuideDistance(WeatherGuideBin(begin) + WeatherGuideRim));
		const float farRim = WeatherGuideDistance(uint(max(int(WeatherGuideBin(min(end, info.rayMarchRange))) - int(WeatherGuideRim), 0)));
#	endif
		uint inCloud = 0u;
#	ifndef WEATHER_NO_DIRECTIONAL_LIGHT
		const float broad = info.lowCloudPhase.w;
		const float reduced = 1.0 - info.msAlbedo * (1.0 - broad);
		const float firstBroad = broad * broadPhase;
		const bool wantSolar = info.msStrength > 0.0 && info.msAlbedo > 0.0;
#	endif
		[loop] while (distance < end && transmittance > storedTransmissionCutoff)
		{
			const float stepBegin = distance;
			const float marchEnd = RegionalViewRange > info.rayMarchRange && distance < info.rayMarchRange ? min(end, info.rayMarchRange) : end;
			const float rawStep = stepScale * CloudViewStep(stepBegin, 0.0);
			const float distBoost = 1.0 + 0.45 * saturate(stepBegin * (GAME_UNIT_TO_M / 18000.0));
			const float opacityBoost = 1.0 + 1.5 * saturate(1.0 - 2.0 * transmittance);
			const float fineStep = rawStep * (0.76 * distBoost * opacityBoost);
			const float coarseStep = rawStep * 3.4;
			const bool searching = (inCloud == 0u);
			const float curStep = min(marchEnd - stepBegin, searching ? coarseStep : fineStep);
#	ifdef WEATHER_VIEW_GUIDED
			if (stepBegin >= nearRim && stepBegin + curStep < farRim &&
#		ifdef WEATHER_MIXED_VIEW_GUIDED
				allowGuide &&
#		endif
				WeatherGuideClear(tracePixel, stepBegin, stepBegin + curStep, guide)) {
				distance = min(marchEnd, max(stepBegin + 1.0, min(guide.clearEnd, farRim)));
				inCloud = 0u;
				continue;
			}
#	endif
			const float t = stepBegin + curStep * (stepBegin * GAME_UNIT_TO_M < 250.0 ? weatherJitter.x : weatherJitter.y);
			bool occupied = true;
#	if defined(WEATHER_COLUMNS_ONLY) && defined(WEATHER_KEEP_VIEW_PHASE)
			occupied = !CloudWeatherEmptyAt(eye + direction * t, layer, info, weatherParameters);
#	endif
			CloudDensityContext sample;
			const float density = SampleWeatherStratum(eye, direction, t, layer, info, weatherParameters, sample, occupied, searching ? 8.0 : 0.0);
			if (searching) {
				if (density > 0.0) {
					inCloud = 6u;
					distance = stepBegin;
					continue;
				}
				distance = stepBegin + curStep;
				continue;
			}
			distance = stepBegin + curStep;
			if (density <= 0.0) {
				inCloud -= 1u;
				continue;
			}
			inCloud = 6u;
			const float3 pos = eye + direction * t;
			const float tau = density * (info.viewExtinction * curStep * GAME_UNIT_TO_M);
			const float transmission = exp(-tau);
			const float opacity = CloudOpacity(tau);
			const float weight = transmittance * opacity;
			if (stepBegin < sheetDistance) {
				const float frontFraction = (sheetDistance - stepBegin) / curStep;
				foregroundOpacity += frontFraction >= 1.0 ? weight : transmittance * CloudOpacity(tau * frontFraction);
			}
			const float height = sample.ndf.height_fraction;
#	ifndef WEATHER_NO_DIRECTIONAL_LIGHT
			float reducedInterval = 0.0;
			float reducedTrans = 0.0;
			[branch] if (wantSolar)
			{
				reducedInterval = CloudOpacity(reduced * tau) / reduced;
				reducedTrans = exp(-reduced * waterViewDepth);
				const float worldWeight = reducedTrans * info.msStrength * reducedInterval * broad;
				// Keep front blocks local so their centroids cannot cross large empty
				// gaps. The last block carries any remaining depth after the lookup budget.
				const float maxSpan = max(360.0 * GAME_UNITS_PER_METER, 0.035 * t);
				if (solarBlockCount < maxSolarBlocks - 1u && solarBlock.y > 0.0 && t - blockBegin > maxSpan) {
					solarBlocks[solarBlockCount++] = solarBlock;
					solarBlock = 0.0;
				}
				if (solarBlock.y == 0.0)
					blockBegin = t;
				solarBlock += worldWeight * float2(t, 1.0);
			}
#	endif
			if (transmittance <= CloudScatteringCutoff) {
				// Only extinction is needed to occlude a bright background behind the cloud.
				airOcclusion += weight * float2(t, 1.0);
#	ifndef WEATHER_NO_DIRECTIONAL_LIGHT
				waterViewDepth += tau;
#	endif
				transmittance *= transmission;
				continue;
			}
#	ifndef WEATHER_NO_DIRECTIONAL_LIGHT
			float3 columnUVW = 0.0;
			float columnWeight = 0.0;
			[branch] if (SunColumnWeight > 0.0)
				columnWeight = WeatherSunColumnLookup(pos + (SunColumnHandoff * GAME_UNITS_PER_METER) * info.dirlightDir, columnUVW);
			float2 sun = 0.0;
			[branch] if (columnWeight < 1.0)
			{
				[branch] if (transmittance > 0.18)
				{
					sun = WeatherCloudSunlightLean(pos, diskMinMid, diskRadius, diskWeight, grazing, sample.weather, info, layer, weatherParameters);
				}
				else
				{
					const float3 uvw = WeatherSunUVW(pos, WeatherLightGrid);
					const float tail = WeatherSunInsideGrid(uvw) ? WeatherDecodeSunColumn(TexWeatherDirectLight.SampleLevel(TransmittanceSampler, uvw, 0u).r) : 0.0;
					sun = WeatherSolarResponse(tail * info.sunExtinction, info);
				}
				[branch] if (grazing > 0.0 && sun.y > 0.004)
				{
					const float blockerDepth = WeatherSolarBlockerDepth(pos, info);
					const float2 nearby = WeatherSolarResponse(blockerDepth, info);
					sun = lerp(sun, min(sun, nearby), grazing);
				}
			}
			[branch] if (columnWeight > 0.0)
			{
				const float cutoff = wantSolar ? max(9.21, 5.52 / reduced) : 9.21;
				const float2 refined = WeatherSunColumnTransmission(pos, columnUVW, density, info, layer, weatherParameters, cutoff, diskWeight);
				sun = lerp(sun, refined, columnWeight);
			}
			const float directWeight = WeatherDirectScatterWeight(density, tau, opacity);
			float stepScalar = transmittance * opacity * directWeight * phase * sun.x;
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
			[branch] if (wantSolar)
			{
				const float msDist = -log(max(sun.x, 1e-30)) + waterViewDepth + tau * WeatherAbsorptionCentroid(tau, transmission, max(opacity, 1e-20));
				const float narrow = WeatherNarrowPhase.SampleLevel(TransmittanceSampler, float2(diskAngle, (0.5 + min(80.0, msDist)) / 81.0), 0);
				stepScalar -= transmittance * info.msStrength * opacity * firstBroad * sun.x;
				stepScalar += (reducedTrans * info.msStrength * reducedInterval) * (sun.y * (firstBroad + narrow));
			}
			directScatterAccum += max(stepScalar, 0.0) * float2(t, 1.0);
			waterViewDepth += tau;
#	endif
			airOcclusion += weight * float2(t, 1.0);
			[branch] if (Lightning::HasAnySource())
			{
				const CloudAerialRay lightningAir = MakeCloudAerialRay(direction);
				const float airTransmission = lightningAir.slices == CloudAerialSharedVolume ? 1.0 : SampleCloudAerialPerspective(lightningAir, t).transmittance.r;
				result.lightning += weight * transmission * airTransmission *
				                    Lightning::CloudMask(pos + float3(0, 0, info.bottomZ), height, sample.ndf.dimension_profile);
			}
			const float motionWeight = saturate((transmittance - 0.1) * 1.1111112) * density *
			                           (1.0 - exp2(stepBegin * (GAME_UNIT_TO_M * -0.36067376)));
			weightSum += motionWeight;
			depthSum += motionWeight * stepBegin;
			heightSum += motionWeight * height;
			transmittance *= transmission;
		}
#	if defined(WEATHER_COLUMN_CACHE) || defined(WEATHER_MIXED_VIEW_GUIDED)
		// Continue extinction only, using a wider footprint after the ray is mostly opaque.
		[branch] if (distance < end && transmittance <= storedTransmissionCutoff)
		{
			[loop] for (uint i = 0u; i < 128u && distance < end && transmittance > tailLimit; ++i)
			{
				const float tailEnd = RegionalViewRange > info.rayMarchRange && distance < info.rayMarchRange ? min(end, info.rayMarchRange) : end;
				const float width = min(tailEnd - distance, max(60.0 * GAME_UNITS_PER_METER, 3.5 * stepScale * CloudViewStep(distance, 0.0)));
#		ifdef WEATHER_VIEW_GUIDED
				if (distance >= nearRim && distance + width < farRim &&
#			ifdef WEATHER_MIXED_VIEW_GUIDED
					allowGuide &&
#			endif
					WeatherGuideClear(tracePixel, distance, distance + width, guide)) {
					distance = min(tailEnd, max(distance + 1.0, min(guide.clearEnd, farRim)));
					continue;
				}
#		endif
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
					if (distance < sheetDistance) {
						const float frontFraction = (sheetDistance - distance) / width;
						foregroundOpacity += frontFraction >= 1.0 ? transmittance - tailTransmission : transmittance * CloudOpacity(depth * frontFraction);
					}
					airOcclusion += (transmittance - tailTransmission) * float2(tailDistance, 1.0);
					transmittance = tailTransmission;
				}
				distance += width;
			}
		}
#	endif
		ambientTransmittance = transmittance;
#else
		float distance = begin;
		float2 stormPiece = 0.0;
		float2 voxelPiece = 0.0;
		[loop] while (distance < end && CloudViewHasSignal(transmittance, ambientEnabled ? ambientTransmittance : 0.0))
		{
#	ifdef CLOUD_REFLECTION
			// A stratum represents its complete finite interval. Use the same
			// extinction and material blend as the view, with footprint-filtered
			// noise and the coarse voxel field supplied by CLOUD_VOXEL_COARSE.
			const float step = end - distance;
			const float sampleDistance = distance + 0.5 * step;
			const float3 pos = eye + direction * sampleDistance;
			const float viewDistance = sampleDistance * GAME_UNIT_TO_M;
			const float minimumMip = min(log2(max(viewDistance * angularFootprint * noiseTexelsPerMeter, 1.0)), maximumNoiseMip);
			CloudDensityContext densityContext;
			const float extinction = sampleCloudDensity(pos, layer, 0.0, viewDistance, minimumMip, densityContext);
			distance = end;
#	else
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
#		ifdef CLOUD_VOXELS
					if (voxelPiece.x > distance)
						next = min(next, voxelPiece.x);
#		endif
					distance = next;
					if (distance >= end)
						break;
				}
			}

			const float marchEnd = RegionalViewRange > info.rayMarchRange && distance < info.rayMarchRange ? min(end, info.rayMarchRange) : end;
			const bool useWeatherStep = UsePerformanceCloudSteps != 0u && !stormRay && !voxelRay;
			float step = CloudViewStep(distance, angularFootprint);
			if (useWeatherStep) {
				const float altitude = WeatherCloudAltitude(eye + direction * distance, info.cloudCurvatureRadius);
				step = WeatherViewStep(distance, end - begin, altitude, info);
			}
#		if defined(CLOUD_MAIN_DISPATCH) && defined(VOLCANIC_STORMS_ONLY)
			// Resolve nearby volume detail in both modes. Farther along a local
			// storm ray the performance mode uses wider depth intervals.
			if (UsePerformanceCloudSteps != 0u && stormRay)
				step *= 1.0 + smoothstep(512.0, 3000.0, distance * GAME_UNIT_TO_M);
#		endif

			step = min(step, marchEnd - distance);
#		ifdef CLOUD_VOXELS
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
#		endif
			const float sampleDistance = distance + 0.5 * step;
			const float3 pos = eye + direction * sampleDistance;
			CloudDensityContext densityContext = (CloudDensityContext)0;
			const float viewDistance = distance * GAME_UNIT_TO_M;
			const float minimumMip = min(log2(max(viewDistance * angularFootprint * noiseTexelsPerMeter, 1.0)), maximumNoiseMip);
#		ifdef CLOUD_VOXELS
			// Keep NDF out of voxel-only segments; the original voxel marcher has
			// no weather-density or weather-lighting probes in its inner loop.
			float extinction = 0.0;
			[branch] if (ndfOccupied)
				extinction = sampleNonVoxelCloudDensity(pos, layer, 0.0, viewDistance, minimumMip, densityContext);
			if (any(occupiedVoxels != 0u))
				extinction = AddVoxelDensity(pos, 0.0, viewDistance, 0.0, occupiedVoxels, extinction, densityContext);
#		else
			const float extinction = sampleCloudDensity(pos, layer, 0.0, viewDistance, minimumMip, densityContext);
#		endif
			const bool weatherSample = extinction > 0.0 && !densityContext.ndf.stormVolume;
			distance += step * (useWeatherStep || weatherSample || densityContext.ndf.dimension_profile > 0.05 || voxelRay ? 1.0 : 2.0);
#	endif
			if (extinction <= 0.0)
				continue;
			const float viewDepth = extinction * info.viewExtinction * step * GAME_UNIT_TO_M;
			const float stepTransmittance = exp(-viewDepth);
			const float opacity = viewDepth < 0.001 ? CloudOpacity(viewDepth) : 1.0 - stepTransmittance;
#	ifdef CLOUD_REFLECTION
			const ViewAtmosphere::Medium perspective = ViewAtmosphere::Identity();
#	else
			const ViewAtmosphere::Medium perspective = SampleCloudAerialPerspective(air, sampleDistance);
#	endif
#	ifndef CLOUD_REFLECTION
			const float backgroundBefore = transmittance;
#	endif
			if (transmittance > CloudScatteringCutoff) {
				float3 source;
				[branch] if (IsWeatherMaterial(densityContext.ndf))
				{
					const float directWeight = WeatherDirectScatterWeight(extinction, viewDepth, opacity);
					const float2 sun = WeatherCloudSunlight(pos, solarDisk, densityContext.weather, info, layer, MakeWeatherDensityParameters(info));
					float3 transported;
					WeatherSolarInterval(pos, solarDisk, directWeight, phase, sun, waterViewDepth, viewDepth, opacity, source, transported);
					const float reducedTransmission = exp(-otherViewDepth - reducedWeather * waterViewDepth);
#	ifdef CLOUD_REFLECTION
					result.weatherTransport.rgb += reducedTransmission * transported;
#	else
					result.lum += reducedTransmission * perspective.transmittance * transported;
#	endif
				}
				else
				{
#	if defined(CLOUD_MAIN_DISPATCH) && !defined(CLOUD_VOXELS)
					const uint material = densityContext.ndf.stormIndex + 1u;
					if (viewDistance >= lightDepthEnd || material != lightMaterial) {
						lightDepth = CloudLightOpticalDepth(pos, direction, densityContext.ndf, extinction, viewDistance, minimumMip);
						lightDepthEnd = viewDistance + min(4.0 * step * GAME_UNIT_TO_M, 64.0);
						lightMaterial = material;
					}
					source = ShadeCloudLighting(pos, densityContext.ndf, extinction, viewDepth, opacity, phase, lightDepth);
#	else
					source = CloudLighting(pos, direction, densityContext.ndf, extinction, viewDepth, opacity, viewDistance, minimumMip, phase);
#	endif
				}
				result.lum += (transmittance * perspective.transmittance) * source;
				if (densityContext.ndf.stormVolume) {
#	if !defined(NO_CLOUD_STORMS) && !defined(VOLCANIC_STORMS_ONLY)
					const float3 emission = densityContext.ndf.stormEmission * saturate(densityContext.ndf.coverage);
#	else
					const float height = StormHeight(pos.z * GAME_UNIT_TO_M, CloudStorms[densityContext.ndf.stormIndex]);
					const float glow = exp(-height / CloudStorms[densityContext.ndf.stormIndex].emission.w) * saturate(densityContext.ndf.coverage);
					const float3 emission = CloudStorms[densityContext.ndf.stormIndex].emission.rgb * glow;
#	endif
					result.lum += (transmittance * opacity * perspective.transmittance) * emission * densityContext.ndf.stormBlend;
				}
			}
			[branch] if (ambientEnabled)
			{
				// Weather uses the same extinction for visible background and for
				// scattered skylight along the view. Preserve the authored storm mix.
				const float2 ambientPhase = CloudMaterialAmbient(densityContext.ndf, float2(1.0, CloudAmbientPhase.y));
				float transport = ambientPhase.x;
#	ifdef CLOUD_VOXELS
				// NVDF opacity is the native density integral, not the NDF forward
				// transport integral. Otherwise details become translucent and the
				// marcher continues through already opaque voxel interiors.
				transport = lerp(transport, 1.0, densityContext.ndf.voxelBlend);
#	endif
				const float reducedDepth = transport * viewDepth;
				const float reducedOpacity = CloudOpacity(reducedDepth);
				const bool weatherMaterial = IsWeatherMaterial(densityContext.ndf);
				const float3 ambientSource = weatherMaterial ? SampleTransportedSky(pos, solarDisk) : CloudAmbientLight::SkySource(pos);
#	ifdef CLOUD_REFLECTION
				const float3 ambientRadiance = ambientTransmittance * reducedOpacity * ambientPhase.y * info.ambientStrength * info.cloudLightingScale *
				                               ambientSource;
				result.transportLum += ambientRadiance;
				if (weatherMaterial)
					weatherEnvironment += ambientRadiance;
#	else
				result.lum += (ambientTransmittance * perspective.transmittance) * reducedOpacity * ambientPhase.y * info.ambientStrength * info.cloudLightingScale *
				              ambientSource;
#	endif
				ambientTransmittance *= exp(-reducedDepth);
			}

			if (Lightning::HasAnySource()) {
#	ifdef CLOUD_REFLECTION
				const float airTransmission = 1.0;
#	else
				// Shared RGB attenuation is applied when resolving the scalar mask.
				const float airTransmission = air.slices == CloudAerialSharedVolume ? 1.0 : perspective.transmittance.r;
#	endif
				result.lightning += transmittance * opacity * stepTransmittance * airTransmission *
				                    Lightning::CloudMask(pos + float3(0, 0, info.bottomZ), densityContext.ndf.height_fraction, densityContext.ndf.dimension_profile);
			}

			const float depthWeight = transmittance * opacity;
			depthSum += depthWeight * sampleDistance;
			weightSum += depthWeight;
			if (densityContext.ndf.stormVolume) {
				result.stormMotion.xyz += depthWeight * densityContext.storm_displacement;
				result.stormMotion.w += depthWeight * densityContext.ndf.stormBlend;
			}
#	ifdef CLOUD_VOXELS
			// The authored field is stationary. Only its detail noise follows wind;
			// do not apply the weather's height shear to this local volume.
			result.stormMotion.xy += depthWeight * densityContext.ndf.voxelBlend * info.cloudWindDelta;
			result.stormMotion.w += depthWeight * densityContext.ndf.voxelBlend;
#	endif
#	if defined(NO_CLOUD_STORMS) && !defined(CLOUD_VOXELS)
			const float weatherWeight = 1.0;
			heightSum += depthWeight * densityContext.ndf.height_fraction;
#	else
			float weatherWeight = 1.0 - densityContext.ndf.stormBlend;
#		ifdef CLOUD_VOXELS
			weatherWeight -= densityContext.ndf.voxelBlend;
#		endif
			heightSum += depthWeight * weatherWeight * densityContext.weather_height_fraction;
#	endif
			waterViewDepth += weatherWeight * viewDepth;
			otherViewDepth += (1.0 - weatherWeight) * viewDepth;
			transmittance *= stepTransmittance;
#	ifndef CLOUD_REFLECTION
			const float backgroundAfter = transmittance;
			// Only the interval's lost background transmission exposes foreground air.
			foregroundAir += (backgroundBefore - backgroundAfter) * perspective.luminance;
#	endif
		}
#endif
	}
#ifdef CLOUD_REFLECTION
	if (ambientEnabled && weightSum > 0.0) {
		const float3 position = eye + direction * (depthSum / weightSum);
		result.transportLum += CloudAmbientLight::ForwardWeatherCorrection(weatherEnvironment, position, direction, exp(-waterViewDepth), exp(-otherViewDepth), angularFootprint, info);
	}
	result.weatherTransport.w = exp(-otherViewDepth - reducedWeather * waterViewDepth);
	result.rawTransmission = float2(transmittance, ambientEnabled ? ambientTransmittance : transmittance);
	result.integralWeights = float4(depthSum, weightSum, 0.0, heightSum);
#else
#	ifdef WEATHER_VIEW
	if (sheetDistance > 0.0)
		result.layerPrefix = -1.0 - saturate(foregroundOpacity);
	const CloudAerialRay air = MakeCloudAerialRay(direction);
#		ifndef WEATHER_NO_DIRECTIONAL_LIGHT
	if (airOcclusion.y > 0.0 || solarBlock.y > 0.0 || directScatterAccum.y > 0.0) {
		const float occDepth = airOcclusion.x / max(airOcclusion.y, 1e-20);
		const float2 directWeight = float2(directFront.sum.y, directBack.sum.y);
		const float directRefinedWeight = directWeight.x + directWeight.y;
		if (directScatterAccum.y > 0.0 || directRefinedWeight > 0.0) {
			const float dirDepth = directScatterAccum.y > 0.0 ?
			                           directScatterAccum.x / directScatterAccum.y :
			                           (dot(directWeight, float2(directFront.origin, directBack.origin)) + directFront.sum.x + directBack.sum.x) *
			                               GAME_UNITS_PER_METER / directRefinedWeight;
			const float3 dirPos = eye + direction * dirDepth;
			const float3 localSun = info.msAlbedo * info.cloudLightingScale * CloudIncidentSunlight(dirPos) * CloudExternalSunTransmission(dirPos);
			float directAmount = directScatterAccum.y;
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
			const float3 directAdd = directAmount * localSun;
			weatherRadiance += directAdd;
			airRadiance += Color::RGBToLuminance(max(directAdd, 0.0)) * float2(dirDepth, 1.0);
		}
		const bool needSolar = solarBlock.y > 0.0;
		const bool needSky = airOcclusion.y > 0.0 && info.ambientStrength > 0.0 && info.msAlbedo > 0.0;
		[branch] if (needSolar || needSky)
		{
			WeatherSolarDisk weatherDisk = (WeatherSolarDisk)0;
			weatherDisk.view = direction;
			FillWeatherSolarDiskPhase(weatherDisk);
			if (needSolar) {
				solarBlocks[solarBlockCount++] = solarBlock;
				float3 solarIntegral = 0.0;
				float solarDepthMoment = 0.0;
				[loop] for (uint block = 0u; block < solarBlockCount; ++block)
				{
					const float2 moments = solarBlocks[block];
					const float blockDepth = moments.x / moments.y;
					const float3 light = moments.y * SampleTransportedSunlight(eye + direction * blockDepth, weatherDisk);
					solarIntegral += light;
					solarDepthMoment += max(Color::RGBToLuminance(light), 0.0) * blockDepth;
				}
				const float lightScale = info.msAlbedo * info.cloudLightingScale;
				const float3 solarAdd = lightScale * solarIntegral;
				weatherRadiance += solarAdd;
				airRadiance += lightScale * float2(solarDepthMoment, max(Color::RGBToLuminance(solarIntegral), 0.0));
			}
			if (needSky) {
				const float3 skyWorld = SampleTransportedSky(eye + direction * occDepth, weatherDisk);
				weatherEnvironment = airOcclusion.y * (CloudAmbientPhase.y * info.ambientStrength * info.cloudLightingScale * skyWorld);
				weatherRadiance += weatherEnvironment;
				airRadiance += Color::RGBToLuminance(max(weatherEnvironment, 0.0)) * float2(occDepth, 1.0);
			}
		}
	}
#		else
	if (airOcclusion.y > 0.0 && info.ambientStrength > 0.0 && info.msAlbedo > 0.0) {
		const float occDepth = airOcclusion.x / airOcclusion.y;
		WeatherSolarDisk solarDisk = (WeatherSolarDisk)0;
		solarDisk.view = direction;
		FillWeatherSolarDiskPhase(solarDisk);
		float3 unusedSolar, skyWorld;
		SampleTransportedLightAt(eye + direction * occDepth, eye + direction * occDepth, solarDisk, false, true, unusedSolar, skyWorld);
		weatherEnvironment = airOcclusion.y * (CloudAmbientPhase.y * info.ambientStrength * info.cloudLightingScale * skyWorld);
		weatherRadiance += weatherEnvironment;
		airRadiance += Color::RGBToLuminance(max(weatherEnvironment, 0.0)) * float2(occDepth, 1.0);
	}
#		endif
	if (ambientEnabled && airOcclusion.y > 0.0) {
		const float3 position = eye + direction * (airOcclusion.x / airOcclusion.y);
		const float3 forward = CloudAmbientLight::ForwardWeatherCorrection(weatherEnvironment, position, direction, transmittance, 1.0, angularFootprint, info);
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
#	endif
	result.transmittance = transmittance;
	if (weightSum > 0.0) {
		result.cloud_depth = depthSum / weightSum;
		result.stormMotion *= (1.0 - result.transmittance.x) / weightSum;
		result.motionMetadata = float2(0.0, saturate(heightSum / weightSum));
#	ifdef CLOUD_AP_SHADOW
		// Preserve the legacy shadow estimate for the foreground air integral.
		if (air.slices > CloudAerialSharedVolume && air.mix.x > 0.0)
			apShadow = AtmosphereShadow::TraceShadow(direction, result.cloud_depth, 0.5);
#	endif
		result.lum += foregroundAir * (air.slices == CloudAerialSharedVolume ? 1.0 : 1.0 - saturate(apShadow));
	}
#endif
	return result;
}

// clang-format off
#include "PhysicalSky/UpperCloud.hlsli"
#include "PhysicalSky/CloudBlur.hlsli"
#include "PhysicalSky/CloudTemporal.hlsli"

#ifdef WEATHER_VIEW_GUIDE_PASSES
#	include "PhysicalSky/WeatherViewGuide.hlsli"
#endif
#include "PhysicalSky/CloudVoxelView.hlsli"
#include "PhysicalSky/LightningView.hlsli"
// clang-format on

float SampleCloudShadowExtinction(float3 position, CloudLayer layer, float mipBias, float viewDistance)
{
	float extinction = 0.0;
#ifdef WEATHER_EMPTY_BOUNDS
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	[branch] if (!CloudWeatherEmptyAt(position, layer, info, MakeWeatherDensityParameters(info)))
#endif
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
#define NTHREADS 256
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

	// Each lane integrates one light ray; neighbouring lanes sample neighbouring
	// columns. Keep the slanted sampling grid, wrap resets and half-voxel integral,
	// without a group-wide prefix scan or shared-memory barriers at every voxel.
	[numthreads(8, 8, 1)] void renderShadowColumns(uint2 ray : SV_DispatchThreadID)
{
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
	if (any(ray >= columns))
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
	const float3 startUv = (start + 0.5) * rcpDims;
	const float stepLength = length(uvIncrement * scale);
	const float2 center = CloudShadowVolume::GridCenter(FrameBuffer::CameraPosAdjust.xy, info.shadowVolumeRange, dims.xy);
	const CloudLayer layer = GetCloudLayer(info);
	float accumulated = 0.0;
	uint previousSegment = 0u;
	[loop] for (uint step = 0u; step < dims[axis]; ++step)
	{
		const float3 rawUv = startUv + step * uvIncrement;
		const float3 uv = rawUv - floor(rawUv);
		const uint3 pixel = uv * dims;
		const uint3 wrap = asuint(int3(floor(rawUv))) & 255u;
		const uint segment = wrap.x | (wrap.y << 8u) | (wrap.z << 16u);
		// Crossing a side of the finite volume starts a new light column.
		if (step == 0u || segment != previousSegment)
			accumulated = 0.0;
		previousSegment = segment;
		const float optScale = info.sunExtinction * GAME_UNIT_TO_M;
		if (accumulated * optScale >= 12.0) {
			RWShadowVolume[pixel] = 0.0;
			continue;
		}
		const float3 position = float3(center + (uv.xy - 0.5) * info.shadowVolumeRange, info.shadowVolumeBottom + thickness * uv.z);
		const float extinction = SampleShadowColumnExtinction(position, layer, 2.5, 2000.0, info.shadowVolumeRange / min(dims.x, dims.y));
		const float density = extinction * stepLength;
		accumulated += density;
		RWShadowVolume[pixel] = exp(-max(accumulated - 0.5 * density, 0.0) * optScale);
	}
}

[numthreads(8, 8, 4)] void resampleShadowVolume(uint3 pixel : SV_DispatchThreadID) {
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
#ifdef NO_CLOUD_STORMS
	[loop]
#else
	[fastopt]
#endif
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

#ifdef NO_CLOUD_STORMS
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
#endif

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
#ifdef NO_CLOUD_STORMS
		uint apWidth, apHeight, apDepth;
		RWProjectedAPShadow.GetDimensions(apWidth, apHeight, apDepth);
		if (apDepth >= ProjectedShadowMaxSteps + 4u && all(uint2(apWidth, apHeight) == dimensions)) {
			BuildProjectedAPColumn(lane, group.xy - uint2(1u, 0u), dimensions, center, info);
			return;
		}
#endif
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
#ifdef NO_CLOUD_STORMS
			[loop]
#else
			[fastopt]
#endif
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
