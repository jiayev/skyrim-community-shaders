#pragma once

#include "Buffer.h"
#include "CloudSkyResponse.h"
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
	static constexpr UINT Width = 96;
	static constexpr UINT Height = 24;
	static constexpr UINT SkyWidth = Width / 2;
	static constexpr UINT SkyHeight = Height / 2;
	static constexpr UINT Levels = 5;
	static constexpr UINT BlendFrames = 8;
	static constexpr UINT RefreshDetailBlendFrames = 16;
	static constexpr UINT IterationsPerFrame = 1;
	static constexpr UINT RootIterations = 24;
	static constexpr UINT RootPreviewIterations = 6;
	static constexpr UINT SolarChildIterations = 16;
	static constexpr UINT SkyChildIterations = 8;

	enum class LevelStage
	{
		Prepare,
		SampleWater,
		BuildMedium,
		Iterate,
		PublishSolar,
		PublishSky,
		Finish
	};

	enum Pass : UINT
	{
		ObserveReceivers,
		SelectGrid,
		SampleWater,
		SampleRootWater,
		RelightWater,
		BuildNarrowPhase,
		BuildSkyBoundary,
		Inject,
		Material,
		Seed,
		Sweep,
		SweepHorizontal,
		Scatter,
		Publish,
		SkyMaterial,
		SeedSky,
		SweepSky,
		SweepSkyHorizontal,
		ScatterSky,
		PublishSky,
		GatherSolarDetail,
		GatherSkyDetail,
		SmoothSolarDetail,
		SmoothSkyDetail,
		PassCount
	};

	struct SolveCB
	{
		WeatherAngular::Operator angular;
		UINT level;
		float detailStrength;
		UINT extrapolate;
		float sunScale;
	};

	struct ViewCB
	{
		UINT currentLevels, previousLevels;
		float blend, skyBroadMean;
		UINT skyCurrentLevels, skyPreviousLevels;
		float skyBlend, progressive;
		std::array<float, WeatherAngular::kCapPhaseLutSize> phaseLut;
		float4 rootUpdate;
	};

	struct Field
	{
		std::unique_ptr<Texture2D> layout;
		std::unique_ptr<Texture3D> radiance;
		std::unique_ptr<Texture3D> sky;
	};

	struct ChannelBuffers
	{
		std::array<std::unique_ptr<Texture3D>, 2> source;
		std::unique_ptr<Texture3D> medium, flight, parent;

		void Allocate(UINT width, UINT height, const char* prefix);
		void Reset();
	};

	struct ChannelState
	{
		UINT publishedLevels = 0;
		bool building = false;
		UINT readyLevels = 0;
		UINT blendFrames = 0;
		UINT rootBlendFrames = 0;
		UINT ping = 0;

		void Reset();
		void Disable();
		void Publish(UINT level, UINT fadeFrames)
		{
			if (level == 0 && readyLevels == 0)
				rootBlendFrames = BlendFrames;
			if (readyLevels != level + 1)
				blendFrames = fadeFrames;
			readyLevels = level + 1;
		}
		static float Blend(UINT frames, UINT duration = BlendFrames)
		{
			const float t = 1.f - float(frames) / duration;
			return t * t * (3.f - 2.f * t);
		}
	};

	void EnsureResources();
	void Dispatch(Pass pass, UINT x, UINT y, UINT z, UINT outputSlot, ID3D11UnorderedAccessView* output);
	void DispatchSweepPair(ID3D11UnorderedAccessView* output, Pass diagonalPass, UINT diagonalGroups, Pass horizontalPass, UINT horizontalGroups);
	void PrepareLevel(const float4& phase, float albedo, const float3& direction, float sunExtinction, float viewExtinction, bool hasEmitter, bool hasSky);
	void SampleLevelWater();
	void BuildMedium();
	void StepSolarIterations(UINT count);
	void StepSkyIterations(UINT count);
	void PublishChannel(ChannelBuffers& channel, Texture3D& atlas, bool sky);
	void PublishSolarLevel(Field& field);
	void PublishSkyLevel(Field& field);
	void CommitField();

	std::array<winrt::com_ptr<ID3D11ComputeShader>, PassCount> programs;
	std::array<Field, 2> fields;
	ChannelBuffers solarBuffers, skyBuffers;
	std::unique_ptr<Texture3D> solarRoot, skyRoot, detailMoments, smoothedDetail;
	std::unique_ptr<Texture3D> water, waterDensity, deposits;
	std::unique_ptr<Texture2D> buildLayout, receivers, narrowPhase, skyBoundary;
	std::unique_ptr<ConstantBuffer> solveConstants, viewConstants;

	SolveCB solve{};
	std::array<float, WeatherAngular::kCapPhaseLutSize> capPhaseLut{};
	float3 narrowKey{ -1.f, -1.f, -1.f };
	float2 capPhaseKey{ -1.f, -1.f };
	float skyBroadMean = 0.f;

	ChannelState solarState, skyState;
	CloudTransportRefresh refresh;
	CloudSkyResponse skyResponse;
	winrt::com_ptr<ID3D11ComputeShader> publishSkyBasis;
	UINT current = 0, buildingField = 0, level = 0;
	UINT solarIteration = 0, skyIteration = 0;
	LevelStage levelStage = LevelStage::Prepare;
	bool refreshPending = false;
	bool fastRoot = false;
	bool publishingPreview = false;
	bool previewPublished = false;
	bool allocationFailed = false;
	CloudTransportMedium waterMedium, solveMedium;
	uint64_t solveSkyVersion = 0;
	float waterExtinction = 0.f, solveExtinction = 0.f;
	bool reuseWater = false;
	bool reuseSkyLayout = false;
	bool waterComplete = false;
};
