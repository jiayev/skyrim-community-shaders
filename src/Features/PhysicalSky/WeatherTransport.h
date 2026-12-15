#pragma once

#include "Buffer.h"
#include "CloudTransportRefresh.h"
#include "Utils/AsyncShaderSet.h"
#include "WeatherTransportPhase.h"

class WeatherTransport
{
public:
	void CompileShaders(Util::AsyncShaderSet& shaders, const std::filesystem::path& directory);
	void Invalidate();
	void Update(const float4& phase, float albedo, const float3& direction, float sunExtinction, float viewExtinction,
		bool hasEmitter, bool hasSky, bool mediumCut, const CloudTransportMedium& medium);
	void Bind() const;

private:
	static constexpr UINT Width = 64;
	static constexpr UINT Height = 32;
	static constexpr UINT SkyWidth = Width / 2;
	static constexpr UINT SkyHeight = Height / 2;
	static constexpr UINT Levels = 3;

	enum Pass : UINT
	{
		SampleWaterRegion,
		RelightWater,
		BuildNarrowPhase,
		BuildSkyBoundary,
		InjectMaterial,
		SeedRegion,
		Sweep,
		SweepHorizontal,
		Scatter,
		Publish,
		SkyMaterial,
		SeedSkyRegion,
		SweepSky,
		SweepSkyHorizontal,
		ScatterSky,
		PublishSky,
		PassCount
	};

	struct SolveCB
	{
		WeatherAngular::Operator angular;
		UINT level;
		UINT extrapolate;
		float sunScale;
		UINT solveFlags;
		int originCells[Levels][4];
		UINT regionRect[4];
	};
	static_assert(sizeof(SolveCB) % 16 == 0);

	struct ViewCB
	{
		UINT currentLevels, previousLevels;
		float blend, skyBroadMean;
		UINT skyCurrentLevels, skyPreviousLevels;
		float skyBlend, progressive;
		std::array<float, WeatherAngular::kCapPhaseLutSize> phaseLut;
		float4 rootUpdate;
	};

	struct StripRect
	{
		UINT x = 0, y = 0, w = 0, h = 0;
		bool Empty() const { return w == 0 || h == 0; }
	};

	struct LevelState
	{
		int originX = 0;
		int originY = 0;
		float stepXY = 0.f;
		bool initialized = false;
		bool needFullWater = true;
		bool needRelight = false;
		bool needInject = true;
		bool needSkyMaterial = true;
		bool needFullSeedSolar = true;
		bool needFullSeedSky = true;
		UINT solarConverge = 0;
		UINT skyConverge = 0;
		UINT solarIterCount = 0;
		UINT skyIterCount = 0;
		UINT bgSlice = 0;
		UINT pendingSlices = 0;
		std::array<StripRect, 2> solarStrips{};
		UINT solarStripCount = 0;
		std::array<StripRect, 2> skyStrips{};
		UINT skyStripCount = 0;
	};

	void EnsureResources();
	void Dispatch(Pass pass, UINT x, UINT y, UINT z, UINT outputSlot, ID3D11UnorderedAccessView* output);
	void UploadGridLayout(const CloudTransportMedium& medium);
	void UpdateSolveCB(UINT level, UINT extrapolate, const StripRect& rect = { 0, 0, Width, Width });
	void SampleWaterStrips(UINT level, const StripRect* rects, UINT count);
	void RunSolarLevel(UINT level, UINT iterations);
	void RunSkyLevel(UINT level, UINT iterations);
	void SweepSolar(UINT level);
	void SweepSkyLevel(UINT level);

	std::array<winrt::com_ptr<ID3D11ComputeShader>, PassCount> programs;

	// Live single-buffered display atlas & layout (zero multi-frame staging delay).
	std::unique_ptr<Texture2D> gridLayout;
	std::unique_ptr<Texture3D> solarAtlas;
	std::unique_ptr<Texture3D> skyAtlas;

	// Persistent toroidal world-anchored ring buffers (3 levels).
	std::unique_ptr<Texture3D> water;         // 3*64 x 64 x 32 RGBA16F: (tauZ, normSunRGB)
	std::unique_ptr<Texture3D> waterDensity;  // 3*64 x 64 x 32 RG16F: tauZ and relative variance
	std::array<std::unique_ptr<Texture3D>, Levels> solarSource;
	std::unique_ptr<Texture3D> solarSourceScratch;
	std::array<std::unique_ptr<Texture3D>, Levels> skySource;
	std::unique_ptr<Texture3D> skySourceScratch;

	// Persistent parent flight caches (levels 0..Levels-2) in linear local coordinates.
	std::array<std::unique_ptr<Texture3D>, Levels - 1> solarParent;
	std::array<std::unique_ptr<Texture3D>, Levels - 1> skyParent;

	// Persistent per-level medium buffers (linear local coords, never shared across levels).
	std::array<std::unique_ptr<Texture3D>, Levels> solarMedium;
	std::array<std::unique_ptr<Texture3D>, Levels> skyMedium;

	// Shared single-level scratch flight buffers for active level solve.
	std::unique_ptr<Texture3D> solarFlight;
	std::unique_ptr<Texture3D> solarCarry;
	std::unique_ptr<Texture3D> skyFlight;

	std::unique_ptr<Texture2D> narrowPhase;
	std::unique_ptr<Texture2D> skyBoundary;
	std::unique_ptr<ConstantBuffer> solveConstants;
	std::unique_ptr<ConstantBuffer> viewConstants;

	SolveCB solve{};
	WeatherAngular::ScatterMatrix cellScatter{};
	std::array<float, WeatherAngular::kCapPhaseLutSize> capPhaseLut{};
	float3 narrowKey{ -1.f, -1.f, -1.f };
	float2 capPhaseKey{ -1.f, -1.f };
	float skyBroadMean = 0.f;

	std::array<LevelState, Levels> levels{};
	float shellZMin = 0.f;
	float shellZMax = 0.f;
	float shellStepZ = 0.f;
	float3 lastSunDir{ 0.f, 0.f, 1.f };
	float lastAlbedo = -1.f;
	float4 lastPhase{ -1.f, -1.f, -1.f, -1.f };
	float lastSunExt = -1.f;
	float lastViewExt = -1.f;
	uint64_t lastRevision = 0;
	bool hadEmitter = false;
	bool hadSky = false;
	bool hasValidHistory = false;
	UINT publishedSolarLevels = 0;
	UINT publishedSkyLevels = 0;
	UINT frameTick = 0;
	bool allocationFailed = false;
};
