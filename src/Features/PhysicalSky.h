#pragma once

#include "Utils/AsyncShaderSet.h"
#include "Utils/TexturePreview.h"

#include "PhysicalSky/Aerosol.h"
#include "PhysicalSky/AtmosphereLutCache.h"
#include "PhysicalSky/CloudNoiseGenerator.h"
#include "PhysicalSky/CloudWeather.h"
#include "PhysicalSky/Lightning.h"
#include "PhysicalSky/MiddleTransport.h"
#include "PhysicalSky/Storm.h"
#include "PhysicalSky/VoxelCloud.h"
#include "PhysicalSky/WeatherTransport.h"

struct PhysicalSky final : public Feature
{
	////////////////////////////////////////////////// Boilerplate

	// Metadata
	inline std::string GetName() override { return "Physical Sky"; }
	std::string GetDisplayName() override { return T("feature.physical_sky.name", "Physical Sky"); }
	inline std::string GetShortName() override { return "PhysicalSky"; }
	inline std::string_view GetCategory() const override { return FeatureCategories::kSky; }
	inline std::string GetFeatureModLink() override { return MakeNexusModURL("999999"); }
	inline std::pair<std::string, std::vector<std::string>> GetFeatureSummary() override
	{
		return {
			T("feature.physical_sky.description", "Physically based sky model for realistic sky gradients and other astronomical effects."),
			{
				T("feature.physical_sky.key_feature_1", "Physically based atmosphere and aerial perspective."),
				T("feature.physical_sky.key_feature_2", "Procedural sun disk and celestial lighting controls."),
				T("feature.physical_sky.key_feature_3", "Worldspace whitelist and interior override support."),
				T("feature.physical_sky.key_feature_4", "Cloud relighting and silver lining controls."),
			}
		};
	}

	// Functionality
	inline std::string_view GetShaderDefineName() override { return "PHYSICAL_SKY"; }
	inline bool HasShaderDefine(RE::BSShader::Type) override { return true; };

	// Settings & UI
	void DataLoaded() override;
	void RestoreDefaultSettings() override;
	void LoadSettings(json& o_json) override;
	void SaveSettings(json& o_json) override;
	json GetSettingMapEntrySchemas() const override;

	/** @brief Whether Physical Sky can run with the current lighting mode and cell settings. */
	bool IsActive() const;
	/** @brief Whether Physical Sky rendered this frame. */
	bool IsRendering() const { return loaded && cbData.enabled; }
	/** @brief Whether Physical Sky rendered this frame and Sky Sync steers the directional light, not the scene's own. */
	bool OwnsDirectionalLight() const { return IsRendering() && cbData.directionalLightEnabled; }
	/** @brief Whether volumetric clouds are enabled and their screen targets have not failed to allocate. */
	bool VolumetricCloudsEnabled() const { return settings.enableVolumetricClouds && !volumetricScreenResourcesFailed; }

	void DrawSettings() override;
	bool HasDebugSection() const override { return true; }
	void DrawDebugSection() override;
	void SettingsGeneral();
	void SettingsCelestials();
	void SettingsAtmosphere();
	void SettingsClouds();
	void SettingsVolumetricClouds();
	void SettingsWeatherEffects();
	void DrawCloudStatus();
	void DrawCloudLayerProfile();
	void DrawWeatherMapSection();
	/// Show an optional inline map, or the contents of the Editor's live map window.
	void DrawCloudWeatherPreview(bool middle, bool standalone = false);
	/// Draw global noise and texture inputs shared by the cloud layers.
	void DrawCloudResourcesSection();
	void DrawLowCloudSection();
	/// Applies an editable low-cloud species to the baseline or the selected scene.
	void DrawCloudSpeciesPresets();
	void DrawMiddleCloudSpeciesPresets();
	void DrawCloudMotionSection();
	void DrawCloudStormSection();
	void DrawCloudLightingSection();
	void DrawCirrusSection();
	void DrawCloudQualitySection();
	void DrawVanillaCloudSection();

	// Resources
	void SetupResources() override;
	void ClearShaderCache() override;
	/** @brief Queues the sky LUT and aerial perspective shaders. */
	void CompileShaders();
	/** @brief Render thread: publishes finished shaders and queues each group the first frame it is needed. */
	void UpdateShaders();
	bool ShadersOK();

	// Draw
	void Reset() override;
	void EarlyPrepass() override;
	void ReflectionsPrepass() override;
	void Prepass() override;
	void GenerateLuts();
	void AccumShadow();
	inline void PostPostLoad() override { Hooks::Install(); }

	////////////////////////////////////////////////// Feature Specific Data
	constexpr static std::wstring_view kShaderDir = L"Data\\Shaders\\PhysicalSky";
	constexpr static float kClearTransmittance[4] = { 1.f, 1.f, 1.f, 1.f };
	constexpr static float kClearLuminance[4] = {};
	constexpr static float kClearShadowVolume[4] = { 1.f, 0.f, 0.f, 0.f };
	constexpr static uint16_t kTrLutW = 256;
	constexpr static uint16_t kTrLutH = 64;
	constexpr static uint16_t kMsLutW = 32;
	constexpr static uint16_t kMsLutH = 32;
	constexpr static uint16_t kSvLutW = 200;
	constexpr static uint16_t kSvLutH = 150;
	constexpr static uint16_t kApLutW = 32;
	constexpr static uint16_t kApLutH = 32;
	constexpr static uint16_t kApLutD = 32;

	struct WorldspaceInfo
	{
		float zBottom = -14500.f;
	};

	/** @brief Volumetric cloud cost settings written together by the Quality & Performance preset buttons. */
	struct CloudQualityPreset
	{
		float rayMarchRange;      // km
		float shadowVolumeRange;  // km
		float marchStepScale;
		int cloudBlurRadius;  // px
		bool cloudFastReconstruction;
		bool cloudCascadeShadows;
	};
	constexpr static CloudQualityPreset kCloudQualityLow = { 5.f, 4.f, 1.5f, 0, true, false };
	constexpr static CloudQualityPreset kCloudQualityMedium = { 10.f, 8.f, 0.8f, 1, true, true };
	constexpr static CloudQualityPreset kCloudQualityHigh = { 32.f, 8.f, 0.5f, 1, false, true };

	struct Settings
	{
		bool enabled = true;
		bool enableAllExteriorCells = false;
		bool forceEnableAllInteriorCells = false;
		bool overrideDirLight = true;
		bool lightSkyStatics = true;
		float skyStaticsBrightness = 1.0f;
		bool halfResApShadow = false;
		float vanillaMix = 0;
		float trMix = 1;
		float apLumMix = 1;
		float apTrMix = 1;

		float2 cloudShadowRemapRange = float2{ 0, 1.f };

		// Linear RGB illuminance before extinction; working-gamut Y is in lux.
		float3 sunlightColor = float3{ 1.0f, 0.97f, 0.95f } * 10.f;
		float3 masserColor = float3{ 1.0f, 0.6f, 0.6f } * 0.1f;
		float3 secundaColor = float3{ 0.8f, 1.0f, 1.0f } * 0.05f;

		bool proceduralSun = true;
		float sunDiskRad = DirectX::XMConvertToRadians(0.53f);
		float masserDiskRad = DirectX::XMConvertToRadians(8.f);
		float secundaDiskRad = DirectX::XMConvertToRadians(4.f);
		// Off tints the disc with the weather's moon glare instead; its brightness stays derived from the light.
		bool masserDiscMatchLight = true;
		bool secundaDiscMatchLight = true;

		std::map<std::string, WorldspaceInfo> worldspaceWhitelist = {
			{ "Tamriel", { -14500.f } },
			{ "WindhelmWorld", { -14500.f } },
			{ "RiftenWorld", { -14500.f } },
			{ "MarkarthWorld", { -14500.f } },
			{ "WhiterunWorld", { -14500.f } },
			{ "SolitudeWorld", { -14500.f } },
			{ "WhiterunDragonsreachWorld", { -14500.f } },
			{ "DLC01FalmerValley", { 3000.f } },
			{ "DLC1HunterHQWorld", { -14500.f } },
			{ "DLC2SolstheimWorld", { 256.f } }
		};
		float fallbackZBottom = 0.f;
		float3 groundAlbedo = { .2f, .2f, .2f };

		float planetRadius = 6.36e3f;      // in km
		float atmosphereRadius = 6.42e3f;  // in km

		float rayleighFalloff = 1 / 8.69645f;                         // in km^-1
		float3 rayleighScatter = { 6.6049f, 12.345f, 29.413f };       // in megameter^-1 (sRGB band-averaged)
		float3 rayleighScatterAP1 = { 6.9344f, 12.0203f, 28.9100f };  // in megameter^-1 (AP1 band-averaged via CIE 1931 spectral integration)
		Aerosol::Type aerosolType = Aerosol::Type::Custom;
		float aerosolLoading = 1.f;
		float aerosolHumidity = 50.f;
		float aerosolFalloff = 1 / 1.2f;
		float aerosolPhaseG = 0.8f;
		float3 aerosolScatter = { 39.96f, 39.96f, 39.96f };
		float3 aerosolAbsorption = { 4.44f, 4.44f, 4.44f };
		float ozoneAltitude = 22.3499f + 35.66071f * .5f;  // in km
		float ozoneThickness = 35.66071f;
		float3 ozoneAbsorption = { 2.2911f, 1.5404f, 0 };        // sRGB band-averaged
		float3 ozoneAbsorptionAP1 = { 2.2499f, 1.6602f, 0.0f };  // AP1 band-averaged via CIE 1931 spectral integration

		// VANILLA CLOUDS
		bool enableVanillaClouds = true;
		float cloudRelightMix = 1.f;
		float cloudOriginalMix = 0.5f;
		float silverLiningMix = 1.f;
		float silverLiningSpread = 0.f;

		// VOLUMETRIC CLOUDS
		bool enableVolumetricClouds = false;
		float lightningIntensity = 0.f;  // zero restores vanilla weather lightning
		struct LightningSettings
		{
			float rate = 3.f;                       // requested discharges per minute
			float2 distanceRange = { 0.35f, 7.f };  // horizontal kilometres
			float radius = 600.f;                   // equivalent luminous cloud radius, metres
			float cloudLuminance = 1000.f;          // peak cd/m^2
			float channelLuminance = 1.0e7f;        // peak cd/m^2
			float channelRadius = 0.12f;            // metres
			int strokeCount = 3;
			float strokeDuration = 20.f;  // milliseconds, full optical pulse duration
			float strokeInterval = 90.f;  // milliseconds between stroke starts
			float strokeDecay = 0.65f;
			float groundChance = 35.f;            // percent
			float cloudBaseChance = 35.f;         // percent; the remainder is embedded cloud lightning
			float3 color = { 0.86f, 0.9f, 1.f };  // linear sRGB chromaticity
		};
		LightningSettings lightning;
		float rayMarchRange = kCloudQualityMedium.rayMarchRange;
		float shadowVolumeRange = kCloudQualityMedium.shadowVolumeRange;
		float marchStepScale = kCloudQualityMedium.marchStepScale;
		bool usePerformanceCloudSteps = false;
		int cloudBlurRadius = kCloudQualityMedium.cloudBlurRadius;
		bool cloudFastReconstruction = kCloudQualityMedium.cloudFastReconstruction;
		bool cloudCascadeShadows = kCloudQualityMedium.cloudCascadeShadows;
		CloudWeatherSettings cloudWeather = {};
		CloudLayer cloudLayer = {};
		CloudNoiseSettings cloudNoise = {};
		SceneBlend voxelClouds;
		SceneBlend supercellStorms;

		Aerosol::Optics GetAerosolOptics() const;
		void ApplyAerosolOptics();
		/// Validates the lightning controls after loading or scene interpolation.
		void SanitizeLightning();
	} settings;

	struct CbData
	{
		// DYNAMIC
		float2 texDim;
		float2 rcpTexDim;  //
		float2 frameDim;
		float2 rcpFrameDim;  //

		float zCameraPlanet;
		float3 sunDir;  //
		float3 sunlightColor;
		float trMix;  //
		float3 masserDir;
		float apLumMix;  //
		float3 masserColor;
		float apTrMix;  //
		float3 secundaDir;
		float sunDiskCos;  //
		float3 secundaColor;

		// GENERAL
		uint enabled;  //
		uint directionalLightEnabled;
		float vanillaMix;

		// WORLD
		float zBottom;
		float rPlanet;  //
		float rAtmosphere;
		float3 groundAlbedo;  //

		// ATMOSPHERE
		float2 cloudShadowRemapRange;

		float aerosolFalloff;
		float aerosolPhaseG;  //
		float3 aerosolScatter;
		uint halfResApShadow;  //
		float3 aerosolAbsorption;

		float rayleighFalloff;
		float3 rayleighScatter;  //

		float ozoneAltitude;  //
		float ozoneThickness;
		float3 ozoneAbsorption;  //

		// CLOUDS (VANILLA)
		uint enableVanillaClouds;
		float cloudRelightMix;
		float cloudOriginalMix;
		float silverLiningMix;  //
		float silverLiningSpread;

		// VOLUMETRIC CLOUDS (toggle + shadow-volume parameters for GetDirlightTransmittance)
		uint enableVolumetricClouds;
		float shadowVolumeRange;
		float lowestCloudAltitude;  //
		float highestCloudAltitude;
		float3 volCloudScatter;  //
		uint volCloudUseSun;
		float3 volCloudAbsorption;  //
		float volCloudLowBottom;
		float volCloudLowThickness;

		// SETTINGS
		uint lightSkyStatics;
		float skyStaticsBrightness;  //
		float4 lightningPositionRadius;
		float4 lightningEndPosition;
		float4 lightningColorIntensity;
		float4 lightningControl;         // generation, mask history valid, segment count, ownership
		float4 lightningPhotometry;      // cloud and channel cd/m^2, channel radius in m, cloud-base mode
		float4 lightningPlacement;       // pending query: distance bounds in game units, seed, base mode
		float4 lightningChannelEmitter;  // centroid and equivalent projected-area radius, game units
		float4 lightningPreparationPositionRadius;
		float4 lightningPreparationControl;  // base mode, history valid, active mask lane, preparing
		float4 diskAngularRadius;            // Sun, Masser, Secunda, directional light, in radians, independent of disc rendering mode.
		float3 dirLightBodyDir;              // towards the body lighting the scene, blended while the light swings between two
		uint dirLightDiskIndex;              // body whose disc phase the clouds show
		float4 dirLightDisc;                 // world direction to that body, and its glow weight fading out and back in across a swap
		float4 diskBillboardScale;
		float4 moonDiscRadiance[2];  // Masser, Secunda; w = 0: rgb is radiance per texture colour, 1: rgb is mean * solid angle / light Y for the glare tint, -1: vanilla
		// xy = sin/cos(diskAngularRadius.w)
		float4 dirLightDiskSinCos{ 0.f, 1.f, 0.f, 0.f };
	} cbData;
	STATIC_ASSERT_ALIGNAS_16(CbData);

	/** @brief A moon's drawn texture luminance relative to its full-moon texture, and both textures' mean linear colours (zero when unreadable). */
	struct MoonPhotometry
	{
		float phase = 1.f;
		float3 fullMean{};
		float3 currentMean{};
		std::string texturePath;  // bound texture the values were measured for
	};
	std::array<MoonPhotometry, 2> moonPhotometry;  // Masser, Secunda

	eastl::unique_ptr<Texture2D> texTrLut = nullptr;  // transmittance
	eastl::unique_ptr<Texture2D> texDirLightTr = nullptr;
	constexpr static uint32_t kDiskPhaseLutSize = 2048;
	constexpr static uint32_t kCloudCoronaLutSize = 1024;
	constexpr static uint32_t kDiskPhaseLutRows = 12;  // three discs, six corona rows, three multiple-scatter rows
	eastl::unique_ptr<Texture2D> texDiskPhaseLut;
	eastl::unique_ptr<ConstantBuffer> diskPhaseCb;
	std::array<float, 16> diskPhaseParameters = {};
	bool diskPhaseValid = false;
	/** @brief Rebuilds normalized finite-disc scattering responses when angular radii or particle optics change. */
	void UpdateDiskPhaseLut();
	eastl::unique_ptr<Texture2D> texMsLut = nullptr;  // multiscattering
	PhysicalSkyLut::AtmosphereLutCache atmosphereLutCache;
	eastl::unique_ptr<Texture2D> texSvLut = nullptr;  // sky view
	eastl::unique_ptr<Texture2D> texSkyTail = nullptr;
	eastl::unique_ptr<Texture3D> texApLut = nullptr;
	eastl::unique_ptr<Texture2D> texApShadow = nullptr;

	// Volumetric cloud resources
	constexpr static uint16_t kShadowVolW = 256;
	constexpr static uint16_t kShadowVolH = 256;
	constexpr static uint16_t kShadowVolD = 64;
	constexpr static uint16_t kShadowMeanHeights = 64;
	constexpr static uint16_t kProjectedShadowWidth = 128;
	constexpr static uint16_t kProjectedAPShadowDepth = 100;  // Three column parameters and up to 97 depth boundaries.
	constexpr static uint16_t kVolCubeSize = 64;
	eastl::unique_ptr<Texture2D> texStormTiles = nullptr;

	eastl::unique_ptr<Texture2D> texVolTr = nullptr;           // full-resolution volumetric transmittance result
	eastl::unique_ptr<Texture2D> texVolLum = nullptr;          // full-resolution volumetric luminance result
	eastl::unique_ptr<Texture2D> texVolAux = nullptr;          // full-resolution cloud depth/metadata
	eastl::unique_ptr<Texture2D> texVolLowTr = nullptr;        // quarter-resolution trace transmittance
	eastl::unique_ptr<Texture2D> texVolLowLum = nullptr;       // quarter-resolution trace luminance
	eastl::unique_ptr<Texture2D> texVolLowAux = nullptr;       // quarter-resolution trace depth/metadata
	eastl::unique_ptr<Texture2D> texVolFilteredTr = nullptr;   // blurred transmittance for compositing
	eastl::unique_ptr<Texture2D> texVolFilteredLum = nullptr;  // blurred luminance for compositing
	eastl::unique_ptr<Texture2D> texVolHistoryTr = nullptr;
	eastl::unique_ptr<Texture2D> texVolHistoryLum = nullptr;
	eastl::unique_ptr<Texture2D> texVolHistoryAux = nullptr;
	eastl::unique_ptr<Texture2D> texVolCubeTr = nullptr;   // low-resolution cubemap transmittance result
	eastl::unique_ptr<Texture2D> texVolCubeLum = nullptr;  // low-resolution cubemap luminance result
	eastl::unique_ptr<Texture2D> texVolCubeAux = nullptr;
	eastl::unique_ptr<Texture2D> texVolCubeHistoryTr = nullptr;
	eastl::unique_ptr<Texture2D> texVolCubeHistoryLum = nullptr;
	eastl::unique_ptr<Texture2D> texVolCubeHistoryAux = nullptr;
	eastl::unique_ptr<Texture2D> texVolCubeTraceTr = nullptr;
	eastl::unique_ptr<Texture2D> texVolCubeTraceLum = nullptr;
	eastl::unique_ptr<Texture2D> texVolCubeTraceAux = nullptr;
	SkyLightning lightning;
	eastl::unique_ptr<Texture2D> texLightningTrace, texLightningMask, texLightningHistory;
	eastl::unique_ptr<Texture2D> texLightningCubeTrace, texLightningCubeMask, texLightningCubeHistory;
	eastl::unique_ptr<Texture2D> texLightningChannels, texLightningCubeLum;
	winrt::com_ptr<ID3D11ComputeShader> csLightningQuery, csLightningComposite, csLightningCubeComposite;
	eastl::unique_ptr<Texture3D> texShadowVolume = nullptr;  // cloud shadow volume 3D
	eastl::unique_ptr<Texture3D> texShadowVolumeRaw = nullptr;
	eastl::unique_ptr<Texture3D> weatherLightVolume, weatherLightHistory;
	struct WeatherSunColumnData
	{
		float4 across, up, direction;  // basis vectors and first texel centres in metres
		float weight = 0.f;
		uint32_t rowPhase = 0;
		uint32_t rowStride = 0;
		uint32_t padding = 0;
		float2 fineOrigin{};
		float2 finePadding{};
	};
	static_assert(offsetof(WeatherSunColumnData, fineOrigin) == 64);
	static_assert(sizeof(WeatherSunColumnData) == 80);
	struct WeatherSunColumnView
	{
		WeatherSunColumnData current;
		float4 previousAcross{}, previousUp{}, previousDirection{}, previousFineAndWeight{};
	};
	static_assert(sizeof(WeatherSunColumnView) == 144);
	eastl::unique_ptr<Texture3D> weatherSunColumns, weatherSunColumnsNext, weatherSunColumnsPrevious;
	eastl::unique_ptr<ConstantBuffer> weatherSunColumnCB;
	winrt::com_ptr<ID3D11ComputeShader> csWeatherSunColumns, csWeatherSunColumnsOnly;
	WeatherSunColumnData weatherSunColumnPending{}, weatherSunColumnPublished{}, weatherSunColumnPrior{};
	float3 weatherSunColumnShape{};
	uint32_t weatherSunColumnPhase = 0;
	uint32_t weatherSunColumnFlags = 0;
	uint32_t weatherSunColumnBlendFrames = 0;
	WeatherTransport weatherTransport;
	MiddleTransport middleTransport;
	eastl::unique_ptr<Texture3D> weatherAmbientResponse, weatherAmbientHistory, weatherAmbientBoundary, weatherAmbientRadiance;
	uint32_t weatherAmbientUpdates = 0;
	bool weatherAmbientValid = false;
	winrt::com_ptr<ID3D11ComputeShader> csWeatherAmbientSlices, csWeatherAmbientBoundary, csWeatherAmbientResolve;
	winrt::com_ptr<ID3D11ComputeShader> csWeatherLightSlices, csWeatherLightReproject;
	static constexpr uint32_t kWeatherSunSlices = 32;
	static constexpr uint32_t kWeatherSlicesPerFrame = kWeatherSunSlices / 12;
	static_assert(kWeatherSunSlices % kWeatherSlicesPerFrame == 0);
	float4 weatherLightGrid{};
	std::array<float3, kWeatherSunSlices / kWeatherSlicesPerFrame> weatherLightSliceDirections{};
	float2 weatherLightLastWind{};
	float2 weatherLightAltitudes{};
	bool weatherLightValid = false;
	std::string weatherLightWorldspace;
	eastl::unique_ptr<Texture2D> texCloudShadowMean = nullptr;
	eastl::unique_ptr<Texture3D> texProjectedAPShadow;
	uint32_t projectedAPShadowFrame = UINT32_MAX;

	// ImGui::Image cannot sample a cubemap or a volume texture, so those are shown
	// through a 2D view built from the resource itself.
	ankerl::unordered_dense::map<ID3D11Resource*, winrt::com_ptr<ID3D11ShaderResourceView>> debugCubeFaceSrvs;
	int32_t debugCubeFace = 0;
	eastl::unique_ptr<Texture2D> debugApSlice = nullptr;
	TexturePreview texturePreview;
	std::array<bool, 2> showCloudWeatherPreview{};
	std::array<int, 2> cloudWeatherPreviewChannel{};
	bool previewCloudColumns = true;
	bool previewMiddleMaterial = false;
	bool previewMiddleFar = false;
	void DrawDebugCloudTexture(ID3D11ShaderResourceView* srv, const char* id, const char* label, float scale, bool scalar = false);
	ID3D11ShaderResourceView* GetDebugCubeFaceSrv(Texture2D* a_texture);
	ID3D11ShaderResourceView* GetDebugVolumeSliceSrv(ID3D11ShaderResourceView* a_srv, eastl::unique_ptr<Texture2D>& a_target);
	void DrawDebugCube(Texture2D* a_texture, const char* a_label, float a_scale);
	void DrawDebugVolume(ID3D11ShaderResourceView* a_srv, const char* a_label, eastl::unique_ptr<Texture2D>& a_target, float a_scale);

	winrt::com_ptr<ID3D11ShaderResourceView> baseShapeNoiseSrv = nullptr;
	winrt::com_ptr<ID3D11ShaderResourceView> cloudProfileLutSrv = nullptr;
	winrt::com_ptr<ID3D11ShaderResourceView> cloudAdjustmentLutSrv = nullptr;
	winrt::com_ptr<ID3D11ShaderResourceView> importedShapeNoiseSrv = nullptr;
	winrt::com_ptr<ID3D11ShaderResourceView> weatherWorleySrv, weatherProfilesSrv, weatherCurlSrv;
	winrt::com_ptr<ID3D11ShaderResourceView> convectiveTransportSrv;
	winrt::com_ptr<ID3D11ShaderResourceView> importedAdjustmentLutSrv = nullptr;
	CloudNoiseGenerator cloudNoiseGenerator;
	ID3D11ShaderResourceView* CumulusParentNoise() const
	{
		return baseShapeNoiseSrv.get() == cloudNoiseGenerator.Shape() ? cloudNoiseGenerator.Parent() : baseShapeNoiseSrv.get();
	}
	TextureManager cloudTextures{ "Cloud Map" };
	CloudWeatherManager weatherMap;
	// The scene controller already interpolates the weather recipe.
	const MidCloudSettings& VisibleMiddle() const { return settings.cloudLayer.middle; }
	const LowCloudSettings& VisibleLow() const { return settings.cloudLayer.low; }
	const CloudWeatherSettings& VisibleWeather() const { return settings.cloudWeather; }
	float lastCloudHours = -1.f;
	float lastCloudHourOfDay = -1.f;
	bool cloudTimeCut = false;
	uint32_t weatherSceneId = 0;
	float weatherSceneProgress = 0.f;
	CirrusMapManager cirrusMapManager;
	MidCloudMapManager midCloudMapManager;

	static constexpr uint32_t kCloudMsCalibrationSize = 49;

	// Volumetric cloud constants (compute-only)
	struct VolumetricCloudCB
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

		float4 weatherDetail;  // NVDF erosion, reserved, base rise width in metres, wind disturbance
		float4x4 previousViewProj;

		float4 lowCloudPhase;
		uint32_t stormCount;
		uint32_t voxelCount;
		float2 voxelAltitude;
		uint32_t skipShapeNoise;
		uint32_t useVoxelNoise;  // Bitflags: MidFlagValid/FinitePaint/HasVirga/HasVoxelNoise
		float2 noisePadding;     // Previous curvature radius, weather-history refresh weight.
		float4 middleLayer;
		float4 middleNearWindow;
		std::array<float4, kCloudMsCalibrationSize> msCalibration;
		float4 middleFarWindow;
		float4 middleWindAndFlags;
		float4 middleOptics;
		uint32_t weatherLightingPadding{};
		uint32_t updateAmbientMip;
		float stormExtinction;
		float stratusExtinction;
		uint32_t usePerformanceCloudSteps;
		uint32_t weatherLightFirstSlice;
		uint32_t weatherLightSeedStride{};
		uint32_t weatherAmbientUpdate{};
		float4 weatherLightGrid;
		float4 weatherPreviousLightGrid;
		float baseHeightVariation;
		float transportPhase;
		uint32_t finiteCloudWeather;
		uint32_t cloudCascadeShadows;
		float2 upperCloudCorona;
		float2 middleFilamentAxis;
		float2 columnOriginUV;
		float2 columnFrequency;
		float2 profileOriginUV;
		float regionalViewRange, padding{};
	};
	static_assert(offsetof(VolumetricCloudCB, usePerformanceCloudSteps) == 1264);
	static_assert(offsetof(VolumetricCloudCB, weatherLightGrid) == 1280);
	static_assert(offsetof(VolumetricCloudCB, baseHeightVariation) == 1312);
	static_assert(offsetof(VolumetricCloudCB, transportPhase) == 1316);
	static_assert(offsetof(VolumetricCloudCB, finiteCloudWeather) == 1320);
	static_assert(offsetof(VolumetricCloudCB, cloudCascadeShadows) == 1324);
	static_assert(offsetof(VolumetricCloudCB, upperCloudCorona) == 1328);
	static_assert(offsetof(VolumetricCloudCB, columnOriginUV) == 1344);
	static_assert(sizeof(VolumetricCloudCB) == 1376);
	static_assert(offsetof(VolumetricCloudCB, dirlightDir) == 48);
	static_assert(offsetof(VolumetricCloudCB, previousCamera) == 64);
	static_assert(offsetof(VolumetricCloudCB, weatherFrequency) == 128);
	static_assert(offsetof(VolumetricCloudCB, cirrusWindDelta) == 160);
	static_assert(offsetof(VolumetricCloudCB, cloudLightingScale) == 224);
	static_assert(offsetof(VolumetricCloudCB, weatherDetail) == 256);
	static_assert(offsetof(VolumetricCloudCB, previousViewProj) == 272);
	static_assert(offsetof(VolumetricCloudCB, lowCloudPhase) == 336);
	static_assert(offsetof(VolumetricCloudCB, stormCount) == 352);
	static_assert(offsetof(VolumetricCloudCB, skipShapeNoise) == 368);
	static_assert(offsetof(VolumetricCloudCB, middleLayer) == 384);
	static_assert(offsetof(VolumetricCloudCB, msCalibration) == 416);
	static_assert(offsetof(VolumetricCloudCB, middleFarWindow) == 1200);
	static_assert(offsetof(VolumetricCloudCB, middleWindAndFlags) == 1216);
	static_assert(offsetof(VolumetricCloudCB, middleOptics) == 1232);
	static_assert(offsetof(VolumetricCloudCB, updateAmbientMip) == 1252);
	eastl::unique_ptr<ConstantBuffer> volCloudCb = nullptr;
	eastl::unique_ptr<ConstantBuffer> cloudDispatchCb;
	eastl::unique_ptr<Texture2D> texVolStormMotion, texVolCubeStormMotion;
	eastl::unique_ptr<Texture2D> texVoxelTraceTr, texVoxelTraceLum, texVoxelTraceAux, texVoxelTraceMotion, texVoxelTraceLightning;

	eastl::unique_ptr<Texture2D> texVolCloudAmbientSH = nullptr;
	eastl::unique_ptr<Texture2D> texCloudAmbientPartial;
	struct CloudAmbientVolumeCB
	{
		float4 phase;
	};
	static_assert(sizeof(CloudAmbientVolumeCB) == 16);
	eastl::unique_ptr<ConstantBuffer> cloudAmbientVolumeCB = nullptr;
	uint32_t volFrameIndex = 0;
	bool volMainHistoryValid = false;
	bool volLightningMaskDirty = false;
	bool cloudSettingsChanged = false;
	uint64_t lowTransportMapRevision = 0;
	uint64_t middleTransportMapRevision = 0;
	bool volHistoryUnifiedMedium = false;
	float2 volHistoryFrameDim = {};
	float volHistoryCurvatureRadius = 0.f;
	struct CloudWindState
	{
		std::array<double, 2> lowOffset = {};
		std::array<double, 2> highOffset = {};
		std::array<double, 2> middleOffset = {};
		double phase = 0.0;
		float disturbance = 0.f;
		double stormTime = 0.0;
	};
	CloudWindState volWind;
	CloudWindState volHistoryWind;
	// The rising lobe field shares the eight-unit cycle of the thermal solve.
	// ReadConvectiveAir takes the fractional part for the 24-frame velocity LUT.
	float TransportPhase() const { return convectiveTransportSrv ? static_cast<float>(std::fmod(volWind.phase, 8.0)) : -1.f; }
	float4x4 volHistoryViewProj = {};
	float3 volHistoryCamera = {};
	float3 volHistoryLightDirection = {};
	std::string volCloudSettingsKey;
	std::string volCloudHistoryKey;

	// Static low-cloud cross-section shown on the Clouds page.
	static constexpr uint32_t kCloudCrossSectionW = 512;
	static constexpr uint32_t kCloudCrossSectionH = 160;
	eastl::unique_ptr<Texture2D> texCloudCrossSection = nullptr;
	winrt::com_ptr<ID3D11ComputeShader> csCloudCrossSection = nullptr;
	eastl::unique_ptr<ConstantBuffer> cloudCrossSectionCB = nullptr;
	bool cloudCrossSectionDirty = true;
	bool cloudCrossSectionRequested = false;
	bool cloudCrossSectionReady = false;
	float2 cloudCrossSectionCamera = {};
	struct alignas(16) CloudCrossSectionCB
	{
		float4 field;       // frequency X/Y, base altitude (m), top altitude (m)
		float4 cameraSpan;  // camera X/Y (m), weather span X/Y (m)
		float4 shape;       // ordinary and storm bases (m), convective transport phase, base fade (m)
		float4 extinction;  // stratus, cumulus, and cumulonimbus peak extinction per metre
		float4 wind;        // wind offset in metres, NVDF erosion, base height variation in metres
		uint32_t skipShapeNoise;
		uint32_t finiteCloudWeather;
		float2 columnOriginUV;
		float2 columnFrequency;
		float2 profileOriginUV;
	};
	static_assert(sizeof(CloudCrossSectionCB) == 112);

	winrt::com_ptr<ID3D11ComputeShader> csVolMainView = nullptr;
	winrt::com_ptr<ID3D11ComputeShader> csUpperView = nullptr, csUpperSunDepth = nullptr;
	eastl::unique_ptr<Texture2D> texUpperSunDepth;
	static constexpr uint32_t kMiddleBoundsSize = 64, kMiddleBoundsLevels = 7;
	eastl::unique_ptr<Texture2D> texMiddleBounds;
	std::array<winrt::com_ptr<ID3D11ShaderResourceView>, kMiddleBoundsLevels> middleBoundsSrvs;
	std::array<winrt::com_ptr<ID3D11UnorderedAccessView>, kMiddleBoundsLevels> middleBoundsUavs;
	winrt::com_ptr<ID3D11ComputeShader> csMiddleBounds, csMiddleBoundsReduce;
	winrt::com_ptr<ID3D11ComputeShader> csUpperTiles, csUpperViewTiles;
	eastl::unique_ptr<Texture2D> texViewScratch;
	bool middleBoundsDirty = true;
	struct WeatherViewShaders
	{
		winrt::com_ptr<ID3D11ComputeShader> general, bounds, columns, columnsSelected, columnsCached, columnsCachedFast, profiles, deck, unlit;
		winrt::com_ptr<ID3D11ComputeShader> columnsGuided, buildGuide, dilateGuide;
		winrt::com_ptr<ID3D11ComputeShader> cumulusQuality;
		winrt::com_ptr<ID3D11ComputeShader> mixedGuided, buildMixedGuide;
	};
	WeatherViewShaders weatherViewShaders;
	winrt::com_ptr<ID3D11ComputeShader> csWeatherViewArguments;
	std::unique_ptr<Buffer> weatherViewArguments;
	eastl::unique_ptr<Texture3D> weatherViewGuideRaw, weatherViewGuide;
	winrt::com_ptr<ID3D11ComputeShader> csWeatherProfileBounds, csWeatherCloudBounds;
	eastl::unique_ptr<Texture2D> texWeatherProfileBounds, texWeatherCloudBounds;
	std::array<float, 7> cloudWeatherBoundsKey{};
	bool weatherProfileBoundsValid = false;
	bool cloudWeatherBoundsValid = false;
	winrt::com_ptr<ID3D11ComputeShader> csStormTiles = nullptr;
	winrt::com_ptr<ID3D11ComputeShader> csVolMainVolcanic, csVolCubemapVolcanic, csVolShadowVolcanic;
	winrt::com_ptr<ID3D11ComputeShader> csVolMainSingleVolcanic;
	winrt::com_ptr<ID3D11ComputeShader> csVoxelView, csVoxelViewSingle, csVolCubemapVoxel, csVolShadowVoxel, csVoxelLighting;
	winrt::com_ptr<ID3D11ComputeShader> csVolFilter, csVolFilterWide, csVolFilterWideFast;
	winrt::com_ptr<ID3D11ComputeShader> csVolReprojectClear, csVolReprojectFastClear;
	winrt::com_ptr<ID3D11ComputeShader> csVolReproject, csVolReprojectFast;
	winrt::com_ptr<ID3D11ComputeShader> csVolCubeReproject = nullptr;
	winrt::com_ptr<ID3D11ComputeShader> csVolShadowVolume = nullptr;
	winrt::com_ptr<ID3D11ComputeShader> csVolShadowWeather, csVolShadowColumns, csCloudShadowMeanWeather;
	winrt::com_ptr<ID3D11ComputeShader> csVolShadowResample = nullptr;
	winrt::com_ptr<ID3D11ComputeShader> csCloudShadowMean, csCloudShadowMeanVolcanic, csCloudShadowMeanVoxel;
	winrt::com_ptr<ID3D11ComputeShader> csVolCubemap = nullptr;
	winrt::com_ptr<ID3D11ComputeShader> csVolAmbientSH = nullptr;
	winrt::com_ptr<ID3D11ComputeShader> csCloudAmbientReduce;

	winrt::com_ptr<ID3D11SamplerState> sampTileable = nullptr;
	winrt::com_ptr<ID3D11SamplerState> sampCirrus = nullptr;

	// Volumetric cloud methods
	enum class VolumetricCloudPass
	{
		kShadowVolume,
		kMainViewAndCubemap
	};
	void SetupVolumetricResources();
	/** @brief Creates the full-resolution cloud targets on first use; on failure disables volumetric clouds for the session. @return True when they exist. */
	bool EnsureVolumetricScreenResources();
	/** @brief Frees the full-resolution cloud targets; EnsureVolumetricScreenResources recreates them. */
	void ReleaseVolumetricScreenResources();
	uint32_t volumetricIdleFrames = 0;
	static constexpr uint32_t kVolumetricIdleReleaseFrames = 600;
	bool volumetricScreenResourcesFailed = false;
	/** @brief Clears every cloud output to white transmittance and black luminance. */
	void ClearVolumetricToNeutral();
	bool volumetricNeutralCleared = false;  ///< Disabled-cloud targets already hold neutral values.
	/** @brief Queues volumetric cloud shaders and the cloud managers' programs. */
	void CompileVolumetricShaders();
	/// Rebuild the conservative view bounds for the current weather map and layer altitudes.
	bool UpdateWeatherCloudBounds(const VolumetricCloudCB& a_cloudData);
	/// Creates transient view records on demand. The fused trace remains available on failure.
	Util::AsyncShaderSet shaders;  ///< Every Physical Sky shader; compiled off the render thread.
	bool baseShadersQueued = false;
	bool volumetricShadersQueued = false;
	std::atomic_bool recompileRequested{ false };  ///< Set by ClearShaderCache, which the file watcher calls off the render thread.
	void LoadCloudTextures();
	void UpdateCloudWind();
	/// Resolves the worldspace-scoped storm and rejects invalid authored parameters.
	void UpdateCloudStorm(const std::string& worldspace);
	/// Identifies geometry owned by the configured reference while its cloud replacement is ready.
	bool IsReplacedSkyGeometry(const RE::BSGeometry* geometry) const;
	CloudStormManager cloudStormManager;
	VoxelCloudManager voxelCloudManager;
	void RenderVolumetricClouds(VolumetricCloudPass a_pass);
	float3 ResolveCloudLightDirection() const;
	VolumetricCloudCB BuildVolumetricCloudCB(const float3& a_cloudLightDir, const float2& a_frameDim, uint32_t a_lowW, uint32_t a_lowH,
		const MidCloudTextureSet& a_middleTextures, bool a_renderCirrus, ID3D11ShaderResourceView* a_voxelNoise,
		float4& a_outAmbientPhase);
	struct WeatherLightPlan
	{
		bool rebuildSun = false;
		bool reprojectSun = false;
		bool rebuildAmbient = false;
	};
	WeatherLightPlan PlanWeatherLightUpdate(VolumetricCloudCB& a_cloudData, const float3& a_cloudLightDir, bool a_mainView, bool a_updateAmbient);
	void UpdateWeatherLightVolumes(const VolumetricCloudCB& a_cloudData, const float3& a_cloudLightDir, const WeatherLightPlan& a_plan, bool a_updateAmbient);
	void InvalidateWeatherSunColumns();
	std::array<ID3D11ShaderResourceView*, 2> UpdateWeatherSunColumns(const VolumetricCloudCB& a_cloudData, bool a_enable);
	void UpdateCloudAmbientVolumes(const std::array<ID3D11ShaderResourceView*, 12>& a_srvs, ID3D11ShaderResourceView* a_ambientShSrv, bool a_updateAmbient);
	void RenderCloudShadowPass(const VolumetricCloudCB& a_cloudData, const float3& a_cloudLightDir, bool a_voxelActive);
	void RenderMainCloudView(const VolumetricCloudCB& a_cloudData, const float3& a_cloudLightDir, uint32_t a_renderW, uint32_t a_renderH,
		uint32_t a_lowW, uint32_t a_lowH, bool a_stormActive, bool a_renderCirrus, int a_blurRadius,
		const float4& a_ambientPhase, const std::array<ID3D11ShaderResourceView*, 12>& a_srvs, ID3D11ShaderResourceView* a_ambientShSrv,
		ID3D11ShaderResourceView* a_columns, ID3D11ShaderResourceView* a_cloudBody, std::array<ID3D11ShaderResourceView*, 3>& a_outputSrvs);
	void RenderCloudCubemap(bool a_voxelActive);
	void UnbindVolumetricCloudPass(const std::array<ID3D11ShaderResourceView*, 3>& a_outputSrvs);
	/// Rebuilds the low-cloud slab preview used by DrawCloudLayerProfile().
	void RenderCloudCrossSection();
	void GenerateSkyTail();

	winrt::com_ptr<ID3D11SamplerState> sampTr = nullptr;
	winrt::com_ptr<ID3D11SamplerState> sampSv = nullptr;
	winrt::com_ptr<ID3D11SamplerState> sampNoise = nullptr;

	winrt::com_ptr<ID3D11ComputeShader> csTrLutGen = nullptr;
	winrt::com_ptr<ID3D11ComputeShader> csDiskPhaseLutGen;
	winrt::com_ptr<ID3D11ComputeShader> csMsLutGen = nullptr;
	winrt::com_ptr<ID3D11ComputeShader> csSvLutGen = nullptr;
	winrt::com_ptr<ID3D11ComputeShader> csSkyTailGen = nullptr;
	winrt::com_ptr<ID3D11ComputeShader> csApLutGen = nullptr;
	winrt::com_ptr<ID3D11ComputeShader> csShadowAccum = nullptr;
	winrt::com_ptr<ID3D11ComputeShader> csShadowAccumHalfRes = nullptr;

	ID3D11SamplerState* originalPSSamplers[2] = { nullptr, nullptr };
	winrt::com_ptr<ID3D11Buffer> originalVSSkyFeatureBuffer = nullptr;
	winrt::com_ptr<ID3D11SamplerState> originalPSGrassSampler = nullptr;
	winrt::com_ptr<ID3D11SamplerState> originalPSWaterSampler = nullptr;
	uint32_t originalPSWaterSamplerModifiedBits = 0;
	bool grassSamplerModified = false;
	bool waterSamplerModified = false;

	void ModifySky();
	void RestoreSamplers();
	void ModifyGrass();
	void RestoreGrassSampler();
	/** @brief Render thread, start of a water batch: binds the sky sampler to s13 once for every draw in it. */
	void ModifyWater();
	/** @brief Render thread, each water draw: keeps the renderer from re-binding s13. */
	void HoldWaterSampler();
	void RestoreWaterSampler();
	struct Hooks
	{
		struct BSCullingProcess_AppendVirtual
		{
			static void thunk(RE::BSCullingProcess* process, RE::BSGeometry& geometry, std::int32_t alphaGroupIndex);
			static inline REL::Relocation<decltype(thunk)> func;
		};

		struct BSEffectShaderProperty_GetRenderPasses
		{
			static RE::BSShaderProperty::RenderPassArray* thunk(RE::BSEffectShaderProperty* property, RE::BSGeometry* geometry, std::uint32_t renderMode, RE::BSShaderAccumulator* accumulator);
			static inline REL::Relocation<decltype(thunk)> func;
		};

		struct BSSkyShader_SetupGeometry
		{
			static void thunk(RE::BSShader* This, RE::BSRenderPass* Pass, uint32_t RenderFlags);
			static inline REL::Relocation<decltype(thunk)> func;
		};

		struct BSSkyShader_RestoreGeometry
		{
			static void thunk(RE::BSShader* This, RE::BSRenderPass* Pass, uint32_t RenderFlags);
			static inline REL::Relocation<decltype(thunk)> func;
		};

		struct BSGrassShader_SetupGeometry
		{
			static void thunk(RE::BSShader* This, RE::BSRenderPass* Pass, uint32_t RenderFlags);
			static inline REL::Relocation<decltype(thunk)> func;
		};

		struct BSGrassShader_RestoreGeometry
		{
			static void thunk(RE::BSShader* This, RE::BSRenderPass* Pass, uint32_t RenderFlags);
			static inline REL::Relocation<decltype(thunk)> func;
		};

		struct BSWaterShader_SetupGeometry
		{
			static void thunk(RE::BSShader* This, RE::BSRenderPass* Pass, uint32_t RenderFlags);
			static inline REL::Relocation<decltype(thunk)> func;
		};

		struct BSWaterShader_SetupTechnique
		{
			static bool thunk(RE::BSShader* This, uint32_t Technique);
			static inline REL::Relocation<decltype(thunk)> func;
		};

		struct BSWaterShader_RestoreTechnique
		{
			static void thunk(RE::BSShader* This, uint32_t Technique);
			static inline REL::Relocation<decltype(thunk)> func;
		};

		static void Install()
		{
			SkyLightning::InstallHooks();
			stl::write_vfunc<0x18, BSCullingProcess_AppendVirtual>(RE::VTABLE_BSCullingProcess[0]);
			stl::write_vfunc<0x2A, BSEffectShaderProperty_GetRenderPasses>(RE::VTABLE_BSEffectShaderProperty[0]);
			stl::write_vfunc<0x6, BSSkyShader_SetupGeometry>(RE::VTABLE_BSSkyShader[0]);
			stl::write_vfunc<0x7, BSSkyShader_RestoreGeometry>(RE::VTABLE_BSSkyShader[0]);
			stl::write_vfunc<0x6, BSGrassShader_SetupGeometry>(RE::VTABLE_BSGrassShader[0]);
			stl::write_vfunc<0x7, BSGrassShader_RestoreGeometry>(RE::VTABLE_BSGrassShader[0]);
			stl::write_vfunc<0x6, BSWaterShader_SetupGeometry>(RE::VTABLE_BSWaterShader[0]);
			stl::write_vfunc<0x2, BSWaterShader_SetupTechnique>(RE::VTABLE_BSWaterShader[0]);
			stl::write_vfunc<0x3, BSWaterShader_RestoreTechnique>(RE::VTABLE_BSWaterShader[0]);
		}
	};
};
