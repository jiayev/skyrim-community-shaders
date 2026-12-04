#include "MiddleTransport.h"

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

void MiddleTransport::ChannelBuffers::Allocate(UINT width, UINT height, const char* prefix)
{
	constexpr UINT kDirections = static_cast<UINT>(WeatherAngular::kDirections);
	const auto name = [prefix](const char* suffix) { return std::string(prefix) + suffix; };
	for (auto& state : source)
		state = MakeMidVolume(width, width, kDirections * height, DXGI_FORMAT_R16G16B16A16_FLOAT, name("Iterate").c_str());
	medium = MakeMidVolume(width, width, height, DXGI_FORMAT_R16G16B16A16_FLOAT, name("Medium").c_str());
	flight = MakeMidVolume(width, width, kDirections * height, DXGI_FORMAT_R16G16B16A16_FLOAT, name("Flight").c_str());
	parent = MakeMidVolume(width, width, kDirections * height, DXGI_FORMAT_R16G16B16A16_FLOAT, name("Parent").c_str());
}

void MiddleTransport::ChannelBuffers::Reset()
{
	source = {};
	medium.reset();
	flight.reset();
	parent.reset();
}

void MiddleTransport::ChannelState::Reset()
{
	*this = {};
}

void MiddleTransport::ChannelState::Disable()
{
	Reset();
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
	shaders.Add(publishSkyBasis, (directory / "MiddleTransport.cs.hlsl").wstring(), { { "CLOUD_SKY_UNIT_RESPONSE", "1" } }, "PublishMidSky");
	skyResponse.Compile(shaders, directory, { SkyWidth, SkyHeight, Levels, 11, 45, 47, 1, 1, 10, SkyWidth / 4 });
}

void MiddleTransport::Invalidate()
{
	solarState.Reset();
	skyState.Reset();
	current = buildingField = level = iteration = blendFrames = rootBlendFrames = 0;
	levelStage = LevelStage::Begin;
	refresh = {};
	refreshPending = fastRoot = false;
	skyMeanKey = { -1.f, -1.f };
	skyBroadMean = 0.f;
	skyResponse.Reset();
	solveMedium = {};
	reuseSkyLayout = false;
}

void MiddleTransport::EnsureResources()
{
	static_assert(Width % 4 == 0 && Height == 8 && SkyWidth * 2 == Width && SkyHeight == 8);
	static_assert(Iterations % IterationsPerFrame == 0);
	static_assert(SkyIterationsRoot % (Iterations / IterationsPerFrame) == 0);
	static_assert((Iterations / IterationsPerFrame) % SkyIterationsChild == 0 || SkyIterationsChild % (Iterations / IterationsPerFrame) == 0);
	if (viewConstants || allocationFailed)
		return;
	try {
		for (auto& field : fields) {
			field.layout = MakeMidPlane(8, 1, DXGI_FORMAT_R32G32B32A32_FLOAT, "PhysicalSky::MiddleTransportGrid");
			field.radiance = MakeMidVolume(4 * Width, Width, Levels * Height, DXGI_FORMAT_R16G16B16A16_FLOAT, "PhysicalSky::MiddleTransportField");
			field.sky = MakeMidVolume(2 * SkyWidth, SkyWidth, Levels * SkyHeight, DXGI_FORMAT_R16G16B16A16_FLOAT, "PhysicalSky::MiddleSkyField");
			field.solarDepth = MakeMidVolume(Width, Width, Levels * Height, DXGI_FORMAT_R16G16_FLOAT, "PhysicalSky::MiddleSolarDepth");
		}
		solarBuffers.Allocate(Width, Height, "PhysicalSky::MiddleTransport");
		skyBuffers.Allocate(SkyWidth, SkyHeight, "PhysicalSky::MiddleSky");
		waterExt = MakeMidVolume(Levels * Width, Width, Height, DXGI_FORMAT_R16G16B16A16_FLOAT, "PhysicalSky::MiddleTransportWaterExt");
		waterSun = MakeMidVolume(Levels * Width, Width, Height, DXGI_FORMAT_R16G16B16A16_FLOAT, "PhysicalSky::MiddleTransportWaterSun");
		skyBoundary = MakeMidPlane(static_cast<UINT>(WeatherAngular::kDirections), SkyHeight, DXGI_FORMAT_R16G16B16A16_FLOAT, "PhysicalSky::MiddleSkyBoundary");
		solveConstants = std::make_unique<ConstantBuffer>(ConstantBufferDesc<SolveCB>(), "PhysicalSky::MiddleTransportSolve");
		viewConstants = std::make_unique<ConstantBuffer>(ConstantBufferDesc<ViewCB>(), "PhysicalSky::MiddleTransportView");
	} catch (const std::exception& e) {
		fields = {};
		solarBuffers.Reset();
		skyBuffers.Reset();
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
	auto* context = globals::d3d::context;
	context->CSSetUnorderedAccessViews(MidSlots::kFlightOrBoundaryUav, 1, &output, nullptr);
	context->CSSetShader(programs[nonHorizPass].get(), nullptr, 0);
	context->Dispatch(1, 1, 10);
	context->CSSetShader(programs[horizPass].get(), nullptr, 0);
	context->Dispatch(horizGroups, 4, 1);
	output = nullptr;
	context->CSSetUnorderedAccessViews(MidSlots::kFlightOrBoundaryUav, 1, &output, nullptr);
}

void MiddleTransport::BeginLevel(Field& field, const float4& phase, float albedo, const float3& direction, float sunExtinction, float viewExtinction, bool hasEmitter, bool hasSky)
{
	constexpr UINT groupsXY = Width / 4;
	constexpr UINT groupsZ = Height / 4;
	constexpr UINT skyGroupsXY = SkyWidth / 4;
	constexpr UINT skyGroupsZ = SkyHeight / 4;

	if (level == 0) {
		solarState.building = hasEmitter;
		skyState.building = hasSky;
		const std::array<float, 3> solveDir = hasEmitter ? std::array<float, 3>{ direction.x, direction.y, direction.z } : std::array<float, 3>{ 0.f, 0.f, 1.f };
		solve.angular = WeatherAngular::MakeOperator(phase.y, phase.z, phase.w, albedo, solveDir);
		solve.sunScale = sunExtinction / std::max(viewExtinction, 1.e-8f);
		if (hasSky && !reuseSkyLayout && publishSkyBasis)
			skyResponse.StartCapture(solveMedium, { phase.y, phase.z }, solve.angular);
		solveSkyVersion = skyResponse.Version();
	}
	solve.level = level;
	solve.pad = 0;
	solve.extrapolate = 0;
	solveConstants->Update(solve);

	if (level == 0) {
		if (reuseSkyLayout)
			globals::d3d::context->CopyResource(field.layout->resource.get(), fields[current].layout->resource.get());
		else
			Dispatch(SelectMidGrid, 1, 1, 1, MidSlots::kGridOrDepthUav, field.layout->uav.get());
		if (skyState.building) {
			BindMidInput(MidSlots::kGridSrv, field.layout->srv.get());
			Dispatch(BuildMidSkyBoundary, 1, 1, 1, MidSlots::kFlightOrBoundaryUav, skyBoundary->uav.get());
			BindMidInput(MidSlots::kGridSrv, nullptr);
		}
	}

	BindMidInput(MidSlots::kGridSrv, field.layout->srv.get());
	// SampleMidWater writes both waterExt (u1) and waterSun (u2) in a single 32x32x8 pass.
	{
		auto* context = globals::d3d::context;
		ID3D11UnorderedAccessView* uavs[2] = { waterExt->uav.get(), waterSun->uav.get() };
		context->CSSetShader(programs[SampleMidWater].get(), nullptr, 0);
		context->CSSetUnorderedAccessViews(MidSlots::kWaterExtOrMediumUav, 2, uavs, nullptr);
		context->Dispatch(groupsXY, groupsXY, groupsZ);
		ID3D11UnorderedAccessView* nullUavs[2] = {};
		context->CSSetUnorderedAccessViews(MidSlots::kWaterExtOrMediumUav, 2, nullUavs, nullptr);
	}

	BindMidInput(MidSlots::kWaterExtSrv, waterExt->srv.get());
	BindMidInput(MidSlots::kWaterSunSrv, waterSun->srv.get());

	if (solarState.building) {
		// InjectMidSolar writes NewMidSolarDepth (u0) and NewMidMedium (u1) simultaneously.
		auto* context = globals::d3d::context;
		ID3D11UnorderedAccessView* uavs[2] = { field.solarDepth->uav.get(), solarBuffers.medium->uav.get() };
		context->CSSetShader(programs[InjectMidSolar].get(), nullptr, 0);
		context->CSSetUnorderedAccessViews(MidSlots::kGridOrDepthUav, 2, uavs, nullptr);
		context->Dispatch(groupsXY, groupsXY, groupsZ);
		ID3D11UnorderedAccessView* nullUavs[2] = {};
		context->CSSetUnorderedAccessViews(MidSlots::kGridOrDepthUav, 2, nullUavs, nullptr);
	}
	if (skyState.building) {
		Dispatch(MidSkyMaterial, skyGroupsXY, skyGroupsXY, skyGroupsZ, MidSlots::kWaterExtOrMediumUav, skyBuffers.medium->uav.get());
		skyResponse.CaptureLevel(level, *skyBuffers.medium);
	}

	BindMidInput(MidSlots::kWaterExtSrv, nullptr);
	BindMidInput(MidSlots::kWaterSunSrv, nullptr);

	if (solarState.building) {
		BindMidInput(MidSlots::kMediumSrv, solarBuffers.medium->srv.get());
		BindMidInput(MidSlots::kParentSrv, level ? solarBuffers.parent->srv.get() : nullptr);
		solarState.ping = 0;
		Dispatch(SeedMidSolar, groupsXY, groupsXY, groupsZ, MidSlots::kWaterSunOrSourceUav, solarBuffers.source[solarState.ping]->uav.get());
	}
	if (skyState.building) {
		BindMidInput(MidSlots::kMediumSrv, nullptr);
		BindMidInput(MidSlots::kParentSrv, level ? skyBuffers.parent->srv.get() : nullptr);
		skyState.ping = 0;
		Dispatch(SeedMidSky, skyGroupsXY, skyGroupsXY, skyGroupsZ, MidSlots::kWaterSunOrSourceUav, skyBuffers.source[skyState.ping]->uav.get());
	}
}

void MiddleTransport::StepSolarIterations(UINT startIteration)
{
	constexpr UINT groupsXY = Width / 4;
	constexpr UINT groupsZ = Height / 4;

	BindMidInput(MidSlots::kMediumSrv, solarBuffers.medium->srv.get());
	BindMidInput(MidSlots::kParentSrv, level ? solarBuffers.parent->srv.get() : nullptr);
	for (UINT i = 0; i < IterationsPerFrame; ++i) {
		BindMidInput(MidSlots::kPreviousSrv, solarBuffers.source[solarState.ping]->srv.get());
		DispatchSweepPair(solarBuffers.flight->uav.get(), SweepMidNonHoriz, SweepMidHoriz, Width / 4);
		BindMidInput(MidSlots::kFlightSrv, solarBuffers.flight->srv.get());
		solve.extrapolate = (startIteration + i) % 2;
		solveConstants->Update(solve);
		Dispatch(ScatterMidSolar, groupsXY, groupsXY, groupsZ, MidSlots::kWaterSunOrSourceUav, solarBuffers.source[1 - solarState.ping]->uav.get());
		BindMidInput(MidSlots::kFlightSrv, nullptr);
		solarState.ping = 1 - solarState.ping;
	}
}

void MiddleTransport::StepSkyIterations(UINT startIteration)
{
	constexpr UINT skyGroupsXY = SkyWidth / 4;
	constexpr UINT skyGroupsZ = SkyHeight / 4;
	constexpr UINT framesPerLevel = Iterations / IterationsPerFrame;

	const UINT targetSky = level == 0 ? SkyIterationsRoot : SkyIterationsChild;
	const UINT frameIndex = startIteration / IterationsPerFrame;
	UINT skySteps = 0;
	UINT skyStart = 0;
	if (targetSky >= framesPerLevel) {
		skySteps = targetSky / framesPerLevel;
		skyStart = frameIndex * skySteps;
	} else {
		const UINT stride = framesPerLevel / targetSky;
		if (frameIndex % stride != 0u)
			return;
		skySteps = 1u;
		skyStart = frameIndex / stride;
	}

	BindMidInput(MidSlots::kMediumSrv, skyBuffers.medium->srv.get());
	BindMidInput(MidSlots::kParentSrv, level ? skyBuffers.parent->srv.get() : nullptr);
	BindMidInput(MidSlots::kSkyBoundarySrv, skyBoundary->srv.get());
	for (UINT i = 0; i < skySteps; ++i) {
		BindMidInput(MidSlots::kPreviousSrv, skyBuffers.source[skyState.ping]->srv.get());
		DispatchSweepPair(skyBuffers.flight->uav.get(), SweepMidSkyNonHoriz, SweepMidSkyHoriz, SkyWidth / 4);
		BindMidInput(MidSlots::kFlightSrv, skyBuffers.flight->srv.get());
		solve.extrapolate = (skyStart + i) % 2;
		solveConstants->Update(solve);
		Dispatch(ScatterMidSky, skyGroupsXY, skyGroupsXY, skyGroupsZ, MidSlots::kWaterSunOrSourceUav, skyBuffers.source[1 - skyState.ping]->uav.get());
		BindMidInput(MidSlots::kFlightSrv, nullptr);
		skyState.ping = 1 - skyState.ping;
	}
	BindMidInput(MidSlots::kSkyBoundarySrv, nullptr);
}

void MiddleTransport::PublishLevel(Field& field)
{
	auto* context = globals::d3d::context;
	if (solarState.building) {
		constexpr UINT groupsXY = Width / 4;
		constexpr UINT groupsZ = Height / 4;

		BindMidInput(MidSlots::kMediumSrv, solarBuffers.medium->srv.get());
		BindMidInput(MidSlots::kParentSrv, level ? solarBuffers.parent->srv.get() : nullptr);
		BindMidInput(MidSlots::kPreviousSrv, solarBuffers.source[solarState.ping]->srv.get());
		DispatchSweepPair(solarBuffers.flight->uav.get(), SweepMidNonHoriz, SweepMidHoriz, Width / 4);
		BindMidInput(MidSlots::kFlightSrv, solarBuffers.flight->srv.get());
		BindMidInput(MidSlots::kParentSrv, nullptr);
		auto* atlas = field.radiance->uav.get();
		context->CSSetUnorderedAccessViews(MidSlots::kSolvedUav, 1, &atlas, nullptr);
		Dispatch(PublishMidSolar, groupsXY, groupsXY, groupsZ, MidSlots::kParentUav, solarBuffers.parent->uav.get());
		atlas = nullptr;
		context->CSSetUnorderedAccessViews(MidSlots::kSolvedUav, 1, &atlas, nullptr);
		BindMidInput(MidSlots::kFlightSrv, nullptr);
	}
	if (skyState.building) {
		constexpr UINT skyGroupsXY = SkyWidth / 4;
		constexpr UINT skyGroupsZ = SkyHeight / 4;

		BindMidInput(MidSlots::kMediumSrv, skyBuffers.medium->srv.get());
		BindMidInput(MidSlots::kParentSrv, level ? skyBuffers.parent->srv.get() : nullptr);
		BindMidInput(MidSlots::kSkyBoundarySrv, skyBoundary->srv.get());
		BindMidInput(MidSlots::kPreviousSrv, skyBuffers.source[skyState.ping]->srv.get());
		DispatchSweepPair(skyBuffers.flight->uav.get(), SweepMidSkyNonHoriz, SweepMidSkyHoriz, SkyWidth / 4);
		BindMidInput(MidSlots::kFlightSrv, skyBuffers.flight->srv.get());
		BindMidInput(MidSlots::kParentSrv, nullptr);
		auto* atlas = field.sky->uav.get();
		context->CSSetUnorderedAccessViews(MidSlots::kSolvedUav, 1, &atlas, nullptr);
		Dispatch(PublishMidSky, skyGroupsXY, skyGroupsXY, skyGroupsZ, MidSlots::kParentUav, skyBuffers.parent->uav.get());
		atlas = nullptr;
		context->CSSetUnorderedAccessViews(MidSlots::kSolvedUav, 1, &atlas, nullptr);
		BindMidInput(MidSlots::kFlightSrv, nullptr);
		BindMidInput(MidSlots::kSkyBoundarySrv, nullptr);
	}
}

void MiddleTransport::CommitField()
{
	if (levelStage == LevelStage::Finish) {
		skyResponse.ClearPreview(solveSkyVersion);
		skyResponse.FinishCapture(*fields[buildingField].layout, *skyBoundary, solveMedium);
	}
	current = buildingField;
	solarState.publishedLevels = std::exchange(solarState.readyLevels, 0u);
	skyState.publishedLevels = std::exchange(skyState.readyLevels, 0u);
}

void MiddleTransport::Update(const float4& phase, float albedo, const float3& direction, float sunExtinction, float viewExtinction,
	bool hasEmitter, bool hasSky, bool mediumCut, const CloudTransportMedium& medium)
{
	if (!hasEmitter && !hasSky) {
		Invalidate();
		return;
	}
	for (const auto& program : programs)
		if (!program)
			return;
	EnsureResources();
	if (!viewConstants)
		return;
	Unbind();
	if (!hasEmitter)
		solarState.Disable();
	if (!hasSky) {
		skyState.Disable();
		skyResponse.Reset();
	}
	if (blendFrames)
		--blendFrames;
	if (rootBlendFrames)
		--rootBlendFrames;

	const bool refreshNow = refresh.Observe(phase, albedo, direction, sunExtinction, viewExtinction, mediumCut);
	refreshPending |= refreshNow;
	if (hasSky && skyState.publishedLevels == Levels) {
		const CloudSkyResponse::Solver shaders{ programs[BuildMidSkyBoundary].get(), programs[SeedMidSky].get(), programs[SweepMidSkyNonHoriz].get(),
			programs[SweepMidSkyHoriz].get(), programs[ScatterMidSky].get(), programs[PublishMidSky].get(), publishSkyBasis.get() };
		skyResponse.Update(shaders, medium, { phase.y, phase.z }, refreshNow, *fields[current].sky, nullptr);
	}
	const auto buildIndex = [&] { return solarState.publishedLevels || skyState.publishedLevels ? 1 - current : current; };
	const bool addedChannel = (hasEmitter && !solarState.building) || (hasSky && !skyState.building);
	const bool solving = level > 0 || levelStage != LevelStage::Begin;
	if ((refreshPending && !fastRoot) || (solving && (addedChannel || buildingField != buildIndex()))) {
		if (blendFrames && (solarState.readyLevels || skyState.readyLevels))
			return;
		if ((solarState.readyLevels || skyState.readyLevels) && !solarState.publishedLevels && !skyState.publishedLevels)
			CommitField();
		solarState.readyLevels = skyState.readyLevels = 0;
		level = 0;
		levelStage = LevelStage::Begin;
		fastRoot = std::exchange(refreshPending, false);
	}

	auto* context = globals::d3d::context;
	auto* solveCb = solveConstants->CB();
	context->CSSetConstantBuffers(MidSlots::kSolveCb, 1, &solveCb);

	const float2 meanKey{ phase.y, phase.z };
	if (meanKey.x != skyMeanKey.x || meanKey.y != skyMeanKey.y) {
		skyBroadMean = static_cast<float>(WeatherAngular::BroadMeanCosine(phase.y, phase.z));
		skyMeanKey = meanKey;
	}

	if (level == 0 && levelStage == LevelStage::Begin) {
		buildingField = buildIndex();
		solveMedium = medium;
		reuseSkyLayout = skyState.publishedLevels == Levels && skyResponse.Matches(medium, meanKey);
	}
	if (!solveMedium.Matches(medium))
		solveMedium.stable = false;
	Field& field = fields[buildingField];
	switch (levelStage) {
	case LevelStage::Begin:
		BeginLevel(field, phase, albedo, direction, sunExtinction, viewExtinction, hasEmitter, hasSky);
		iteration = 0;
		levelStage = LevelStage::Iterate;
		break;
	case LevelStage::Iterate:
		BindMidInput(MidSlots::kGridSrv, field.layout->srv.get());
		if (solarState.building)
			StepSolarIterations(iteration);
		if (skyState.building)
			StepSkyIterations(iteration);
		iteration += IterationsPerFrame;
		if (iteration >= Iterations)
			levelStage = LevelStage::Publish;
		break;
	case LevelStage::Publish:
		BindMidInput(MidSlots::kGridSrv, field.layout->srv.get());
		PublishLevel(field);
		if (level == 0 && fastRoot)
			rootBlendFrames = BlendFrames;
		solarState.readyLevels = solarState.building ? level + 1 : 0u;
		skyState.readyLevels = skyState.building ? level + 1 : 0u;
		blendFrames = fastRoot && level + 1 == Levels ? RefreshDetailBlendFrames : BlendFrames;
		levelStage = ++level == Levels ? LevelStage::Finish : LevelStage::Begin;
		break;
	case LevelStage::Finish:
		if (!blendFrames) {
			CommitField();
			level = 0;
			levelStage = LevelStage::Begin;
			fastRoot = false;
		}
		break;
	}

	// Clean up solve-only SRVs & CB.
	constexpr UINT kSolveSrvCount = MidSlots::kParentSrv - MidSlots::kWaterExtSrv + 1;
	ID3D11ShaderResourceView* nullSrvs[kSolveSrvCount] = {};
	context->CSSetShaderResources(MidSlots::kWaterExtSrv, kSolveSrvCount, nullSrvs);
	solveCb = nullptr;
	context->CSSetConstantBuffers(MidSlots::kSolveCb, 1, &solveCb);
}

void MiddleTransport::Bind() const
{
	if (!viewConstants)
		return;
	auto* context = globals::d3d::context;
	const UINT ready = std::max(solarState.readyLevels, skyState.readyLevels);
	const bool havePrevious = solarState.publishedLevels > 0 || skyState.publishedLevels > 0;
	const bool incomingVisible = ready && (!havePrevious || fastRoot || ready == Levels);
	const UINT incoming = incomingVisible ? buildingField : current;
	const auto smooth = [](UINT frames, UINT duration) {
		const float t = 1.f - static_cast<float>(frames) / duration;
		return t * t * (3.f - 2.f * t);
	};
	const float blend = smooth(blendFrames, fastRoot && ready == Levels ? RefreshDetailBlendFrames : BlendFrames);
	const bool rootUpdate = fastRoot && incomingVisible && havePrevious;
	const bool blendGenerations = incomingVisible && (havePrevious || ready == 1);
	auto* skyPreview = skyResponse.Preview();
	const ViewCB view{
		.currentLevels = incomingVisible ? solarState.readyLevels : solarState.publishedLevels,
		.previousLevels = blendGenerations ? solarState.publishedLevels : 0u,
		.blend = rootUpdate && ready < Levels ? 0.f : blendGenerations ? blend :
		                                                                 1.f,
		.skyBroadMean = skyBroadMean,
		.skyCurrentLevels = incomingVisible ? skyState.readyLevels : skyState.publishedLevels,
		.skyPreviousLevels = blendGenerations ? skyState.publishedLevels : 0u,
		.detailFade = incomingVisible && !havePrevious && ready > 1 ? 1.f - blend : 0.f,
		// The root can overestimate illumination inside a thin cloud. Keep
		// most of the old fine-scale lighting until the new fine field is ready.
		.rootBlend = rootUpdate ? 0.4f * smooth(rootBlendFrames, BlendFrames) : 0.f,
		.preview = { skyPreview ? 1.f : 0.f, 0.f, 0.f, 0.f },
	};
	viewConstants->Update(view);
	auto* viewCb = viewConstants->CB();
	context->CSSetConstantBuffers(MidSlots::kViewCb, 1, &viewCb);

	std::array<ID3D11ShaderResourceView*, MidSlots::kViewCount> srvs{
		fields[incoming].layout->srv.get(),
		fields[incoming].radiance->srv.get(),
		fields[current].layout->srv.get(),
		fields[current].radiance->srv.get(),
		fields[incoming].sky->srv.get(),
		fields[current].sky->srv.get(),
		fields[incoming].solarDepth->srv.get(),
	};
	if (skyPreview) {
		srvs[5] = skyPreview;
		if (!incomingVisible)
			srvs[4] = skyPreview;
	}
	context->CSSetShaderResources(MidSlots::kViewBaseSrv, MidSlots::kViewCount, srvs.data());
	auto* prevDepth = fields[current].solarDepth->srv.get();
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
