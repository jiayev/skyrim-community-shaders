#include "WeatherTransport.h"
#include "CloudSkyResponse.h"

namespace
{
	// Register slots owned by WeatherTransport during Update() and Bind().
	// Kept strictly disjoint from storm textures (t55-t57) bound by VolumetricClouds.
	namespace Slots
	{
		constexpr UINT kWaterSrv = 43;
		constexpr UINT kPreviousSrv = 44;
		constexpr UINT kReceiversSrv = 44;
		constexpr UINT kFlightSrv = 45;
		constexpr UINT kGridSrv = 46;
		constexpr UINT kViewSrvBase = 47;
		constexpr UINT kViewSrvCount = 7;  // t47..t53
		constexpr UINT kPreviousGridSrv = 47;
		constexpr UINT kRootFieldSrv = 48;
		constexpr UINT kDetailMomentsSrv = 49;
		constexpr UINT kSkyBoundarySrv = 51;
		constexpr UINT kDepositsSrv = 52;
		constexpr UINT kMediumSrv = 53;
		constexpr UINT kParentSrv = 54;

		constexpr UINT kGridOrDepositsUav = 0;
		constexpr UINT kWaterOrMediumUav = 1;
		constexpr UINT kSourceOrPhaseUav = 2;
		constexpr UINT kFlightOrBoundaryUav = 3;
		constexpr UINT kParentUav = 4;
		constexpr UINT kSolvedUav = 5;
		constexpr UINT kRootOrDetailUav = 6;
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
}

void CloudSkyResponse::Compile(Util::AsyncShaderSet& shaders, const std::filesystem::path& directory, Grid dimensions)
{
	Reset();
	grid = dimensions;
	const auto path = (directory / "CloudSkyResponse.cs.hlsl").wstring();
	const Util::AsyncShaderSet::Defines defines{
		{ "SKY_RESPONSE_WIDTH", grid.width == 48 ? "48" : "16" },
		{ "SKY_RESPONSE_HEIGHT", grid.height == 12 ? "12" : "8" }
	};
	shaders.Add(buildBasis, path, defines, "BuildSkyResponse");
	shaders.Add(fitBoundary, path, defines, "FitSkyResponse");
	shaders.Add(mixBasis, path, defines, "MixSkyResponse");
}

bool CloudSkyResponse::Allocate()
{
	if (!buildBasis || !fitBoundary || !mixBasis || allocationFailed)
		return false;
	if (solveConstants)
		return true;
	try {
		constexpr auto half = DXGI_FORMAT_R16G16B16A16_FLOAT;
		constexpr auto full = DXGI_FORMAT_R32G32B32A32_FLOAT;
		constexpr auto directions = static_cast<UINT>(WeatherAngular::kDirections);
		layout = MakePlaneTexture(8, 1, full, "PhysicalSky::SkyResponseLayout");
		boundary = MakePlaneTexture(directions, grid.height, half, "PhysicalSky::SkyResponseBoundary");
		requestedBoundary = MakePlaneTexture(directions, grid.height, half, "PhysicalSky::SkyResponseRequestedBoundary");
		referenceBoundary = MakePlaneTexture(directions, grid.height, half, "PhysicalSky::SkyResponseReferenceBoundary");
		lastBoundary = MakePlaneTexture(directions, grid.height, half, "PhysicalSky::SkyResponseLastBoundary");
		weights = MakePlaneTexture(BasisCount + 1, 1, full, "PhysicalSky::SkyResponseWeights");
		const auto volume = [this](UINT width, UINT depth, const char* name) {
			return MakeVolumeTexture(width, grid.width, depth, DXGI_FORMAT_R16G16B16A16_FLOAT, name);
		};
		for (auto& state : source)
			state = volume(grid.width, grid.height * directions, "PhysicalSky::SkyResponseIterate");
		flight = volume(grid.width, grid.height * directions, "PhysicalSky::SkyResponseFlight");
		parent = volume(grid.width, grid.height * directions, "PhysicalSky::SkyResponseParent");
		medium = volume(grid.width, grid.height, "PhysicalSky::SkyResponseMedium");
		capturedMedium = volume(grid.width, grid.height * grid.levels, "PhysicalSky::SkyResponseCapturedMedium");
		bases = volume(BasisCount * grid.width, grid.height * grid.levels, "PhysicalSky::SkyResponseBases");
		preview = volume(2 * grid.width, grid.height * grid.levels, "PhysicalSky::SkyResponsePreview");
		partialSky = volume(2 * grid.width, grid.height * grid.levels, "PhysicalSky::SkyResponseShortSolve");
		const D3D11_TEXTURE2D_DESC desc{ 1, 1, 1, 1, full, { 1, 0 }, D3D11_USAGE_STAGING, 0, D3D11_CPU_ACCESS_READ };
		winrt::check_hresult(globals::d3d::device->CreateTexture2D(&desc, nullptr, readback.put()));
		Util::SetResourceName(readback.get(), "PhysicalSky::SkyResponseFitReadback");
		basisConstants = std::make_unique<ConstantBuffer>(ConstantBufferDesc(16), "PhysicalSky::SkyResponseBasis");
		solveConstants = std::make_unique<ConstantBuffer>(ConstantBufferDesc<SolveConstants>(), "PhysicalSky::SkyResponseSolve");
		return true;
	} catch (const std::exception& e) {
		allocationFailed = true;
		logger::warn("Cloud sky response allocation failed: {}", e.what());
		return false;
	}
}

void CloudSkyResponse::Reset()
{
	capturing = frozen = running = shortSolve = fitPending = previewVisible = false;
	capturedLevels = basis = 0;
	tick = 0;
	++skyVersion;
}

void CloudSkyResponse::ClearPreview(uint64_t exactVersion)
{
	if (exactVersion != skyVersion || fitPending)
		return;
	previewVisible = false;
	if (shortSolve)
		running = shortSolve = false;
}

bool CloudSkyResponse::Matches(const CloudTransportMedium& cloud, const float2& phase) const
{
	return frozen && anchor.Matches(cloud) && phaseKey == phase;
}

void CloudSkyResponse::StartCapture(const CloudTransportMedium& cloud, const float2& phase, const WeatherAngular::Operator& op)
{
	Reset();
	if (!cloud.stable || !Allocate())
		return;
	anchor = cloud;
	phaseKey = phase;
	angular = op;
	capturing = true;
}

void CloudSkyResponse::CaptureLevel(UINT atLevel, const Texture3D& cloud)
{
	if (!capturing || atLevel != capturedLevels)
		return;
	globals::d3d::context->CopySubresourceRegion(capturedMedium->resource.get(), 0, 0, 0, atLevel * grid.height,
		cloud.resource.get(), 0, nullptr);
	++capturedLevels;
}

void CloudSkyResponse::FinishCapture(const Texture2D& gridLayout, const Texture2D& sky, const CloudTransportMedium& cloud)
{
	if (!capturing)
		return;
	capturing = false;
	if (capturedLevels != grid.levels || !anchor.Matches(cloud))
		return;
	globals::d3d::context->CopyResource(layout->resource.get(), gridLayout.resource.get());
	globals::d3d::context->CopyResource(referenceBoundary->resource.get(), sky.resource.get());
	globals::d3d::context->CopyResource(lastBoundary->resource.get(), sky.resource.get());
	frozen = true;
}

namespace
{
	void DispatchSkyResponse(ID3D11ComputeShader* shader, UINT x, UINT y, UINT z, UINT outputSlot, ID3D11UnorderedAccessView* output)
	{
		auto* context = globals::d3d::context;
		context->CSSetShader(shader, nullptr, 0);
		context->CSSetUnorderedAccessViews(outputSlot, 1, &output, nullptr);
		context->Dispatch(x, y, z);
		output = nullptr;
		context->CSSetUnorderedAccessViews(outputSlot, 1, &output, nullptr);
	}
}

void CloudSkyResponse::StartSolve(bool useShortSolve)
{
	shortSolve = useShortSolve;
	running = true;
	level = iteration = 0;
	stage = Stage::Seed;
	if (shortSolve) {
		globals::d3d::context->CopyResource(boundary->resource.get(), requestedBoundary->resource.get());
	} else {
		basisConstants->Update(std::array<UINT, 4>{ basis });
		BindInput(46, referenceBoundary->srv.get());
		DispatchSkyResponse(buildBasis.get(), 1, grid.height, 1, 3, boundary->uav.get());
	}
}

void CloudSkyResponse::Sweep(const Solver& shaders)
{
	auto* context = globals::d3d::context;
	BindInput(grid.previousSlot, source[iteration & 1u]->srv.get());
	auto* output = flight->uav.get();
	context->CSSetUnorderedAccessViews(3, 1, &output, nullptr);
	context->CSSetShader(shaders.diagonal, nullptr, 0);
	context->Dispatch(grid.diagonalX, grid.diagonalY, grid.diagonalZ);
	context->CSSetShader(shaders.horizontal, nullptr, 0);
	context->Dispatch(grid.horizontalX, 4, 1);
	output = nullptr;
	context->CSSetUnorderedAccessViews(3, 1, &output, nullptr);
}

void CloudSkyResponse::Step(const Solver& shaders)
{
	auto* context = globals::d3d::context;
	const SolveConstants constants{ angular, level, 0, iteration & 1u, 1.f };
	solveConstants->Update(constants);
	BindInput(46, layout->srv.get());
	BindInput(51, boundary->srv.get());
	BindInput(53, medium->srv.get());
	BindInput(54, level ? parent->srv.get() : nullptr);
	const UINT xy = grid.width / 4, z = grid.height / 4;
	switch (stage) {
	case Stage::Seed:
		{
			BindInput(53, nullptr);
			const D3D11_BOX slice{ 0, 0, level * grid.height, grid.width, grid.width, (level + 1) * grid.height };
			context->CopySubresourceRegion(medium->resource.get(), 0, 0, 0, 0, capturedMedium->resource.get(), 0, &slice);
			DispatchSkyResponse(shaders.seed, xy, xy, z, 2, source[0]->uav.get());
			stage = Stage::Scatter;
			break;
		}
	case Stage::Scatter:
		Sweep(shaders);
		BindInput(grid.flightSlot, flight->srv.get());
		DispatchSkyResponse(shaders.scatter, xy, xy, z, 2, source[(iteration + 1) & 1u]->uav.get());
		if (++iteration == (shortSolve ? 2u : 4u))
			stage = Stage::SweepForPublish;
		break;
	case Stage::SweepForPublish:
		Sweep(shaders);
		stage = Stage::Publish;
		break;
	case Stage::Publish:
		{
			BindInput(grid.previousSlot, source[iteration & 1u]->srv.get());
			BindInput(grid.flightSlot, flight->srv.get());
			BindInput(54, nullptr);
			auto* atlas = shortSolve ? partialSky->uav.get() : bases->uav.get();
			context->CSSetUnorderedAccessViews(5, 1, &atlas, nullptr);
			DispatchSkyResponse(shortSolve ? shaders.publish : shaders.publishBasis, xy, xy, z, 4, parent->uav.get());
			atlas = nullptr;
			context->CSSetUnorderedAccessViews(5, 1, &atlas, nullptr);
			stage = Stage::Seed;
			iteration = 0;
			if (++level < grid.levels)
				break;
			running = false;
			if (shortSolve) {
				preview.swap(partialSky);
				previewVisible = true;
			} else {
				++basis;
			}
			break;
		}
	}
}

void CloudSkyResponse::Project(const Texture3D& publishedSky)
{
	if (!previewVisible)
		globals::d3d::context->CopyResource(preview->resource.get(), publishedSky.resource.get());
	BindInput(43, requestedBoundary->srv.get());
	BindInput(46, referenceBoundary->srv.get());
	BindInput(47, lastBoundary->srv.get());
	DispatchSkyResponse(fitBoundary.get(), 1, 1, 1, 0, weights->uav.get());
	BindInput(43, bases->srv.get());
	BindInput(44, weights->srv.get());
	DispatchSkyResponse(mixBasis.get(), grid.width / 8, grid.width / 4, grid.levels * grid.height / 2, 5, preview->uav.get());
	const D3D11_BOX flag{ BasisCount, 0, 0, BasisCount + 1, 1, 1 };
	globals::d3d::context->CopySubresourceRegion(readback.get(), 0, 0, 0, 0, weights->resource.get(), 0, &flag);
	fitPending = true;
}

void CloudSkyResponse::Update(const Solver& shaders, const CloudTransportMedium& cloud, const float2& phase, bool refresh,
	const Texture3D& publishedSky, ID3D11Buffer* normalSolve)
{
	if (!Matches(cloud, phase) || !shaders.publishBasis) {
		if (frozen)
			Reset();
		return;
	}
	const auto frame = tick++;
	const bool periodic = basis == BasisCount && !fitPending && !running && (frame & 3u) == (grid.solveSlot == 9 ? 0u : 2u);
	if (!refresh && !fitPending && !running && !periodic && basis == BasisCount)
		return;
	// Only the two-iteration solve is latency sensitive. Interleave bank
	// preparation for the two layers to keep the maintenance cost bounded.
	if (!refresh && !fitPending && !periodic && !shortSolve && (frame & 1u) != (grid.solveSlot == 9 ? 0u : 1u))
		return;
	auto* context = globals::d3d::context;
	winrt::com_ptr<ID3D11Buffer> oldBasis;
	context->CSGetConstantBuffers(7, 1, oldBasis.put());
	auto* cb = solveConstants->CB();
	context->CSSetConstantBuffers(grid.solveSlot, 1, &cb);
	cb = basisConstants->CB();
	context->CSSetConstantBuffers(7, 1, &cb);
	if (refresh || periodic) {
		BindInput(46, layout->srv.get());
		DispatchSkyResponse(shaders.boundary, 1, grid.solveSlot == 9 ? grid.height : 1u, 1, 3, requestedBoundary->uav.get());
		if (basis == BasisCount) {
			running = false;
			basisConstants->Update(std::array<UINT, 4>{ refresh ? 1u : 0u });
			Project(publishedSky);
		} else {
			++skyVersion;
			StartSolve(true);
		}
	} else if (fitPending) {
		D3D11_MAPPED_SUBRESOURCE map{};
		const HRESULT hr = context->Map(readback.get(), 0, D3D11_MAP_READ, D3D11_MAP_FLAG_DO_NOT_WAIT, &map);
		if (hr != DXGI_ERROR_WAS_STILL_DRAWING) {
			fitPending = false;
			float state = 0.f;
			if (SUCCEEDED(hr)) {
				state = *static_cast<const float*>(map.pData);
				context->Unmap(readback.get(), 0);
			}
			if (state >= 0.f) {
				++skyVersion;
				BindInput(47, nullptr);
				context->CopyResource(lastBoundary->resource.get(), requestedBoundary->resource.get());
			}
			if (state == 0.f)
				StartSolve(true);
			else if (state > 0.f)
				previewVisible = true;
		}
	} else {
		if (!running)
			StartSolve(false);
		if (!shortSolve)
			basisConstants->Update(std::array<UINT, 4>{ basis });
		const UINT startLevel = level;
		do {
			Step(shaders);
		} while (shortSolve && running && level == startLevel);
	}
	ID3D11ShaderResourceView* nulls[12]{};
	context->CSSetShaderResources(43, 12, nulls);
	context->CSSetConstantBuffers(grid.solveSlot, 1, &normalSolve);
	cb = oldBasis.get();
	context->CSSetConstantBuffers(7, 1, &cb);
}

void WeatherTransport::ChannelBuffers::Allocate(UINT width, UINT height, const char* prefix)
{
	constexpr UINT kDirections = static_cast<UINT>(WeatherAngular::kDirections);
	const auto name = [prefix](const char* suffix) { return std::string(prefix) + suffix; };
	for (auto& state : source)
		state = MakeVolumeTexture(width, width, kDirections * height, DXGI_FORMAT_R16G16B16A16_FLOAT, name("Iterate").c_str());
	medium = MakeVolumeTexture(width, width, height, DXGI_FORMAT_R16G16B16A16_FLOAT, name("Medium").c_str());
	flight = MakeVolumeTexture(width, width, kDirections * height, DXGI_FORMAT_R16G16B16A16_FLOAT, name("Flight").c_str());
	parent = MakeVolumeTexture(width, width, kDirections * height, DXGI_FORMAT_R16G16B16A16_FLOAT, name("Parent").c_str());
}

void WeatherTransport::ChannelBuffers::Reset()
{
	source = {};
	medium.reset();
	flight.reset();
	parent.reset();
}

void WeatherTransport::ChannelState::Reset()
{
	*this = {};
}

void WeatherTransport::ChannelState::Disable()
{
	Reset();
}

void WeatherTransport::CompileShaders(Util::AsyncShaderSet& shaders, const std::filesystem::path& directory)
{
	Invalidate();
	allocationFailed = false;
	constexpr const char* entries[] = {
		"ObserveReceivers", "SelectGrid", "SampleWater", "SampleRootWater", "RelightWater", "BuildNarrowPhase", "BuildSkyBoundary",
		"Inject", "Material", "Seed", "Sweep", "SweepHorizontal", "Scatter", "Publish",
		"SkyMaterial", "SeedSky", "SweepSky", "SweepSkyHorizontal", "ScatterSky", "PublishSky",
		"GatherSolarDetail", "GatherSkyDetail", "SmoothSolarDetail", "SmoothSkyDetail"
	};
	static_assert(std::size(entries) == PassCount);
	for (UINT i = 0; i < PassCount; ++i) {
		const bool scene = i <= BuildSkyBoundary;
		const auto path = directory / (scene ? "WeatherTransportScene.cs.hlsl" : "WeatherTransport.cs.hlsl");
		Util::AsyncShaderSet::Defines defines;
		if (scene)
			defines = { { "NO_CLOUD_STORMS", "" }, { "CLOUD_AP_SHADOW", "" } };
		if (i == ObserveReceivers || i == SampleRootWater)
			defines.emplace_back("WEATHER_EMPTY_BOUNDS", "");
		if (i == SampleWater || i == SampleRootWater)
			defines.emplace_back("WEATHER_STORE_TRANSPORT_WATER", "");
		shaders.Add(programs[i], path.wstring(), std::move(defines), entries[i]);
	}
	shaders.Add(publishSkyBasis, (directory / "WeatherTransport.cs.hlsl").wstring(), { { "CLOUD_SKY_UNIT_RESPONSE", "1" } }, "PublishSky");
	skyResponse.Compile(shaders, directory, { SkyWidth, SkyHeight, Levels, 9, 44, 45, (SkyWidth * SkyWidth + 2 * SkyWidth * SkyHeight + 63) / 64, 10, 1, SkyWidth / 2 });
}

void WeatherTransport::Invalidate()
{
	solarState.Reset();
	skyState.Reset();
	current = buildingField = level = 0;
	solarIteration = skyIteration = 0;
	levelStage = LevelStage::Prepare;
	refresh = {};
	refreshPending = fastRoot = publishingPreview = previewPublished = false;
	narrowKey = { -1.f, -1.f, -1.f };
	capPhaseKey = { -1.f, -1.f };
	capPhaseLut.fill(1.f);
	skyBroadMean = 0.f;
	waterComplete = reuseWater = false;
	reuseSkyLayout = false;
	skyResponse.Reset();
	solveMedium = waterMedium = {};
	solveExtinction = waterExtinction = 0.f;
}

void WeatherTransport::EnsureResources()
{
	static_assert(Width % 8 == 0 && Height % 8 == 0);
	static_assert((RootIterations - RootPreviewIterations) / IterationsPerFrame >= BlendFrames);
	static_assert(RefreshDetailBlendFrames <= SolarChildIterations / IterationsPerFrame);
	if (viewConstants || allocationFailed)
		return;
	try {
		for (auto& field : fields) {
			field.layout = MakePlaneTexture(8, 1, DXGI_FORMAT_R32G32B32A32_FLOAT, "PhysicalSky::WeatherTransportGrid");
			field.radiance = MakeVolumeTexture(4 * Width, Width, Levels * Height, DXGI_FORMAT_R16G16B16A16_FLOAT, "PhysicalSky::WeatherTransportField");
			field.sky = MakeVolumeTexture(2 * SkyWidth, SkyWidth, Levels * SkyHeight, DXGI_FORMAT_R16G16B16A16_FLOAT, "PhysicalSky::WeatherSkyField");
		}
		buildLayout = MakePlaneTexture(8, 1, DXGI_FORMAT_R32G32B32A32_FLOAT, "PhysicalSky::WeatherTransportBuildGrid");
		receivers = MakePlaneTexture(128, 1, DXGI_FORMAT_R32G32B32A32_FLOAT, "PhysicalSky::WeatherTransportReceivers");
		solarBuffers.Allocate(Width, Height, "PhysicalSky::WeatherTransport");
		skyBuffers.Allocate(SkyWidth, SkyHeight, "PhysicalSky::WeatherSky");
		// Read the root while writing a fine slice of the view atlas.
		constexpr auto format = DXGI_FORMAT_R16G16B16A16_FLOAT;
		solarRoot = MakeVolumeTexture(4 * Width, Width, Height, format, "PhysicalSky::WeatherTransportRoot");
		skyRoot = MakeVolumeTexture(2 * SkyWidth, SkyWidth, SkyHeight, format, "PhysicalSky::WeatherSkyRoot");
		detailMoments = MakeVolumeTexture(5 * SkyWidth, SkyWidth, SkyHeight, format, "PhysicalSky::WeatherTransportDetailMoments");
		smoothedDetail = MakeVolumeTexture(5 * SkyWidth, SkyWidth, SkyHeight, format, "PhysicalSky::WeatherTransportSmoothedDetail");
		water = MakeVolumeTexture(Levels * 2 * Width, 2 * Width, 2 * Height, DXGI_FORMAT_R16G16B16A16_FLOAT, "PhysicalSky::WeatherTransportWater");
		deposits = MakeVolumeTexture(3 * Width, Width, Height, DXGI_FORMAT_R32_UINT, "PhysicalSky::WeatherTransportDeposits");
		narrowPhase = MakePlaneTexture(2048, 81, DXGI_FORMAT_R32_FLOAT, "PhysicalSky::WeatherTransportPhase");
		skyBoundary = MakePlaneTexture(static_cast<UINT>(WeatherAngular::kDirections), SkyHeight, DXGI_FORMAT_R16G16B16A16_FLOAT, "PhysicalSky::WeatherSkyBoundary");
		solveConstants = std::make_unique<ConstantBuffer>(ConstantBufferDesc<SolveCB>(), "PhysicalSky::WeatherTransportSolve");
		viewConstants = std::make_unique<ConstantBuffer>(ConstantBufferDesc<ViewCB>(), "PhysicalSky::WeatherTransportView");
	} catch (const std::exception& e) {
		fields = {};
		solarBuffers.Reset();
		skyBuffers.Reset();
		solarRoot.reset();
		skyRoot.reset();
		detailMoments.reset();
		smoothedDetail.reset();
		water.reset();
		deposits.reset();
		buildLayout.reset();
		receivers.reset();
		narrowPhase.reset();
		skyBoundary.reset();
		solveConstants.reset();
		viewConstants.reset();
		allocationFailed = true;
		logger::warn("Weather cloud transport allocation failed: {}", e.what());
	}
	if (viewConstants && programs[RelightWater]) {
		try {
			waterDensity = MakeVolumeTexture(Levels * 2 * Width, 2 * Width, 2 * Height, DXGI_FORMAT_R16_FLOAT, "PhysicalSky::WeatherTransportDensity");
		} catch (const std::exception& e) {
			logger::warn("Weather cloud transport density cache allocation failed: {}", e.what());
		}
	}
}

void WeatherTransport::Dispatch(Pass pass, UINT x, UINT y, UINT z, UINT outputSlot, ID3D11UnorderedAccessView* output)
{
	auto context = globals::d3d::context;
	context->CSSetShader(programs[pass].get(), nullptr, 0);
	context->CSSetUnorderedAccessViews(outputSlot, 1, &output, nullptr);
	context->Dispatch(x, y, z);
	output = nullptr;
	context->CSSetUnorderedAccessViews(outputSlot, 1, &output, nullptr);
}

void WeatherTransport::DispatchSweepPair(ID3D11UnorderedAccessView* output, Pass diagonalPass, UINT diagonalGroups, Pass horizontalPass, UINT horizontalGroups)
{
	auto context = globals::d3d::context;
	// Keep the flight UAV bound across both disjoint ray sets so the GPU can overlap them.
	context->CSSetUnorderedAccessViews(Slots::kFlightOrBoundaryUav, 1, &output, nullptr);
	context->CSSetShader(programs[diagonalPass].get(), nullptr, 0);
	context->Dispatch(diagonalGroups, 10, 1);
	context->CSSetShader(programs[horizontalPass].get(), nullptr, 0);
	context->Dispatch(horizontalGroups, 4, 1);
	output = nullptr;
	context->CSSetUnorderedAccessViews(Slots::kFlightOrBoundaryUav, 1, &output, nullptr);
}

void WeatherTransport::PrepareLevel(const float4& phase, float albedo, const float3& direction, float sunExtinction, float viewExtinction, bool hasEmitter, bool hasSky)
{
	if (level == 0) {
		solarState.building = hasEmitter;
		skyState.building = hasSky;
		const std::array<float, 3> solveDir = hasEmitter ? std::array<float, 3>{ direction.x, direction.y, direction.z } : std::array<float, 3>{ 0.f, 0.f, 1.f };
		solve.angular = WeatherAngular::MakeOperator(phase.y, phase.z, phase.w, albedo, solveDir);
		// Project half a root cell of height uncertainty into first-refinement cells.
		// At grazing light this span exceeds the receiver guard band and can
		// push the fine brick off the visible cloud bank.
		const float shadowCells = 2.f * std::max(std::abs(solveDir[0]), std::abs(solveDir[1])) / std::max(std::abs(solveDir[2]), 1.e-5f);
		const float blend = std::clamp((shadowCells - 12.f) / (30.f - 12.f), 0.f, 1.f);
		solve.detailStrength = blend * blend * (3.f - 2.f * blend);
		solve.sunScale = sunExtinction / std::max(viewExtinction, 1.e-8f);
	}
	solve.level = level;
	solve.extrapolate = 0;
	solveConstants->Update(solve);
	solarIteration = skyIteration = 0;

	if (level == 0) {
		const bool anyPublished = solarState.publishedLevels > 0 || skyState.publishedLevels > 0;
		if (reuseWater || reuseSkyLayout) {
			globals::d3d::context->CopyResource(buildLayout->resource.get(), fields[current].layout->resource.get());
			if (!reuseWater)
				waterComplete = false;
		} else {
			waterComplete = false;
			Dispatch(ObserveReceivers, 128, 1, 1, Slots::kGridOrDepositsUav, receivers->uav.get());
			BindInput(Slots::kReceiversSrv, receivers->srv.get());
			BindInput(Slots::kPreviousGridSrv, anyPublished ? fields[current].layout->srv.get() : nullptr);
			Dispatch(SelectGrid, 1, 1, 1, Slots::kGridOrDepositsUav, buildLayout->uav.get());
			BindInput(Slots::kReceiversSrv, nullptr);
			BindInput(Slots::kPreviousGridSrv, nullptr);
		}
		if (skyState.building) {
			BindInput(Slots::kGridSrv, buildLayout->srv.get());
			Dispatch(BuildSkyBoundary, 1, SkyHeight, 1, Slots::kFlightOrBoundaryUav, skyBoundary->uav.get());
			BindInput(Slots::kGridSrv, nullptr);
		}
	}
}

void WeatherTransport::SampleLevelWater()
{
	if (reuseWater) {
		BindInput(Slots::kWaterSrv, waterDensity->srv.get());
		Dispatch(RelightWater, Width / 4, Width / 2, Height, Slots::kWaterOrMediumUav, water->uav.get());
		BindInput(Slots::kWaterSrv, nullptr);
		return;
	}
	auto* context = globals::d3d::context;
	auto* density = waterDensity ? waterDensity->uav.get() : nullptr;
	context->CSSetUnorderedAccessViews(Slots::kWaterDensityUav, 1, &density, nullptr);
	if (level == 0)
		Dispatch(SampleRootWater, Width / 2, Width / 2, 2 * Height, Slots::kWaterOrMediumUav, water->uav.get());
	else
		Dispatch(SampleWater, Width / 2, Width / 2, Height / 2, Slots::kWaterOrMediumUav, water->uav.get());
	density = nullptr;
	context->CSSetUnorderedAccessViews(Slots::kWaterDensityUav, 1, &density, nullptr);
}

void WeatherTransport::BuildMedium()
{
	constexpr UINT groupsXY = Width / 4;
	constexpr UINT groupsZ = Height / 4;
	constexpr UINT skyGroupsXY = (SkyWidth + 3) / 4;
	constexpr UINT skyGroupsZ = SkyHeight / 4;

	BindInput(Slots::kWaterSrv, water->srv.get());

	if (solarState.building) {
		constexpr UINT zero[4]{};
		globals::d3d::context->ClearUnorderedAccessViewUint(deposits->uav.get(), zero);
		// Two beams per solar subcell along each projected axis. The
		// oblique projection may span twice the width of the brick.
		Dispatch(Inject, (8 * Width + 8) / 8, (8 * Width + 8) / 8, 1, Slots::kGridOrDepositsUav, deposits->uav.get());
		BindInput(Slots::kDepositsSrv, deposits->srv.get());
		Dispatch(Material, groupsXY, groupsXY, groupsZ, Slots::kWaterOrMediumUav, solarBuffers.medium->uav.get());
		BindInput(Slots::kDepositsSrv, nullptr);
	}
	if (skyState.building) {
		Dispatch(SkyMaterial, skyGroupsXY, skyGroupsXY, skyGroupsZ, Slots::kWaterOrMediumUav, skyBuffers.medium->uav.get());
		skyResponse.CaptureLevel(level, *skyBuffers.medium);
	}
	BindInput(Slots::kWaterSrv, nullptr);

	if (solarState.building) {
		BindInput(Slots::kMediumSrv, solarBuffers.medium->srv.get());
		BindInput(Slots::kParentSrv, level ? solarBuffers.parent->srv.get() : nullptr);
		solarState.ping = 0;
		Dispatch(Seed, groupsXY, groupsXY, groupsZ, Slots::kSourceOrPhaseUav, solarBuffers.source[solarState.ping]->uav.get());
	}
	if (skyState.building) {
		BindInput(Slots::kMediumSrv, nullptr);
		BindInput(Slots::kParentSrv, level ? skyBuffers.parent->srv.get() : nullptr);
		skyState.ping = 0;
		Dispatch(SeedSky, skyGroupsXY, skyGroupsXY, skyGroupsZ, Slots::kSourceOrPhaseUav, skyBuffers.source[skyState.ping]->uav.get());
	}
}

void WeatherTransport::StepSolarIterations(UINT count)
{
	constexpr UINT groupsXY = Width / 4;
	constexpr UINT groupsZ = Height / 4;
	constexpr UINT sweepGroups = (Width * Width + 2 * Width * Height + 63) / 64;

	BindInput(Slots::kMediumSrv, solarBuffers.medium->srv.get());
	BindInput(Slots::kParentSrv, level ? solarBuffers.parent->srv.get() : nullptr);
	for (UINT i = 0; i < count; ++i) {
		BindInput(Slots::kPreviousSrv, solarBuffers.source[solarState.ping]->srv.get());
		DispatchSweepPair(solarBuffers.flight->uav.get(), Sweep, sweepGroups, SweepHorizontal, Width);
		BindInput(Slots::kFlightSrv, solarBuffers.flight->srv.get());
		solve.extrapolate = solarIteration++ % 2;
		solveConstants->Update(solve);
		Dispatch(Scatter, groupsXY, groupsXY, groupsZ, Slots::kSourceOrPhaseUav, solarBuffers.source[1 - solarState.ping]->uav.get());
		BindInput(Slots::kFlightSrv, nullptr);
		solarState.ping = 1 - solarState.ping;
	}
}

void WeatherTransport::StepSkyIterations(UINT count)
{
	constexpr UINT skyGroupsXY = (SkyWidth + 3) / 4;
	constexpr UINT skyGroupsZ = SkyHeight / 4;
	constexpr UINT skySweepGroups = (SkyWidth * SkyWidth + 2 * SkyWidth * SkyHeight + 63) / 64;

	BindInput(Slots::kMediumSrv, skyBuffers.medium->srv.get());
	BindInput(Slots::kParentSrv, level ? skyBuffers.parent->srv.get() : nullptr);
	BindInput(Slots::kSkyBoundarySrv, skyBoundary->srv.get());
	for (UINT i = 0; i < count; ++i) {
		BindInput(Slots::kPreviousSrv, skyBuffers.source[skyState.ping]->srv.get());
		DispatchSweepPair(skyBuffers.flight->uav.get(), SweepSky, skySweepGroups, SweepSkyHorizontal, (SkyWidth + 1) / 2);
		BindInput(Slots::kFlightSrv, skyBuffers.flight->srv.get());
		solve.extrapolate = skyIteration++ % 2;
		solveConstants->Update(solve);
		Dispatch(ScatterSky, skyGroupsXY, skyGroupsXY, skyGroupsZ, Slots::kSourceOrPhaseUav, skyBuffers.source[1 - skyState.ping]->uav.get());
		BindInput(Slots::kFlightSrv, nullptr);
		skyState.ping = 1 - skyState.ping;
	}
	BindInput(Slots::kSkyBoundarySrv, nullptr);
}

void WeatherTransport::PublishChannel(ChannelBuffers& channel, Texture3D& atlas, bool sky)
{
	auto& root = sky ? skyRoot : solarRoot;
	const UINT width = sky ? SkyWidth : Width;
	const UINT height = sky ? SkyHeight : Height;

	BindInput(Slots::kFlightSrv, channel.flight->srv.get());
	BindInput(Slots::kParentSrv, nullptr);
	const bool preserveDetail = solve.detailStrength > 0.f;
	if (preserveDetail && level > 0) {
		const UINT block = (1u << std::min(level, 3u)) / (sky ? 2u : 1u);
		const UINT cellsPerGroup = 64 / std::min(64u, block * block * block);
		const UINT coarseWidth = width / block;
		const UINT coarseHeight = height / block;
		const UINT strips = sky ? 3 : 5;
		BindInput(Slots::kRootFieldSrv, root->srv.get());
		Dispatch(sky ? GatherSkyDetail : GatherSolarDetail, (coarseWidth + cellsPerGroup - 1) / cellsPerGroup,
			coarseWidth, coarseHeight, Slots::kRootOrDetailUav, detailMoments->uav.get());
		BindInput(Slots::kDetailMomentsSrv, detailMoments->srv.get());
		Dispatch(sky ? SmoothSkyDetail : SmoothSolarDetail, (strips * coarseWidth + 3) / 4, (coarseWidth + 3) / 4,
			(coarseHeight + 3) / 4, Slots::kRootOrDetailUav, smoothedDetail->uav.get());
		BindInput(Slots::kDetailMomentsSrv, smoothedDetail->srv.get());
	}

	auto context = globals::d3d::context;
	ID3D11UnorderedAccessView* outputs[] = { atlas.uav.get(), preserveDetail && level == 0 ? root->uav.get() : nullptr };
	context->CSSetUnorderedAccessViews(Slots::kSolvedUav, std::size(outputs), outputs, nullptr);
	Dispatch(sky ? PublishSky : Publish, width / 4, width / 4, height / 4, Slots::kParentUav, channel.parent->uav.get());
	ID3D11UnorderedAccessView* clear[std::size(outputs)]{};
	context->CSSetUnorderedAccessViews(Slots::kSolvedUav, std::size(clear), clear, nullptr);
	BindInput(Slots::kFlightSrv, nullptr);
	BindInput(Slots::kRootFieldSrv, nullptr);
	BindInput(Slots::kDetailMomentsSrv, nullptr);
}

void WeatherTransport::PublishSolarLevel(Field& field)
{
	constexpr UINT sweepGroups = (Width * Width + 2 * Width * Height + 63) / 64;
	BindInput(Slots::kMediumSrv, solarBuffers.medium->srv.get());
	BindInput(Slots::kParentSrv, level ? solarBuffers.parent->srv.get() : nullptr);
	BindInput(Slots::kPreviousSrv, solarBuffers.source[solarState.ping]->srv.get());
	DispatchSweepPair(solarBuffers.flight->uav.get(), Sweep, sweepGroups, SweepHorizontal, Width);
	PublishChannel(solarBuffers, *field.radiance, false);
}

void WeatherTransport::PublishSkyLevel(Field& field)
{
	constexpr UINT skySweepGroups = (SkyWidth * SkyWidth + 2 * SkyWidth * SkyHeight + 63) / 64;
	BindInput(Slots::kMediumSrv, skyBuffers.medium->srv.get());
	BindInput(Slots::kParentSrv, level ? skyBuffers.parent->srv.get() : nullptr);
	BindInput(Slots::kSkyBoundarySrv, skyBoundary->srv.get());
	BindInput(Slots::kPreviousSrv, skyBuffers.source[skyState.ping]->srv.get());
	DispatchSweepPair(skyBuffers.flight->uav.get(), SweepSky, skySweepGroups, SweepSkyHorizontal, (SkyWidth + 1) / 2);
	BindInput(Slots::kSkyBoundarySrv, nullptr);
	PublishChannel(skyBuffers, *field.sky, true);
}

void WeatherTransport::CommitField()
{
	if (levelStage == LevelStage::Finish && !reuseWater) {
		waterMedium = solveMedium;
		waterExtinction = solveExtinction;
		waterComplete = waterDensity && solveMedium.stable;
	}
	if (levelStage == LevelStage::Finish) {
		skyResponse.ClearPreview(solveSkyVersion);
		skyResponse.FinishCapture(*fields[buildingField].layout, *skyBoundary, solveMedium);
	}
	current = buildingField;
	solarState.publishedLevels = std::exchange(solarState.readyLevels, 0u);
	skyState.publishedLevels = std::exchange(skyState.readyLevels, 0u);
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
		if (pass != RelightWater && !programs[pass])
			return;
	EnsureResources();
	if (!viewConstants)
		return;

	auto context = globals::d3d::context;
	// Clear view SRV slots so previously bound fields cannot hazard against building UAVs.
	ID3D11ShaderResourceView* clearView[Slots::kViewSrvCount]{};
	context->CSSetShaderResources(Slots::kViewSrvBase, Slots::kViewSrvCount, clearView);

	const auto solveCB = solveConstants->CB();
	context->CSSetConstantBuffers(Slots::kSolveCb, 1, &solveCB);
	if (hasEmitter) {
		const float3 phaseKey{ phase.x, phase.w, albedo };
		if (narrowKey != phaseKey) {
			Dispatch(BuildNarrowPhase, 256, 11, 1, Slots::kSourceOrPhaseUav, narrowPhase->uav.get());
			narrowKey = phaseKey;
		}
	} else {
		solarState.Disable();
	}
	if (!hasSky) {
		skyState.Disable();
		skyResponse.Reset();
	}

	const float2 capKey{ phase.y, phase.z };
	if (capPhaseKey != capKey) {
		capPhaseLut = WeatherAngular::MakeCapPhaseLut(phase.y, phase.z);
		skyBroadMean = static_cast<float>(WeatherAngular::BroadMeanCosine(phase.y, phase.z));
		capPhaseKey = capKey;
	}
	if (solarState.blendFrames > 0)
		--solarState.blendFrames;
	if (skyState.blendFrames > 0)
		--skyState.blendFrames;
	if (solarState.rootBlendFrames > 0)
		--solarState.rootBlendFrames;
	if (skyState.rootBlendFrames > 0)
		--skyState.rootBlendFrames;

	const bool refreshNow = refresh.Observe(phase, albedo, direction, sunExtinction, viewExtinction, mediumCut);
	refreshPending |= refreshNow;
	if (hasSky && skyState.publishedLevels == Levels) {
		const CloudSkyResponse::Solver shaders{ programs[BuildSkyBoundary].get(), programs[SeedSky].get(), programs[SweepSky].get(),
			programs[SweepSkyHorizontal].get(), programs[ScatterSky].get(), programs[PublishSky].get(), publishSkyBasis.get() };
		skyResponse.Update(shaders, medium, capKey, refreshNow, *fields[current].sky, solveCB);
	}
	const auto buildIndex = [&] { return solarState.publishedLevels || skyState.publishedLevels ? 1 - current : current; };
	const bool addedChannel = (hasEmitter && !solarState.building) || (hasSky && !skyState.building);
	const bool solving = level > 0 || levelStage != LevelStage::Prepare;
	const bool restart = (refreshPending && !fastRoot) ||
	                     (solving && (addedChannel || buildingField != buildIndex()));
	const bool partialRoot = level == 0 && levelStage == LevelStage::PublishSky;
	if (restart && !partialRoot) {
		// Finish a visible fade before recycling either atlas. Further changes
		// coalesce at the next root instead of starving the preview in flight.
		if (solarState.blendFrames || skyState.blendFrames)
			return;
		if ((solarState.readyLevels || skyState.readyLevels) && !solarState.publishedLevels && !skyState.publishedLevels)
			CommitField();
		solarState.readyLevels = skyState.readyLevels = 0;
		level = 0;
		levelStage = LevelStage::Prepare;
		fastRoot = std::exchange(refreshPending, false);
		publishingPreview = previewPublished = false;
	}
	const bool root = level == 0;
	if (levelStage == LevelStage::Prepare) {
		buildingField = buildIndex();
		if (root) {
			solveMedium = medium;
			solveExtinction = (1.f - albedo * (1.f - phase.w)) * viewExtinction;
			reuseWater = fastRoot && hasEmitter && waterComplete && waterMedium.Matches(medium) && waterExtinction == solveExtinction;
			reuseSkyLayout = skyState.publishedLevels == Levels && skyResponse.Matches(medium, capKey);
		}
		PrepareLevel(phase, albedo, direction, sunExtinction, viewExtinction, hasEmitter, hasSky);
		if (root && hasSky && !reuseSkyLayout && publishSkyBasis)
			skyResponse.StartCapture(medium, capKey, solve.angular);
		if (root)
			solveSkyVersion = skyResponse.Version();
		levelStage = LevelStage::SampleWater;
		if (root)
			return;
	}
	if (!solveMedium.Matches(medium))
		solveMedium.stable = false;
	if (reuseWater && (!solveMedium.stable || (1.f - albedo * (1.f - phase.w)) * viewExtinction != solveExtinction)) {
		// The frozen grid and cached material belong to one solve. Restart if
		// the medium changes before all of its levels have been published.
		reuseWater = waterComplete = false;
		refreshPending = true;
		fastRoot = false;
		return;
	}

	BindInput(Slots::kGridSrv, buildLayout->srv.get());
	bool publishedLevel = false;
	switch (levelStage) {
	case LevelStage::Prepare:
		break;
	case LevelStage::SampleWater:
		SampleLevelWater();
		levelStage = LevelStage::BuildMedium;
		break;
	case LevelStage::BuildMedium:
		BuildMedium();
		levelStage = LevelStage::Iterate;
		break;
	case LevelStage::Iterate:
		{
			const UINT solarTarget = solarState.building ? (root ? RootIterations : SolarChildIterations) : 0u;
			const UINT skyTarget = skyState.building ? (root ? RootIterations : SkyChildIterations) : 0u;
			const UINT batch = IterationsPerFrame;
			if (solarIteration < solarTarget)
				StepSolarIterations(std::min(batch, solarTarget - solarIteration));
			const UINT skyDue = solarTarget > 0 ? skyTarget * solarIteration / solarTarget : skyTarget;
			if (skyIteration < skyDue)
				StepSkyIterations(std::min(batch, skyDue - skyIteration));
			const bool converged = solarIteration >= solarTarget && skyIteration >= skyTarget;
			publishingPreview = root && fastRoot && !previewPublished &&
			                    solarIteration >= std::min(solarTarget, RootPreviewIterations) &&
			                    skyIteration >= std::min(skyTarget, RootPreviewIterations);
			if (converged || publishingPreview)
				levelStage = LevelStage::PublishSolar;
			break;
		}
	case LevelStage::PublishSolar:
		if (root)
			context->CopyResource(fields[buildingField].layout->resource.get(), buildLayout->resource.get());
		if (solarState.building) {
			PublishSolarLevel(fields[buildingField]);
			solarState.Publish(level, fastRoot && !root ? RefreshDetailBlendFrames : BlendFrames);
			publishedLevel = !skyState.building;
			levelStage = LevelStage::PublishSky;
			break;
		}
		[[fallthrough]];
	case LevelStage::PublishSky:
		if (skyState.building) {
			PublishSkyLevel(fields[buildingField]);
			skyState.Publish(level, fastRoot && !root ? RefreshDetailBlendFrames : BlendFrames);
		}
		publishedLevel = true;
		break;
	case LevelStage::Finish:
		if (solarState.blendFrames == 0 && skyState.blendFrames == 0) {
			CommitField();
			level = 0;
			levelStage = LevelStage::Prepare;
			fastRoot = previewPublished = false;
		}
		break;
	}
	if (publishedLevel) {
		if (publishingPreview) {
			previewPublished = true;
			publishingPreview = false;
			levelStage = LevelStage::Iterate;
		} else {
			levelStage = ++level == Levels ? LevelStage::Finish : LevelStage::Prepare;
		}
	}

	ID3D11ShaderResourceView* nulls[3]{};
	context->CSSetShaderResources(Slots::kPreviousSrv, 3, nulls);
	BindInput(Slots::kSkyBoundarySrv, nullptr);
	context->CSSetShaderResources(Slots::kMediumSrv, 2, nulls);
}

void WeatherTransport::Bind() const
{
	ID3D11Buffer* view = nullptr;
	ID3D11ShaderResourceView* inputs[Slots::kViewSrvCount]{};
	if (viewConstants) {
		const bool useIncoming = solarState.readyLevels > 0 || skyState.readyLevels > 0;
		const auto blend = [useIncoming, this](const ChannelState& channel) {
			const UINT duration = fastRoot && channel.readyLevels > 1 ? RefreshDetailBlendFrames : BlendFrames;
			return useIncoming ? (channel.readyLevels ? ChannelState::Blend(channel.blendFrames, duration) : 0.f) : 1.f;
		};
		auto* skyPreview = skyResponse.Preview();
		const ViewCB data{
			useIncoming ? solarState.readyLevels : solarState.publishedLevels,
			useIncoming ? solarState.publishedLevels : 0u,
			blend(solarState),
			skyBroadMean,
			useIncoming ? skyState.readyLevels : skyState.publishedLevels,
			useIncoming ? skyState.publishedLevels : 0u,
			blend(skyState),
			1.f,
			capPhaseLut,
			{ ChannelState::Blend(solarState.rootBlendFrames), skyPreview ? 0.f : ChannelState::Blend(skyState.rootBlendFrames), fastRoot ? 1.f : 0.f, 0.f }
		};
		viewConstants->Update(data);
		view = viewConstants->CB();
		const auto& field = fields[useIncoming ? buildingField : current];
		const auto& previous = fields[current];
		inputs[0] = field.layout->srv.get();
		inputs[1] = field.radiance->srv.get();
		inputs[2] = previous.layout->srv.get();
		inputs[3] = previous.radiance->srv.get();
		inputs[4] = narrowPhase->srv.get();
		inputs[5] = field.sky->srv.get();
		inputs[6] = previous.sky->srv.get();
		if (skyPreview) {
			inputs[6] = skyPreview;
			if (!useIncoming)
				inputs[5] = skyPreview;
		}
	}
	globals::d3d::context->CSSetShaderResources(Slots::kViewSrvBase, Slots::kViewSrvCount, inputs);
	globals::d3d::context->CSSetConstantBuffers(Slots::kViewCb, 1, &view);
}
