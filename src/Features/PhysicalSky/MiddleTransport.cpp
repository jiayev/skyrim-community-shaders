#include "MiddleTransport.h"

#include <algorithm>
#include <cmath>

namespace
{
	// Solve-time slots mirror WeatherTransport (only bound during MiddleTransport::Update()).
	// View-time slots (t71, t78..t84, b10) are strictly disjoint from WeatherTransport (t47..t53, b8)
	// and storms (t55..t57) so both low and middle transport stay bound cleanly in cubemap & upper passes.
	namespace MidSlots
	{
		constexpr UINT kWaterExtSrv = 43;
		constexpr UINT kWaterSunSrv = 44;
		constexpr UINT kPreviousSrv = 45;
		constexpr UINT kGridSrv = 46;
		constexpr UINT kFlightSrv = 47;
		constexpr UINT kSkyBoundarySrv = 51;
		constexpr UINT kMediumSrv = 53;
		constexpr UINT kParentSrv = 54;

		constexpr UINT kViewPrevDepthSrv = 71;
		constexpr UINT kViewBaseSrv = 78;  // t78..t84 (7 SRVs)
		constexpr UINT kViewCount = 7;

		constexpr UINT kGridOrDepthUav = 0;
		constexpr UINT kWaterExtOrMediumUav = 1;
		constexpr UINT kWaterSunOrSourceUav = 2;
		constexpr UINT kFlightOrBoundaryUav = 3;
		constexpr UINT kParentUav = 4;
		constexpr UINT kSolvedUav = 5;

		constexpr UINT kViewCb = 10;
		constexpr UINT kSolveCb = 11;
	}

	constexpr float kMidLevelStepXY[3] = { 7500.f, 2000.f, 500.f };

	std::unique_ptr<Texture3D> MakeMidVolume(UINT width, UINT height, UINT depth, DXGI_FORMAT format, const char* name)
	{
		D3D11_TEXTURE3D_DESC desc{ width, height, depth, 1, format, D3D11_USAGE_DEFAULT, D3D11_BIND_SHADER_RESOURCE | D3D11_BIND_UNORDERED_ACCESS };
		auto result = std::make_unique<Texture3D>(desc, name);
		D3D11_SHADER_RESOURCE_VIEW_DESC srv{ .Format = format, .ViewDimension = D3D11_SRV_DIMENSION_TEXTURE3D, .Texture3D = { 0, 1 } };
		D3D11_UNORDERED_ACCESS_VIEW_DESC uav{ .Format = format, .ViewDimension = D3D11_UAV_DIMENSION_TEXTURE3D, .Texture3D = { 0, 0, depth } };
		result->CreateSRV(srv);
		result->CreateUAV(uav);
		return result;
	}

	std::unique_ptr<Texture2D> MakeMidPlane(UINT width, UINT height, DXGI_FORMAT format, const char* name)
	{
		D3D11_TEXTURE2D_DESC desc{ width, height, 1, 1, format, { 1, 0 }, D3D11_USAGE_DEFAULT, D3D11_BIND_SHADER_RESOURCE | D3D11_BIND_UNORDERED_ACCESS };
		auto result = std::make_unique<Texture2D>(desc, name);
		D3D11_SHADER_RESOURCE_VIEW_DESC srv{ .Format = format, .ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D, .Texture2D = { 0, 1 } };
		D3D11_UNORDERED_ACCESS_VIEW_DESC uav{ .Format = format, .ViewDimension = D3D11_UAV_DIMENSION_TEXTURE2D, .Texture2D = {} };
		result->CreateSRV(srv);
		result->CreateUAV(uav);
		return result;
	}

	void BindMidInput(UINT slot, ID3D11ShaderResourceView* resource)
	{
		globals::d3d::context->CSSetShaderResources(slot, 1, &resource);
	}
}

void MiddleTransport::CompileShaders(Util::AsyncShaderSet& shaders, const std::filesystem::path& directory)
{
	Invalidate();
	allocationFailed = false;
	constexpr const char* entries[] = {
		"SelectMidGrid", "SampleMidWater", "BuildMidSkyBoundary",
		"InjectMidSolar", "SeedMidSolar", "SweepMidNonHoriz", "SweepMidHoriz", "ScatterMidSolar", "PublishMidSolar",
		"MidSkyMaterial", "SeedMidSky", "SweepMidSkyNonHoriz", "SweepMidSkyHoriz", "ScatterMidSky", "PublishMidSky"
	};
	static_assert(std::size(entries) == PassCount);
	for (UINT i = 0; i < PassCount; ++i) {
		const bool scene = i <= BuildMidSkyBoundary;
		const auto path = directory / (scene ? "MiddleTransportScene.cs.hlsl" : "MiddleTransport.cs.hlsl");
		Util::AsyncShaderSet::Defines defines;
		if (scene)
			defines = { { "NO_CLOUD_STORMS", "" } };
		shaders.Add(programs[i], path.wstring(), std::move(defines), entries[i]);
	}
}

void MiddleTransport::Invalidate()
{
	for (auto& lvl : levels)
		lvl = {};
	skyMeanKey = { -1.f, -1.f };
	skyBroadMean = 0.f;
	lastSunDir = { 0.f, 0.f, 1.f };
	lastAlbedo = -1.f;
	lastPhase = { -1.f, -1.f, -1.f, -1.f };
	lastSunExt = lastViewExt = -1.f;
	lastRevision = 0;
	hadEmitter = hadSky = hasValidHistory = false;
	publishedSolarLevels = publishedSkyLevels = 0;
	frameTick = 0;
}

void MiddleTransport::EnsureResources()
{
	static_assert(Width % 4 == 0 && Height == 8 && SkyWidth * 2 == Width && SkyHeight == 8 && Levels == 3);
	if (viewConstants || allocationFailed)
		return;
	try {
		constexpr auto half = DXGI_FORMAT_R16G16B16A16_FLOAT;
		constexpr UINT kDirections = static_cast<UINT>(WeatherAngular::kDirections);
		layout = MakeMidPlane(8, 1, DXGI_FORMAT_R32G32B32A32_FLOAT, "PhysicalSky::MiddleTransportGrid");
		radiance = MakeMidVolume(4 * Width, Width, Levels * Height, half, "PhysicalSky::MiddleTransportField");
		sky = MakeMidVolume(2 * SkyWidth, SkyWidth, Levels * SkyHeight, half, "PhysicalSky::MiddleSkyField");
		solarDepth = MakeMidVolume(Width, Width, Levels * Height, DXGI_FORMAT_R16G16_FLOAT, "PhysicalSky::MiddleSolarDepth");

		for (UINT i = 0; i < Levels; ++i) {
			solarSource[i] = MakeMidVolume(Width, Width, kDirections * Height, half, "PhysicalSky::MiddleTransportSource");
			skySource[i] = MakeMidVolume(SkyWidth, SkyWidth, kDirections * SkyHeight, half, "PhysicalSky::MiddleSkySource");
			solarMedium[i] = MakeMidVolume(Width, Width, Height, half, "PhysicalSky::MiddleTransportMedium");
			skyMedium[i] = MakeMidVolume(SkyWidth, SkyWidth, SkyHeight, half, "PhysicalSky::MiddleSkyMedium");
		}
		solarSourceScratch = MakeMidVolume(Width, Width, kDirections * Height, half, "PhysicalSky::MiddleTransportSourceScratch");
		skySourceScratch = MakeMidVolume(SkyWidth, SkyWidth, kDirections * SkyHeight, half, "PhysicalSky::MiddleSkySourceScratch");

		for (UINT i = 0; i < Levels - 1; ++i) {
			solarParent[i] = MakeMidVolume(Width, Width, kDirections * Height, half, "PhysicalSky::MiddleTransportParent");
			skyParent[i] = MakeMidVolume(SkyWidth, SkyWidth, kDirections * SkyHeight, half, "PhysicalSky::MiddleSkyParent");
		}

		solarFlight = MakeMidVolume(Width, Width, kDirections * Height, half, "PhysicalSky::MiddleTransportFlight");
		skyFlight = MakeMidVolume(SkyWidth, SkyWidth, kDirections * SkyHeight, half, "PhysicalSky::MiddleSkyFlight");
		waterExt = MakeMidVolume(Levels * Width, Width, Height, half, "PhysicalSky::MiddleTransportWaterExt");
		waterSun = MakeMidVolume(Levels * Width, Width, Height, half, "PhysicalSky::MiddleTransportWaterSun");
		skyBoundary = MakeMidPlane(kDirections, SkyHeight, half, "PhysicalSky::MiddleSkyBoundary");
		solveConstants = std::make_unique<ConstantBuffer>(ConstantBufferDesc<SolveCB>(), "PhysicalSky::MiddleTransportSolve");
		viewConstants = std::make_unique<ConstantBuffer>(ConstantBufferDesc<ViewCB>(), "PhysicalSky::MiddleTransportView");
	} catch (const std::exception& e) {
		layout.reset();
		radiance.reset();
		sky.reset();
		solarDepth.reset();
		solarSource = {};
		solarSourceScratch.reset();
		skySource = {};
		skySourceScratch.reset();
		solarMedium = {};
		skyMedium = {};
		solarParent = {};
		skyParent = {};
		solarFlight.reset();
		skyFlight.reset();
		waterExt.reset();
		waterSun.reset();
		skyBoundary.reset();
		solveConstants.reset();
		viewConstants.reset();
		allocationFailed = true;
		logger::warn("Middle cloud transport allocation failed: {}", e.what());
	}
}

void MiddleTransport::Dispatch(Pass pass, UINT x, UINT y, UINT z, UINT outputSlot, ID3D11UnorderedAccessView* output)
{
	auto* context = globals::d3d::context;
	context->CSSetShader(programs[pass].get(), nullptr, 0);
	context->CSSetUnorderedAccessViews(outputSlot, 1, &output, nullptr);
	context->Dispatch(x, y, z);
	output = nullptr;
	context->CSSetUnorderedAccessViews(outputSlot, 1, &output, nullptr);
}

void MiddleTransport::DispatchSweepPair(ID3D11UnorderedAccessView* output, Pass nonHorizPass, Pass horizPass, UINT horizGroups)
{
	static_assert(Width % 4u == 0 && SkyWidth % 4u == 0 && Height == 8u && SkyHeight == 8u);
	auto* context = globals::d3d::context;
	context->CSSetUnorderedAccessViews(MidSlots::kFlightOrBoundaryUav, 1, &output, nullptr);
	context->CSSetShader(programs[nonHorizPass].get(), nullptr, 0);
	context->Dispatch(1, 1, 10);
	context->CSSetShader(programs[horizPass].get(), nullptr, 0);
	context->Dispatch(horizGroups, 4, 1);
	output = nullptr;
	context->CSSetUnorderedAccessViews(MidSlots::kFlightOrBoundaryUav, 1, &output, nullptr);
}

void MiddleTransport::RunLevel(UINT level, bool hasEmitter, bool hasSky, UINT solarIters, UINT skyIters)
{
	auto* context = globals::d3d::context;
	auto& st = levels[level];
	constexpr UINT groupsXY = Width / 4;
	constexpr UINT groupsZ = Height / 4;
	constexpr UINT skyGroupsXY = SkyWidth / 4;
	constexpr UINT skyGroupsZ = SkyHeight / 4;

	solve.level = level;
	solve.pad = 0;
	solve.extrapolate = 0;
	solveConstants->Update(solve);

	if (st.needWater) {
		ID3D11UnorderedAccessView* uavs[2] = { waterExt->uav.get(), waterSun->uav.get() };
		context->CSSetShader(programs[SampleMidWater].get(), nullptr, 0);
		context->CSSetUnorderedAccessViews(MidSlots::kWaterExtOrMediumUav, 2, uavs, nullptr);
		context->Dispatch(groupsXY, groupsXY, groupsZ);
		ID3D11UnorderedAccessView* nullUavs[2] = {};
		context->CSSetUnorderedAccessViews(MidSlots::kWaterExtOrMediumUav, 2, nullUavs, nullptr);
		st.needWater = false;
		st.needInject = true;
	}

	if (st.needInject) {
		BindMidInput(MidSlots::kWaterExtSrv, waterExt->srv.get());
		BindMidInput(MidSlots::kWaterSunSrv, waterSun->srv.get());
		if (hasEmitter) {
			ID3D11UnorderedAccessView* uavs[2] = { solarDepth->uav.get(), solarMedium[level]->uav.get() };
			context->CSSetShader(programs[InjectMidSolar].get(), nullptr, 0);
			context->CSSetUnorderedAccessViews(MidSlots::kGridOrDepthUav, 2, uavs, nullptr);
			context->Dispatch(groupsXY, groupsXY, groupsZ);
			ID3D11UnorderedAccessView* nullUavs[2] = {};
			context->CSSetUnorderedAccessViews(MidSlots::kGridOrDepthUav, 2, nullUavs, nullptr);
		}
		if (hasSky) {
			Dispatch(MidSkyMaterial, skyGroupsXY, skyGroupsXY, skyGroupsZ, MidSlots::kWaterExtOrMediumUav, skyMedium[level]->uav.get());
		}
		BindMidInput(MidSlots::kWaterExtSrv, nullptr);
		BindMidInput(MidSlots::kWaterSunSrv, nullptr);
		st.needInject = false;
	}

	if (hasEmitter && solarIters > 0) {
		BindMidInput(MidSlots::kMediumSrv, solarMedium[level]->srv.get());
		BindMidInput(MidSlots::kParentSrv, level > 0 ? solarParent[level - 1]->srv.get() : nullptr);
		if (st.needSeedSolar) {
			Dispatch(SeedMidSolar, groupsXY, groupsXY, groupsZ, MidSlots::kWaterSunOrSourceUav, solarSource[level]->uav.get());
			st.needSeedSolar = false;
			st.solarIterCount = 0;
		}
		for (UINT i = 0; i < solarIters; ++i) {
			const bool isLast = (i + 1u == solarIters);
			solve.extrapolate = st.solarIterCount & 1u;
			solveConstants->Update(solve);
			BindMidInput(MidSlots::kPreviousSrv, solarSource[level]->srv.get());
			DispatchSweepPair(solarFlight->uav.get(), SweepMidNonHoriz, SweepMidHoriz, Width / 4);
			BindMidInput(MidSlots::kFlightSrv, solarFlight->srv.get());
			// Publish and scatter read the same fourteen incident directions.
			// The last iteration writes both targets from a single flight.
			if (isLast) {
				BindMidInput(MidSlots::kParentSrv, nullptr);
				ID3D11UnorderedAccessView* outputs[] = {
					level + 1u < Levels ? solarParent[level]->uav.get() : nullptr,
					radiance->uav.get()
				};
				static_assert(MidSlots::kSolvedUav == MidSlots::kParentUav + 1u);
				context->CSSetUnorderedAccessViews(MidSlots::kParentUav, 2, outputs, nullptr);
			}
			Dispatch(isLast ? PublishMidSolar : ScatterMidSolar, groupsXY, groupsXY, groupsZ, MidSlots::kWaterSunOrSourceUav, solarSourceScratch->uav.get());
			if (isLast) {
				ID3D11UnorderedAccessView* nullOutputs[2]{};
				context->CSSetUnorderedAccessViews(MidSlots::kParentUav, 2, nullOutputs, nullptr);
			}
			BindMidInput(MidSlots::kFlightSrv, nullptr);
			solarSource[level].swap(solarSourceScratch);
			++st.solarIterCount;
		}
		BindMidInput(MidSlots::kPreviousSrv, nullptr);
		BindMidInput(MidSlots::kMediumSrv, nullptr);
		BindMidInput(MidSlots::kParentSrv, nullptr);
	}

	if (hasSky && skyIters > 0) {
		BindMidInput(MidSlots::kMediumSrv, skyMedium[level]->srv.get());
		BindMidInput(MidSlots::kParentSrv, level > 0 ? skyParent[level - 1]->srv.get() : nullptr);
		BindMidInput(MidSlots::kSkyBoundarySrv, skyBoundary->srv.get());
		if (st.needSeedSky) {
			Dispatch(SeedMidSky, skyGroupsXY, skyGroupsXY, skyGroupsZ, MidSlots::kWaterSunOrSourceUav, skySource[level]->uav.get());
			st.needSeedSky = false;
			st.skyIterCount = 0;
		}
		for (UINT i = 0; i < skyIters; ++i) {
			const bool isLast = (i + 1u == skyIters);
			solve.extrapolate = st.skyIterCount & 1u;
			solveConstants->Update(solve);
			BindMidInput(MidSlots::kPreviousSrv, skySource[level]->srv.get());
			DispatchSweepPair(skyFlight->uav.get(), SweepMidSkyNonHoriz, SweepMidSkyHoriz, SkyWidth / 4);
			BindMidInput(MidSlots::kFlightSrv, skyFlight->srv.get());
			// Publish and scatter read the same fourteen incident directions.
			// The last iteration writes both targets from a single flight.
			if (isLast) {
				BindMidInput(MidSlots::kParentSrv, nullptr);
				ID3D11UnorderedAccessView* outputs[] = {
					level + 1u < Levels ? skyParent[level]->uav.get() : nullptr,
					sky->uav.get()
				};
				static_assert(MidSlots::kSolvedUav == MidSlots::kParentUav + 1u);
				context->CSSetUnorderedAccessViews(MidSlots::kParentUav, 2, outputs, nullptr);
			}
			Dispatch(isLast ? PublishMidSky : ScatterMidSky, skyGroupsXY, skyGroupsXY, skyGroupsZ, MidSlots::kWaterSunOrSourceUav, skySourceScratch->uav.get());
			if (isLast) {
				ID3D11UnorderedAccessView* nullOutputs[2]{};
				context->CSSetUnorderedAccessViews(MidSlots::kParentUav, 2, nullOutputs, nullptr);
			}
			BindMidInput(MidSlots::kFlightSrv, nullptr);
			skySource[level].swap(skySourceScratch);
			++st.skyIterCount;
		}
		BindMidInput(MidSlots::kPreviousSrv, nullptr);
		BindMidInput(MidSlots::kSkyBoundarySrv, nullptr);
		BindMidInput(MidSlots::kMediumSrv, nullptr);
		BindMidInput(MidSlots::kParentSrv, nullptr);
	}
}

void MiddleTransport::Update(const float4& phase, float albedo, const float3& direction, float sunExtinction, float viewExtinction,
	bool hasEmitter, bool hasSky, bool mediumCut, const CloudTransportMedium& medium)
{
	if (!hasEmitter && !hasSky) {
		Invalidate();
		return;
	}
	if (allocationFailed)
		return;
	for (const auto& program : programs)
		if (!program)
			return;
	EnsureResources();
	if (!viewConstants)
		return;
	Unbind();

	if (!hasEmitter)
		publishedSolarLevels = 0;
	if (!hasSky)
		publishedSkyLevels = 0;

	const float2 meanKey{ phase.y, phase.z };
	if (meanKey.x != skyMeanKey.x || meanKey.y != skyMeanKey.y) {
		skyBroadMean = static_cast<float>(WeatherAngular::BroadMeanCosine(phase.y, phase.z));
		skyMeanKey = meanKey;
	}

	const std::array<float, 3> solveDir = hasEmitter ? std::array<float, 3>{ direction.x, direction.y, direction.z } : std::array<float, 3>{ 0.f, 0.f, 1.f };
	solve.angular = WeatherAngular::MakeOperator(phase.y, phase.z, phase.w, albedo, solveDir);
	solve.sunScale = sunExtinction / std::max(viewExtinction, 1.e-8f);

	auto* context = globals::d3d::context;
	auto* solveCb = solveConstants->CB();
	context->CSSetConstantBuffers(MidSlots::kSolveCb, 1, &solveCb);

	const auto relChanged = [](float a, float b) {
		return std::abs(a - b) > 0.02f * std::max({ std::abs(a), std::abs(b), 0.01f });
	};
	const float sunDot = hasValidHistory ? lastSunDir.Dot(direction) : -1.f;
	const bool lightCut = sunDot < CloudTransportRefresh::EmitterCutCosine || hasEmitter != hadEmitter;
	const bool sunBigJump = hasEmitter && lightCut;
	const bool resetSky = hasSky && (!hadSky || lightCut);
	const bool sunSmallMove = hasEmitter && hasValidHistory && sunDot < CloudTransportRefresh::EmitterRefreshCosine;
	const bool opticsChanged = !hasValidHistory ||
	                           std::abs(albedo - lastAlbedo) > 0.005f ||
	                           relChanged(phase.y, lastPhase.y) || relChanged(phase.z, lastPhase.z) || relChanged(phase.w, lastPhase.w) ||
	                           relChanged(sunExtinction, lastSunExt) || relChanged(viewExtinction, lastViewExt);
	const bool mediumChanged = !hasValidHistory || mediumCut || medium.revision != lastRevision || !medium.stable;

	bool anyGridMoved = !hasValidHistory;
	for (UINT i = 0; i < Levels; ++i) {
		auto& st = levels[i];
		const int cx = static_cast<int>(std::round(medium.receiver.x / kMidLevelStepXY[i]));
		const int cy = static_cast<int>(std::round(medium.receiver.y / kMidLevelStepXY[i]));
		const bool moved = !st.initialized || cx != st.cellX || cy != st.cellY;
		if (moved || mediumChanged) {
			st.cellX = cx;
			st.cellY = cy;
			st.needWater = true;
			st.needInject = true;
			if (moved || !st.initialized || mediumCut) {
				st.needSeedSolar = true;
				st.needSeedSky = true;
			}
			st.solarConverge = std::max(st.solarConverge, !st.initialized ? 6u : (moved ? 4u : 2u));
			st.skyConverge = std::max(st.skyConverge, !st.initialized ? 4u : (moved ? 3u : 2u));
			anyGridMoved = true;
		}
		// SampleMidWater stores atmospheric transmission and low-cloud shadows.
		// Reinjection alone would still use the previous sun at a time jump.
		if (sunBigJump || sunSmallMove || opticsChanged || resetSky)
			st.needWater = true;
		st.needSeedSolar |= sunBigJump;
		if (resetSky) {
			st.needSeedSky = true;
			st.skyConverge = std::max(st.skyConverge, 4u);
		}
		if (sunBigJump || opticsChanged) {
			st.needInject = true;
			st.solarConverge = std::max(st.solarConverge, sunBigJump ? 5u : 2u);
			st.skyConverge = std::max(st.skyConverge, 2u);
		} else if (sunSmallMove) {
			st.needInject = true;
			st.solarConverge = std::max(st.solarConverge, 1u);
		}
	}

	// Update layout texture when needed (tiny 1-thread dispatch).
	if (anyGridMoved || !hasValidHistory)
		Dispatch(SelectMidGrid, 1, 1, 1, MidSlots::kGridOrDepthUav, layout->uav.get());

	BindMidInput(MidSlots::kGridSrv, layout->srv.get());
	if (hasSky)
		Dispatch(BuildMidSkyBoundary, 1, 1, 1, MidSlots::kFlightOrBoundaryUav, skyBoundary->uav.get());

	// Publish all dirty levels in parent order, then maintain one level per frame.
	const UINT roundRobin = frameTick % Levels;
	for (UINT i = 0; i < Levels; ++i) {
		auto& st = levels[i];
		const bool active = st.needWater || st.needInject || (hasEmitter && st.solarConverge > 0) || (hasSky && st.skyConverge > 0) || (i == roundRobin) ||
		                    (hasEmitter && publishedSolarLevels <= i) || (hasSky && publishedSkyLevels <= i);
		if (!active)
			continue;
		const UINT sIters = hasEmitter ? (st.solarConverge > 0 ? std::min(st.solarConverge, 3u) : 1u) : 0u;
		const UINT kIters = hasSky ? (st.skyConverge > 0 ? std::min(st.skyConverge, 2u) : 1u) : 0u;
		RunLevel(i, hasEmitter, hasSky, sIters, kIters);
		st.initialized = true;
		st.solarConverge = st.solarConverge > sIters ? st.solarConverge - sIters : 0u;
		st.skyConverge = st.skyConverge > kIters ? st.skyConverge - kIters : 0u;
		if (hasEmitter)
			publishedSolarLevels = std::max(publishedSolarLevels, i + 1u);
		if (hasSky)
			publishedSkyLevels = std::max(publishedSkyLevels, i + 1u);
	}

	constexpr UINT kSolveSrvCount = MidSlots::kParentSrv - MidSlots::kWaterExtSrv + 1;
	ID3D11ShaderResourceView* nullSrvs[kSolveSrvCount] = {};
	context->CSSetShaderResources(MidSlots::kWaterExtSrv, kSolveSrvCount, nullSrvs);
	solveCb = nullptr;
	context->CSSetConstantBuffers(MidSlots::kSolveCb, 1, &solveCb);

	// Track the values baked into the field. Small per-frame changes must accumulate.
	if (!hasEmitter || lightCut || sunSmallMove || opticsChanged)
		lastSunDir = direction;
	if (opticsChanged) {
		lastAlbedo = albedo;
		lastPhase = phase;
		lastSunExt = sunExtinction;
		lastViewExt = viewExtinction;
	}
	lastRevision = medium.revision;
	hadEmitter = hasEmitter;
	hadSky = hasSky;
	hasValidHistory = true;
	++frameTick;
}

void MiddleTransport::Bind() const
{
	if (!viewConstants)
		return;
	auto* context = globals::d3d::context;
	const ViewCB view{
		.currentLevels = publishedSolarLevels,
		.previousLevels = 0u,
		.blend = 1.f,
		.skyBroadMean = skyBroadMean,
		.skyCurrentLevels = publishedSkyLevels,
		.skyPreviousLevels = 0u,
		.detailFade = 0.f,
		.rootBlend = 0.f,
		.preview = { 0.f, 0.f, 0.f, 0.f },
	};
	viewConstants->Update(view);
	auto* viewCb = viewConstants->CB();
	context->CSSetConstantBuffers(MidSlots::kViewCb, 1, &viewCb);

	std::array<ID3D11ShaderResourceView*, MidSlots::kViewCount> srvs{
		layout->srv.get(),
		radiance->srv.get(),
		layout->srv.get(),
		radiance->srv.get(),
		sky->srv.get(),
		sky->srv.get(),
		solarDepth->srv.get(),
	};
	context->CSSetShaderResources(MidSlots::kViewBaseSrv, MidSlots::kViewCount, srvs.data());
	auto* prevDepth = solarDepth->srv.get();
	context->CSSetShaderResources(MidSlots::kViewPrevDepthSrv, 1, &prevDepth);
}

void MiddleTransport::Unbind() const
{
	auto* context = globals::d3d::context;
	ID3D11ShaderResourceView* nullSrvs[MidSlots::kViewCount] = {};
	context->CSSetShaderResources(MidSlots::kViewBaseSrv, MidSlots::kViewCount, nullSrvs);
	ID3D11ShaderResourceView* nullOne = nullptr;
	context->CSSetShaderResources(MidSlots::kViewPrevDepthSrv, 1, &nullOne);
	ID3D11Buffer* nullCb = nullptr;
	context->CSSetConstantBuffers(MidSlots::kViewCb, 1, &nullCb);
}
