#pragma once

#include "Buffer.h"
#include "CloudSkyResponse.h"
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
	static constexpr UINT Iterations = 10;
	static constexpr UINT IterationsPerFrame = 1;
	static constexpr UINT SkyIterationsRoot = 10;
	static constexpr UINT SkyIterationsChild = 5;
	static constexpr UINT BlendFrames = 6;
	static constexpr UINT RefreshDetailBlendFrames = 12;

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

	struct Field
	{
		std::unique_ptr<Texture2D> layout;
		std::unique_ptr<Texture3D> radiance;
		std::unique_ptr<Texture3D> sky;
		std::unique_ptr<Texture3D> solarDepth;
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
		bool building = false;
		UINT publishedLevels = 0;
		UINT readyLevels = 0;
		UINT ping = 0;

		void Reset();
		void Disable();
	};

	void EnsureResources();
	void Dispatch(Pass pass, UINT x, UINT y, UINT z, UINT outputSlot, ID3D11UnorderedAccessView* output);
	void DispatchSweepPair(ID3D11UnorderedAccessView* output, Pass nonHorizPass, Pass horizPass, UINT horizGroups);
	void BeginLevel(Field& field, const float4& phase, float albedo, const float3& direction, float sunExtinction, float viewExtinction, bool hasEmitter, bool hasSky);
	void StepSolarIterations(UINT startIteration);
	void StepSkyIterations(UINT startIteration);
	void PublishLevel(Field& field);
	void CommitField();

	std::array<winrt::com_ptr<ID3D11ComputeShader>, PassCount> programs;
	std::array<Field, 2> fields;
	ChannelBuffers solarBuffers, skyBuffers;
	std::unique_ptr<Texture3D> waterExt, waterSun;
	std::unique_ptr<Texture2D> skyBoundary;
	std::unique_ptr<ConstantBuffer> solveConstants, viewConstants;

	SolveCB solve{};
	float2 skyMeanKey{ -1.f, -1.f };
	float skyBroadMean = 0.f;

	enum class LevelStage
	{
		Begin,
		Iterate,
		Publish,
		Finish
	};

	ChannelState solarState, skyState;
	CloudTransportRefresh refresh;
	CloudSkyResponse skyResponse;
	winrt::com_ptr<ID3D11ComputeShader> publishSkyBasis;
	CloudTransportMedium solveMedium;
	uint64_t solveSkyVersion = 0;
	bool reuseSkyLayout = false;
	UINT current = 0, buildingField = 0, level = 0, iteration = 0, blendFrames = 0, rootBlendFrames = 0;
	LevelStage levelStage = LevelStage::Begin;
	bool refreshPending = false;
	bool fastRoot = false;
	bool allocationFailed = false;
};
