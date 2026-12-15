#include "WeatherTransport.h"

#include <algorithm>
#include <cmath>

namespace
{
	// Register slots owned by WeatherTransport during Update() and Bind().
	// Kept strictly disjoint from storm textures (t55-t57) bound by VolumetricClouds.
	namespace Slots
	{
		constexpr UINT kWaterSrv = 43;
		constexpr UINT kPreviousSrv = 44;
		constexpr UINT kFlightSrv = 45;
		constexpr UINT kGridSrv = 46;
		constexpr UINT kViewSrvBase = 47;
		constexpr UINT kViewSrvCount = 7;  // t47..t53
		constexpr UINT kWaterStatsSrv = 49;
		constexpr UINT kSkyBoundarySrv = 51;
		constexpr UINT kMediumSrv = 53;
		constexpr UINT kParentSrv = 54;

		constexpr UINT kWaterOrMediumUav = 1;
		constexpr UINT kSourceOrPhaseUav = 2;
		constexpr UINT kFlightOrBoundaryUav = 3;
		constexpr UINT kParentUav = 4;
		constexpr UINT kSolvedUav = 5;
		constexpr UINT kSolarCarryUav = 6;
		constexpr UINT kWaterDensityUav = 7;

		constexpr UINT kViewCb = 8;
		constexpr UINT kSolveCb = 9;
	}

	std::unique_ptr<Texture3D> MakeVolumeTexture(UINT width, UINT height, UINT depth, DXGI_FORMAT format, const char* name)
	{
		D3D11_TEXTURE3D_DESC desc{ width, height, depth, 1, format, D3D11_USAGE_DEFAULT, D3D11_BIND_SHADER_RESOURCE | D3D11_BIND_UNORDERED_ACCESS };
		auto result = std::make_unique<Texture3D>(desc, name);
		D3D11_SHADER_RESOURCE_VIEW_DESC srv{ .Format = format, .ViewDimension = D3D11_SRV_DIMENSION_TEXTURE3D, .Texture3D = { 0, 1 } };
		D3D11_UNORDERED_ACCESS_VIEW_DESC uav{ .Format = format, .ViewDimension = D3D11_UAV_DIMENSION_TEXTURE3D, .Texture3D = { 0, 0, depth } };
		result->CreateSRV(srv);
		result->CreateUAV(uav);
		return result;
	}

	std::unique_ptr<Texture2D> MakePlaneTexture(UINT width, UINT height, DXGI_FORMAT format, const char* name)
	{
		D3D11_TEXTURE2D_DESC desc{ width, height, 1, 1, format, { 1, 0 }, D3D11_USAGE_DEFAULT, D3D11_BIND_SHADER_RESOURCE | D3D11_BIND_UNORDERED_ACCESS };
		auto result = std::make_unique<Texture2D>(desc, name);
		D3D11_SHADER_RESOURCE_VIEW_DESC srv{ .Format = format, .ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D, .Texture2D = { 0, 1 } };
		D3D11_UNORDERED_ACCESS_VIEW_DESC uav{ .Format = format, .ViewDimension = D3D11_UAV_DIMENSION_TEXTURE2D, .Texture2D = {} };
		result->CreateSRV(srv);
		result->CreateUAV(uav);
		return result;
	}

	void BindInput(UINT slot, ID3D11ShaderResourceView* resource)
	{
		globals::d3d::context->CSSetShaderResources(slot, 1, &resource);
	}

	UINT DivUp(UINT n, UINT d)
	{
		return (n + d - 1u) / d;
	}
}

void WeatherTransport::CompileShaders(Util::AsyncShaderSet& shaders, const std::filesystem::path& directory)
{
	Invalidate();
	allocationFailed = false;
	constexpr const char* entries[] = {
		"SampleWaterRegion", "RelightWater", "BuildNarrowPhase", "BuildSkyBoundary",
		"InjectMaterial", "SeedRegion", "Sweep", "SweepHorizontal", "Scatter", "Publish",
		"SkyMaterial", "SeedSkyRegion", "SweepSky", "SweepSkyHorizontal", "ScatterSky", "PublishSky"
	};
	static_assert(std::size(entries) == PassCount);
	for (UINT i = 0; i < PassCount; ++i) {
		const bool scene = i <= BuildSkyBoundary;
		const auto path = directory / (scene ? "WeatherTransportScene.cs.hlsl" : "WeatherTransport.cs.hlsl");
		Util::AsyncShaderSet::Defines defines;
		if (scene)
			defines = { { "NO_CLOUD_STORMS", "" }, { "CLOUD_AP_SHADOW", "" } };
		if (i == SampleWaterRegion) {
			defines.emplace_back("WEATHER_EMPTY_BOUNDS", "");
			defines.emplace_back("WEATHER_STORE_TRANSPORT_WATER", "");
		}
		shaders.Add(programs[i], path.wstring(), std::move(defines), entries[i]);
	}
}

void WeatherTransport::Invalidate()
{
	for (auto& lvl : levels)
		lvl = {};
	shellZMin = shellZMax = shellStepZ = 0.f;
	narrowKey = { -1.f, -1.f, -1.f };
	capPhaseKey = { -1.f, -1.f };
	capPhaseLut.fill(1.f);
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

void WeatherTransport::EnsureResources()
{
	static_assert(Width == 64 && Height == 32 && SkyWidth == 32 && SkyHeight == 16 && Levels == 3);
	if (viewConstants || allocationFailed)
		return;
	try {
		constexpr auto half = DXGI_FORMAT_R16G16B16A16_FLOAT;
		constexpr UINT kDirections = static_cast<UINT>(WeatherAngular::kDirections);
		gridLayout = MakePlaneTexture(8, 1, DXGI_FORMAT_R32G32B32A32_FLOAT, "PhysicalSky::WeatherTransportGrid");
		solarAtlas = MakeVolumeTexture(4 * Width, Width, Levels * Height, half, "PhysicalSky::WeatherTransportField");
		skyAtlas = MakeVolumeTexture(2 * SkyWidth, SkyWidth, Levels * SkyHeight, half, "PhysicalSky::WeatherSkyField");

		water = MakeVolumeTexture(Levels * Width, Width, Height, half, "PhysicalSky::WeatherTransportWater");
		waterDensity = MakeVolumeTexture(Levels * Width, Width, Height, DXGI_FORMAT_R16G16_FLOAT, "PhysicalSky::WeatherTransportDensity");

		for (UINT i = 0; i < Levels; ++i) {
			solarSource[i] = MakeVolumeTexture(Width, Width, kDirections * Height, half, "PhysicalSky::WeatherTransportSource");
			skySource[i] = MakeVolumeTexture(SkyWidth, SkyWidth, kDirections * SkyHeight, half, "PhysicalSky::WeatherSkySource");
			solarMedium[i] = MakeVolumeTexture(Width, Width, Height, half, "PhysicalSky::WeatherTransportMedium");
			skyMedium[i] = MakeVolumeTexture(SkyWidth, SkyWidth, SkyHeight, half, "PhysicalSky::WeatherSkyMedium");
		}
		solarSourceScratch = MakeVolumeTexture(Width, Width, kDirections * Height, half, "PhysicalSky::WeatherTransportSourceScratch");
		skySourceScratch = MakeVolumeTexture(SkyWidth, SkyWidth, kDirections * SkyHeight, half, "PhysicalSky::WeatherSkySourceScratch");

		for (UINT i = 0; i < Levels - 1; ++i) {
			solarParent[i] = MakeVolumeTexture(Width, Width, kDirections * Height, half, "PhysicalSky::WeatherTransportParent");
			skyParent[i] = MakeVolumeTexture(SkyWidth, SkyWidth, kDirections * SkyHeight, half, "PhysicalSky::WeatherSkyParent");
		}

		solarCarry = MakeVolumeTexture(Width, Width, 2 * 10, DXGI_FORMAT_R32_UINT, "PhysicalSky::WeatherSolarCarry");
		solarFlight = MakeVolumeTexture(Width, Width, kDirections * Height, half, "PhysicalSky::WeatherTransportFlight");
		skyFlight = MakeVolumeTexture(SkyWidth, SkyWidth, kDirections * SkyHeight, half, "PhysicalSky::WeatherSkyFlight");

		narrowPhase = MakePlaneTexture(2048, 81, DXGI_FORMAT_R32_FLOAT, "PhysicalSky::WeatherTransportPhase");
		skyBoundary = MakePlaneTexture(kDirections, SkyHeight, half, "PhysicalSky::WeatherSkyBoundary");
		solveConstants = std::make_unique<ConstantBuffer>(ConstantBufferDesc<SolveCB>(), "PhysicalSky::WeatherTransportSolve");
		viewConstants = std::make_unique<ConstantBuffer>(ConstantBufferDesc<ViewCB>(), "PhysicalSky::WeatherTransportView");
	} catch (const std::exception& e) {
		gridLayout.reset();
		solarAtlas.reset();
		skyAtlas.reset();
		water.reset();
		waterDensity.reset();
		solarSource = {};
		solarSourceScratch.reset();
		skySource = {};
		skySourceScratch.reset();
		solarParent = {};
		skyParent = {};
		solarMedium = {};
		skyMedium = {};
		solarFlight.reset();
		solarCarry.reset();
		skyFlight.reset();
		narrowPhase.reset();
		skyBoundary.reset();
		solveConstants.reset();
		viewConstants.reset();
		allocationFailed = true;
		logger::warn("Weather cloud transport allocation failed: {}", e.what());
	}
}

void WeatherTransport::Dispatch(Pass pass, UINT x, UINT y, UINT z, UINT outputSlot, ID3D11UnorderedAccessView* output)
{
	auto* context = globals::d3d::context;
	context->CSSetShader(programs[pass].get(), nullptr, 0);
	context->CSSetUnorderedAccessViews(outputSlot, 1, &output, nullptr);
	context->Dispatch(x, y, z);
	output = nullptr;
	context->CSSetUnorderedAccessViews(outputSlot, 1, &output, nullptr);
}

void WeatherTransport::UploadGridLayout(const CloudTransportMedium& medium)
{
	const float windXM = medium.windOffsetGU.x * Util::Units::GAME_UNIT_TO_M;
	const float windYM = medium.windOffsetGU.y * Util::Units::GAME_UNIT_TO_M;
	float rows[8][4]{};
	for (UINT i = 0; i < Levels; ++i) {
		rows[i][0] = windXM + static_cast<float>(levels[i].originX) * levels[i].stepXY;
		rows[i][1] = windYM + static_cast<float>(levels[i].originY) * levels[i].stepXY;
		rows[i][2] = shellZMin;
		rows[i][3] = levels[i].stepXY;
	}
	rows[3][0] = shellStepZ;
	rows[3][1] = shellZMin;
	rows[3][2] = shellZMax;
	rows[3][3] = medium.curvatureRadiusGU;
	rows[5][0] = medium.windOffsetGU.x;
	rows[5][1] = medium.windOffsetGU.y;
	rows[5][2] = medium.curvatureRadiusGU;
	rows[5][3] = 0.f;
	rows[6][0] = medium.cameraMeters.x;
	rows[6][1] = medium.cameraMeters.y;
	rows[6][2] = medium.cameraMeters.z;
	rows[6][3] = 0.f;
	globals::d3d::context->UpdateSubresource(gridLayout->resource.get(), 0, nullptr, rows, sizeof(rows), 0);
}

void WeatherTransport::UpdateSolveCB(UINT level, UINT extrapolate, const StripRect& rect)
{
	solve.level = level;
	solve.extrapolate = extrapolate;
	UINT finestReady = 0u;
	for (UINT i = 0; i < Levels; ++i)
		if (levels[i].initialized)
			finestReady = i;
	solve.solveFlags = finestReady;
	for (UINT i = 0; i < Levels; ++i) {
		solve.originCells[i][0] = levels[i].originX;
		solve.originCells[i][1] = levels[i].originY;
		solve.originCells[i][2] = 0;
		solve.originCells[i][3] = 0;
	}
	solve.regionRect[0] = rect.x;
	solve.regionRect[1] = rect.y;
	solve.regionRect[2] = rect.w;
	solve.regionRect[3] = rect.h;
	solveConstants->Update(solve);
}

void WeatherTransport::SampleWaterStrips(UINT level, const StripRect* rects, UINT count)
{
	auto* context = globals::d3d::context;
	auto* densityUav = waterDensity->uav.get();
	context->CSSetUnorderedAccessViews(Slots::kWaterDensityUav, 1, &densityUav, nullptr);
	for (UINT i = 0; i < count; ++i) {
		if (rects[i].Empty())
			continue;
		UpdateSolveCB(level, 0, rects[i]);
		Dispatch(SampleWaterRegion, DivUp(rects[i].w, 4), DivUp(rects[i].h, 4), Height / 4,
			Slots::kWaterOrMediumUav, water->uav.get());
	}
	densityUav = nullptr;
	context->CSSetUnorderedAccessViews(Slots::kWaterDensityUav, 1, &densityUav, nullptr);
}

void WeatherTransport::SweepSolar(UINT level)
{
	auto* context = globals::d3d::context;
	BindInput(Slots::kPreviousSrv, solarSource[level]->srv.get());
	auto* out = solarFlight->uav.get();
	context->CSSetUnorderedAccessViews(Slots::kFlightOrBoundaryUav, 1, &out, nullptr);
	// One diagonal substep depends on ceil(shift) upstream cells. Cover
	// the full dependency cone with the halo of the 24x24 shader tile.
	// The tallest supported shell spans < 31 km at >= 64 m XY spacing.
	const float aspect = shellStepZ / levels[level].stepXY;
	const UINT steps = std::clamp(static_cast<UINT>(std::ceil(aspect)), 1u, 4u);
	const UINT reach = steps * static_cast<UINT>(std::ceil(aspect / steps));
	const UINT core = reach <= 8u ? 16u : 8u;
	const UINT depth = std::max(1u, (24u - core) / reach);
	auto* carry = solarCarry->uav.get();
	context->CSSetUnorderedAccessViews(Slots::kSolarCarryUav, 1, &carry, nullptr);
	context->CSSetShader(programs[Sweep].get(), nullptr, 0);
	const UINT bands = DivUp(Height, depth);
	for (UINT band = 0; band < bands; ++band) {
		UpdateSolveCB(level, levels[level].solarIterCount & 1u, { band, depth, core, 0u });
		context->Dispatch(Width / core, Width / core, 10);
	}
	carry = nullptr;
	context->CSSetUnorderedAccessViews(Slots::kSolarCarryUav, 1, &carry, nullptr);
	context->CSSetShader(programs[SweepHorizontal].get(), nullptr, 0);
	context->Dispatch(Width / 2, 4, 1);
	out = nullptr;
	context->CSSetUnorderedAccessViews(Slots::kFlightOrBoundaryUav, 1, &out, nullptr);
}

void WeatherTransport::SweepSkyLevel(UINT level)
{
	auto* context = globals::d3d::context;
	BindInput(Slots::kPreviousSrv, skySource[level]->srv.get());
	auto* out = skyFlight->uav.get();
	context->CSSetUnorderedAccessViews(Slots::kFlightOrBoundaryUav, 1, &out, nullptr);
	context->CSSetShader(programs[SweepSky].get(), nullptr, 0);
	context->Dispatch(1, 1, 10);
	context->CSSetShader(programs[SweepSkyHorizontal].get(), nullptr, 0);
	context->Dispatch(SkyWidth / 4, 4, 1);
	out = nullptr;
	context->CSSetUnorderedAccessViews(Slots::kFlightOrBoundaryUav, 1, &out, nullptr);
}

void WeatherTransport::RunSolarLevel(UINT level, UINT iterations)
{
	auto* context = globals::d3d::context;
	auto& st = levels[level];
	constexpr UINT groupsXY = Width / 4;
	constexpr UINT groupsZ = Height / 4;

	BindInput(Slots::kParentSrv, level > 0 ? solarParent[level - 1]->srv.get() : nullptr);

	if (st.needInject) {
		UpdateSolveCB(level, 0);
		BindInput(Slots::kWaterSrv, water->srv.get());
		BindInput(Slots::kWaterStatsSrv, waterDensity->srv.get());
		Dispatch(InjectMaterial, groupsXY, groupsXY, groupsZ, Slots::kWaterOrMediumUav, solarMedium[level]->uav.get());
		BindInput(Slots::kWaterStatsSrv, nullptr);
		BindInput(Slots::kWaterSrv, nullptr);
		st.needInject = false;
	}

	BindInput(Slots::kMediumSrv, solarMedium[level]->srv.get());

	if (st.needFullSeedSolar) {
		UpdateSolveCB(level, 0, { 0, 0, Width, Width });
		Dispatch(SeedRegion, groupsXY, groupsXY, groupsZ, Slots::kSourceOrPhaseUav, solarSource[level]->uav.get());
		st.needFullSeedSolar = false;
		st.solarStripCount = 0;
		st.solarIterCount = 0;
	} else if (st.solarStripCount > 0) {
		for (UINT i = 0; i < st.solarStripCount; ++i) {
			const auto& r = st.solarStrips[i];
			if (r.Empty())
				continue;
			UpdateSolveCB(level, 0, r);
			Dispatch(SeedRegion, DivUp(r.w, 4), DivUp(r.h, 4), groupsZ, Slots::kSourceOrPhaseUav, solarSource[level]->uav.get());
		}
		st.solarStripCount = 0;
	}

	// Execute (iterations - 1) sweep+scatter steps, then final sweep -> publish + scatter.
	// In steady state (iterations == 1), a single Sweep serves both live Publish and next-frame Scatter!
	const UINT count = std::max(1u, iterations);
	for (UINT i = 0; i < count; ++i) {
		const bool isLast = (i + 1u == count);
		SweepSolar(level);
		BindInput(Slots::kFlightSrv, solarFlight->srv.get());
		if (isLast) {
			BindInput(Slots::kParentSrv, nullptr);
			auto* atlas = solarAtlas->uav.get();
			context->CSSetUnorderedAccessViews(Slots::kSolvedUav, 1, &atlas, nullptr);
			auto* parentOut = (level + 1u < Levels) ? solarParent[level]->uav.get() : nullptr;
			Dispatch(Publish, groupsXY, groupsXY, groupsZ, Slots::kParentUav, parentOut);
			atlas = nullptr;
			context->CSSetUnorderedAccessViews(Slots::kSolvedUav, 1, &atlas, nullptr);
			if (level > 0)
				BindInput(Slots::kParentSrv, solarParent[level - 1]->srv.get());
		}
		BindInput(Slots::kPreviousSrv, solarSource[level]->srv.get());
		Dispatch(Scatter, groupsXY, groupsXY, groupsZ, Slots::kSourceOrPhaseUav, solarSourceScratch->uav.get());
		BindInput(Slots::kPreviousSrv, nullptr);
		BindInput(Slots::kFlightSrv, nullptr);
		solarSource[level].swap(solarSourceScratch);
		++st.solarIterCount;
	}
	BindInput(Slots::kMediumSrv, nullptr);
	BindInput(Slots::kParentSrv, nullptr);
}

void WeatherTransport::RunSkyLevel(UINT level, UINT iterations)
{
	auto* context = globals::d3d::context;
	auto& st = levels[level];
	constexpr UINT skyXY = SkyWidth / 4;
	constexpr UINT skyZ = SkyHeight / 4;

	BindInput(Slots::kParentSrv, level > 0 ? skyParent[level - 1]->srv.get() : nullptr);
	BindInput(Slots::kSkyBoundarySrv, skyBoundary->srv.get());

	if (st.needSkyMaterial) {
		UpdateSolveCB(level, 0);
		BindInput(Slots::kWaterSrv, water->srv.get());
		Dispatch(SkyMaterial, skyXY, skyXY, skyZ, Slots::kWaterOrMediumUav, skyMedium[level]->uav.get());
		BindInput(Slots::kWaterSrv, nullptr);
		st.needSkyMaterial = false;
	}

	BindInput(Slots::kMediumSrv, skyMedium[level]->srv.get());

	if (st.needFullSeedSky) {
		UpdateSolveCB(level, 0, { 0, 0, SkyWidth, SkyWidth });
		Dispatch(SeedSkyRegion, skyXY, skyXY, skyZ, Slots::kSourceOrPhaseUav, skySource[level]->uav.get());
		st.needFullSeedSky = false;
		st.skyStripCount = 0;
		st.skyIterCount = 0;
	} else if (st.skyStripCount > 0) {
		for (UINT i = 0; i < st.skyStripCount; ++i) {
			const auto& r = st.skyStrips[i];
			if (r.Empty())
				continue;
			const StripRect sr{ r.x / 2, r.y / 2, DivUp(r.w, 2), DivUp(r.h, 2) };
			UpdateSolveCB(level, 0, sr);
			Dispatch(SeedSkyRegion, DivUp(sr.w, 4), DivUp(sr.h, 4), skyZ, Slots::kSourceOrPhaseUav, skySource[level]->uav.get());
		}
		st.skyStripCount = 0;
	}

	const UINT count = std::max(1u, iterations);
	for (UINT i = 0; i < count; ++i) {
		const bool isLast = (i + 1u == count);
		UpdateSolveCB(level, st.skyIterCount & 1u);
		SweepSkyLevel(level);
		BindInput(Slots::kFlightSrv, skyFlight->srv.get());
		if (isLast) {
			BindInput(Slots::kParentSrv, nullptr);
			auto* atlas = skyAtlas->uav.get();
			context->CSSetUnorderedAccessViews(Slots::kSolvedUav, 1, &atlas, nullptr);
			auto* parentOut = (level + 1u < Levels) ? skyParent[level]->uav.get() : nullptr;
			Dispatch(PublishSky, skyXY, skyXY, skyZ, Slots::kParentUav, parentOut);
			atlas = nullptr;
			context->CSSetUnorderedAccessViews(Slots::kSolvedUav, 1, &atlas, nullptr);
			if (level > 0)
				BindInput(Slots::kParentSrv, skyParent[level - 1]->srv.get());
		}
		BindInput(Slots::kPreviousSrv, skySource[level]->srv.get());
		Dispatch(ScatterSky, skyXY, skyXY, skyZ, Slots::kSourceOrPhaseUav, skySourceScratch->uav.get());
		BindInput(Slots::kPreviousSrv, nullptr);
		BindInput(Slots::kFlightSrv, nullptr);
		skySource[level].swap(skySourceScratch);
		++st.skyIterCount;
	}
	BindInput(Slots::kSkyBoundarySrv, nullptr);
	BindInput(Slots::kMediumSrv, nullptr);
	BindInput(Slots::kParentSrv, nullptr);
}

void WeatherTransport::Update(const float4& phase, float albedo, const float3& direction, float sunExtinction, float viewExtinction,
	bool hasEmitter, bool hasSky, bool mediumCut, const CloudTransportMedium& medium)
{
	if (!hasEmitter && !hasSky) {
		Invalidate();
		return;
	}
	if (allocationFailed)
		return;
	for (UINT pass = 0; pass < PassCount; ++pass)
		if (!programs[pass])
			return;
	EnsureResources();
	if (!viewConstants)
		return;

	auto* context = globals::d3d::context;
	// Clear view SRV slots so previously bound live atlases cannot hazard against UAVs.
	ID3D11ShaderResourceView* clearView[Slots::kViewSrvCount]{};
	context->CSSetShaderResources(Slots::kViewSrvBase, Slots::kViewSrvCount, clearView);

	auto* solveCB = solveConstants->CB();
	context->CSSetConstantBuffers(Slots::kSolveCb, 1, &solveCB);

	if (hasEmitter) {
		const float3 phaseKey{ phase.x, phase.w, albedo };
		if (narrowKey != phaseKey) {
			Dispatch(BuildNarrowPhase, 256, 11, 1, Slots::kSourceOrPhaseUav, narrowPhase->uav.get());
			narrowKey = phaseKey;
		}
	} else {
		publishedSolarLevels = 0;
	}
	if (!hasSky)
		publishedSkyLevels = 0;

	const float2 capKey{ phase.y, phase.z };
	if (capPhaseKey != capKey) {
		capPhaseLut = WeatherAngular::MakeCapPhaseLut(phase.y, phase.z);
		cellScatter = WeatherAngular::MakeCellScatter(phase.y, phase.z);
		skyBroadMean = static_cast<float>(WeatherAngular::BroadMeanCosine(phase.y, phase.z));
		capPhaseKey = capKey;
	}

	// Update angular scattering operator & sun scale.
	const std::array<float, 3> solveDir = hasEmitter ? std::array<float, 3>{ direction.x, direction.y, direction.z } : std::array<float, 3>{ 0.f, 0.f, 1.f };
	solve.angular = WeatherAngular::MakeOperator(phase.y, phase.z, phase.w, albedo, solveDir, &cellScatter);
	solve.sunScale = sunExtinction / std::max(viewExtinction, 1.e-8f);

	// Compute tight cloud-shell Z bounds & 360-degree clipmap horizontal steps.
	const float newZMin = medium.zMinM - 128.f;
	const float newZMax = std::max(medium.zMaxM + 128.f, newZMin + 1200.f);
	const float newStepZ = (newZMax - newZMin) / static_cast<float>(Height);
	const float step0 = std::max(512.f, std::ceil((2.f * medium.traceRadiusM / 60.f) / 64.f) * 64.f);
	const float step1 = std::max(192.f, std::round((step0 / 3.5f) / 32.f) * 32.f);
	const float step2 = std::max(64.f, std::round((step0 / 10.67f) / 16.f) * 16.f);
	const std::array<float, Levels> desiredSteps{ step0, step1, step2 };

	const bool shellChanged = !hasValidHistory ||
	                          std::abs(newZMin - shellZMin) > 0.25f * std::max(shellStepZ, 1.f) ||
	                          std::abs(newZMax - shellZMax) > 0.25f * std::max(shellStepZ, 1.f);
	const auto relChanged = [](float a, float b) {
		return std::abs(a - b) > 0.02f * std::max({ std::abs(a), std::abs(b), 0.01f });
	};
	const float sunDot = hasValidHistory ? lastSunDir.Dot(direction) : -1.f;
	const bool lightCut = sunDot < CloudTransportRefresh::EmitterCutCosine || hasEmitter != hadEmitter;
	const bool sunBigJump = hasEmitter && lightCut;
	const bool sunSmallMove = hasEmitter && hasValidHistory && sunDot < CloudTransportRefresh::EmitterRefreshCosine;
	const bool opticsChanged = !hasValidHistory ||
	                           std::abs(albedo - lastAlbedo) > 0.005f ||
	                           relChanged(phase.y, lastPhase.y) || relChanged(phase.z, lastPhase.z) || relChanged(phase.w, lastPhase.w) ||
	                           relChanged(sunExtinction, lastSunExt) || relChanged(viewExtinction, lastViewExt);
	const bool densityParamsChanged = mediumCut || shellChanged ||
	                                  (hasValidHistory && (relChanged(viewExtinction, lastViewExt) || relChanged(phase.w, lastPhase.w) || std::abs(albedo - lastAlbedo) > 0.005f));
	const bool mediumEvolved = hasValidHistory && (medium.revision != lastRevision || !medium.stable);
	const bool resetSky = hasSky && (!hadSky || lightCut);

	if (shellChanged) {
		shellZMin = newZMin;
		shellZMax = newZMax;
		shellStepZ = newStepZ;
	}

	// Update per-level world-anchored even-aligned toroidal origins and compute scroll strips.
	bool anyFullNeeded = false;
	std::array<std::array<StripRect, 2>, Levels> waterStrips{};
	std::array<UINT, Levels> waterStripCount{};
	for (UINT i = 0; i < Levels; ++i) {
		auto& st = levels[i];
		const float step = desiredSteps[i];
		const bool stepChanged = !st.initialized || std::abs(step - st.stepXY) > 1.f;
		const float cellPair = 2.f * step;
		const int desiredX = static_cast<int>(std::floor(medium.receiver.x / cellPair + 0.5f)) * 2 - static_cast<int>(Width / 2);
		const int desiredY = static_cast<int>(std::floor(medium.receiver.y / cellPair + 0.5f)) * 2 - static_cast<int>(Width / 2);

		if (densityParamsChanged || stepChanged) {
			st.stepXY = step;
			st.originX = desiredX;
			st.originY = desiredY;
			st.initialized = false;
			st.needFullWater = true;
			st.needInject = true;
			st.needSkyMaterial = true;
			st.needFullSeedSolar = true;
			st.needFullSeedSky = true;
			st.solarStripCount = 0;
			st.skyStripCount = 0;
			st.solarConverge = (i == 0) ? 8u : 5u;
			st.skyConverge = (i == 0) ? 6u : 4u;
			publishedSolarLevels = std::min(publishedSolarLevels, i);
			publishedSkyLevels = std::min(publishedSkyLevels, i);
			anyFullNeeded = true;
		} else {
			// Hysteresis: only scroll when camera moves >= 1.5 cells off current even-aligned center.
			const float centerX = (static_cast<float>(st.originX) + 0.5f * Width) * step;
			const float centerY = (static_cast<float>(st.originY) + 0.5f * Width) * step;
			const int newX = std::abs(medium.receiver.x - centerX) >= 1.5f * step ? desiredX : st.originX;
			const int newY = std::abs(medium.receiver.y - centerY) >= 1.5f * step ? desiredY : st.originY;
			const int dx = newX - st.originX;
			const int dy = newY - st.originY;
			if (dx != 0 || dy != 0) {
				st.originX = newX;
				st.originY = newY;
				if (std::abs(dx) >= static_cast<int>(Width) || std::abs(dy) >= static_cast<int>(Width)) {
					st.initialized = false;
					st.needFullWater = true;
					st.needInject = true;
					st.needSkyMaterial = true;
					st.needFullSeedSolar = true;
					st.needFullSeedSky = true;
					st.solarStripCount = 0;
					st.skyStripCount = 0;
					st.solarConverge = (i == 0) ? 8u : 5u;
					st.skyConverge = (i == 0) ? 6u : 4u;
					publishedSolarLevels = std::min(publishedSolarLevels, i);
					publishedSkyLevels = std::min(publishedSkyLevels, i);
					anyFullNeeded = true;
				} else {
					if (dx > 0)
						waterStrips[i][waterStripCount[i]++] = { Width - static_cast<UINT>(dx), 0, static_cast<UINT>(dx), Width };
					else if (dx < 0)
						waterStrips[i][waterStripCount[i]++] = { 0, 0, static_cast<UINT>(-dx), Width };
					if (dy > 0)
						waterStrips[i][waterStripCount[i]++] = { 0, Width - static_cast<UINT>(dy), Width, static_cast<UINT>(dy) };
					else if (dy < 0)
						waterStrips[i][waterStripCount[i]++] = { 0, 0, Width, static_cast<UINT>(-dy) };
					st.solarStrips = waterStrips[i];
					st.solarStripCount = waterStripCount[i];
					st.skyStrips = waterStrips[i];
					st.skyStripCount = waterStripCount[i];
					st.needInject = true;
					st.needSkyMaterial = true;
					st.solarConverge = std::max(st.solarConverge, 2u);
					st.skyConverge = std::max(st.skyConverge, 2u);
				}
			}
		}

		if (sunBigJump || opticsChanged) {
			st.needRelight = st.initialized && !st.needFullWater;
			st.needInject = true;
			st.solarConverge = std::max(st.solarConverge, sunBigJump ? (i == 0 ? 6u : 4u) : 2u);
		} else if (sunSmallMove) {
			st.needRelight = st.initialized && !st.needFullWater;
			st.needInject = true;
			st.solarConverge = std::max(st.solarConverge, 1u);
		}
		// The old angular sources already contain the previous beam. Reseed
		// both channels on light cuts before publishing the first sweep.
		st.needFullSeedSolar |= sunBigJump;
		if (resetSky || opticsChanged) {
			st.needSkyMaterial = true;
			st.needFullSeedSky |= resetSky;
			st.skyConverge = std::max(st.skyConverge, resetSky ? 4u : 2u);
		}
	}

	UploadGridLayout(medium);
	BindInput(Slots::kGridSrv, gridLayout->srv.get());

	// All three levels use the current frame's boundary radiance.
	if (hasSky) {
		UpdateSolveCB(0, 0);
		Dispatch(BuildSkyBoundary, 1, SkyHeight, 1, Slots::kFlightOrBoundaryUav, skyBoundary->uav.get());
	}

	// A coarse solar ray can enter a finer ring. Finish all water writes
	// before any ray sees the new origins, including on a teleport.
	const UINT roundRobinLevel = frameTick % Levels;
	std::array<bool, Levels> touched{};
	for (UINT i = 0; i < Levels; ++i) {
		auto& st = levels[i];
		if (st.needFullWater) {
			const StripRect full{ 0, 0, Width, Width };
			SampleWaterStrips(i, &full, 1);
			st.needFullWater = false;
			st.needRelight = false;
			st.needInject = true;
			st.needSkyMaterial = true;
			st.initialized = true;
			st.pendingSlices = 0;
			touched[i] = true;
		} else {
			if (waterStripCount[i] > 0) {
				SampleWaterStrips(i, waterStrips[i].data(), waterStripCount[i]);
				touched[i] = true;
			}
			// A one-frame revision must not leave the other 47 strips stale.
			if (mediumEvolved)
				st.pendingSlices = 16u;
			if (st.needRelight && hasEmitter) {
				UpdateSolveCB(i, 0);
				BindInput(Slots::kWaterSrv, waterDensity->srv.get());
				Dispatch(RelightWater, Width / 4, Width / 4, Height / 4, Slots::kWaterOrMediumUav, water->uav.get());
				BindInput(Slots::kWaterSrv, nullptr);
				st.needRelight = false;
				touched[i] = true;
			} else if (st.pendingSlices > 0 && i == roundRobinLevel && waterStripCount[i] == 0) {
				// Smooth background cloud-morph evolution: 4 rows (1/16 level) per frame.
				const StripRect bg{ 0, (st.bgSlice & 15u) * 4u, Width, 4u };
				st.bgSlice = (st.bgSlice + 1u) & 15u;
				--st.pendingSlices;
				SampleWaterStrips(i, &bg, 1);
				st.needInject = true;
				st.needSkyMaterial = true;
				touched[i] = true;
			}
		}
	}

	// Seed children from the current parent flight. All distances become
	// visible together, while subsequent iterations refine the same field.
	for (UINT i = 0; i < Levels; ++i) {
		auto& st = levels[i];
		st.needInject |= anyFullNeeded;
		const bool isRoundRobin = (i == roundRobinLevel);
		const bool runSolar = hasEmitter && (touched[i] || st.needInject || st.solarConverge > 0 || isRoundRobin || publishedSolarLevels <= i);
		const bool runSky = hasSky && (touched[i] || st.needSkyMaterial || st.skyConverge > 0 || isRoundRobin || publishedSkyLevels <= i);

		if (runSolar) {
			const UINT maxStep = (st.solarConverge >= 4u) ? (i == 0 ? 4u : 3u) : std::max(1u, st.solarConverge);
			const UINT iters = st.solarConverge > 0 ? std::min(st.solarConverge, maxStep) : 1u;
			RunSolarLevel(i, iters);
			st.solarConverge = st.solarConverge > iters ? st.solarConverge - iters : 0u;
			publishedSolarLevels = std::max(publishedSolarLevels, i + 1u);
		}
		if (runSky) {
			const UINT maxStep = (st.skyConverge >= 4u) ? 3u : std::max(1u, st.skyConverge);
			const UINT iters = st.skyConverge > 0 ? std::min(st.skyConverge, maxStep) : 1u;
			RunSkyLevel(i, iters);
			st.skyConverge = st.skyConverge > iters ? st.skyConverge - iters : 0u;
			publishedSkyLevels = std::max(publishedSkyLevels, i + 1u);
		}
	}

	// Clean up solve SRVs.
	ID3D11ShaderResourceView* nulls[12]{};
	context->CSSetShaderResources(Slots::kWaterSrv, 12, nulls);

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

void WeatherTransport::Bind() const
{
	ID3D11Buffer* view = nullptr;
	ID3D11ShaderResourceView* inputs[Slots::kViewSrvCount]{};
	if (viewConstants) {
		const ViewCB data{
			publishedSolarLevels,
			0u,
			1.f,
			skyBroadMean,
			publishedSkyLevels,
			0u,
			1.f,
			1.f,
			capPhaseLut,
			{ 0.f, 0.f, 0.f, 1.f }
		};
		viewConstants->Update(data);
		view = viewConstants->CB();
		inputs[0] = gridLayout->srv.get();
		inputs[1] = solarAtlas->srv.get();
		inputs[2] = gridLayout->srv.get();
		inputs[3] = solarAtlas->srv.get();
		inputs[4] = narrowPhase->srv.get();
		inputs[5] = skyAtlas->srv.get();
		inputs[6] = skyAtlas->srv.get();
	}
	globals::d3d::context->CSSetShaderResources(Slots::kViewSrvBase, Slots::kViewSrvCount, inputs);
	globals::d3d::context->CSSetConstantBuffers(Slots::kViewCb, 1, &view);
}
