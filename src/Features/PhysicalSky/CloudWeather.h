#pragma once

#include "Buffer.h"
#include "Utils/SceneBlend.h"
#include "Utils/Serialize.h"

#include <optional>

namespace Util
{
	class AsyncShaderSet;
}

struct TextureManager
{
	std::string name;
	uint64_t revision = 0;
	struct WeatherRegistration
	{
		float2 span;
		bool finiteOrdinary = false;
		bool columns = false;
		float2 origin{};
		bool convectiveDepth = false;
		uint32_t columnResolution = 512;
		bool midColumns = false;
		std::string materialMap;
		std::string virgaDepthMap;
		bool worldProfile = false;
		float viewKm = 0.f;
	};
	ankerl::unordered_dense::map<std::string, WeatherRegistration> registrations;
	ankerl::unordered_dense::map<std::string, winrt::com_ptr<ID3D11ShaderResourceView>> texList;
	ankerl::unordered_dense::map<std::string, HRESULT> loadResults;

	bool LoadTexture(std::filesystem::path path);
	void EnsureLoaded(const std::string& path);
	void Reload();
	static std::string Key(const std::filesystem::path& path);

	inline ID3D11ShaderResourceView* Query(const std::string& path) const
	{
		const auto key = Key(std::filesystem::u8path(path));
		if (texList.contains(key))
			return texList.at(key).get();
		return nullptr;
	}

	inline std::vector<std::string> ListPaths()
	{
		std::vector<std::string> retval;
		std::ranges::transform(texList, std::back_inserter(retval), [](auto& pair) { return pair.first; });
		std::ranges::sort(retval);
		return retval;
	}

	std::string uiPath;
	void DrawUI();
};

namespace nlohmann
{
	void to_json(json&, const TextureManager&);
	void from_json(const json&, TextureManager&);
}

struct WeatherNoiseParameters
{
	uint32_t type = 1;
	uint32_t seed = 1337;
	uint32_t frequency = 16;
	uint32_t octaves = 4;
	float persistence = 0.5f;
	uint32_t lacunarity = 2;
	float contrast = 1.f;
	float bias = 0.f;
	uint32_t repetitions = 1;
	float responseExponent = 1.f;
	uint32_t frequencyY = 0;
	float padding = 0.f;
};
static_assert(sizeof(WeatherNoiseParameters) == 48);

struct WeatherNoiseInput
{
	WeatherNoiseParameters parameters;
	std::string texturePath;
};

struct CloudWeatherLayout
{
	uint32_t baseSeed = 1763;
	uint32_t stormSeed = 15373;
	std::array<int, 2> baseCells = { 6, 6 };
	std::array<int, 2> stormCells = { 4, 4 };
	// Zero spacing preserves the cell counts in an existing layout.
	std::array<float, 2> cellSpacingMeters{};
	std::array<float, 3> noiseWavelengthMeters{};
	std::array<int, 3> noiseTypes{ -1, -1, -1 };
	float stormNoiseWavelengthMeters = 18000.f;
	int stormNoiseType = -1;
	float towerGrowth = 0.f;
	float crownDiameter = 2000.f, secondaryDiameter = 900.f;
	float stormWidthMeters = 8000.f;
	float anvilLengthMeters = 16000.f;
	float baseEdge = .18f;
	float stormEdge = .24f;
	float coreFraction = .35f;
	float cellular = 0.f;
	uint32_t stratocumulusPattern = 0;
	float updraftOrganization = .65f;
	float stormOutflow = .65f;
	std::array<float, 3> coverageWeights = { .45f, .35f, .20f };
	float secondaryCoverage = 0.f;
	float peakCoverage = 1.f;
	float fragmentShear = 0.f;
	float regionalCoverageStrength = 0.f;
	int regionalCells = 3;
	std::string paintedMap;
	float paintedWeight = 1.f;
	bool mixedColumns = false;
	float liftedLayerDepthMeters = 0.f;
	float inversionHeightMeters = 0.f;  // Above low-cloud base. Zero follows the procedural stability field.
	float cellularOpening = -1.f;       // Negative retains the authored discrete cellular pattern.
};

NLOHMANN_DEFINE_TYPE_NON_INTRUSIVE_WITH_DEFAULT(
	CloudWeatherLayout,
	baseSeed, stormSeed, baseCells, stormCells, baseEdge, stormEdge, coreFraction, cellular, stratocumulusPattern, stormOutflow,
	coverageWeights, secondaryCoverage, peakCoverage, fragmentShear, regionalCoverageStrength, regionalCells, updraftOrganization, paintedMap, paintedWeight,
	cellSpacingMeters, noiseWavelengthMeters, noiseTypes, stormNoiseWavelengthMeters, stormNoiseType, towerGrowth, crownDiameter, secondaryDiameter, stormWidthMeters, anvilLengthMeters, mixedColumns, liftedLayerDepthMeters,
	inversionHeightMeters, cellularOpening)

struct RegionalWeatherSettings
{
	float strength = 0.f;
	float frontality = 0.85f;
	float directionDegrees = 20.f;
	float scaleKm = 120.f;
	float offsetKm = 0.f;
	uint32_t seed = 3191;
};

NLOHMANN_DEFINE_TYPE_NON_INTRUSIVE_WITH_DEFAULT(RegionalWeatherSettings, strength, frontality, directionDegrees, scaleKm, offsetKm, seed)

struct RegionalWeatherParameters
{
	float strength{}, fronts{};
	float2 normal{};
	float inverseScale{}, displacement{};
	float2 windDelta{};
	uint32_t seed{};
	float padding[3]{};
};
static_assert(sizeof(RegionalWeatherParameters) == 48);

struct CloudWeatherSettings
{
	CloudWeatherSettings();
	float coverage = 0.58f;
	float cloudType = 0.24f;
	float typeVariation = 0.30f;
	float convection = 0.f;
	RegionalWeatherSettings region;
	SceneBlend layout;
	std::array<WeatherNoiseInput, 4> noise = { { { { .type = 1, .seed = 1763, .frequency = 3, .octaves = 4 } },
		{ { .type = 1, .seed = 2137, .frequency = 7, .octaves = 4, .persistence = 0.6f } },
		{ { .type = 1, .frequency = 32 } },
		{ { .type = 2, .seed = 15373, .frequency = 10, .octaves = 4 } } } };
};

struct NdfTextureSet
{
	ID3D11ShaderResourceView* height = nullptr;
	ID3D11ShaderResourceView* modeling = nullptr;
	explicit operator bool() const { return height && modeling; }
};

struct CloudWeatherManager
{
	static constexpr uint32_t kMapSize = 512;
	winrt::com_ptr<ID3D11ComputeShader> generatorProgram, noiseProgram, stormParentProgram, regionalParentProgram, columnProgram, bodyProgram, feederProgram, frontProgram, advanceProgram, crownProgram;
	winrt::com_ptr<ID3D11ComputeShader> packCrownProgram, connectCrownProgram;

	void SetupResources();
	void CompileShaders(Util::AsyncShaderSet& shaders);
	bool Update(const CloudWeatherSettings& settings, TextureManager& textures, double phase, float2 shear, float2 lowWind, float2 spanKm, float2 airPosition, float traceRangeKm);
	struct CumulusTextures
	{
		ID3D11ShaderResourceView *transport, *billowy, *shape, *parent, *profile, *adjustment;
	};
	/// Advance a private solve using the unwrapped weather clock. Return true on publication.
	bool UpdateBody(CumulusTextures textures, double phase, float detail, bool skipShapeNoise);
	/// Reconstruct rising cells and detrained ice after the low-cloud material is available.
	bool UpdateConvection(float baseDeltaMeters, bool bodyChanged);
	ID3D11ShaderResourceView* Convection() const { return convectionValid ? convection->srv.get() : nullptr; }
	ID3D11ShaderResourceView* ConvectionMask() const { return convectionValid ? convectionMask->srv.get() : nullptr; }
	static void DrawNoise(CloudWeatherSettings& settings, TextureManager& textures);
	static void DrawLayout(CloudWeatherSettings& settings, TextureManager& textures);
	bool Ready() const { return generatorProgram && noiseProgram && stormParentProgram && regionalParentProgram && columnProgram && bodyProgram && feederProgram && frontProgram && advanceProgram && crownProgram && packCrownProgram && connectCrownProgram && maps[0] && maps[1] && stormParents; }
	ID3D11ShaderResourceView* Weather() const { return generatedValid ? maps[outputIndex]->srv.get() : nullptr; }
	ID3D11ShaderResourceView* Columns() const { return generatedValid && hasColumns ? columnMaps[columnIndex]->srv.get() : nullptr; }
	/// Low-cloud source with a procedural updraft contribution, excluding wholly painted columns.
	ID3D11ShaderResourceView* OutflowColumns() const { return hasProceduralColumns ? Columns() : nullptr; }
	/// Build the view interpolation cache using the bound column map (t86) and clamp sampler (s3).
	ID3D11ShaderResourceView* PrepareColumnViewFilter();
	ID3D11ShaderResourceView* Body() const { return generatedValid && bodyValid ? bodyAtlas->srv.get() : nullptr; }
	ID3D11ShaderResourceView* BodyMaterial() const { return Body() ? bodyMaterial->srv.get() : nullptr; }
	// Sub-LCL mixing depth in kilometres, mirrored by CumulusBaseAllowance in HLSL.
	float CumulusBaseAllowanceKm() const { return Body() ? .192f : 0.f; }
	ID3D11ShaderResourceView* Preview() const { return columnsOnly ? Columns() : Weather(); }
	bool ColumnsOnly() const { return columnsOnly; }
	bool ShallowProfilesOnly() const { return generatedValid && shallowProfilesOnly && !hasColumns; }
	float2 ProfileOriginUV() const { return { profileOrigin.x / outputSpan.x, profileOrigin.y / outputSpan.y }; }
	float RegionalViewKm() const { return regionalViewKm; }
	float2 SpanMeters() const { return outputSpan; }
	float2 ColumnFrequency() const { return { 1.f / columnSpan.x, 1.f / columnSpan.y }; }
	float2 ColumnOriginUV() const { return { columnOrigin.x / columnSpan.x, columnOrigin.y / columnSpan.y }; }
	uint32_t AddressFlags() const
	{
		return 1u | (finiteOrdinary ? 2u : 0u) | (hasColumns ? 4u : 0u) | (Body() ? 8u : 0u) |
		       (columnsOnly ? 16u : 0u) | (convectionValid ? 32u : 0u);
	}
	bool SaveSnapshot(const std::array<double, 2>& windOffset, float2 layerBases, float transportPhase) const;

	const std::array<ID3D11ShaderResourceView*, 4>& GetNoiseInputs() const { return noiseInputs; }
	uint64_t GetNoiseRevision() const { return noiseRevision; }
	uint64_t GetWeatherNoiseRevision() const { return weatherNoiseRevision; }

	static bool IsLinearTexture(ID3D11ShaderResourceView* srv, uint32_t channels);
	static bool IsLinearFormat(DXGI_FORMAT format, uint32_t channels);
	static bool IsTexturePair(NdfTextureSet maps);

private:
	winrt::com_ptr<ID3D11ComputeShader> columnFilterProgram;
	eastl::unique_ptr<Texture2D> columnViewFilter;
	uint32_t failedColumnFilterWidth = 0;
	bool columnViewFilterValid = false;

	struct BodyParameters
	{
		float2 span, origin;
		float phase;
		uint32_t level, width;
		float detail;
	};
	static_assert(sizeof(BodyParameters) == 32);
	struct GenerationParameters
	{
		float4 weather;
		float4 shape;  // base edge, storm edge, core fraction, painted map weight
		std::array<uint32_t, 4> base;
		std::array<uint32_t, 4> storm;
		float phase;
		float weight;
		uint32_t fieldFlags;
		float shearSpeed;
		float4 organization;  // upper flow in map space, cellular organization, outflow reach
		float4 coverageMix;
		float updraftOrganization;
		float regionalCoverageStrength;
		uint32_t regionalCells;
		uint32_t generateStorm;
		float2 spanMeters, paintScale;
		float stormWidth, anvilLength, towerGrowth, crownDiameter;
		float secondaryDiameter;
		uint32_t finitePaint;
		float coverageReduction, fragmentShear;
		float2 columnSpacing;
		float2 columnOrigin;
		float2 paintOrigin;
		float inversionHeightMeters, cellularOpening;
		float liftedLayerDepthMeters;
		float2 lowWind;
		float padding = 0.f;
		RegionalWeatherParameters region;
		float2 profileSpan, profileOrigin;
	};
	static_assert(offsetof(GenerationParameters, columnSpacing) == 176);
	static_assert(offsetof(GenerationParameters, liftedLayerDepthMeters) == 208);
	static_assert(offsetof(GenerationParameters, lowWind) == 212);
	static_assert(sizeof(GenerationParameters) == 288);
	struct NoiseField
	{
		eastl::unique_ptr<Texture2D> texture;
		WeatherNoiseParameters parameters;
		bool valid = false;
	};
	static constexpr size_t kWeatherNoiseFields = 4;
	struct ConvectionEndpoint
	{
		GenerationParameters parameters;
		std::array<winrt::com_ptr<ID3D11ShaderResourceView>, kWeatherNoiseFields> noise;
	};
	struct ConvectionParameters
	{
		float2 columnSpan;
		float baseDeltaMeters;
		uint32_t flags;
		// Integral of high minus low wind, path length and elapsed seconds.
		std::array<float4, 18> drift;
	};
	static_assert(sizeof(ConvectionParameters) == 19 * 16);
	void AdvanceConvectionWind(double seconds, float2 shear);
	std::array<float4, 18> shearIntervals{};
	double lastConvectionTime = -1.0;
	bool PrepareConvection(uint32_t width);
	winrt::com_ptr<ID3D11ComputeShader> sourceProgram, convectionProgram, resolveConvectionProgram, publishConvectionProgram;
	eastl::unique_ptr<Texture2D> convectionSources, convectionMask;
	eastl::unique_ptr<Texture3D> convectionScratch, convection;
	eastl::unique_ptr<ConstantBuffer> convectionCb;
	std::vector<ConvectionEndpoint> convectionEndpoints;
	float convectionBaseDelta = 0.f;
	bool hadConvectionShaders = false, generateConvection = false, convectionValid = false, convectionDirty = false;
	bool convectionOnlyProfiles = false;
	uint32_t failedConvectionWidth = 0;
	struct RollingColumnWindow
	{
		float2 span;
		float2 origin;
		uint32_t width;
	};
	bool UpdateNoise(NoiseField& field, const WeatherNoiseParameters& parameters);
	void UpdateSharedNoiseInputs(const CloudWeatherSettings& settings, TextureManager& textures);
	static RollingColumnWindow ComputeRollingColumnWindow(float2 configuredSpan, float2 airPosition, float traceRangeKm);
	void UpdateLayoutNoiseInputs(const CloudWeatherSettings& settings, TextureManager& textures,
		const std::vector<std::pair<CloudWeatherLayout, float>>& layouts, float2 span, float4 weather,
		std::vector<std::array<ID3D11ShaderResourceView*, kWeatherNoiseFields>>& outSources);
	void DispatchWeatherEndpoint(const CloudWeatherLayout& layout, float weight, float4 weather, float2 span,
		uint32_t columnWidth, bool rebuildProfiles, bool prepared, float2 flow, float shearSpeed, float2 lowWind, float continuousPhase, float fieldPhase, TextureManager& textures,
		const std::array<ID3D11ShaderResourceView*, kWeatherNoiseFields>& noiseSources,
		ID3D11ShaderResourceView*& previous, ID3D11ShaderResourceView*& previousColumns, uint32_t& target);

	std::array<eastl::unique_ptr<Texture2D>, 2> maps;
	std::array<eastl::unique_ptr<Texture2D>, 2> columnMaps;
	static constexpr double kFieldRate = 1.5;
	static constexpr double kFieldTicks = 256.0;
	static constexpr float kBodyPhaseStep = 0.004f;
	static constexpr uint32_t kBodyLevels = 63;  // The last atlas tile holds height bounds.
	static constexpr uint32_t kAscentEnd = 1 + kBodyLevels;
	static constexpr uint32_t kBodyComplete = kAscentEnd + 17;
	uint32_t PlanBodyUpdate(double phase, bool transport, bool reset);
	bool PrepareNextColumns();
	void AllocateEddyField(uint32_t airWidth);
	eastl::unique_ptr<Texture2D> bodyAtlas, bodyParent, bodyShoulders, bodyFeeders, bodyFront, crownMasks;
	// A single procedural endpoint can use the second blend target for the
	// next field tick. Never expose it to readers before that tick.
	GenerationParameters columnRecipe{};
	std::array<winrt::com_ptr<ID3D11ShaderResourceView>, 2 + kWeatherNoiseFields> columnRecipeInputs;
	bool predictColumns = false;
	bool columnStagingFailed = false;
	float preparedField = -1.f;
	float predictedColumnPhase = -1.f;
	double lastBodyClock = -1.0;
	double lastBodyInterval = 0.0;
	uint32_t steadyIntervals = 0;
	uint32_t bodyStep = 0;
	float pendingBodyPhase = -1.f;
	bool pendingColumns = false;
	bool columnsChanged = false;
	double bodyDeadline = 0.0;
	bool readyBody = false;
	bool readyColumns = false;
	float readyPhase = -1.f;
	bool publishReady = false;
	bool finishAhead = false;
	bool stagingFailed = false;
	eastl::unique_ptr<Texture2D> readyAtlas;
	eastl::unique_ptr<Texture3D> readyMaterial;
	// The lower half of the updraft accounts for most of the wet parcels.
	static constexpr UINT kEddyLevels = 32;
	UINT eddyLayersReady = 0;
	winrt::com_ptr<ID3D11ComputeShader> eddyProgram, cachedBodyProgram;
	eastl::unique_ptr<Texture3D> eddyField;
	winrt::com_ptr<ID3D11ShaderResourceView> eddyNoise;
	float2 eddySpan{}, eddyOrigin{};
	bool eddyAllocationFailed = false;
	eastl::unique_ptr<Texture3D> bodyMaterial;
	std::array<eastl::unique_ptr<Texture2D>, 2> risingAir;
	eastl::unique_ptr<Texture2D> stormParents;
	eastl::unique_ptr<ConstantBuffer> generatorCb, noiseCb, bodyCb;
	winrt::com_ptr<ID3D11SamplerState> sampler, bodyBorderSampler;
	std::array<winrt::com_ptr<ID3D11ShaderResourceView>, 6> bodyInputs;
	float bodyPhase = -1.f;
	float bodyDetail = 0.f;
	bool bodySkipShapeNoise = false;
	bool bodyValid = false;
	std::array<NoiseField, 4> sharedNoise;
	std::vector<std::array<NoiseField, kWeatherNoiseFields>> layoutNoise;
	float4 generatedWeather = {};
	nlohmann::json generatedLayout, generatedPaint;
	float generatedPhase = 0.f, generatedProfilePhase = 0.f;
	float2 generatedShear = {};
	float2 generatedLowWind = {};
	uint32_t outputIndex = 0;
	uint32_t columnIndex = 0;
	float2 generatedSpanKm = {};
	bool finiteOrdinary = false;
	bool hasColumns = false;
	bool hasConvectiveDepth = false;
	bool columnsOnly = false;
	bool shallowProfilesOnly = false;
	RegionalWeatherParameters region{};
	float2 profileOrigin{}, profileSpan{};
	float regionalViewKm{};
	float paintedViewKm{};
	bool rollingProfiles = false;
	uint32_t profileWidth = kMapSize;
	float2 outputSpan = { 24000.f, 24000.f };
	bool hasProceduralLayout = true;
	bool hasProceduralColumns = false;
	bool rollingColumns = false;
	float2 columnOrigin{};
	float2 columnSpan{ 24000.f, 24000.f };
	uint64_t noiseRevision = 0;
	uint64_t weatherNoiseRevision = 0;
	uint64_t generatedNoiseRevision = 0;
	uint64_t textureRevision = 0;
	std::array<ID3D11ShaderResourceView*, 4> noiseInputs = {};
	std::array<winrt::com_ptr<ID3D11ShaderResourceView>, 4> noiseInputResources;
	bool generatedValid = false;
};

struct LowCloudSettings
{
	// Horizontal weather-map values are independent of layer placement.
	static constexpr float referenceBase = 1750.f;
	// Visible extinction at full condensate, beta = 3 LWC / (2 rho_water r_eff).
	// Liquid-water equivalents (g/m^3, micrometres): (.30,10), (.84,12), (.72,18).
	static constexpr float defaultStratusExtinction = .045f, defaultCumulusExtinction = .105f, defaultStormExtinction = .060f;
	float baseAltitude = referenceBase;
	float stormBaseAltitude = referenceBase;
	float2 weatherSize = { 24.f, 24.f };
	float stratusExtinction = defaultStratusExtinction;
	float cumulusExtinction = defaultCumulusExtinction;
	float stormExtinction = defaultStormExtinction;
	float baseFadeMeters = 160.f;
	float baseHeightVariation = 0.f;
	float nvdfDetail = 0.65f;

	float2 GetLayerRangeKm(bool storm) const;
	float2 GetAltitudeRangeKm(float cumulusBaseAllowanceKm = 0.f) const;
	float GetShadowBottomKm(float bottomKm, float rangeKm, uint32_t resolution, float2 cameraXY, float radiusKm) const;
};

struct CirrusNoiseLayer
{
	uint32_t noise = 2;
	float frequency = 1.f;
	float2 offset = {};
	float4 range = { -1.f, 1.f, 0.f, 1.f };
};
static_assert(sizeof(CirrusNoiseLayer) == 32);

struct CirrusWeatherState
{
	std::array<CirrusNoiseLayer, 2> layers = { { { .noise = 1, .range = { -0.7f, 0.7f, 0.f, 0.6f } }, {} } };
	std::string localMap;
	float localWeight = 0.f;
	float localWindScale = 1.f;
	uint32_t localBlendMode = 0;
};

NLOHMANN_DEFINE_TYPE_NON_INTRUSIVE_WITH_DEFAULT(
	CirrusNoiseLayer,
	noise, frequency, offset, range)

NLOHMANN_DEFINE_TYPE_NON_INTRUSIVE_WITH_DEFAULT(
	CirrusWeatherState,
	layers, localMap, localWeight, localWindScale, localBlendMode)

struct MidCloudLayout
{
	uint32_t seed = 3191;

	// Synoptic moisture & regional envelope (metres)
	float systemWavelengthMeters = 48000.f;
	float patchWavelengthMeters = 14000.f;
	float regionalContrast = 0.45f;
	float edgeSoftness = 0.22f;
	float stabilityBias = 0.f;  // -1 = uncapped, +1 = stable
	float layerLiftMeters = 0.f;
	float cumulusOutflow = 0.f;

	// Cellular Ac / Lacunosus / Floccus organization
	float cellSpacingMeters = 540.f;
	float cellStrength = 0.54f;
	uint32_t cellPattern = 0;  // 0 = closed Ac cells, 1 = lacunosus holes, 2 = floccus tufts

	// Gravity-wave / Undulatus / Radiatus organization
	float bandDirection = 0.f;
	float bandWavelengthMeters = 1500.f;
	float bandBend = 0.42f;
	float bandStrength = 0.22f;
	float bandUndulation = 0.12f;
	float crossWaveStrength = 0.f;

	// Standing lee-wave lenticularis organization
	float lenticularStrength = 0.f;
	float lenticularLengthMeters = 8200.f;
	float lenticularAspect = 3.6f;
	float laminarStacking = 0.f;

	// Elevated convective castellanus turrets
	float turretStrength = 0.f;
	float turretSpacingMeters = 520.f;
	float turretHeightMeters = 760.f;

	// Vertical geometry & microphysics
	float baseThicknessMeters = 320.f;
	float opticalDensity = 0.55f;
	float erosion = 0.42f;
	float virgaDepthMeters = 250.f;
	float virgaDensity = 0.15f;
	float glaciation = 0.18f;

	// Wind advection (0 = stationary mountain lee wave, 1 = full high-altitude wind)
	float windAdvectionScale = 1.f;

	// Optional painted / imported map (Data/Textures/PhysicalSky/WeatherMaps/<name>/MidWeather.dds)
	std::string paintedMap;
	float paintedWeight = 1.f;
};

NLOHMANN_DEFINE_TYPE_NON_INTRUSIVE_WITH_DEFAULT(
	MidCloudLayout,
	seed, systemWavelengthMeters, patchWavelengthMeters, regionalContrast, edgeSoftness, stabilityBias, layerLiftMeters, cumulusOutflow,
	cellSpacingMeters, cellStrength, cellPattern,
	bandDirection, bandWavelengthMeters, bandBend, bandStrength, bandUndulation, crossWaveStrength,
	lenticularStrength, lenticularLengthMeters, lenticularAspect, laminarStacking,
	turretStrength, turretSpacingMeters, turretHeightMeters,
	baseThicknessMeters, opticalDensity, erosion, virgaDepthMeters, virgaDensity, glaciation,
	windAdvectionScale, paintedMap, paintedWeight)

struct CirrusSettings
{
	CirrusSettings();
	bool enabled = true;
	float altitude = 8000.f;
	float uvSize = 1.f;
	float densityScale = 1.f;
	float coronaDiameter = 25.f;
	SceneBlend weather;

	float GetAltitudeKm() const;
	float GetUvSize() const;
};

struct CloudLightingSettings
{
	float brightness = 1.f;
	float sunExtinction = 1.f;
	float viewExtinction = 1.f;
	float dropletDiameter = 20.f;
	float phaseForwardG = 0.85f;
	float phaseBackwardG = -0.3f;
	float msStrength = 1.f;
	float msAlbedo = 0.999f;
	float msBoundaryWidth = 100.f;
	float ambientStrength = 1.f;
	float scatterDensityThreshold = 0.001f;
	float scatterDensityPower = 1.f;
	float cirrusLightThickness = 200.f;
};

struct CloudWindSettings
{
	float2 lowVelocity = { 5.f, 0.f };
	float2 highVelocity = { 10.f, 0.f };
	float development = 0.25f;
	float disturbance = 0.2f;

	float2 VelocityShear() const;
	float2 LowVelocity() const;
	static CloudWindSettings Interpolate(const CloudWindSettings& from, const CloudWindSettings& to, float weight);
};

struct MidCloudSettings
{
	MidCloudSettings();
	static constexpr float defaultExtinction = 0.040f;
	static constexpr float kHeightScaleMeters = 4000.f;
	static constexpr float kVirgaScaleMeters = 2000.f;

	bool enabled = false;
	float densityScale = defaultExtinction;
	float altitude = 3800.f;
	float coverage = 0.58f;
	float cloudForm = 0.62f;
	float thicknessScale = 1.f;
	float coronaDiameter = 14.f;
	float nvdfDetail = 0.70f;
	SceneBlend weather;

	/// Conservative curved-layer vertical support in metres above the atmosphere base,
	/// including sub-cloud virga below and turrets/undulation above.
	float2 GetAltitudeRange(float regionalStrength) const;
	float GetWindAdvectionScale() const;
	float GetLaminarStacking() const;
};

struct MidCloudTextureSet
{
	ID3D11ShaderResourceView* nearGeo = nullptr;
	ID3D11ShaderResourceView* nearMat = nullptr;
	ID3D11ShaderResourceView* farGeo = nullptr;
	ID3D11ShaderResourceView* farMat = nullptr;
	ID3D11ShaderResourceView* nearVirga = nullptr;
	ID3D11ShaderResourceView* farVirga = nullptr;
	explicit operator bool() const { return nearGeo && nearMat && farGeo && farMat && nearVirga && farVirga; }
};

struct MidCloudMapManager
{
	static constexpr uint32_t kNearSize = 1024;
	static constexpr uint32_t kFarSize = 512;
	static constexpr float kNearSpanMeters = 48000.f;
	static constexpr float kFarSpanMeters = 256000.f;
	static constexpr float kNearSnapMeters = 3000.f;  // Exact 64 near texels
	static constexpr float kFarSnapMeters = 16000.f;  // Exact 32 far texels

	/// Allocate lightweight generation constants and samplers (textures are lazy-allocated on first use).
	void SetupResources();
	/// Queue the generation shaders and invalidate cached outputs.
	void CompileShaders(Util::AsyncShaderSet& a_shaders);
	/// Regenerate changed weather, phase, or rolling windows; returns true when any map changed.
	bool Update(const MidCloudSettings& settings, TextureManager& textures, double phase, float2 airPositionMeters,
		const RegionalWeatherSettings& region, float2 layerWindDelta, const CloudWeatherManager& lowWeather,
		float2 lowBasesMeters, std::string_view worldspace);
	/// Draw middle-layer and scene weather controls.
	static void DrawSettings(MidCloudSettings& settings, TextureManager& textures);
	/// Return the published geometry, material and virga depth SRVs for both windows.
	MidCloudTextureSet GetTextures() const;
	float2 NearOriginMeters() const { return nearOrigin; }
	float2 NearSpanMeters() const { return nearSpan; }
	float2 FarOriginMeters() const { return farOrigin; }
	float2 FarSpanMeters() const { return farSpan; }
	bool IsBuilding() const { return generation.has_value(); }
	uint32_t AddressFlags() const
	{
		return valid ? (1u | (finitePaint ? 2u : 0u) | (hasVirga ? 4u : 0u)) : 0u;
	}
	bool SaveSnapshot(const std::array<double, 2>& windOffsetMeters, float baseAltitudeMeters) const;

private:
	static constexpr size_t kOutflowSamples = 3;
	struct SourceParameters
	{
		float4 columnRect, stormRect;
		float2 contactHeight;
		uint32_t hasBody, hasStorm;
	};
	static_assert(sizeof(SourceParameters) == 48);

	struct OutflowSample
	{
		eastl::unique_ptr<Texture2D> supply;
		double phase = -1.0;
		float4 rect{};  // UV bias and frequency in the middle-layer air frame.
		float baseMeters = 0.f;
		float texelsPerMeter = 0.f;
	};

	struct GenerationParameters
	{
		float4 window;        // originX, originY, spanX, spanY (metres)
		float4 weather;       // coverage, cloudForm, thicknessScale, weight
		float4 synoptic;      // systemWavelength, patchWavelength, regionalContrast, edgeSoftness
		float4 cells;         // cellSpacing, cellStrength, bandDirectionRad, bandWavelength
		float4 bands;         // bandBend, bandStrength, bandUndulation, crossWaveStrength
		float4 lenticular;    // lenticularStrength, lenticularLength, lenticularAspect, laminarStacking
		float4 turrets;       // turretStrength, turretSpacing, turretHeight, baseThickness
		float4 microphysics;  // opticalDensity, erosion, virgaStrength, glaciation
		float4 paintRect;     // paintOriginX, paintOriginY, invPaintSpanX, invPaintSpanY (metres)
		float4 paintControl;  // paintedWeight, phase, finitePaint, hasPaintedMaterial
		uint32_t seed;
		uint32_t cellPattern;
		uint32_t hasPrevious;
		uint32_t pixelOffsetX;
		float virgaDepth;
		uint32_t paintedMapMode;
		float stabilityBias;
		uint32_t pixelOffsetY;
		RegionalWeatherParameters region;
		float layerLiftMeters;
		float cumulusOutflow;
		float padding[2]{};
		std::array<float4, kOutflowSamples> outflowRects;
		std::array<float4, kOutflowSamples> outflowStates;  // Age, relative base, availability, texels per metre.
	};
	static_assert(sizeof(GenerationParameters) == 352);

	struct WindowPair
	{
		std::array<eastl::unique_ptr<Texture2D>, 2> geo;
		std::array<eastl::unique_ptr<Texture2D>, 2> mat;
		std::array<eastl::unique_ptr<Texture2D>, 2> virga;
		uint32_t activeIndex = 0;
	};

	struct Generation
	{
		MidCloudSettings settings;
		std::vector<std::pair<MidCloudLayout, float>> states;
		std::string key;
		RegionalWeatherParameters region;
		float2 nearOrigin, farOrigin;
		float phase;
		uint64_t textureRevision;
		uint32_t strip = 0;
	};

	static constexpr uint32_t kGenerationStrips = 16u;
	static bool EnsureWindow(WindowPair& window, uint32_t size, bool doubleBuffer, const char* tag);
	bool EnsureTextures(bool needDoubleBuffer);
	void DispatchWindow(WindowPair& window, uint32_t size, bool areaFilter, float2 originMeters, float2 spanMeters,
		const MidCloudSettings& settings, const std::vector<std::pair<MidCloudLayout, float>>& states,
		TextureManager& textures, float continuousPhase, const RegionalWeatherParameters& region,
		std::array<int32_t, 2> shift, uint32_t firstRow = 0, uint32_t rowCount = 0);
	bool AdvanceGeneration(TextureManager& textures);
	void CaptureOutflow(const CloudWeatherManager& lowWeather, double phase, float2 layerWindDelta, float2 lowBasesMeters, float altitude);
	void PublishWindows();
	void UpdateLayoutFlags(const std::vector<std::pair<MidCloudLayout, float>>& states, const TextureManager& textures);

	WindowPair nearWindow;
	WindowPair farWindow;
	WindowPair buildingNear, buildingFar;
	std::optional<Generation> generation;
	eastl::unique_ptr<ConstantBuffer> parameters;
	eastl::unique_ptr<ConstantBuffer> sourceParameters;
	winrt::com_ptr<ID3D11ComputeShader> sourceShader;
	winrt::com_ptr<ID3D11ComputeShader> nearShader;
	winrt::com_ptr<ID3D11ComputeShader> farShader;
	winrt::com_ptr<ID3D11SamplerState> wrapSampler;
	winrt::com_ptr<ID3D11SamplerState> clampSampler;
	MidCloudTextureSet outputs{};
	std::array<OutflowSample, kOutflowSamples> outflowSamples;
	double outflowPhase = 0.0;
	std::string outflowWorldspace;
	std::array<winrt::com_ptr<ID3D11ShaderResourceView>, 6> outputResources;
	std::string weatherKey;
	float2 nearOrigin{}, farOrigin{};
	float2 nearSpan{ kNearSpanMeters, kNearSpanMeters };
	float2 farSpan{ kFarSpanMeters, kFarSpanMeters };
	float generatedPhase = 0.f;
	uint64_t textureRevision = 0;
	bool finitePaint = false;
	bool hasVirga = false;
	bool scrollBuffersUnavailable = false;
	bool generationBuffersUnavailable = false;
	bool valid = false;
};

struct CloudLayer
{
	float curvatureRadius = 6360.f;  // Physical shell radius in kilometres.
	LowCloudSettings low;
	MidCloudSettings middle;
	CirrusSettings cirrus;
	CloudLightingSettings lighting;
	CloudWindSettings wind;
};

struct CirrusTextureSet
{
	ID3D11ShaderResourceView* weather = nullptr;
	ID3D11ShaderResourceView* patterns = nullptr;
	explicit operator bool() const { return weather && patterns; }
};

struct CirrusMapManager
{
	void SetupResources();
	void CompileShaders(Util::AsyncShaderSet& a_shaders);
	bool ShadersReady(const CirrusSettings& settings) const;
	static void DrawSettings(CirrusSettings& settings, CloudLightingSettings& lighting, TextureManager& textures);
	bool Update(const CirrusSettings& settings, TextureManager& textures, const CloudWeatherManager& weatherMap);
	CirrusTextureSet GetTextures() const;

private:
	static constexpr uint32_t kDimension = 512;
	struct GenerationParameters
	{
		std::array<CirrusNoiseLayer, 2> weather;
		float2 windOffset = {};
		float localWeight = 0.f;
		float localWindScale = 1.f;
		uint32_t localBlendMode = 0;
		float weight = 1.f;
		uint32_t hasPrevious = 0;
		float padding = 0.f;
	};
	static_assert(sizeof(GenerationParameters) == 96);
	std::array<eastl::unique_ptr<Texture2D>, 2> texWeather;
	eastl::unique_ptr<ConstantBuffer> generationCb;
	winrt::com_ptr<ID3D11ComputeShader> weatherProgram;
	winrt::com_ptr<ID3D11ComputeShader> patternProgram;
	winrt::com_ptr<ID3D11ShaderResourceView> patternSource;
	eastl::unique_ptr<Texture2D> patternMoments;
	winrt::com_ptr<ID3D11SamplerState> sampler;
	std::string generatedKey;
	uint64_t generatedRevision = 0;
	uint64_t noiseRevision = 0;
	bool generatedValid = false;
	CirrusTextureSet outputs;
	std::array<winrt::com_ptr<ID3D11ShaderResourceView>, 2> outputResources;
};
