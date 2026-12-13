#pragma once

#include "Buffer.h"
#include "CloudTransportRefresh.h"
#include "Utils/AsyncShaderSet.h"
#include "WeatherTransportPhase.h"

class MiddleTransport
{
public:
	void CompileShaders(Util::AsyncShaderSet& shaders, const std::filesystem::path& directory);
	void Invalidate();
	void Update(const float4& phase, float albedo, const float3& direction, float sunExtinction, float viewExtinction,
		bool hasEmitter, bool hasSky, bool mediumCut, const CloudTransportMedium& medium);
	void Bind() const;
	void Unbind() const;

private:
	static constexpr UINT Width = 32;
	static constexpr UINT Height = 8;
	static constexpr UINT SkyWidth = 16;
	static constexpr UINT SkyHeight = 8;
	static constexpr UINT Levels = 3;

	enum Pass : UINT
	{
		SelectMidGrid,
		SampleMidWater,
		BuildMidSkyBoundary,
		InjectMidSolar,
		SeedMidSolar,
		SweepMidNonHoriz,
		SweepMidHoriz,
		ScatterMidSolar,
		PublishMidSolar,
		MidSkyMaterial,
		SeedMidSky,
		SweepMidSkyNonHoriz,
		SweepMidSkyHoriz,
		ScatterMidSky,
		PublishMidSky,
		PassCount
	};

	struct SolveCB
	{
		WeatherAngular::Operator angular;
		UINT level, pad, extrapolate;
		float sunScale;
	};

	struct ViewCB
	{
		UINT currentLevels, previousLevels;
		float blend, skyBroadMean;
		UINT skyCurrentLevels, skyPreviousLevels;
		float detailFade, rootBlend;
		float4 preview;
	};
	static_assert(sizeof(ViewCB) == 48);

	struct LevelState
	{
		int cellX = 0;
		int cellY = 0;
		bool initialized = false;
		bool needWater = true;
		bool needInject = true;
		bool needSeedSolar = true;
		bool needSeedSky = true;
		UINT solarConverge = 0;
		UINT skyConverge = 0;
		UINT solarIterCount = 0;
		UINT skyIterCount = 0;
	};

	void EnsureResources();
	void Dispatch(Pass pass, UINT x, UINT y, UINT z, UINT outputSlot, ID3D11UnorderedAccessView* output);
	void DispatchSweepPair(ID3D11UnorderedAccessView* output, Pass nonHorizPass, Pass horizPass, UINT horizGroups);
	void RunLevel(UINT level, bool hasEmitter, bool hasSky, UINT solarIters, UINT skyIters);

	std::array<winrt::com_ptr<ID3D11ComputeShader>, PassCount> programs;

	// Live single-buffered display atlas (zero 42-frame staging delay).
	std::unique_ptr<Texture2D> layout;
	std::unique_ptr<Texture3D> radiance;
	std::unique_ptr<Texture3D> sky;
	std::unique_ptr<Texture3D> solarDepth;

	// Persistent per-level warm-start source & medium caches.
	std::array<std::unique_ptr<Texture3D>, Levels> solarSource;
	std::unique_ptr<Texture3D> solarSourceScratch;
	std::array<std::unique_ptr<Texture3D>, Levels> skySource;
	std::unique_ptr<Texture3D> skySourceScratch;
	std::array<std::unique_ptr<Texture3D>, Levels> solarMedium;
	std::array<std::unique_ptr<Texture3D>, Levels> skyMedium;
	std::array<std::unique_ptr<Texture3D>, Levels - 1> solarParent;
	std::array<std::unique_ptr<Texture3D>, Levels - 1> skyParent;

	std::unique_ptr<Texture3D> solarFlight;
	std::unique_ptr<Texture3D> skyFlight;
	std::unique_ptr<Texture3D> waterExt;
	std::unique_ptr<Texture3D> waterSun;
	std::unique_ptr<Texture2D> skyBoundary;
	std::unique_ptr<ConstantBuffer> solveConstants;
	std::unique_ptr<ConstantBuffer> viewConstants;

	SolveCB solve{};
	float2 skyMeanKey{ -1.f, -1.f };
	float skyBroadMean = 0.f;

	std::array<LevelState, Levels> levels{};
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
