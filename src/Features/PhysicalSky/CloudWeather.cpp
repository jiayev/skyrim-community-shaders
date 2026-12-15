#include "Features/PhysicalSky.h"

#include "CSEditor/SceneManager/SceneWidgetInterceptor.h"
#include "I18n/I18n.h"
#include "Menu.h"
#include "State.h"
#include "Util.h"

#include <DDSTextureLoader.h>
#include <DirectXTex.h>
#include <algorithm>
#include <cfloat>
#include <cmath>
#include <cstring>
#include <imgui_stdlib.h>
#include <numbers>
#include <numeric>
#include <span>
#include <utility>

#define I18N_KEY_PREFIX "feature.physical_sky."

std::string TextureManager::Key(const std::filesystem::path& path)
{
	if (path.empty())
		return {};
	const auto utf8 = path.lexically_normal().generic_u8string();
	std::string result(utf8.begin(), utf8.end());
	std::ranges::transform(result, result.begin(), [](unsigned char c) { return static_cast<char>(c >= 'A' && c <= 'Z' ? c + ('a' - 'A') : c); });
	return result;
}

void TextureManager::EnsureLoaded(const std::string& path)
{
	if (!path.empty() && !loadResults.contains(Key(std::filesystem::u8path(path))))
		LoadTexture(std::filesystem::u8path(path));
}

void TextureManager::Reload()
{
	std::vector<std::string> paths;
	for (const auto& [path, result] : loadResults)
		paths.push_back(path);
	for (const auto& path : paths)
		LoadTexture(std::filesystem::u8path(path));
}

bool TextureManager::LoadTexture(std::filesystem::path path)
{
	if (path.empty())
		return false;
	const auto key = Key(path);
	winrt::com_ptr<ID3D11ShaderResourceView> loaded;
	HRESULT result = DirectX::CreateDDSTextureFromFile(globals::d3d::device, globals::d3d::context,
		path.wstring().c_str(), nullptr, loaded.put());
	registrations.erase(key);
	if (SUCCEEDED(result) && key.ends_with("/weather.dds")) {
		std::ifstream input(path.parent_path() / "Weather.json");
		if (input) {
			bool columns = false;
			try {
				const auto registration = json::parse(input);
				const auto encoding = registration.value("encoding", std::string{});
				const bool convectiveDepth = encoding == "column-v2";
				columns = encoding == "column-v1" || convectiveDepth;
				if (columns) {
					D3D11_SHADER_RESOURCE_VIEW_DESC desc{};
					loaded->GetDesc(&desc);
					if (desc.ViewDimension != D3D11_SRV_DIMENSION_TEXTURE2D || desc.Format != DXGI_FORMAT_R16G16B16A16_FLOAT)
						result = E_INVALIDARG;
				}
				const auto span = registration.value("spanMeters", std::array<float, 2>{});
				const auto origin = columns || registration.value("worldProfile", false) ? registration.value("originMeters", std::array<float, 2>{}) : std::array<float, 2>{};
				const bool validSpan = std::ranges::all_of(span, [](float axis) { return axis >= 1.f && axis <= 4.e7f; });
				const uint32_t resolution = registration.value(columns ? "columnResolution" : "profileResolution", 512u);
				if (SUCCEEDED(result) && validSpan && std::isfinite(origin[0]) && std::isfinite(origin[1])) {
					registrations[key] = { { span[0], span[1] }, columns || registration.value("ordinaryAddress", "repeat") == "finite", columns, { origin[0], origin[1] }, convectiveDepth,
						(resolution == 1024u || resolution == 1536u) ? resolution : 512u };
					auto& source = registrations[key];
					source.worldProfile = !columns && registration.value("worldProfile", false);
					if (source.worldProfile)
						source.viewKm = std::clamp(registration.value("regionalViewKm", 0.f), 0.f, 64.f);
				} else if (columns)
					result = E_INVALIDARG;
			} catch (const json::exception& e) {
				if (columns)
					result = E_INVALIDARG;
				logger::warn("Invalid weather map registration {}: {}", key, e.what());
			}
		}
	} else if (SUCCEEDED(result) && key.ends_with("/midweather.dds")) {
		std::ifstream input(path.parent_path() / "MidWeather.json");
		if (input) {
			try {
				const auto registration = json::parse(input);
				const auto encoding = registration.value("encoding", std::string{});
				const bool separateVirgaDepth = encoding == "mid-column-v2";
				const bool midColumns = encoding == "mid-column-v1" || separateVirgaDepth;
				if (midColumns) {
					D3D11_SHADER_RESOURCE_VIEW_DESC desc{};
					loaded->GetDesc(&desc);
					if (desc.ViewDimension != D3D11_SRV_DIMENSION_TEXTURE2D || desc.Format != DXGI_FORMAT_R16G16B16A16_FLOAT)
						result = E_INVALIDARG;
				}
				const auto span = registration.value("spanMeters", std::array<float, 2>{ 48000.f, 48000.f });
				const auto origin = registration.value("originMeters", std::array<float, 2>{});
				const bool validSpan = std::ranges::all_of(span, [](float axis) { return axis >= 1.f && axis <= 4.e7f; });
				const bool finite = registration.value("address", "repeat") == "finite";
				std::string matPath;
				std::string virgaPath;
				if (const auto matFile = registration.value("materialMap", std::string{}); !matFile.empty())
					matPath = Util::PathHelpers::ToUtf8(path.parent_path() / std::filesystem::u8path(matFile));
				if (separateVirgaDepth) {
					const auto virgaFile = registration.value("virgaDepthMap", std::string{ "MidWeatherVirga.dds" });
					virgaPath = Util::PathHelpers::ToUtf8(path.parent_path() / std::filesystem::u8path(virgaFile));
				}
				if (SUCCEEDED(result) && validSpan && std::isfinite(origin[0]) && std::isfinite(origin[1])) {
					registrations[key] = { { span[0], span[1] }, finite, false, { origin[0], origin[1] }, false, 512u, midColumns, std::move(matPath), std::move(virgaPath) };
				} else if (midColumns) {
					result = E_INVALIDARG;
				}
			} catch (const json::exception& e) {
				result = E_INVALIDARG;
				logger::warn("Invalid middle weather map registration {}: {}", key, e.what());
			}
		}
	}
	loadResults[key] = result;
	if (FAILED(result)) {
		texList.erase(key);
		logger::warn("Cloud texture load failed: {} (0x{:08X})", key, static_cast<uint32_t>(result));
	} else {
		texList[key] = std::move(loaded);
	}
	++revision;
	return SUCCEEDED(result);
}

void TextureManager::DrawUI()
{
	ImGui::InputText(T(TKEY("path"), "Path"), &uiPath, 0);
	if (Util::Button(T(TKEY("load"), "Load"))) {
		LoadTexture(std::filesystem::u8path(uiPath));
	}
	ImGui::SameLine();
	if (Util::Button(T(TKEY("remove"), "Remove"))) {
		loadResults[Key(std::filesystem::u8path(uiPath))] = S_FALSE;
		if (texList.erase(Key(std::filesystem::u8path(uiPath))))
			++revision;
	}

	if (ImGui::BeginListBox(T(TKEY("loaded_textures"), "Loaded Textures"))) {
		for (const auto& path : ListPaths()) {
			if (ImGui::Selectable(path.c_str(), uiPath == path))
				uiPath = path;
		}
		ImGui::EndListBox();
	}
	for (const auto& [path, result] : loadResults) {
		if (FAILED(result)) {
			ImGui::TextColored({ 1, 0.6f, 0.2f, 1 }, "%s: %s (0x%08X)",
				T(TKEY("texture_load_failed"), "Texture load failed; reload after correcting the file"), path.c_str(), static_cast<unsigned>(result));
		}
	}
}

namespace nlohmann
{
	void to_json(json& j, const TextureManager& v)
	{
		std::vector<std::string> tex_list;
		std::ranges::transform(v.texList, std::back_inserter(tex_list), [](auto kvpair) { return kvpair.first; });
		j = tex_list;
	}

	void from_json(const json& j, TextureManager& v)
	{
		if (j.empty())
			return;
		std::vector<std::string> tex_list = j;
		for (auto& tex : tex_list)
			if (!v.LoadTexture(std::filesystem::u8path(tex)))
				logger::warn("Loading texture manager from config: Texture {} missing.", tex);
	}
}

namespace
{
	constexpr auto kWeatherMapDirectory = "Data/Textures/PhysicalSky/WeatherMaps";

	std::vector<std::filesystem::path> ScanPaintedWeatherFile(const char* filename)
	{
		std::vector<std::filesystem::path> maps;
		std::error_code ec;
		for (std::filesystem::directory_iterator it(kWeatherMapDirectory, ec), end; !ec && it != end; it.increment(ec)) {
			const auto file = it->path() / filename;
			DirectX::TexMetadata metadata{};
			if (SUCCEEDED(DirectX::GetMetadataFromDDSFile(file.c_str(), DirectX::DDS_FLAGS_NONE, metadata)) &&
				metadata.dimension == DirectX::TEX_DIMENSION_TEXTURE2D && metadata.arraySize == 1 && !metadata.IsCubemap() &&
				CloudWeatherManager::IsLinearFormat(metadata.format, 4))
				maps.push_back(file);
		}
		std::ranges::sort(maps);
		return maps;
	}

	std::vector<std::filesystem::path> ScanPaintedWeather()
	{
		return ScanPaintedWeatherFile("Weather.dds");
	}

	std::vector<std::filesystem::path> ScanPaintedMidWeather()
	{
		return ScanPaintedWeatherFile("MidWeather.dds");
	}

	eastl::unique_ptr<Texture2D> CreateWeatherTexture(uint32_t dimension, DXGI_FORMAT format, const char* name, bool mips = false, uint32_t height = 0)
	{
		D3D11_TEXTURE2D_DESC desc{
			.Width = dimension,
			.Height = height ? height : dimension,
			.MipLevels = mips ? 0u : 1u,
			.ArraySize = 1,
			.Format = format,
			.SampleDesc = { .Count = 1 },
			.Usage = D3D11_USAGE_DEFAULT,
			.BindFlags = D3D11_BIND_SHADER_RESOURCE | D3D11_BIND_UNORDERED_ACCESS | (mips ? D3D11_BIND_RENDER_TARGET : 0u),
			.MiscFlags = mips ? D3D11_RESOURCE_MISC_GENERATE_MIPS : 0u
		};
		auto texture = eastl::make_unique<Texture2D>(desc, name);
		texture->CreateSRV({ .Format = format, .ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D, .Texture2D = { .MostDetailedMip = 0, .MipLevels = mips ? UINT(-1) : 1u } });
		texture->CreateUAV({ .Format = format, .ViewDimension = D3D11_UAV_DIMENSION_TEXTURE2D, .Texture2D = { .MipSlice = 0 } });
		return texture;
	}

	winrt::com_ptr<ID3D11SamplerState> CreateLinearSampler(D3D11_TEXTURE_ADDRESS_MODE address, const char* name)
	{
		D3D11_SAMPLER_DESC desc{
			.Filter = D3D11_FILTER_MIN_MAG_MIP_LINEAR,
			.AddressU = address,
			.AddressV = address,
			.AddressW = address,
			.ComparisonFunc = D3D11_COMPARISON_NEVER,
			.MinLOD = 0.f,
			.MaxLOD = D3D11_FLOAT32_MAX
		};
		winrt::com_ptr<ID3D11SamplerState> state;
		DX::ThrowIfFailed(globals::d3d::device->CreateSamplerState(&desc, state.put()));
		if (name)
			Util::SetResourceName(state.get(), name);
		return state;
	}

	std::pair<uint32_t, uint32_t> GetSrvDimensions2D(ID3D11ShaderResourceView* srv)
	{
		D3D11_SHADER_RESOURCE_VIEW_DESC view{};
		srv->GetDesc(&view);
		winrt::com_ptr<ID3D11Resource> resource;
		srv->GetResource(resource.put());
		D3D11_TEXTURE2D_DESC desc{};
		resource.as<ID3D11Texture2D>()->GetDesc(&desc);
		return { std::max(desc.Width >> view.Texture2D.MostDetailedMip, 1u),
			std::max(desc.Height >> view.Texture2D.MostDetailedMip, 1u) };
	}

	struct ScopedCSSampler0
	{
		ID3D11DeviceContext* context;
		winrt::com_ptr<ID3D11SamplerState> previous;

		ScopedCSSampler0(ID3D11DeviceContext* a_context, ID3D11SamplerState* a_sampler) :
			context(a_context)
		{
			context->CSGetSamplers(0, 1, previous.put());
			context->CSSetSamplers(0, 1, &a_sampler);
		}

		~ScopedCSSampler0()
		{
			auto* saved = previous.get();
			context->CSSetSamplers(0, 1, &saved);
		}
	};

	template <class State, class GetTexturePath>
	std::vector<std::pair<State, float>> ExtractWeightedStates(const nlohmann::json& endpoints, TextureManager& textures, GetTexturePath&& getTexturePath)
	{
		std::vector<std::pair<State, float>> states;
		for (const auto& endpoint : endpoints) {
			try {
				const float weight = endpoint.at("weight").get<float>();
				if (!std::isfinite(weight) || weight <= 0.f)
					continue;
				auto state = endpoint.at("value").get<State>();
				textures.EnsureLoaded(getTexturePath(state));
				states.emplace_back(std::move(state), weight);
			} catch (const nlohmann::json::exception&) {
			}
		}
		return states;
	}

	float FiniteClamp(float value, float minimum, float maximum, float fallback)
	{
		return std::isfinite(value) ? std::clamp(value, minimum, maximum) : fallback;
	}

	void SanitizeRange(float4& range, bool limitOutput = true)
	{
		range.x = FiniteClamp(range.x, -16.f, 16.f, -1.f);
		range.y = FiniteClamp(range.y, -16.f, 16.f, 1.f);
		if (std::abs(range.y - range.x) < 1e-5f)
			range.y = range.x + 1e-5f;
		range.z = limitOutput ? FiniteClamp(range.z, -16.f, 16.f, 0.f) : (std::isfinite(range.z) ? range.z : 0.f);
		range.w = limitOutput ? FiniteClamp(range.w, -16.f, 16.f, 1.f) : (std::isfinite(range.w) ? range.w : 1.f);
	}

	void SanitizeCirrusNoiseLayers(std::span<CirrusNoiseLayer> layers, bool limitOutput)
	{
		for (auto& layer : layers) {
			layer.noise = std::min(layer.noise, 4u);
			layer.frequency = FiniteClamp(layer.frequency, 0.f, 64.f, 1.f);
			layer.offset.x = FiniteClamp(layer.offset.x, -10000.f, 10000.f, 0.f);
			layer.offset.y = FiniteClamp(layer.offset.y, -10000.f, 10000.f, 0.f);
			SanitizeRange(layer.range, limitOutput);
		}
	}

	RegionalWeatherParameters MakeRegionalWeather(const RegionalWeatherSettings& settings, float2 windDelta = {})
	{
		const float strength = FiniteClamp(settings.strength, 0.f, 1.f, 0.f);
		if (strength == 0.f)
			return {};
		const float radians = FiniteClamp(settings.directionDegrees, -180.f, 180.f, 20.f) * std::numbers::pi_v<float> / 180.f;
		// Sub-texel motion of a hundred-kilometre front need not invalidate both
		// middle maps every frame. Maximum registration error is 8 m per axis.
		return { .strength = strength, .fronts = FiniteClamp(settings.frontality, 0.f, 1.f, .85f), .normal = { std::cos(radians), std::sin(radians) }, .inverseScale = .001f / FiniteClamp(settings.scaleKm, 60.f, 320.f, 120.f), .displacement = 1000.f * FiniteClamp(settings.offsetKm, -1000.f, 1000.f, 0.f), .windDelta = { std::round(windDelta.x / 16.f) * 16.f, std::round(windDelta.y / 16.f) * 16.f }, .seed = settings.seed };
	}

	std::array<uint32_t, 4> MakeLatticeField(const std::array<int, 2>& cells, uint32_t seed)
	{
		return { static_cast<uint32_t>(std::clamp(cells[0], 1, 64)),
			static_cast<uint32_t>(std::clamp(cells[1], 1, 64)), seed, 0u };
	}

	std::array<uint32_t, 4> MakeBaseLatticeField(const CloudWeatherLayout& layout, float2 span)
	{
		auto cells = MakeLatticeField(layout.baseCells, layout.baseSeed);
		// The ragged bands are sampled analytically. A 64 km window still
		// resolves a 400 m band on the 512-texel map.
		const float limit = layout.fragmentShear > 0.f ? CloudWeatherManager::kMapSize * .5f : 64.f;
		for (size_t axis = 0; axis < 2; ++axis) {
			const float spacing = layout.cellSpacingMeters[axis];
			if (spacing > 0.f && std::isfinite(spacing))
				cells[axis] = static_cast<uint32_t>(std::round(std::clamp((axis ? span.y : span.x) / spacing, 1.f, limit)));
		}
		return cells;
	}
}

void CloudWeatherManager::SetupResources()
{
	generatorCb = eastl::make_unique<ConstantBuffer>(ConstantBufferDesc<GenerationParameters>(), "PhysicalSky::CloudWeatherConstants");
	bodyCb = eastl::make_unique<ConstantBuffer>(ConstantBufferDesc<BodyParameters>(), "PhysicalSky::CloudBodyConstants");
	noiseCb = eastl::make_unique<ConstantBuffer>(ConstantBufferDesc<WeatherNoiseParameters>());
	for (auto& map : maps)
		map = CreateWeatherTexture(kMapSize, DXGI_FORMAT_R16G16B16A16_FLOAT, "PhysicalSky::CloudWeather");
	stormParents = CreateWeatherTexture(128, DXGI_FORMAT_R32G32B32A32_FLOAT, "PhysicalSky::StormParents", false, 64);
	sampler = CreateLinearSampler(D3D11_TEXTURE_ADDRESS_WRAP, "PhysicalSky::CloudWeatherSampler");
	bodyBorderSampler = CreateLinearSampler(D3D11_TEXTURE_ADDRESS_BORDER, "PhysicalSky::CloudSourceBorderSampler");
	bodyValid = false;
}

CloudWeatherSettings::CloudWeatherSettings()
{
	CloudWeatherLayout initial;
	initial.cellSpacingMeters = { 3200.f, 2800.f };
	initial.noiseWavelengthMeters = { 16000.f, 2800.f, 850.f };
	initial.noiseTypes = { 1, 0, 2 };
	layout.states.push_back({ { "value", initial }, { "weight", 1.f } });
}

void CloudWeatherManager::CompileShaders(Util::AsyncShaderSet& a_shaders)
{
	generatedValid = false;
	convectionValid = false;
	lastConvectionTime = -1.0;
	convectionEndpoints.clear();
	failedConvectionWidth = 0;
	bodyValid = false;
	columnViewFilterValid = false;
	failedColumnFilterWidth = 0;
	for (auto& field : sharedNoise)
		field.valid = false;
	layoutNoise.clear();
	noiseInputs.fill(nullptr);
	for (auto& resource : noiseInputResources)
		resource = nullptr;
	a_shaders.Add(generatorProgram, L"Data\\Shaders\\PhysicalSky\\CloudWeatherGenerate.cs.hlsl");
	a_shaders.Add(stormParentProgram, L"Data\\Shaders\\PhysicalSky\\CloudWeatherGenerate.cs.hlsl", {}, "chooseStormParent");
	a_shaders.Add(regionalParentProgram, L"Data\\Shaders\\PhysicalSky\\CloudWeatherGenerate.cs.hlsl", {}, "chooseRegionalStormParent");
	a_shaders.Add(sourceProgram, L"Data\\Shaders\\PhysicalSky\\CloudConvection.cs.hlsl", {}, "findStormSources");
	a_shaders.Add(convectionProgram, L"Data\\Shaders\\PhysicalSky\\CloudConvection.cs.hlsl", {}, "growStorm");
	a_shaders.Add(resolveConvectionProgram, L"Data\\Shaders\\PhysicalSky\\CloudConvection.cs.hlsl", {}, "resolveStorm");
	a_shaders.Add(publishConvectionProgram, L"Data\\Shaders\\PhysicalSky\\CloudConvection.cs.hlsl", {}, "publishStorm");
	a_shaders.Add(columnProgram, L"Data\\Shaders\\PhysicalSky\\CloudWeatherGenerate.cs.hlsl", {}, "accumulateColumnWeather");
	a_shaders.Add(columnFilterProgram, L"Data\\Shaders\\PhysicalSky\\CloudWeatherGenerate.cs.hlsl", {}, "filterColumnWeather");
	a_shaders.Add(bodyProgram, L"Data\\Shaders\\PhysicalSky\\CloudBodyGenerate.cs.hlsl", {}, "buildCloudBody");
	eddyNoise = nullptr;
	eddyAllocationFailed = false;
	stagingFailed = false;
	columnStagingFailed = false;
	a_shaders.Add(eddyProgram, L"Data\\Shaders\\PhysicalSky\\CloudBodyGenerate.cs.hlsl", {}, "buildCumulusEddies");
	a_shaders.Add(cachedBodyProgram, L"Data\\Shaders\\PhysicalSky\\CloudBodyGenerate.cs.hlsl", { { "CLOUD_EDDY_LUT", "" } }, "buildCloudBody");
	a_shaders.Add(crownProgram, L"Data\\Shaders\\PhysicalSky\\CloudBodyGenerate.cs.hlsl", {}, "growCumulus");
	a_shaders.Add(frontProgram, L"Data\\Shaders\\PhysicalSky\\CloudBodyGenerate.cs.hlsl", {}, "locateCumulusFront");
	a_shaders.Add(feederProgram, L"Data\\Shaders\\PhysicalSky\\CloudBodyGenerate.cs.hlsl", {}, "measureCumulusFeeders");
	a_shaders.Add(advanceProgram, L"Data\\Shaders\\PhysicalSky\\CloudBodyGenerate.cs.hlsl", {}, "advanceCumulusFront");
	a_shaders.Add(packCrownProgram, L"Data\\Shaders\\PhysicalSky\\CloudBodyGenerate.cs.hlsl", {}, "packCumulusCrowns");
	a_shaders.Add(connectCrownProgram, L"Data\\Shaders\\PhysicalSky\\CloudBodyGenerate.cs.hlsl", {}, "connectCumulusCrowns");
	a_shaders.Add(noiseProgram, L"Data\\Shaders\\PhysicalSky\\WeatherNoise.cs.hlsl");
}

namespace
{
	/// One texture slot of the weather map: a combo over the loaded textures, plus a validity line.
	void DrawWeatherTextureChoice(TextureManager& textures, const char* a_label, std::string& a_path, uint32_t a_channels,
		const char* a_emptyLabel = nullptr)
	{
		if (!a_emptyLabel)
			a_emptyLabel = T(TKEY("ndf_none"), "None");
		if (ImGui::BeginCombo(a_label, a_path.empty() ? a_emptyLabel : a_path.c_str())) {
			if (ImGui::Selectable(a_emptyLabel, a_path.empty()))
				a_path.clear();
			for (const auto& choice : textures.ListPaths())
				if (ImGui::Selectable(choice.c_str(), a_path == choice))
					a_path = choice;
			ImGui::EndCombo();
		}
		if (!a_path.empty() && !CloudWeatherManager::IsLinearTexture(textures.Query(a_path), a_channels))
			Util::Text::WrappedWarning("%s", T(TKEY("ndf_incompatible_texture"), "Missing or incompatible texture; using generated input (local influences are skipped)."));
	}
}

void CloudWeatherManager::DrawNoise(CloudWeatherSettings& settings, TextureManager& textures)
{
	if (SceneWidgetInterceptor::IsArmed())
		return;
	for (uint32_t index = 0; index < 4; ++index) {
		ImGui::PushID(static_cast<int>(index));
		if (ImGui::TreeNode("Noise", T(TKEY("ndf_noise_input"), "Noise input %u"), index)) {  // i18n-ignore: ImGui ID
			auto& input = settings.noise[index];
			DrawWeatherTextureChoice(textures, T(TKEY("ndf_dds_override"), "DDS override"), input.texturePath, 1, T(TKEY("ndf_generated"), "Generated"));
			auto& noise = input.parameters;
			if (Util::Button(T(TKEY("ndf_reset_noise_parameters"), "Reset noise parameters")))
				noise = CloudWeatherSettings{}.noise[index].parameters;
			const char* noiseTypes[] = {
				T(TKEY("ndf_noise_alligator"), "Alligator"),
				T(TKEY("ndf_noise_perlin_fbm"), "Perlin fBm"),
				T(TKEY("ndf_noise_perlin_worley"), "Perlin-Worley")
			};
			int type = static_cast<int>(std::min(noise.type, 2u));
			if (ImGui::Combo(T(TKEY("ndf_noise_type"), "Noise type"), &type, noiseTypes, IM_ARRAYSIZE(noiseTypes)))
				noise.type = static_cast<uint32_t>(type);
			ImGui::InputScalar(T(TKEY("ndf_seed"), "Seed"), ImGuiDataType_U32, &noise.seed);
			const uint32_t one = 1, maxOctaves = 8, maxLacunarity = 4, maxRepetitions = 8;
			ImGui::SliderScalar(T(TKEY("ndf_tile_repetitions"), "Tile repetitions"), ImGuiDataType_U32, &noise.repetitions, &one, &maxRepetitions);
			const uint32_t maxFrequency = std::min(128u, kMapSize / (2u * std::clamp(noise.repetitions, 1u, maxRepetitions)));
			ImGui::SliderScalar(T(TKEY("ndf_base_frequency"), "Base frequency"), ImGuiDataType_U32, &noise.frequency, &one, &maxFrequency);
			ImGui::SliderScalar(T(TKEY("ndf_octaves"), "Octaves"), ImGuiDataType_U32, &noise.octaves, &one, &maxOctaves);
			ImGui::SliderScalar(T(TKEY("ndf_lacunarity"), "Lacunarity"), ImGuiDataType_U32, &noise.lacunarity, &one, &maxLacunarity);
			ImGui::SliderFloat(T(TKEY("ndf_persistence"), "Persistence"), &noise.persistence, 0.f, 1.f);
			ImGui::SliderFloat(T(TKEY("ndf_contrast"), "Contrast"), &noise.contrast, 0.1f, 8.f);
			ImGui::SliderFloat(T(TKEY("ndf_response_exponent"), "Response exponent"), &noise.responseExponent, 0.1f, 8.f);
			ImGui::SliderFloat(T(TKEY("ndf_bias"), "Bias"), &noise.bias, -1.f, 1.f);
			ImGui::TreePop();
		}
		ImGui::PopID();
	}
}

#undef I18N_KEY_PREFIX

void PhysicalSky::UpdateWeatherScene(bool settingsChanged)
{
	const auto* sky = globals::game::sky;
	const auto id = sky && sky->currentWeather ? sky->currentWeather->GetFormID() : 0u;
	const float progress = sky ? sky->currentWeatherPct : 0.f;
	const bool cut = id != weatherSceneId || std::abs(progress - weatherSceneProgress) > 0.1f;
	weatherSceneId = id;
	weatherSceneProgress = progress;
	const double now = volWind.stormTime;
	if (cut && weatherSceneValid && (shownWeather.low.region.strength > 0.f || settings.cloudWeather.region.strength > 0.f)) {
		weatherFadeSource = shownWeather;
		weatherFadeStart = now;
	}
	if (weatherSceneValid && !settingsChanged && weatherFadeStart < 0.0)
		return;
	weatherSceneValid = true;
	shownWeather = { settings.cloudWeather, settings.cloudLayer.middle, settings.cloudLayer.low };
	if (weatherFadeStart < 0.0)
		return;
	const float t = std::clamp(static_cast<float>((now - weatherFadeStart) / 5.0), 0.f, 1.f);
	if (t == 1.f) {
		weatherFadeStart = -1.0;
		return;
	}
	const float weight = t * t * (3.f - 2.f * t);
	const auto blend = [weight](float from, float& to) { to = std::lerp(from, to, weight); };
	const auto blendStates = [weight](const SceneBlend& from, SceneBlend& to) {
		if (from.states != to.states)
			to = SceneBlend::Interpolate(from, to, weight).get<SceneBlend>();
	};
	const auto& from = weatherFadeSource;
	auto& [low, middle, layer] = shownWeather;
	blend(from.low.coverage, low.coverage);
	blend(from.low.cloudType, low.cloudType);
	blend(from.low.typeVariation, low.typeVariation);
	blend(from.low.convection, low.convection);
	blendStates(from.low.layout, low.layout);
	blend(from.low.region.strength, low.region.strength);
	blend(from.low.region.frontality, low.region.frontality);
	blend(from.low.region.scaleKm, low.region.scaleKm);
	blend(from.low.region.offsetKm, low.region.offsetKm);
	const float startAngle = from.low.region.directionDegrees;
	low.region.directionDegrees = std::remainder(startAngle + weight * std::remainder(low.region.directionDegrees - startAngle, 360.f), 360.f);
	blend(from.middle.coverage, middle.coverage);
	blend(from.middle.cloudForm, middle.cloudForm);
	blend(from.middle.thicknessScale, middle.thicknessScale);
	blend(from.middle.altitude, middle.altitude);
	middle.densityScale = std::lerp(from.middle.enabled ? from.middle.densityScale : 0.f, middle.enabled ? middle.densityScale : 0.f, weight);
	middle.enabled |= from.middle.enabled;
	blendStates(from.middle.weather, middle.weather);
	blend(from.layer.weatherSize.x, layer.weatherSize.x);
	blend(from.layer.weatherSize.y, layer.weatherSize.y);
	blend(from.layer.baseAltitude, layer.baseAltitude);
	blend(from.layer.stormBaseAltitude, layer.stormBaseAltitude);
	blend(from.layer.stratusExtinction, layer.stratusExtinction);
	blend(from.layer.cumulusExtinction, layer.cumulusExtinction);
	blend(from.layer.stormExtinction, layer.stormExtinction);
	blend(from.layer.baseFadeMeters, layer.baseFadeMeters);
	blend(from.layer.baseHeightVariation, layer.baseHeightVariation);
	blend(from.layer.nvdfDetail, layer.nvdfDetail);
}

bool CloudWeatherManager::UpdateNoise(NoiseField& field, const WeatherNoiseParameters& parameters)
{
	auto data = parameters;
	data.type = std::min(data.type, 2u);
	data.repetitions = std::clamp(data.repetitions, 1u, 8u);
	const uint32_t maxFrequency = std::min(128u, kMapSize / (2u * data.repetitions));
	data.frequency = std::clamp(data.frequency, 1u, maxFrequency);
	data.frequencyY = std::min(data.frequencyY, maxFrequency);
	data.octaves = std::clamp(data.octaves, 1u, 8u);
	data.lacunarity = std::clamp(data.lacunarity, 1u, 4u);
	data.persistence = FiniteClamp(data.persistence, 0.f, 1.f, 0.5f);
	data.contrast = FiniteClamp(data.contrast, 0.1f, 8.f, 1.f);
	data.bias = FiniteClamp(data.bias, -1.f, 1.f, 0.f);
	data.responseExponent = FiniteClamp(data.responseExponent, 0.1f, 8.f, 1.f);
	data.padding = 0.f;
	if (field.valid && std::memcmp(&field.parameters, &data, sizeof(data)) == 0)
		return false;
	if (!field.texture)
		field.texture = CreateWeatherTexture(kMapSize, DXGI_FORMAT_R16_FLOAT, "PhysicalSky::WeatherNoise", true);

	auto* context = globals::d3d::context;
	noiseCb->Update(data);
	auto* cb = noiseCb->CB();
	auto* uav = field.texture->uav.get();
	context->CSSetConstantBuffers(1, 1, &cb);
	context->CSSetUnorderedAccessViews(0, 1, &uav, nullptr);
	context->CSSetShader(noiseProgram.get(), nullptr, 0);
	context->Dispatch((kMapSize + 7u) >> 3, (kMapSize + 7u) >> 3, 1);
	uav = nullptr;
	cb = nullptr;
	context->CSSetUnorderedAccessViews(0, 1, &uav, nullptr);
	context->CSSetConstantBuffers(1, 1, &cb);
	context->CSSetShader(nullptr, nullptr, 0);
	context->GenerateMips(field.texture->srv.get());
	field.parameters = data;
	field.valid = true;
	return true;
}

void CloudWeatherManager::UpdateSharedNoiseInputs(const CloudWeatherSettings& settings, TextureManager& textures)
{
	std::array<ID3D11ShaderResourceView*, 4> sources{};
	for (const auto& input : settings.noise)
		textures.EnsureLoaded(input.texturePath);
	for (uint32_t i = 0; i < 4; ++i) {
		const auto& input = settings.noise[i];
		if (auto* inputTexture = textures.Query(input.texturePath); IsLinearTexture(inputTexture, 1)) {
			sources[i] = inputTexture;
			continue;
		}
		if (UpdateNoise(sharedNoise[i], input.parameters)) {
			++weatherNoiseRevision;
			if (i == 2u)
				++noiseRevision;
		}
		sources[i] = sharedNoise[i].texture->srv.get();
	}

	if (noiseInputs[2] != sources[2])
		++noiseRevision;
	if (sources != noiseInputs) {
		++weatherNoiseRevision;
		noiseInputs = sources;
		for (size_t i = 0; i < noiseInputs.size(); ++i)
			noiseInputResources[i].copy_from(noiseInputs[i]);
	}
}

static constexpr uint32_t CumulusBodyWidth(uint32_t columnWidth)
{
	return std::clamp(columnWidth / 2u, 32u, 256u);
}

CloudWeatherManager::RollingColumnWindow CloudWeatherManager::ComputeRollingColumnWindow(float2 configuredSpan, float2 airPosition, float traceRangeKm)
{
	// The column cache covers the traced disk plus a feeder halo. A shift of
	// whole source mip footprints preserves their world-space alignment.
	const float diameter = 2000.f * FiniteClamp(traceRangeKm, 1.f, 64.f, 10.f);
	const float minimumSpan = (diameter + 8192.f) / (1.f - 64.f / kMapSize);
	const float2 requiredSpan{ std::max(configuredSpan.x, minimumSpan), std::max(configuredSpan.y, minimumSpan) };
	const auto tiers = std::clamp(static_cast<uint32_t>(std::ceil(std::max(requiredSpan.x, requiredSpan.y) / 45056.f)), 1u, 3u);
	const uint32_t rollingWidth = kMapSize * tiers;
	// Integer metre texels keep the rebased world positions identical at
	// overlapping samples, including across negative cell coordinates.
	const float2 rollingSpan{ std::ceil(requiredSpan.x / rollingWidth) * rollingWidth,
		std::ceil(requiredSpan.y / rollingWidth) * rollingWidth };
	const auto feederTexels = static_cast<uint32_t>(std::ceil(2200.f * rollingWidth / std::min(rollingSpan.x, rollingSpan.y)));
	// A three-tier window has six inlet texels per body voxel. Preserve both
	// the feeder mip lattice and the coarser transported material on a scroll.
	const uint32_t bodyStride = rollingWidth / CumulusBodyWidth(rollingWidth);
	const uint32_t scrollTexels = std::lcm(std::max(8u, std::bit_ceil(feederTexels)), bodyStride);
	const float2 tileSize = rollingSpan * (static_cast<float>(scrollTexels) / rollingWidth);
	const float2 cameraOrigin{ std::round(airPosition.x / tileSize.x) * tileSize.x, std::round(airPosition.y / tileSize.y) * tileSize.y };
	return { rollingSpan, cameraOrigin, rollingWidth };
}

void CloudWeatherManager::UpdateLayoutNoiseInputs(const CloudWeatherSettings& settings, TextureManager& textures,
	const std::vector<std::pair<CloudWeatherLayout, float>>& layouts, float2 span, float4 weather,
	std::vector<std::array<ID3D11ShaderResourceView*, kWeatherNoiseFields>>& outSources)
{
	layoutNoise.resize(layouts.size());
	outSources.assign(layouts.size(), {});
	constexpr std::array<size_t, kWeatherNoiseFields> sharedInputs{ 0, 1, 3, 2 };
	constexpr uint32_t deckNoiseCells = 8u;  // Mirrors DeckNoiseCells in CloudWeatherGenerate.cs.hlsl.
	// NDF Alligator response. Its four bands have relative weights 1, 1/2, 1/4 and 1/8.
	constexpr WeatherNoiseParameters ndfAlligator{ .type = 0u, .frequency = 4u };
	for (size_t i = 0; i < layouts.size(); ++i) {
		const auto& layout = layouts[i].first;
		if (layout.paintedWeight >= 1.f && IsLinearTexture(textures.Query(layout.paintedMap), 4))
			continue;
		const auto base = MakeBaseLatticeField(layout, span);
		const auto storm = MakeLatticeField(layout.stormCells, layout.stormSeed);
		if (layout.mixedColumns && weather.x > 0.f) {
			// Fit more distinct thermal cores into the tile while retaining
			// the NDF octave spacing and response.
			auto thermalNoise = ndfAlligator;
			thermalNoise.seed = base[2] ^ 0x90e1u;
			thermalNoise.frequency = 16u;
			auto& noise = layoutNoise[i][1];
			UpdateNoise(noise, thermalNoise);
			outSources[i][1] = noise.texture->srv.get();
		}
		for (size_t channel = 0; channel < kWeatherNoiseFields; ++channel) {
			const bool convective = channel == 3;
			if (layout.mixedColumns && (!convective || weather.w <= 0.f))
				continue;
			const auto& configuration = convective ? storm : base;
			const auto slot = sharedInputs[channel];
			const uint32_t referenceCells = convective ? 4u : 6u;
			const uint32_t referenceSeed = convective ? 15373u : 1763u;
			const auto& shared = sharedNoise[slot];
			const bool imported = !shared.valid || shared.texture->srv.get() != noiseInputs[slot];
			const bool deckField = layout.cellular > 0.f && channel < 2;
			const float wavelength = convective ? layout.stormNoiseWavelengthMeters : layout.noiseWavelengthMeters[channel];
			const int algorithm = convective ? layout.stormNoiseType : layout.noiseTypes[channel];
			if (imported || (!deckField && wavelength <= 0.f && algorithm < 0 && configuration[0] == referenceCells && configuration[1] == referenceCells && configuration[2] == referenceSeed)) {
				outSources[i][channel] = noiseInputs[slot];
				continue;
			}
			auto params = settings.noise[slot].parameters;
			const uint32_t frequency = std::clamp(params.frequency, 1u, 128u);
			params.frequency = std::max(1u, (frequency * configuration[0] + referenceCells / 2u) / referenceCells);
			params.frequencyY = std::max(1u, (frequency * configuration[1] + referenceCells / 2u) / referenceCells);
			if (channel == 2 && layout.cellular > 0.f && algorithm == 0) {
				params = ndfAlligator;
			} else if (deckField) {
				// Sample the bank and cell noise at separate world scales. The
				// texture stores a fixed number of features regardless of the view.
				params.frequency = params.frequencyY = deckNoiseCells;
				params.repetitions = 1u;
			} else if (wavelength > 0.f && std::isfinite(wavelength)) {
				const float tile = std::max(1.f, wavelength) * std::clamp(params.repetitions, 1u, 8u);
				params.frequency = static_cast<uint32_t>(std::round(std::clamp(span.x / tile, 1.f, 128.f)));
				params.frequencyY = static_cast<uint32_t>(std::round(std::clamp(span.y / tile, 1.f, 128.f)));
			}
			if (algorithm >= 0)
				params.type = static_cast<uint32_t>(std::min(algorithm, 2));
			params.seed ^= configuration[2] ^ referenceSeed;
			auto& noise = layoutNoise[i][channel];
			UpdateNoise(noise, params);
			outSources[i][channel] = noise.texture->srv.get();
		}
	}
}

void CloudWeatherManager::DispatchWeatherEndpoint(const CloudWeatherLayout& layout, float weight, float4 weather, float2 span,
	uint32_t columnWidth, bool rebuildProfiles, bool prepared, float2 flow, float shearSpeed, float2 lowWind, float continuousPhase, float fieldPhase, TextureManager& textures,
	const std::array<ID3D11ShaderResourceView*, kWeatherNoiseFields>& noiseSources,
	ID3D11ShaderResourceView*& previous, ID3D11ShaderResourceView*& previousColumns, uint32_t& target)
{
	auto* context = globals::d3d::context;
	ID3D11ShaderResourceView* nullSrvs[3 + kWeatherNoiseFields] = {};
	ID3D11UnorderedAccessView* nullUavs[2] = {};

	auto* painted = textures.Query(layout.paintedMap);
	const float paintedWeight = IsLinearTexture(painted, 4) ? FiniteClamp(layout.paintedWeight, 0.f, 1.f, 1.f) : 0.f;
	hasProceduralLayout |= paintedWeight < 1.f && (weather.x > 0.f || weather.w > 0.f);
	const CloudWeatherLayout defaults;
	std::array<float, 3> weights;
	for (size_t channel = 0; channel < weights.size(); ++channel)
		weights[channel] = FiniteClamp(layout.coverageWeights[channel], 0.f, 1.f, defaults.coverageWeights[channel]);
	if (weights[0] + weights[1] + weights[2] <= 0.f)
		weights = defaults.coverageWeights;
	auto base = MakeBaseLatticeField(layout, span);
	base[3] = std::min(layout.stratocumulusPattern, 2u);
	const auto registration = textures.registrations.find(TextureManager::Key(std::filesystem::u8path(layout.paintedMap)));
	const bool columnSource = paintedWeight > 0.f && registration != textures.registrations.end() && registration->second.columns;
	const bool generateColumns = layout.mixedColumns && paintedWeight < 1.f;
	// A painted endpoint or an organized tower can exceed the procedural
	// type interval. Keep the full transport shell throughout such blends.
	shallowProfilesOnly &= paintedWeight == 0.f && !generateColumns && layout.fragmentShear <= 0.f &&
	                       (layout.updraftOrganization <= 0.f || layout.towerGrowth <= 0.f);
	const bool paintedConvectiveDepth = columnSource && registration->second.convectiveDepth;
	const bool columnThermalNoise = generateColumns && noiseSources[1];
	const bool alligatorDeckNoise = layout.cellular > 0.f && layout.noiseTypes[2] == 0 && noiseSources[2] && noiseSources[2] != noiseInputs[3];
	const float sourceStrength = FiniteClamp(layout.peakCoverage, 0.f, 1.f, 1.f);
	const float inversionHeight = FiniteClamp(layout.inversionHeightMeters, 0.f, 5700.f, 0.f);
	hasConvectiveDepth |= paintedConvectiveDepth || (generateColumns && sourceStrength > 0.f && weather.x > 0.f);
	hasProceduralColumns |= generateColumns && weather.x > 0.f;
	columnsOnly &= (paintedWeight == 0.f || columnSource) && (paintedWeight == 1.f || (generateColumns && weather.w == 0.f));
	const float2 paintScale = registration == textures.registrations.end() ? float2{ 1.f, 1.f } :
	                                                                         float2{ span.x / registration->second.span.x, span.y / registration->second.span.y };
	const auto resolveCellSpacing = [&](size_t axis, float spanMeters, float fallback) {
		const float metres = layout.cellSpacingMeters[axis];
		return !layout.mixedColumns && !(metres > 0.f) ? spanMeters / base[axis] : FiniteClamp(metres, 400.f, 40000.f, fallback);
	};
	GenerationParameters data{
		.weather = weather,
		.shape = { FiniteClamp(layout.baseEdge, .01f, 1.f, .18f), FiniteClamp(layout.stormEdge, .01f, 1.f, .24f),
			FiniteClamp(layout.coreFraction, 0.f, 1.f, .35f), paintedWeight },
		.base = base,
		.storm = MakeLatticeField(layout.stormCells, layout.stormSeed),
		.phase = generateColumns && region.strength == 0.f ? continuousPhase : fieldPhase,
		.weight = weight,
		.fieldFlags = (previous ? 1u : 0u) | (columnSource ? 2u : 0u) | (generateColumns ? 4u : 0u) |
		              (paintedConvectiveDepth ? 8u : 0u) | (columnThermalNoise ? 16u : 0u) | (alligatorDeckNoise ? 32u : 0u),
		.shearSpeed = shearSpeed,
		.organization = { flow.x, flow.y, FiniteClamp(layout.cellular, 0.f, 1.f, 0.f), FiniteClamp(layout.stormOutflow, 0.f, 1.f, .65f) },
		.coverageMix = { weights[0], weights[1], weights[2], FiniteClamp(layout.secondaryCoverage, 0.f, 1.f, 0.f) },
		.updraftOrganization = FiniteClamp(layout.updraftOrganization, 0.f, 1.f, defaults.updraftOrganization),
		.regionalCoverageStrength = FiniteClamp(layout.regionalCoverageStrength, 0.f, 1.f, 0.f),
		.regionalCells = static_cast<uint32_t>(std::clamp(layout.regionalCells, 2, 8)),
		.generateStorm = weather.w > 0.f && weather.x > 0.f ? 1u : 0u,
		.spanMeters = span,
		.paintScale = paintScale,
		.stormWidth = FiniteClamp(layout.stormWidthMeters, 1000.f, 30000.f, 8000.f),
		.anvilLength = FiniteClamp(layout.anvilLengthMeters, 1000.f, 60000.f, 16000.f),
		.towerGrowth = FiniteClamp(layout.towerGrowth, 0.f, 1.f, 0.f),
		.crownDiameter = FiniteClamp(layout.crownDiameter, 500.f, 4000.f, 2000.f),
		.secondaryDiameter = FiniteClamp(layout.secondaryDiameter, 200.f, 2000.f, 900.f),
		.finitePaint = registration != textures.registrations.end() && registration->second.finiteOrdinary ? 1u : 0u,
		.coverageReduction = 1.f - sourceStrength,
		.fragmentShear = FiniteClamp(layout.fragmentShear, 0.f, 1.f, 0.f),
		.columnSpacing = { resolveCellSpacing(0, span.x, 3200.f), resolveCellSpacing(1, span.y, 2800.f) },
		.columnOrigin = columnOrigin,
		.paintOrigin = registration != textures.registrations.end() ? registration->second.origin : float2{},
		.inversionHeightMeters = inversionHeight,
		.cellularOpening = FiniteClamp(layout.cellularOpening, -1.f, 1.f, -1.f),
		.liftedLayerDepthMeters = FiniteClamp(layout.liftedLayerDepthMeters, 0.f, 5700.f, 0.f),
		.lowWind = lowWind,
		.region = region,
		.profileSpan = profileSpan,
		.profileOrigin = profileOrigin,
	};
	if (rebuildProfiles && generateConvection) {
		auto& endpoint = convectionEndpoints.emplace_back();
		endpoint.parameters = data;
		for (size_t i = 0; i < noiseSources.size(); ++i)
			endpoint.noise[i].copy_from(noiseSources[i]);
		// Only the ordinary background goes into the first profile pass.
		data.generateStorm = 0;
	}
	if (rebuildProfiles && !convectionOnlyProfiles) {
		generatorCb->Update(data);
		std::array<ID3D11ShaderResourceView*, 2 + kWeatherNoiseFields> inputs{ paintedWeight > 0.f ? painted : nullptr, previous };
		std::copy(noiseSources.begin(), noiseSources.end(), inputs.begin() + 2);
		ID3D11UnorderedAccessView* outputs[]{ maps[target]->uav.get() };
		context->CSSetShaderResources(0, static_cast<UINT>(inputs.size()), inputs.data());
		context->CSSetUnorderedAccessViews(0, ARRAYSIZE(outputs), outputs, nullptr);
		if (data.generateStorm && paintedWeight < 1.f) {
			auto* parentUav = stormParents->uav.get();
			context->CSSetUnorderedAccessViews(1, 1, &parentUav, nullptr);
			const auto activeCells = [&](float metres, uint32_t requested) {
				return std::min(requested, static_cast<uint32_t>(std::ceil(metres / data.stormWidth)));
			};
			if (region.strength < 1.f) {
				context->CSSetShader(stormParentProgram.get(), nullptr, 0);
				context->Dispatch(activeCells(span.x, data.storm[0]), activeCells(span.y, data.storm[1]), 1);
			}
			if (region.strength > 0.f) {
				context->CSSetShader(regionalParentProgram.get(), nullptr, 0);
				// One parent per absolute world cell, plus the contributing neighbours
				// outside the window. See RegionalStormSpacing in the generator.
				const float spacing = std::max({ 32000.f, 0.35f / region.inverseScale, 2.5f * data.stormWidth, 1.6f * data.anvilLength });
				context->Dispatch(static_cast<UINT>(std::ceil(profileSpan.x / spacing)) + 5u,
					static_cast<UINT>(std::ceil(profileSpan.y / spacing)) + 5u, 1);
			}
			context->CSSetUnorderedAccessViews(1, 1, nullUavs, nullptr);
			auto* parents = stormParents->srv.get();
			context->CSSetShaderResources(6, 1, &parents);
		}
		context->CSSetShader(generatorProgram.get(), nullptr, 0);
		context->Dispatch(profileWidth / 8u, profileWidth / 8u, 1);
		context->CSSetUnorderedAccessViews(0, ARRAYSIZE(nullUavs), nullUavs, nullptr);
		context->CSSetShaderResources(0, ARRAYSIZE(nullSrvs), nullSrvs);
		previous = maps[target]->srv.get();
		outputIndex = target;
		target ^= 1u;
	}

	if (columnSource || generateColumns) {
		data.spanMeters = columnSpan;
		data.phase = continuousPhase;
		if (columnSource)
			data.paintScale = { columnSpan.x / registration->second.span.x, columnSpan.y / registration->second.span.y };
		if (predictColumns) {
			columnRecipe = data;
			columnRecipeInputs[0].copy_from(painted);
			for (size_t i = 0; i < noiseSources.size(); ++i)
				columnRecipeInputs[i + 2].copy_from(noiseSources[i]);
		}
		if (prepared) {
			columnMaps[0].swap(columnMaps[1]);
			previousColumns = columnMaps[0]->srv.get();
			return;
		}
		generatorCb->Update(data);
		columnIndex = previousColumns ? columnIndex ^ 1u : 0u;
		auto& map = columnMaps[columnIndex];
		if (!map || map->desc.Width != columnWidth)
			map = CreateWeatherTexture(columnWidth, DXGI_FORMAT_R16G16B16A16_FLOAT, "PhysicalSky::CloudColumns", true);
		auto* columnOutput = columnMaps[columnIndex]->uav.get();
		std::array<ID3D11ShaderResourceView*, 2 + kWeatherNoiseFields> columnInputs{ painted, previousColumns };
		std::copy(noiseSources.begin(), noiseSources.end(), columnInputs.begin() + 2);
		context->CSSetShaderResources(0, static_cast<UINT>(columnInputs.size()), columnInputs.data());
		context->CSSetUnorderedAccessViews(0, 1, &columnOutput, nullptr);
		context->CSSetShader(columnProgram.get(), nullptr, 0);
		context->Dispatch(columnWidth / 8u, columnWidth / 8u, 1);
		context->CSSetUnorderedAccessViews(0, 1, nullUavs, nullptr);
		context->CSSetShaderResources(0, static_cast<UINT>(columnInputs.size()), nullSrvs);
		previousColumns = columnMaps[columnIndex]->srv.get();
	}
}

bool CloudWeatherManager::Update(const CloudWeatherSettings& settings, TextureManager& textures, double phase, float2 shear, float2 lowWind, float2 spanKm, float2 airPosition, float traceRangeKm)
{
	if (!Ready() || !generatorCb || !noiseCb || !sampler)
		return false;
	UpdateSharedNoiseInputs(settings, textures);

	spanKm = { FiniteClamp(spanKm.x, 4.f, 64.f, 24.f), FiniteClamp(spanKm.y, 4.f, 64.f, 24.f) };
	const float2 configuredSpan = spanKm * 1000.f;
	const auto nextRegion = MakeRegionalWeather(settings.region);
	const auto rolling = ComputeRollingColumnWindow(configuredSpan, airPosition, traceRangeKm);
	const float4 weather{
		FiniteClamp(settings.coverage, 0.f, 1.f, .58f),
		FiniteClamp(settings.cloudType, -1.f, 1.f, .24f),
		FiniteClamp(settings.typeVariation, 0.f, 1.f, .30f),
		FiniteClamp(settings.convection, 0.f, 1.f, 0.f)
	};
	// Only extend the view when a procedural regional storm is possible.
	const float nextViewKm = weather.w > 0.f ? std::lerp(traceRangeKm, std::max(traceRangeKm, 32.f), nextRegion.strength) : traceRangeKm;
	const auto profileWindow = [&](float paintedRange) {
		const float extent = std::max(paintedRange, nextRegion.strength > 0.f && weather.w > 0.f ? 32.f : 0.f);
		return extent > traceRangeKm ? ComputeRollingColumnWindow(configuredSpan, airPosition, extent) : rolling;
	};
	auto profile = profileWindow(paintedViewKm);
	const bool sameRegion = std::memcmp(&nextRegion, &region, sizeof(region)) == 0;
	// The slow local moisture changes update roughly three times a second at the default speed.
	const double phaseInCycle = std::fmod(phase * kFieldRate, 4096.0);
	const float continuousPhase = static_cast<float>(phaseInCycle);
	const auto fieldPhase = static_cast<float>(std::floor(phaseInCycle * kFieldTicks) / kFieldTicks);
	const bool convectionReady = sourceProgram && convectionProgram && resolveConvectionProgram && publishConvectionProgram;
	const bool sameInputs = generatedValid && (weather.w == 0.f || convectionReady == hadConvectionShaders) && generatedLayout == settings.layout.states &&
	                        (sameRegion || !generatedPaint.empty()) && textureRevision == textures.revision &&
	                        generatedNoiseRevision == weatherNoiseRevision && generatedSpanKm == spanKm && generatedShear == shear &&
	                        generatedLowWind == lowWind && weather == generatedWeather;
	const bool sameProfileWindow = !rollingProfiles || (profileOrigin == profile.origin && profileSpan == profile.span &&
														   (region.strength == 0.f || regionalViewKm == std::max(nextViewKm, paintedViewKm)));
	if (sameInputs && sameProfileWindow && (!rollingColumns || (rolling.origin == columnOrigin && rolling.span == columnSpan)) &&
		(!hasProceduralLayout || generatedPhase == fieldPhase))
		return false;

	auto layouts = ExtractWeightedStates<CloudWeatherLayout>(settings.layout.states, textures, [](const CloudWeatherLayout& l) -> const std::string& { return l.paintedMap; });
	if (layouts.empty())
		layouts.emplace_back(CloudWeatherLayout{}, 1.f);
	else {
		float totalWeight = 0.f;
		for (const auto& [layout, weight] : layouts)
			totalWeight += weight;
		for (auto& [layout, weight] : layouts)
			weight /= totalWeight;
	}

	// Editing a procedural recipe while a painting owns the entire map
	// must not trigger a dispatch or change temporal accumulation.
	json paintKey = json::array();
	for (const auto& [layout, weight] : layouts) {
		const auto path = TextureManager::Key(std::filesystem::u8path(layout.paintedMap));
		if (layout.paintedWeight < 1.f || !IsLinearTexture(textures.Query(path), 4)) {
			paintKey.clear();
			break;
		}
		paintKey.push_back({ path, weight });
	}
	if (generatedValid && sameProfileWindow && !paintKey.empty() && paintKey == generatedPaint && textureRevision == textures.revision &&
		spanKm.x == generatedSpanKm.x && spanKm.y == generatedSpanKm.y) {
		generatedLayout = settings.layout.states;
		generatedWeather = weather;
		generatedNoiseRevision = weatherNoiseRevision;
		return false;
	}
	generatedPaint = std::move(paintKey);
	const bool regional = nextRegion.strength > 0.f && generatedPaint.empty();
	bool rebuildProfiles = !regional || !sameInputs || !sameProfileWindow || generatedProfilePhase != fieldPhase;
	region = regional ? nextRegion : RegionalWeatherParameters{};

	// Resolve every endpoint into the same world-aligned window. A fully
	// painted endpoint uses the exact footprint recorded with its DDS.
	float2 span = configuredSpan;
	bool sharedPaintSpan = !generatedPaint.empty();
	float2 firstSpan{};
	float2 registeredOrigin{};
	uint32_t paintedWidth = kMapSize;
	bool commonOrigin = true;
	bool hasWorldProfile = false;
	bool hasProceduralDeck = false;
	bool hasOrdinaryBackground = false;
	bool hasPaint = false;
	paintedViewKm = 0.f;
	rollingColumns = false;
	finiteOrdinary = false;
	for (const auto& [layout, weight] : layouts) {
		const auto registration = textures.registrations.find(TextureManager::Key(std::filesystem::u8path(layout.paintedMap)));
		const bool validPaint = IsLinearTexture(textures.Query(layout.paintedMap), 4);
		hasPaint |= validPaint && FiniteClamp(layout.paintedWeight, 0.f, 1.f, 1.f) > 0.f;
		const bool procedural = layout.paintedWeight < 1.f || !validPaint;
		rollingColumns |= layout.mixedColumns && procedural;
		hasOrdinaryBackground |= (procedural && !layout.mixedColumns) ||
		                         (validPaint && layout.paintedWeight > 0.f && (registration == textures.registrations.end() || !registration->second.columns));
		// Mirrors the shallow and deep sheet branches of GenerateBackgroundWeather.
		const bool sheetType = std::abs(weather.y) < .060f || weather.y < -.15f;
		const bool stratiform = sheetType && layout.updraftOrganization <= 0.f && layout.fragmentShear <= 0.f;
		hasProceduralDeck |= procedural && !layout.mixedColumns && weather.x > 0.f && (layout.cellular > 0.f || stratiform);
		if (registration == textures.registrations.end()) {
			sharedPaintSpan = false;
			continue;
		}
		const auto& source = registration->second;
		if (layout.paintedWeight > 0.f && source.worldProfile) {
			hasWorldProfile = true;
			paintedViewKm = std::max(paintedViewKm, source.viewKm);
		}
		paintedWidth = std::max(paintedWidth, source.columnResolution);
		if (firstSpan.x == 0.f) {
			firstSpan = source.span;
			registeredOrigin = source.origin;
		}
		commonOrigin &= source.origin.x == registeredOrigin.x && source.origin.y == registeredOrigin.y;
		sharedPaintSpan &= source.span.x == firstSpan.x && source.span.y == firstSpan.y;
		finiteOrdinary |= layout.paintedWeight > 0.f && !source.columns && source.finiteOrdinary;
	}
	if (sharedPaintSpan)
		span = firstSpan;
	const bool sameWindow = rollingColumns && rolling.origin == columnOrigin && rolling.span == columnSpan;
	columnOrigin = rollingColumns ? rolling.origin : (sharedPaintSpan && commonOrigin ? registeredOrigin : float2{});
	columnSpan = rollingColumns ? rolling.span : span;
	const uint32_t columnWidth = rollingColumns ? rolling.width : paintedWidth;
	// Preserve the signed BA encoding throughout blends with authored weather.
	// A moving profile window lets old ice pass the finite source lattice.
	hadConvectionShaders = convectionReady;
	const bool useVolume = weather.w > 0.f && weather.x > 0.f && !hasPaint && convectionReady &&
	                       PrepareConvection(rolling.width == kMapSize && !regional ? 128u : 256u);
	rebuildProfiles |= generateConvection != useVolume;
	generateConvection = useVolume;
	convectionOnlyProfiles = useVolume && !hasOrdinaryBackground;
	if (generateConvection) {
		// The ordinary weather phase advances at 0.03 * development per
		// second. Express history in seconds at the default development.
		AdvanceConvectionWind(phase / .0075, shear);
	} else {
		lastConvectionTime = -1.0;
		convectionScratch.reset();
		convection.reset();
		convectionMask.reset();
		convectionSources.reset();
	}
	if (rebuildProfiles) {
		convectionDirty = generateConvection;
		convectionValid = false;
		convectionEndpoints.clear();
	}
	rollingProfiles = generateConvection || regional || hasProceduralDeck || (hasWorldProfile && !(sharedPaintSpan && commonOrigin));
	profile = profileWindow(paintedViewKm);
	profileOrigin = rollingProfiles ? profile.origin : (sharedPaintSpan && commonOrigin ? registeredOrigin : float2{});
	profileSpan = rollingProfiles ? profile.span : span;
	profileWidth = rollingProfiles ? profile.width : (sharedPaintSpan && !rollingColumns ? paintedWidth : kMapSize);
	// The projection alone contains at most 256x256 independent columns.
	// The ordinary cumulus material retains its full rolling resolution.
	if (convectionOnlyProfiles)
		profileWidth = kMapSize;
	regionalViewKm = std::max(regional ? nextViewKm : 0.f, paintedViewKm);
	// With a column-only background the profile's RG channels contain only
	// the low clouds feeding the finite storms in BA. Keep them together.
	finiteOrdinary |= rollingProfiles || (weather.w > 0.f && !hasOrdinaryBackground);
	for (auto& map : maps) {
		if (map->desc.Width != profileWidth)
			map = CreateWeatherTexture(profileWidth, DXGI_FORMAT_R16G16B16A16_FLOAT, "PhysicalSky::CloudWeather");
	}

	std::vector<std::array<ID3D11ShaderResourceView*, kWeatherNoiseFields>> layoutSources;
	UpdateLayoutNoiseInputs(settings, textures, layouts, span, weather, layoutSources);

	auto* context = globals::d3d::context;
	auto* cb = generatorCb->CB();
	{
		ScopedCSSampler0 scopedSampler(context, sampler.get());
		context->CSSetConstantBuffers(1, 1, &cb);
		globals::profiler->BeginPass("PhysicalSky::CloudWeather");
		ID3D11ShaderResourceView* previous = nullptr;
		ID3D11ShaderResourceView* previousColumns = nullptr;
		uint32_t target = 0;
		hasProceduralLayout = false;
		hasProceduralColumns = false;
		hasConvectiveDepth = false;
		columnsOnly = true;
		// ApplyWeatherTypeSpread is bounded by y +/- z. Leave room for
		// half precision rounding below WeatherDeckType (0.08).
		shallowProfilesOnly = weather.w == 0.f && std::abs(weather.y) + weather.z <= .079f;
		const float shearSpeed = std::hypot(shear.x, shear.y);
		const float2 flow = shear * (1.f / std::max(shearSpeed, 1.f));
		// The field tick selects the update frame, but the column generator
		// samples continuous time. Both must match, including any overshoot.
		const bool prepared = predictColumns && layouts.size() == 1 && sameInputs && sameWindow && sameProfileWindow &&
		                      preparedField == fieldPhase && columnRecipe.phase == continuousPhase &&
		                      columnMaps[1] && columnMaps[1]->desc.Width == columnWidth;
		preparedField = -1.f;
		predictColumns = !columnStagingFailed && layouts.size() == 1 && rollingColumns;
		if (!predictColumns)
			columnRecipeInputs = {};
		for (size_t i = 0; i < layouts.size(); ++i) {
			DispatchWeatherEndpoint(layouts[i].first, layouts[i].second, weather, span, columnWidth, rebuildProfiles, prepared, flow, shearSpeed, lowWind,
				continuousPhase, fieldPhase, textures, layoutSources[i], previous, previousColumns, target);
		}
		hasColumns = previousColumns != nullptr;
		columnViewFilterValid = false;
		columnsChanged = true;
		if (!prepared)
			readyBody = false;
		if (!prepared || !pendingColumns)
			bodyStep = 0;
		pendingColumns = false;
		if (!prepared && hasConvectiveDepth && previousColumns)
			context->GenerateMips(previousColumns);
		globals::profiler->EndPass();
		cb = nullptr;
		context->CSSetConstantBuffers(1, 1, &cb);
		context->CSSetShader(nullptr, nullptr, 0);
	}

	textureRevision = textures.revision;
	generatedWeather = weather;
	generatedLayout = settings.layout.states;
	generatedPhase = fieldPhase;
	generatedShear = shear;
	generatedLowWind = lowWind;
	generatedProfilePhase = fieldPhase;
	generatedSpanKm = spanKm;
	outputSpan = profileSpan;
	generatedNoiseRevision = weatherNoiseRevision;
	generatedValid = true;
	return true;
}

ID3D11ShaderResourceView* CloudWeatherManager::PrepareColumnViewFilter()
{
	if (!Columns() || !columnFilterProgram)
		return nullptr;
	const uint32_t width = columnMaps[columnIndex]->desc.Width;
	// The view cache is optional and uses at most 32 MiB.
	if (width > 2u * kMapSize || width == failedColumnFilterWidth)
		return nullptr;
	if (columnViewFilterValid)
		return columnViewFilter->srv.get();
	const uint32_t filteredWidth = 2u * width;
	if (!columnViewFilter || columnViewFilter->desc.Width != filteredWidth) {
		try {
			columnViewFilter = CreateWeatherTexture(filteredWidth, DXGI_FORMAT_R16G16B16A16_FLOAT, "PhysicalSky::ColumnViewFilter");
		} catch (const std::exception& e) {
			failedColumnFilterWidth = width;
			logger::warn("Physical Sky column view filter allocation failed: {}", e.what());
			return nullptr;
		}
	}

	auto* context = globals::d3d::context;
	auto* destination = columnViewFilter->uav.get();
	globals::profiler->BeginPass("PhysicalSky::ColumnViewFilter");
	context->CSSetUnorderedAccessViews(7, 1, &destination, nullptr);
	context->CSSetShader(columnFilterProgram.get(), nullptr, 0);
	context->Dispatch((filteredWidth + 7u) / 8u, (filteredWidth + 7u) / 8u, 1);
	destination = nullptr;
	context->CSSetUnorderedAccessViews(7, 1, &destination, nullptr);
	globals::profiler->EndPass();
	columnViewFilterValid = true;
	return columnViewFilter->srv.get();
}

// Keep the original publication clock. Speculation uses private targets.
// A miss must finish on the due frame.
uint32_t CloudWeatherManager::PlanBodyUpdate(double phase, bool transport, bool reset)
{
	const double elapsed = phase - std::exchange(lastBodyClock, phase);
	const double previous = std::exchange(lastBodyInterval, elapsed);
	// Variable frame times rarely predict the exact FP32 column phase.
	// Continue to prepare quantized transport ticks even in that case.
	steadyIntervals = elapsed > 0.0 && std::abs(elapsed - previous) <= 1.e-9 ? std::min(steadyIntervals + 1u, 3u) : 0u;
	const float tick = std::floor(static_cast<float>(std::fmod(phase, 1.0)) / kBodyPhaseStep);
	const float current = transport ? tick * kBodyPhaseStep : -1.f;
	publishReady = false;
	finishAhead = false;
	if (reset || columnsChanged || current != bodyPhase) {
		// A completed prediction is usable only for the exact phase and
		// column generation being published. A cut invalidates both slots.
		publishReady = !reset && readyBody && readyPhase == current && readyColumns == columnsChanged;
		readyBody = false;
		columnsChanged = false;
		if (publishReady)
			return 0;
		if (reset || pendingBodyPhase != current || pendingColumns)
			bodyStep = 0;
		pendingColumns = false;
		pendingBodyPhase = current;
		return kBodyComplete;
	}

	if (elapsed <= 0.0 || (!transport && !hasProceduralLayout))
		return 0;
	const float nextTick = (tick + 1.f) * kBodyPhaseStep;
	const double nextBody = transport ? std::floor(phase) + std::min(1.f, nextTick) : DBL_MAX;
	constexpr double rate = kFieldRate * kFieldTicks;
	const double nextField = hasProceduralLayout ? (std::floor(phase * rate) + 1.0) / rate : DBL_MAX;
	const double first = std::min(nextField, nextBody);
	const double second = std::max(nextField, nextBody);
	// When the two clocks nearly coincide, finish the first generation
	// early and reuse the scratch volumes to start the second one. There
	// is only one future column map, so never speculate past its lifetime.
	const bool canPredictField = predictColumns && (steadyIntervals == 3u || preparedField >= 0.f);
	const bool pair = canPredictField && hasProceduralLayout && transport && nextBody < nextField + 1.0 / rate &&
	                  nextField < nextBody + kBodyPhaseStep;
	if (readyBody && (!pair || (readyColumns && readyPhase != current)))
		return 0;
	if (bodyStep == 0) {
		const double display = phase + std::ceil((first - phase) / elapsed) * elapsed;
		const bool together = pair && second <= display;
		const double target = readyBody || together ? second : first;
		bodyDeadline = readyBody ? second : first;
		if (pair && !readyBody && !together && !stagingFailed)
			bodyDeadline = std::min(first, (phase + second) * 0.5);
		pendingColumns = nextField <= target;
		if (pendingColumns) {
			if (!canPredictField)
				return 0;
			// A tick on a frame boundary can land a few ulps beyond the
			// integer count. Round only the prediction, never the acceptance test.
			const double framesToField = std::max(1.0, std::ceil((nextField - phase) / elapsed - 1.e-7));
			const double fieldDisplay = phase + framesToField * elapsed;
			predictedColumnPhase = static_cast<float>(std::fmod(fieldDisplay * kFieldRate, 4096.0));
		}
		pendingBodyPhase = nextBody <= target ? (nextTick >= 1.f ? 0.f : nextTick) : current;
	}
	// Dispatch cost varies by more than an order of magnitude between a
	// dry ascent slice and a distance transform. Weight work accordingly.
	const uint32_t end = readyBody || stagingFailed ? kBodyComplete - 1 : kBodyComplete;
	if (bodyStep >= end)
		return 0;
	const auto cost = [](uint32_t pass) {
		if (pass < kAscentEnd)
			return pass <= 24u ? 16u : (pass <= 37u ? 11u : 6u);
		constexpr uint32_t crown[] = { 34, 76, 76, 76, 86, 33, 33, 33, 33, 60, 14, 36, 34, 76, 76, 76, 140 };
		static_assert(std::size(crown) == kBodyComplete - kAscentEnd);
		return crown[pass - kAscentEnd];
	};
	const double frames = std::max(1.0, std::floor((bodyDeadline - phase) / elapsed));
	uint32_t remaining = 0;
	for (auto i = bodyStep; i < end; ++i)
		remaining += cost(i);
	const double budget = remaining / frames;
	uint32_t limit = bodyStep;
	uint32_t spent = 0;
	while (limit < end && (limit == bodyStep || spent + 0.5 * cost(limit) <= budget))
		spent += cost(limit++);
	finishAhead = limit == kBodyComplete;
	return limit;
}

bool CloudWeatherManager::PrepareNextColumns()
{
	// Use the predicted display time. Update discards the entire prediction
	// if the actual display time yields a different shader constant.
	auto& next = columnMaps[1];
	const UINT size = columnMaps[0]->desc.Width;
	if (!next || next->desc.Width != size) {
		try {
			next = CreateWeatherTexture(size, DXGI_FORMAT_R16G16B16A16_FLOAT, "PhysicalSky::CloudColumns", true);
		} catch (const std::exception& e) {
			logger::warn("[PhysicalSky] Preparing columns on their publication frame: {}", e.what());
			predictColumns = false;
			columnStagingFailed = true;
			return false;
		}
	}
	auto* context = globals::d3d::context;
	ScopedCSSampler0 scopedSampler(context, sampler.get());
	preparedField = std::fmod(generatedPhase + static_cast<float>(1.0 / kFieldTicks), 4096.f);
	columnRecipe.phase = predictedColumnPhase;
	generatorCb->Update(columnRecipe);
	auto* constants = generatorCb->CB();
	context->CSSetConstantBuffers(1, 1, &constants);
	std::array<ID3D11ShaderResourceView*, 2 + kWeatherNoiseFields> sources{};
	for (size_t i = 0; i < sources.size(); ++i)
		sources[i] = columnRecipeInputs[i].get();
	auto* output = next->uav.get();
	globals::profiler->BeginPass("PhysicalSky::CloudWeather");
	context->CSSetShaderResources(0, static_cast<UINT>(sources.size()), sources.data());
	context->CSSetUnorderedAccessViews(0, 1, &output, nullptr);
	context->CSSetShader(columnProgram.get(), nullptr, 0);
	context->Dispatch(size / 8, size / 8, 1);
	output = nullptr;
	context->CSSetUnorderedAccessViews(0, 1, &output, nullptr);
	context->GenerateMips(next->srv.get());
	globals::profiler->EndPass();
	return true;
}

void CloudWeatherManager::AllocateEddyField(uint32_t airWidth)
{
	eddyNoise = nullptr;
	eddyField.reset();
	const auto adapter = globals::menu ? globals::menu->GetDXGIAdapter3() : nullptr;
	DXGI_QUERY_VIDEO_MEMORY_INFO memory{};
	const uint64_t bytes = uint64_t(airWidth) * airWidth * 2u * kEddyLevels * sizeof(float4);
	if (adapter && SUCCEEDED(adapter->QueryVideoMemoryInfo(0, DXGI_MEMORY_SEGMENT_GROUP_LOCAL, &memory)) && memory.Budget &&
		memory.CurrentUsage + bytes + (256ull << 20) > memory.Budget) {
		eddyAllocationFailed = true;
		return;
	}
	try {
		const D3D11_TEXTURE3D_DESC desc{ airWidth, airWidth, 2u * kEddyLevels, 1, DXGI_FORMAT_R32G32B32A32_FLOAT,
			D3D11_USAGE_DEFAULT, D3D11_BIND_SHADER_RESOURCE | D3D11_BIND_UNORDERED_ACCESS, 0, 0 };
		auto field = eastl::make_unique<Texture3D>(desc, "PhysicalSky::CumulusEddies");
		field->CreateSRV({ .Format = desc.Format, .ViewDimension = D3D11_SRV_DIMENSION_TEXTURE3D, .Texture3D = { 0, 1 } });
		field->CreateUAV({ .Format = desc.Format, .ViewDimension = D3D11_UAV_DIMENSION_TEXTURE3D, .Texture3D = { 0, 0, 2u * kEddyLevels } });
		eddyField = std::move(field);
	} catch (const std::exception& e) {
		logger::warn("[PhysicalSky] Evaluating cumulus eddies directly: {}", e.what());
		eddyAllocationFailed = true;
	}
}

bool CloudWeatherManager::UpdateBody(CumulusTextures textures, double phase, float detail, bool skipShapeNoise)
{
	const std::array resources{ textures.transport, textures.billowy, textures.shape, textures.parent, textures.profile, textures.adjustment };
	if (!hasConvectiveDepth || !Columns() || !bodyProgram || !feederProgram || !advanceProgram || !frontProgram || !crownProgram ||
		!packCrownProgram || !connectCrownProgram || !textures.shape || !textures.parent || !textures.profile || !textures.adjustment) {
		const bool changed = bodyValid;
		bodyValid = false;
		readyBody = false;
		bodyStep = 0;
		return changed;
	}

	const float strength = textures.billowy ? std::clamp(detail, 0.f, 1.f) : 0.f;
	const bool reset = !bodyValid || bodyDetail != strength || bodySkipShapeNoise != skipShapeNoise ||
	                   !std::equal(resources.begin(), resources.end(), bodyInputs.begin(), [](auto* a, const auto& b) { return a == b.get(); });
	uint32_t limit = PlanBodyUpdate(phase, textures.transport != nullptr, reset);
	if (publishReady) {
		bodyAtlas.swap(readyAtlas);
		bodyMaterial.swap(readyMaterial);
		bodyPhase = readyPhase;
		return true;
	}
	if (limit == 0)
		return false;

	const uint32_t width = CumulusBodyWidth(columnMaps[columnIndex]->desc.Width);
	const uint32_t airWidth = 2u * width;
	const auto allocate = [](auto& texture, uint32_t size, const char* name) {
		if (!texture || texture->desc.Width != size)
			texture = CreateWeatherTexture(size, DXGI_FORMAT_R16G16B16A16_FLOAT, name);
	};
	allocate(bodyAtlas, 8u * width, "PhysicalSky::CloudBody");
	allocate(bodyParent, 8u * width, "PhysicalSky::CloudParentFront");
	allocate(bodyShoulders, 8u * width, "PhysicalSky::CloudShoulderFront");
	allocate(bodyFront, 8u * width, "PhysicalSky::CloudPendingFront");
	static_assert(kBodyLevels <= 64);
	if (!crownMasks || crownMasks->desc.Width != width)
		crownMasks = CreateWeatherTexture(width, DXGI_FORMAT_R32G32B32A32_UINT, "PhysicalSky::CumulusCrownMasks");
	allocate(bodyFeeders, width, "PhysicalSky::CumulusFeeders");
	allocate(risingAir[0], airWidth, "PhysicalSky::RisingAirA");
	allocate(risingAir[1], airWidth, "PhysicalSky::RisingAirB");
	const auto makeMaterial = [width](const char* name) {
		const D3D11_TEXTURE3D_DESC desc{ width, width, kBodyLevels, 1, DXGI_FORMAT_R16G16B16A16_FLOAT,
			D3D11_USAGE_DEFAULT, D3D11_BIND_SHADER_RESOURCE | D3D11_BIND_UNORDERED_ACCESS, 0, 0 };
		auto volume = eastl::make_unique<Texture3D>(desc, name);
		volume->CreateSRV({ .Format = desc.Format, .ViewDimension = D3D11_SRV_DIMENSION_TEXTURE3D, .Texture3D = { 0, 1 } });
		volume->CreateUAV({ .Format = desc.Format, .ViewDimension = D3D11_UAV_DIMENSION_TEXTURE3D, .Texture3D = { 0, 0, kBodyLevels } });
		return volume;
	};
	if (!bodyMaterial || bodyMaterial->desc.Width != width)
		bodyMaterial = makeMaterial("PhysicalSky::CumulusMaterial");
	if (finishAhead) {
		try {
			allocate(readyAtlas, 8u * width, "PhysicalSky::CumulusReady");
			if (!readyMaterial || readyMaterial->desc.Width != width)
				readyMaterial = makeMaterial("PhysicalSky::CumulusReadyMaterial");
		} catch (const std::exception& e) {
			logger::warn("[PhysicalSky] Finishing cumulus on its publication frame: {}", e.what());
			readyAtlas.reset();
			readyMaterial.reset();
			stagingFailed = true;
			finishAhead = false;
			if (--limit == bodyStep)
				return false;
		}
	}
	auto* destination = finishAhead ? readyAtlas.get() : bodyAtlas.get();
	auto* materialVolume = finishAhead ? readyMaterial.get() : bodyMaterial.get();

	auto* context = globals::d3d::context;
	constexpr std::array<UINT, 13> slots{ 0, 1, 2, 3, 4, 75, 11, 12, 6, 7, 5, 8, 9 };
	std::array<winrt::com_ptr<ID3D11ShaderResourceView>, slots.size()> savedInputs;
	winrt::com_ptr<ID3D11ComputeShader> savedShader;
	winrt::com_ptr<ID3D11Buffer> savedCb;
	std::array<winrt::com_ptr<ID3D11SamplerState>, 2> savedSamplers;
	std::array<winrt::com_ptr<ID3D11UnorderedAccessView>, 3> savedOutputs;
	for (size_t i = 0; i < slots.size(); ++i)
		context->CSGetShaderResources(slots[i], 1, savedInputs[i].put());
	for (UINT i = 0; i < 2; ++i) {
		context->CSGetSamplers(i, 1, savedSamplers[i].put());
		context->CSGetUnorderedAccessViews(i, 1, savedOutputs[i].put());
	}
	context->CSGetUnorderedAccessViews(2, 1, savedOutputs[2].put());
	context->CSGetShader(savedShader.put(), nullptr, nullptr);
	context->CSGetConstantBuffers(1, 1, savedCb.put());
	if (pendingColumns && preparedField < 0.f && !PrepareNextColumns()) {
		bodyStep = 0;
		pendingColumns = false;
		return false;
	}
	const std::array samplers{ sampler.get(), bodyBorderSampler.get() };
	context->CSSetSamplers(0, 2, samplers.data());
	auto* columns = pendingColumns ? columnMaps[1]->srv.get() : Columns();
	const std::array<ID3D11ShaderResourceView*, slots.size()> inputs{ columns, nullptr, textures.transport, textures.billowy, textures.shape, textures.parent, textures.profile, textures.adjustment, nullptr, columns, nullptr, nullptr, nullptr };
	for (size_t i = 0; i < slots.size(); ++i)
		context->CSSetShaderResources(slots[i], 1, &inputs[i]);
	auto* cb = bodyCb->CB();
	context->CSSetConstantBuffers(1, 1, &cb);
	ID3D11UnorderedAccessView* nullOutputs[2]{};
	ID3D11ShaderResourceView* nullInput = nullptr;
	// The coarse front lives in three scratch atlases. Only the last pass
	// writes the visible normal atlas and 3D material, so every reader sees
	// the same complete generation even when ascent spans many frames.
	const auto parameters = [&](uint32_t level) {
		bodyCb->Update(BodyParameters{ columnSpan, columnOrigin, pendingBodyPhase, level, width, strength });
	};
	// Cache only the spatial noise. A changed window must use the same
	// coordinates for every parcel, even during a speculative ascent.
	// Build the LUT during prediction, outside the initial synchronous
	// solve. Low-memory systems evaluate the same functions directly.
	const bool predicting = limit < kBodyComplete || finishAhead;
	const bool cacheEddies = bodyStep <= kEddyLevels && eddyProgram && cachedBodyProgram && !eddyAllocationFailed && bodyValid;
	if (cacheEddies && predicting && (!eddyField || eddyField->desc.Width != airWidth))
		AllocateEddyField(airWidth);
	UINT cachedLevels = 0;
	if (cacheEddies && !eddyAllocationFailed && eddyField && eddyField->desc.Width == airWidth) {
		if (eddyNoise.get() != textures.parent || eddyOrigin != columnOrigin || eddySpan != columnSpan) {
			eddyLayersReady = 0;
			eddyNoise.copy_from(textures.parent);
			eddySpan = columnSpan;
			eddyOrigin = columnOrigin;
		}
		const UINT needed = std::min(kEddyLevels, limit - 1u);
		if (predicting && eddyLayersReady < needed) {
			parameters(eddyLayersReady);
			auto* table = eddyField->uav.get();
			context->CSSetShader(eddyProgram.get(), nullptr, 0);
			context->CSSetUnorderedAccessViews(2, 1, &table, nullptr);
			globals::profiler->BeginPass("PhysicalSky::CumulusEddies");
			context->Dispatch((airWidth + 7u) / 8u, (airWidth + 7u) / 8u, needed - eddyLayersReady);
			globals::profiler->EndPass();
			context->CSSetUnorderedAccessViews(2, 1, nullOutputs, nullptr);
			eddyLayersReady = needed;
		}
		cachedLevels = eddyLayersReady;
		auto* field = eddyField->srv.get();
		context->CSSetShaderResources(8, 1, &field);
	}
	if (bodyStep < kAscentEnd) {
		globals::profiler->BeginPass("PhysicalSky::CumulusAscent");
		if (bodyStep == 0) {
			parameters(0);
			auto* feedersOut = bodyFeeders->uav.get();
			context->CSSetShader(feederProgram.get(), nullptr, 0);
			context->CSSetUnorderedAccessViews(1, 1, &feedersOut, nullptr);
			context->Dispatch((width + 7u) / 8u, (width + 7u) / 8u, 1);
			context->CSSetUnorderedAccessViews(1, 1, nullOutputs, nullptr);
			++bodyStep;
		}
		context->CSSetShader(bodyStep <= cachedLevels && cachedLevels > 0 ? cachedBodyProgram.get() : bodyProgram.get(), nullptr, 0);
	}
	auto* feeders = bodyFeeders->srv.get();
	context->CSSetShaderResources(6, 1, &feeders);
	const bool ascending = bodyStep < kAscentEnd;
	const uint32_t end = std::min(kAscentEnd, limit);
	for (; bodyStep < end; ++bodyStep) {
		const uint32_t z = bodyStep - 1u;
		if (z == cachedLevels && z > 0)
			context->CSSetShader(bodyProgram.get(), nullptr, 0);
		parameters(z);
		auto* previous = z ? risingAir[(z - 1u) & 1u]->srv.get() : nullptr;
		context->CSSetShaderResources(1, 1, &previous);
		const std::array outputs{ bodyParent->uav.get(), risingAir[z & 1u]->uav.get() };
		context->CSSetUnorderedAccessViews(0, 2, outputs.data(), nullptr);
		context->Dispatch((airWidth + 7u) / 8u, (airWidth + 7u) / 8u, 1);
		context->CSSetUnorderedAccessViews(0, 2, nullOutputs, nullptr);
		context->CSSetShaderResources(1, 1, &nullInput);
	}
	if (ascending)
		globals::profiler->EndPass();

	auto* parent = bodyParent.get();
	auto* shoulders = bodyShoulders.get();
	auto* front = bodyFront.get();
	// Keep the parent immutable through each distance transform. Four
	// relaxation passes carry the shoulder. Two packed passes resolve connectivity.
	struct Pass
	{
		ID3D11ComputeShader* shader;
		Texture2D *input, *output;
		UINT level;
	};
	auto* locate = frontProgram.get();
	auto* grow = crownProgram.get();
	auto* advance = advanceProgram.get();
	const Pass passes[] = {
		{ locate, parent, shoulders, 0 }, { locate, shoulders, front, 4 },
		{ locate, front, shoulders, 2 }, { locate, shoulders, front, 1 },
		{ grow, front, shoulders, 0 },
		{ advance, shoulders, parent, 4 }, { advance, parent, shoulders, 4 },
		{ advance, shoulders, parent, 4 }, { advance, parent, shoulders, 4 },
		{ grow, shoulders, parent, 1 },
		{ packCrownProgram.get(), parent, crownMasks.get(), 0 },
		{ connectCrownProgram.get(), parent, shoulders, 0 },
		{ locate, shoulders, front, 0 }, { locate, front, parent, 4 },
		{ locate, parent, front, 2 }, { locate, front, parent, 1 },
		{ grow, parent, destination, skipShapeNoise ? 3u : 2u }
	};
	static_assert(kBodyComplete == kAscentEnd + std::size(passes));
	if (bodyStep < limit) {
		globals::profiler->BeginPass("PhysicalSky::CumulusCrowns");
		for (; bodyStep < limit; ++bodyStep) {
			const auto& pass = passes[bodyStep - kAscentEnd];
			const bool column = pass.shader == grow;
			const bool publish = pass.output == destination;
			parameters(pass.level);
			auto* root = publish ? shoulders->srv.get() : (column && pass.level == 0u ? parent->srv.get() : nullptr);
			auto* input = pass.input->srv.get();
			auto* output = pass.output->uav.get();
			context->CSSetShader(pass.shader, nullptr, 0);
			context->CSSetShaderResources(0, 1, &root);
			context->CSSetShaderResources(1, 1, &input);
			context->CSSetUnorderedAccessViews(0, 1, &output, nullptr);
			if (publish) {
				auto* material = materialVolume->uav.get();
				context->CSSetUnorderedAccessViews(2, 1, &material, nullptr);
			}
			if (pass.shader == packCrownProgram.get()) {
				context->Dispatch((width + 7u) / 8u, (width + 7u) / 8u, 1);
			} else if (pass.shader == connectCrownProgram.get()) {
				auto* masks = crownMasks->srv.get();
				context->CSSetShaderResources(9, 1, &masks);
				context->Dispatch((width + 15u) / 16u, (width + 15u) / 16u, 1);
				context->CSSetShaderResources(9, 1, &nullInput);
			} else {
				context->Dispatch((width + 3u) / 4u, column ? (width + 1u) / 2u : (width + 3u) / 4u, column ? 1u : (kBodyLevels + 3u) / 4u);
			}
			context->CSSetUnorderedAccessViews(0, 1, nullOutputs, nullptr);
			context->CSSetShaderResources(0, 1, &nullInput);
			context->CSSetShaderResources(1, 1, &nullInput);
		}
		globals::profiler->EndPass();
	}
	auto* previousMaterialOutput = savedOutputs[2].get();
	context->CSSetUnorderedAccessViews(2, 1, &previousMaterialOutput, nullptr);

	for (size_t i = 0; i < slots.size(); ++i) {
		auto* previous = savedInputs[i].get();
		context->CSSetShaderResources(slots[i], 1, &previous);
	}
	for (UINT i = 0; i < 2; ++i) {
		auto* previous = savedSamplers[i].get();
		auto* output = savedOutputs[i].get();
		context->CSSetSamplers(i, 1, &previous);
		context->CSSetUnorderedAccessViews(i, 1, &output, nullptr);
	}
	cb = savedCb.get();
	context->CSSetConstantBuffers(1, 1, &cb);
	context->CSSetShader(savedShader.get(), nullptr, 0);
	if (bodyStep != kBodyComplete)
		return false;

	bodyStep = 0;
	if (finishAhead) {
		readyBody = true;
		readyPhase = pendingBodyPhase;
		readyColumns = pendingColumns;
		return false;
	}
	bodyValid = true;
	bodyPhase = pendingBodyPhase;
	bodyDetail = strength;
	bodySkipShapeNoise = skipShapeNoise;
	for (size_t i = 0; i < resources.size(); ++i)
		bodyInputs[i].copy_from(resources[i]);
	return true;
}

void CloudWeatherManager::AdvanceConvectionWind(double seconds, float2 shear)
{
	// Keep an open interval and seventeen completed two-minute intervals.
	// A jump or a new storm initializes the unknown past with the current wind.
	constexpr float interval = 120.f;
	const float speed = std::hypot(shear.x, shear.y);
	double elapsed = seconds - lastConvectionTime;
	if (lastConvectionTime < 0.0 || elapsed < 0.0 || elapsed >= interval * (shearIntervals.size() - 1)) {
		shearIntervals.fill({ shear.x * interval, shear.y * interval, speed * interval, interval });
		shearIntervals.front() = {};
	} else {
		while (elapsed > 0.0) {
			auto& open = shearIntervals.front();
			if (open.w >= interval) {
				std::rotate(shearIntervals.rbegin(), shearIntervals.rbegin() + 1, shearIntervals.rend());
				open = {};
			}
			const double dt = std::min(elapsed, static_cast<double>(interval - open.w));
			open.x += shear.x * static_cast<float>(dt);
			open.y += shear.y * static_cast<float>(dt);
			open.z += speed * static_cast<float>(dt);
			open.w += static_cast<float>(dt);
			elapsed -= dt;
		}
	}
	lastConvectionTime = seconds;
}

bool CloudWeatherManager::PrepareConvection(uint32_t width)
{
	if (failedConvectionWidth == width)
		return false;
	if (convection && convection->desc.Width == width)
		return true;

	const auto makeVolume = [width](uint32_t depth, DXGI_FORMAT format, const char* name) {
		const D3D11_TEXTURE3D_DESC desc{ width, width, depth, 1, format,
			D3D11_USAGE_DEFAULT, D3D11_BIND_SHADER_RESOURCE | D3D11_BIND_UNORDERED_ACCESS, 0, 0 };
		auto texture = eastl::make_unique<Texture3D>(desc, name);
		texture->CreateSRV({ .Format = format, .ViewDimension = D3D11_SRV_DIMENSION_TEXTURE3D, .Texture3D = { 0, 1 } });
		texture->CreateUAV({ .Format = format, .ViewDimension = D3D11_UAV_DIMENSION_TEXTURE3D, .Texture3D = { 0, 0, depth } });
		return texture;
	};
	try {
		if (!convectionCb)
			convectionCb = eastl::make_unique<ConstantBuffer>(ConstantBufferDesc<ConvectionParameters>(), "PhysicalSky::ConvectionConstants");
		if (!convectionSources)
			convectionSources = CreateWeatherTexture(64, DXGI_FORMAT_R32G32B32A32_FLOAT, "PhysicalSky::ConvectiveSources", false, 64 * 6 * 3);
		// Two independent atomic fields. Only the compact, linearly filtered
		// volume and its support mask are accessed during ray integration.
		auto scratch = makeVolume(96, DXGI_FORMAT_R32_UINT, "PhysicalSky::ConvectiveDeposits");
		auto volume = makeVolume(48, DXGI_FORMAT_R8G8_UNORM, "PhysicalSky::Convection");
		auto mask = CreateWeatherTexture(width, DXGI_FORMAT_R32_UINT, "PhysicalSky::ConvectionMask");
		convectionScratch = std::move(scratch);
		convection = std::move(volume);
		convectionMask = std::move(mask);
		return true;
	} catch (const std::exception& e) {
		failedConvectionWidth = width;
		logger::warn("Physical Sky convection cache unavailable, using profile weather: {}", e.what());
		return false;
	}
}

bool CloudWeatherManager::UpdateConvection(float baseDeltaMeters, bool bodyChanged)
{
	if (!generatedValid || !generateConvection || convectionEndpoints.empty() ||
		(!bodyChanged && !convectionDirty && convectionBaseDelta == baseDeltaMeters))
		return false;

	auto* context = globals::d3d::context;
	ScopedCSSampler0 scopedSampler(context, sampler.get());
	constexpr UINT inputCount = 10, outputCount = 5;
	ID3D11ShaderResourceView* savedInputs[inputCount]{};
	ID3D11UnorderedAccessView* savedOutputs[outputCount]{};
	ID3D11Buffer* savedBuffers[2]{};
	winrt::com_ptr<ID3D11ComputeShader> savedShader;
	context->CSGetShader(savedShader.put(), nullptr, nullptr);
	context->CSGetShaderResources(0, inputCount, savedInputs);
	context->CSGetUnorderedAccessViews(0, outputCount, savedOutputs);
	context->CSGetConstantBuffers(1, 2, savedBuffers);
	ID3D11UnorderedAccessView* nullOutputs[outputCount]{};
	ID3D11ShaderResourceView* nullInputs[inputCount]{};
	auto clearBindings = [&] {
		context->CSSetUnorderedAccessViews(0, outputCount, nullOutputs, nullptr);
		context->CSSetShaderResources(0, inputCount, nullInputs);
	};
	clearBindings();
	globals::profiler->BeginPass("PhysicalSky::Convection");
	const UINT zero[4]{};
	context->ClearUnorderedAccessViewUint(convectionScratch->uav.get(), zero);
	ID3D11Buffer* buffers[]{ generatorCb->CB(), convectionCb->CB() };
	context->CSSetConstantBuffers(1, 2, buffers);

	ConvectionParameters parameters{ columnSpan, baseDeltaMeters, 0u, shearIntervals };
	for (size_t i = 1; i < parameters.drift.size(); ++i) {
		auto& total = parameters.drift[i];
		const auto& prior = parameters.drift[i - 1];
		total = { prior.x + total.x, prior.y + total.y, prior.z + total.z, prior.w + total.w };
	}
	for (const auto& endpoint : convectionEndpoints) {
		auto data = endpoint.parameters;
		// In regional mode the column cache can scroll without rebuilding
		// the larger profile cache. Sample the current body registration.
		data.columnOrigin = columnOrigin;
		generatorCb->Update(data);
		const auto deposit = [&](bool regional, UINT x, UINT y) {
			// Allow one successor per kilometre of parent diameter, up to
			// six. Tiny cells do not need six nearly coincident searches.
			const auto sourcesPerCell = std::min(6u, static_cast<UINT>(std::ceil(data.stormWidth / 1000.f)));
			parameters.flags = (regional ? 1u : 0u) | (Body() ? 2u : 0u) | (convectionOnlyProfiles ? 4u : 0u);
			convectionCb->Update(parameters);
			ID3D11ShaderResourceView* inputs[inputCount]{};
			for (size_t i = 0; i < endpoint.noise.size(); ++i)
				inputs[i + 2] = endpoint.noise[i].get();
			inputs[9] = BodyMaterial();
			context->CSSetShaderResources(0, inputCount, inputs);
			auto* sources = convectionSources->uav.get();
			context->CSSetUnorderedAccessViews(1, 1, &sources, nullptr);
			context->CSSetShader(sourceProgram.get(), nullptr, 0);
			context->Dispatch(x, y, sourcesPerCell);
			context->CSSetUnorderedAccessViews(1, 1, nullOutputs, nullptr);

			auto* sites = convectionSources->srv.get();
			context->CSSetShaderResources(6, 1, &sites);
			auto* deposits = convectionScratch->uav.get();
			context->CSSetUnorderedAccessViews(2, 1, &deposits, nullptr);
			context->CSSetShader(convectionProgram.get(), nullptr, 0);
			context->Dispatch(x, y, sourcesPerCell * 48);
			clearBindings();
		};
		if (data.region.strength < 1.f) {
			const auto cells = [&](float metres, uint32_t requested) {
				return std::min(requested, static_cast<uint32_t>(std::ceil(metres / data.stormWidth)));
			};
			deposit(false, cells(data.spanMeters.x, data.storm[0]), cells(data.spanMeters.y, data.storm[1]));
		}
		if (data.region.strength > 0.f) {
			const float spacing = std::max({ 32000.f, .35f / data.region.inverseScale, 2.5f * data.stormWidth, 1.6f * data.anvilLength });
			deposit(true, static_cast<UINT>(std::ceil(profileSpan.x / spacing)) + 5u, static_cast<UINT>(std::ceil(profileSpan.y / spacing)) + 5u);
		}
	}

	auto* deposits = convectionScratch->srv.get();
	context->CSSetShaderResources(7, 1, &deposits);
	ID3D11UnorderedAccessView* resolved[]{ convection->uav.get(), convectionMask->uav.get() };
	context->CSSetUnorderedAccessViews(3, 2, resolved, nullptr);
	context->CSSetShader(resolveConvectionProgram.get(), nullptr, 0);
	context->Dispatch(convection->desc.Width / 8u, convection->desc.Height / 8u, 1u);
	clearBindings();

	auto* ordinary = convectionOnlyProfiles ? nullptr : Weather();
	auto* mask = convectionMask->srv.get();
	context->CSSetShaderResources(1, 1, &ordinary);
	context->CSSetShaderResources(8, 1, &mask);
	outputIndex ^= 1u;
	auto* published = maps[outputIndex]->uav.get();
	context->CSSetUnorderedAccessViews(0, 1, &published, nullptr);
	context->CSSetShader(publishConvectionProgram.get(), nullptr, 0);
	context->Dispatch(profileWidth / 8u, profileWidth / 8u, 1u);
	clearBindings();
	globals::profiler->EndPass();

	context->CSSetUnorderedAccessViews(0, outputCount, savedOutputs, nullptr);
	context->CSSetShaderResources(0, inputCount, savedInputs);
	context->CSSetConstantBuffers(1, 2, savedBuffers);
	context->CSSetShader(savedShader.get(), nullptr, 0);
	for (auto* input : savedInputs)
		if (input)
			input->Release();
	for (auto* output : savedOutputs)
		if (output)
			output->Release();
	for (auto* buffer : savedBuffers)
		if (buffer)
			buffer->Release();
	convectionBaseDelta = baseDeltaMeters;
	convectionDirty = false;
	convectionValid = true;
	return true;
}

bool CloudWeatherManager::SaveSnapshot(const std::array<double, 2>& windOffset, float2 layerBases, float transportPhase) const
{
	auto* weather = Preview();
	if (hasColumns && !columnsOnly)
		return false;
	if (!weather)
		return false;
	winrt::com_ptr<ID3D11Resource> resource;
	weather->GetResource(resource.put());
	DirectX::ScratchImage image;
	if (FAILED(DirectX::CaptureTexture(globals::d3d::device, globals::d3d::context, resource.get(), image)))
		return false;

	const auto path = std::filesystem::path(kWeatherMapDirectory) /
	                  std::format("Snapshot {}", std::chrono::system_clock::now().time_since_epoch().count());
	std::error_code ec;
	if (!std::filesystem::create_directories(path, ec))
		return false;
	const auto file = path / "Weather.dds";
	const auto registration = path / "Weather.json";
	auto metadata = json{ { "spanMeters", { outputSpan.x, outputSpan.y } }, { "originMeters", { profileOrigin.x, profileOrigin.y } }, { "worldProfile", !columnsOnly }, { "profileResolution", profileWidth },
		{ "axes", { "+X", "+Y" } }, { "ordinaryAddress", finiteOrdinary || columnsOnly ? "finite" : "repeat" }, { "stormAddress", "finite" },
		{ "layerBaseMeters", { layerBases.x, layerBases.y } }, { "windOffsetMeters", windOffset },
		{ "generatorPhase", generatedPhase }, { "transportPhase", transportPhase } };
	if (!columnsOnly && regionalViewKm > 0.f)
		metadata["regionalViewKm"] = regionalViewKm;
	if (convectionValid)
		metadata["stormProjection"] = "core-and-ice";
	if (columnsOnly) {
		metadata["spanMeters"] = { columnSpan.x, columnSpan.y };
		metadata["columnResolution"] = columnMaps[columnIndex]->desc.Width;
		metadata["encoding"] = hasConvectiveDepth ? "column-v2" : "column-v1";
		metadata["originMeters"] = { columnOrigin.x, columnOrigin.y };
	}
	std::ofstream output(registration);
	output << metadata.dump(2);
	output.close();
	if (output && SUCCEEDED(DirectX::SaveToDDSFile(*image.GetImage(0, 0, 0), DirectX::DDS_FLAGS_FORCE_DX10_EXT, file.c_str())))
		return true;
	std::filesystem::remove(file, ec);
	std::filesystem::remove(registration, ec);
	std::filesystem::remove(path, ec);
	return false;
}

bool CloudWeatherManager::IsLinearTexture(ID3D11ShaderResourceView* srv, uint32_t channels)
{
	if (!srv)
		return false;
	D3D11_SHADER_RESOURCE_VIEW_DESC desc;
	srv->GetDesc(&desc);
	if (desc.ViewDimension != D3D11_SRV_DIMENSION_TEXTURE2D)
		return false;
	return IsLinearFormat(desc.Format, channels);
}

bool CloudWeatherManager::IsLinearFormat(DXGI_FORMAT format, uint32_t channels)
{
	switch (format) {
	case DXGI_FORMAT_R8_UNORM:
	case DXGI_FORMAT_R16_UNORM:
	case DXGI_FORMAT_R16_FLOAT:
	case DXGI_FORMAT_R32_FLOAT:
	case DXGI_FORMAT_BC4_UNORM:
		return channels <= 1u;
	case DXGI_FORMAT_R8G8_UNORM:
	case DXGI_FORMAT_R16G16_UNORM:
	case DXGI_FORMAT_R16G16_FLOAT:
	case DXGI_FORMAT_R32G32_FLOAT:
	case DXGI_FORMAT_BC5_UNORM:
		return channels <= 2u;
	case DXGI_FORMAT_R32G32B32_FLOAT:
	case DXGI_FORMAT_B8G8R8X8_UNORM:
		return channels <= 3u;
	case DXGI_FORMAT_R8G8B8A8_UNORM:
	case DXGI_FORMAT_B8G8R8A8_UNORM:
	case DXGI_FORMAT_R16G16B16A16_UNORM:
	case DXGI_FORMAT_R16G16B16A16_FLOAT:
	case DXGI_FORMAT_R32G32B32A32_FLOAT:
	case DXGI_FORMAT_BC1_UNORM:
	case DXGI_FORMAT_BC2_UNORM:
	case DXGI_FORMAT_BC3_UNORM:
	case DXGI_FORMAT_BC7_UNORM:
		return true;
	default:
		return false;
	}
}

bool CloudWeatherManager::IsTexturePair(NdfTextureSet maps)
{
	if (!IsLinearTexture(maps.height, 2) || !IsLinearTexture(maps.modeling, 3))
		return false;
	return GetSrvDimensions2D(maps.height) == GetSrvDimensions2D(maps.modeling);
}

CirrusSettings::CirrusSettings()
{
	weather.states.push_back({ { "value", CirrusWeatherState{} }, { "weight", 1.f } });
}

MidCloudSettings::MidCloudSettings()
{
	weather.states.push_back({ { "value", MidCloudLayout{} }, { "weight", 1.f } });
}

namespace
{
	template <class Fn>
	void ForEachMidLayout(const SceneBlend& blend, Fn&& fn)
	{
		float totalWeight = 0.f;
		std::vector<std::pair<MidCloudLayout, float>> entries;
		if (blend.states.is_array()) {
			for (const auto& entry : blend.states) {
				if (!entry.is_object() || !entry.contains("value") || !entry.contains("weight"))
					continue;
				const float w = entry["weight"].is_number() ? std::max(entry["weight"].get<float>(), 0.f) : 0.f;
				if (w <= 0.f)
					continue;
				MidCloudLayout layout{};
				try {
					layout = entry["value"].get<MidCloudLayout>();
				} catch (const nlohmann::json::exception&) {
				}
				entries.emplace_back(std::move(layout), w);
				totalWeight += w;
			}
		}
		if (entries.empty() || totalWeight <= 0.f) {
			fn(MidCloudLayout{}, 1.f);
			return;
		}
		for (const auto& [layout, w] : entries)
			fn(layout, w / totalWeight);
	}
}

float2 MidCloudSettings::GetAltitudeRange(float regionalStrength) const
{
	const float refAlt = FiniteClamp(altitude, 1000.f, 12000.f, 3800.f);
	const float thickMul = FiniteClamp(thicknessScale, 0.25f, 2.5f, 1.f);
	const float form = FiniteClamp(cloudForm, 0.f, 1.f, 0.62f);
	float minOffset = 0.f;
	float maxOffset = 400.f;
	ForEachMidLayout(weather, [&](const MidCloudLayout& layout, float) {
		const float baseH = FiniteClamp(layout.baseThicknessMeters, 60.f, 3800.f, 320.f) * thickMul *
		                    (1.f + .25f * FiniteClamp(regionalStrength, 0.f, 1.f, 0.f));
		const float undul = FiniteClamp(layout.bandUndulation, 0.f, 0.5f, 0.12f) * baseH + 0.14f * baseH;
		const float turret = FiniteClamp(layout.turretStrength, 0.f, 1.f, 0.f) > 0.f ?
		                         FiniteClamp(layout.turretHeightMeters, 0.f, 2800.f, 0.f) * thickMul :
		                         0.f;
		const float virgaDensity = FiniteClamp(layout.virgaDensity, 0.f, 1.f, 0.f);
		const float virga = virgaDensity > 0.f ?
		                        FiniteClamp(layout.virgaDepthMeters, 0.f, kVirgaScaleMeters, 0.f) :
		                        0.f;
		// Upper limits of the sheet and cellular thickness multipliers in MidCloudGenerate.
		const float cells = FiniteClamp(layout.cellStrength, 0.f, 1.f, 0.54f);
		const float waves = FiniteClamp(layout.bandStrength, 0.f, 1.f, 0.22f);
		const float fold = form < 0.35f && cells < 0.15f ? 1.38f : 1.f;
		const float sheet = std::lerp(1.18f * 1.16f, 1.58f * 1.32f, form);
		const float thickness = std::min(kHeightScaleMeters,
			baseH * sheet * (1.f + 0.50f * cells) * (1.f + 0.285f * waves) * fold + turret);
		constexpr float margin = 140.f;
		// Additional underside relief in MidCloudGenerate. Frontal
		// lowering extends the base but leaves the cloud top in place.
		const float relief = std::min(0.13f * baseH, 95.f) * cells * form;
		const float lowering = fold > 1.f ?
		                           std::min(0.35f * baseH, 640.f) * virgaDensity * FiniteClamp(regionalStrength, 0.f, 1.f, 0.f) :
		                           0.f;
		minOffset = std::min(minOffset, -undul - relief - lowering - virga - margin);
		maxOffset = std::max(maxOffset, undul + relief + thickness + margin);
		if (layout.cumulusOutflow > 0.f) {
			minOffset = std::min(minOffset, -179.f - margin);
			maxOffset = std::max(maxOffset, 438.f + margin);
		}
	});
	const float bottom = std::max(refAlt + minOffset, 200.f);
	const float top = std::min(refAlt + maxOffset, 16000.f);
	return { bottom, std::max(top, bottom + 200.f) };
}

float MidCloudSettings::GetWindAdvectionScale() const
{
	float sum = 0.f;
	ForEachMidLayout(weather, [&](const MidCloudLayout& layout, float w) {
		sum += w * FiniteClamp(layout.windAdvectionScale, 0.f, 1.f, 1.f);
	});
	return std::clamp(sum, 0.f, 1.f);
}

float MidCloudSettings::GetLaminarStacking() const
{
	float sum = 0.f;
	ForEachMidLayout(weather, [&](const MidCloudLayout& layout, float w) {
		sum += w * FiniteClamp(layout.laminarStacking, 0.f, 1.f, 0.f) * FiniteClamp(layout.lenticularStrength, 0.f, 1.f, 0.f);
	});
	return std::clamp(sum, 0.f, 1.f);
}

void MidCloudMapManager::SetupResources()
{
	parameters = eastl::make_unique<ConstantBuffer>(ConstantBufferDesc<GenerationParameters>(), "PhysicalSky::MiddleCloudWeatherConstants");
	sourceParameters = eastl::make_unique<ConstantBuffer>(ConstantBufferDesc<SourceParameters>(), "PhysicalSky::MidCloudSourceConstants");
	wrapSampler = CreateLinearSampler(D3D11_TEXTURE_ADDRESS_WRAP, "PhysicalSky::MiddleCloudWrapSampler");
	clampSampler = CreateLinearSampler(D3D11_TEXTURE_ADDRESS_CLAMP, "PhysicalSky::MiddleCloudClampSampler");
}

bool MidCloudMapManager::EnsureWindow(WindowPair& window, uint32_t size, bool doubleBuffer, const char* tag)
{
	const uint32_t count = doubleBuffer ? 2u : 1u;
	for (uint32_t i = 0; i < count; ++i) {
		if (!window.geo[i])
			window.geo[i] = CreateWeatherTexture(size, DXGI_FORMAT_R16G16B16A16_FLOAT, std::format("PhysicalSky::MidGeo{}{}", tag, i).c_str());
		if (!window.mat[i])
			window.mat[i] = CreateWeatherTexture(size, DXGI_FORMAT_R16G16B16A16_FLOAT, std::format("PhysicalSky::MidMat{}{}", tag, i).c_str());
		if (!window.virga[i])
			window.virga[i] = CreateWeatherTexture(size, DXGI_FORMAT_R16_FLOAT, std::format("PhysicalSky::MidVirga{}{}", tag, i).c_str());
		if (!window.geo[i] || !window.mat[i] || !window.virga[i])
			return false;
	}
	return true;
}

bool MidCloudMapManager::EnsureTextures(bool needDoubleBuffer)
{
	return EnsureWindow(nearWindow, kNearSize, needDoubleBuffer, "Near") &&
	       EnsureWindow(farWindow, kFarSize, needDoubleBuffer, "Far");
}

void MidCloudMapManager::CompileShaders(Util::AsyncShaderSet& a_shaders)
{
	valid = false;
	generation.reset();
	outputs = {};
	for (auto& res : outputResources)
		res = nullptr;
	weatherKey.clear();
	constexpr auto path = L"Data\\Shaders\\PhysicalSky\\MidCloudGenerate.cs.hlsl";
	outflowSamples = {};
	a_shaders.Add(sourceShader, L"Data\\Shaders\\PhysicalSky\\MidCloudSource.cs.hlsl");
	a_shaders.Add(nearShader, path);
	a_shaders.Add(farShader, path, {}, "generateFar");
}

MidCloudTextureSet MidCloudMapManager::GetTextures() const
{
	return valid ? outputs : MidCloudTextureSet{};
}

void MidCloudMapManager::DispatchWindow(WindowPair& window, uint32_t size, bool areaFilter, float2 originMeters, float2 spanMeters,
	const MidCloudSettings& settings, const std::vector<std::pair<MidCloudLayout, float>>& states,
	TextureManager& textures, float continuousPhase, const RegionalWeatherParameters& region,
	std::array<int32_t, 2> shift, uint32_t firstRow, uint32_t rowCount)
{
	auto* context = globals::d3d::context;
	ID3D11ShaderResourceView* prevGeo = nullptr;
	ID3D11ShaderResourceView* prevMat = nullptr;
	ID3D11ShaderResourceView* prevVirga = nullptr;
	std::array<ID3D11ShaderResourceView*, 6 + kOutflowSamples> nullSrvs{};
	std::array<ID3D11UnorderedAccessView*, 3> nullUavs{};
	std::array<std::array<uint32_t, 4>, 2> regions{ { { 0u, firstRow, size, rowCount ? rowCount : size }, {} } };
	const bool scroll = shift[0] != 0 || shift[1] != 0;
	const uint32_t firstTarget = scroll ? (window.activeIndex ^ uint32_t(states.size() & 1u)) : 0u;
	uint32_t target = firstTarget;
	if (scroll) {
		const uint32_t dx = static_cast<uint32_t>(std::abs(shift[0]));
		const uint32_t dy = static_cast<uint32_t>(std::abs(shift[1]));
		const uint32_t srcX = shift[0] > 0 ? dx : 0u;
		const uint32_t srcY = shift[1] > 0 ? dy : 0u;
		const uint32_t dstX = dx - srcX;
		const uint32_t dstY = dy - srcY;
		const uint32_t width = size - dx;
		const uint32_t height = size - dy;
		const D3D11_BOX overlap{ srcX, srcY, 0u, srcX + width, srcY + height, 1u };
		// All endpoints write only the exposed strips. Publish the old overlap
		// in the final buffer, including when multiple endpoints blend in place.
		const uint32_t published = window.activeIndex ^ 1u;
		for (const auto* channel : { &window.geo, &window.mat, &window.virga })
			context->CopySubresourceRegion((*channel)[published]->resource.get(), 0, dstX, dstY, 0,
				(*channel)[window.activeIndex]->resource.get(), 0, &overlap);
		regions = { { { shift[0] > 0 ? width : 0u, 0u, dx, size },
			{ dstX, shift[1] > 0 ? height : 0u, width, dy } } };
	}

	std::array<ID3D11SamplerState*, 2> samplers = { wrapSampler.get(), clampSampler.get() };
	context->CSSetSamplers(0, 2, samplers.data());
	auto* cb = parameters->CB();
	context->CSSetConstantBuffers(1, 1, &cb);
	context->CSSetShader(areaFilter ? farShader.get() : nearShader.get(), nullptr, 0);
	const uint32_t texelsPerGroup = areaFilter ? 4u : 8u;

	for (const auto& [layout, weight] : states) {
		ID3D11ShaderResourceView* paintGeo = textures.Query(layout.paintedMap);
		if (!CloudWeatherManager::IsLinearTexture(paintGeo, 4))
			paintGeo = nullptr;

		ID3D11ShaderResourceView* paintMat = nullptr;
		ID3D11ShaderResourceView* paintVirga = nullptr;
		uint32_t paintedMapMode = 0u;
		float2 paintOrigin{};
		float2 paintSpan{ kNearSpanMeters, kNearSpanMeters };
		bool paintFinite = false;
		if (paintGeo) {
			const auto regIt = textures.registrations.find(TextureManager::Key(std::filesystem::u8path(layout.paintedMap)));
			if (regIt != textures.registrations.end()) {
				paintSpan = regIt->second.span;
				paintOrigin = regIt->second.origin;
				paintFinite = regIt->second.finiteOrdinary;
				const auto materialPath = regIt->second.materialMap;
				const auto virgaPath = regIt->second.virgaDepthMap;
				if (!materialPath.empty()) {
					textures.EnsureLoaded(materialPath);
					paintMat = textures.Query(materialPath);
					if (!CloudWeatherManager::IsLinearTexture(paintMat, 4))
						paintMat = nullptr;
				}
				if (!virgaPath.empty()) {
					textures.EnsureLoaded(virgaPath);
					paintVirga = textures.Query(virgaPath);
					if (!CloudWeatherManager::IsLinearTexture(paintVirga, 1))
						paintVirga = nullptr;
					paintedMapMode = paintVirga ? 1u : 2u;
				}
			}
		}

		const float virgaStrength = FiniteClamp(layout.virgaDensity, 0.f, 1.f, 0.f);
		const float virgaDepth = FiniteClamp(layout.virgaDepthMeters, 0.f, MidCloudSettings::kVirgaScaleMeters, 0.f);
		GenerationParameters data{
			.window = { originMeters.x, originMeters.y, spanMeters.x, spanMeters.y },
			.weather = { FiniteClamp(settings.coverage, 0.f, 1.f, 0.58f), FiniteClamp(settings.cloudForm, 0.f, 1.f, 0.62f),
				FiniteClamp(settings.thicknessScale, 0.25f, 2.5f, 1.f), std::clamp(weight, 0.f, 1.f) },
			.synoptic = { FiniteClamp(layout.systemWavelengthMeters, 6000.f, 160000.f, 48000.f),
				FiniteClamp(layout.patchWavelengthMeters, 2000.f, 60000.f, 14000.f),
				FiniteClamp(layout.regionalContrast, 0.f, 1.f, 0.45f),
				FiniteClamp(layout.edgeSoftness, 0.02f, 1.f, 0.22f) },
			.cells = { FiniteClamp(layout.cellSpacingMeters, 150.f, 6000.f, 540.f),
				FiniteClamp(layout.cellStrength, 0.f, 1.f, 0.54f),
				FiniteClamp(layout.bandDirection, -360.f, 360.f, 0.f) * (std::numbers::pi_v<float> / 180.f),
				FiniteClamp(layout.bandWavelengthMeters, 300.f, 24000.f, 1500.f) },
			.bands = { FiniteClamp(layout.bandBend, 0.f, 1.f, 0.42f),
				FiniteClamp(layout.bandStrength, 0.f, 1.f, 0.22f),
				FiniteClamp(layout.bandUndulation, 0.f, 0.5f, 0.12f),
				FiniteClamp(layout.crossWaveStrength, 0.f, 1.f, 0.f) },
			.lenticular = { FiniteClamp(layout.lenticularStrength, 0.f, 1.f, 0.f),
				FiniteClamp(layout.lenticularLengthMeters, 1500.f, 20000.f, 8200.f),
				FiniteClamp(layout.lenticularAspect, 1.4f, 6.f, 3.6f),
				FiniteClamp(layout.laminarStacking, 0.f, 1.f, 0.f) },
			.turrets = { FiniteClamp(layout.turretStrength, 0.f, 1.f, 0.f),
				FiniteClamp(layout.turretSpacingMeters, 280.f, 8000.f, 520.f),
				FiniteClamp(layout.turretHeightMeters, 0.f, 2800.f, 760.f),
				FiniteClamp(layout.baseThicknessMeters, 60.f, 3800.f, 320.f) },
			.microphysics = { FiniteClamp(layout.opticalDensity, 0.02f, 2.5f, 0.55f),
				FiniteClamp(layout.erosion, 0.f, 1.f, 0.42f),
				virgaStrength,
				FiniteClamp(layout.glaciation, 0.f, 1.f, 0.18f) },
			.paintRect = { paintOrigin.x, paintOrigin.y, 1.f / std::max(paintSpan.x, 1.f), 1.f / std::max(paintSpan.y, 1.f) },
			.paintControl = { paintGeo ? FiniteClamp(layout.paintedWeight, 0.f, 1.f, 1.f) : 0.f,
				continuousPhase, paintFinite ? 1.f : 0.f, paintMat ? 1.f : 0.f },
			.seed = layout.seed,
			.cellPattern = std::min(layout.cellPattern, 2u),
			.hasPrevious = prevGeo ? 1u : 0u,
			.virgaDepth = virgaStrength > 0.f ? virgaDepth / MidCloudSettings::kVirgaScaleMeters : 0.f,
			.paintedMapMode = paintedMapMode,
			.stabilityBias = FiniteClamp(layout.stabilityBias, -1.f, 1.f, 0.f),
			.region = region,
			.layerLiftMeters = FiniteClamp(layout.layerLiftMeters, -400.f, 800.f, 0.f),
			.cumulusOutflow = FiniteClamp(layout.cumulusOutflow, 0.f, 1.f, 0.f),
		};

		std::array<ID3D11ShaderResourceView*, 6 + kOutflowSamples> srvs = { paintGeo, paintMat, prevGeo, prevMat, paintVirga, prevVirga };
		if (data.cumulusOutflow > 0.f && data.paintControl.x < 1.f) {
			const float altitude = FiniteClamp(settings.altitude, 1000.f, 12000.f, 3800.f);
			for (size_t i = 0; i < outflowSamples.size(); ++i) {
				const auto& source = outflowSamples[i];
				if (source.phase >= 0.0 && outflowPhase - source.phase < 0.30) {
					data.outflowRects[i] = source.rect;
					data.outflowStates[i] = { static_cast<float>(outflowPhase - source.phase), source.baseMeters - altitude, 1.f, source.texelsPerMeter };
					srvs[6 + i] = source.supply->srv.get();
				}
			}
		}
		const std::array<ID3D11UnorderedAccessView*, 3> uavs = { window.geo[target]->uav.get(), window.mat[target]->uav.get(), window.virga[target]->uav.get() };
		context->CSSetShaderResources(0, static_cast<UINT>(srvs.size()), srvs.data());
		context->CSSetUnorderedAccessViews(0, static_cast<UINT>(uavs.size()), uavs.data(), nullptr);
		for (const auto& [x, y, width, height] : regions) {
			if (width == 0 || height == 0)
				continue;
			data.pixelOffsetX = x;
			data.pixelOffsetY = y;
			parameters->Update(data);
			context->Dispatch((width + texelsPerGroup - 1u) / texelsPerGroup,
				(height + texelsPerGroup - 1u) / texelsPerGroup, 1);
		}
		context->CSSetUnorderedAccessViews(0, static_cast<UINT>(nullUavs.size()), nullUavs.data(), nullptr);
		context->CSSetShaderResources(0, static_cast<UINT>(nullSrvs.size()), nullSrvs.data());

		prevGeo = window.geo[target]->srv.get();
		prevMat = window.mat[target]->srv.get();
		prevVirga = window.virga[target]->srv.get();
		window.activeIndex = target;
		target ^= 1u;
	}

	if (!prevGeo) {
		const float zero[4] = {};
		context->ClearUnorderedAccessViewFloat(window.geo[0]->uav.get(), zero);
		context->ClearUnorderedAccessViewFloat(window.mat[0]->uav.get(), zero);
		context->ClearUnorderedAccessViewFloat(window.virga[0]->uav.get(), zero);
		window.activeIndex = 0u;
	}

	ID3D11SamplerState* nullSamplers[2] = {};
	context->CSSetSamplers(0, 2, nullSamplers);
	cb = nullptr;
	context->CSSetConstantBuffers(1, 1, &cb);
	context->CSSetShader(nullptr, nullptr, 0);
}

void MidCloudMapManager::UpdateLayoutFlags(const std::vector<std::pair<MidCloudLayout, float>>& states, const TextureManager& textures)
{
	finitePaint = false;
	hasVirga = false;
	for (const auto& [layout, weight] : states) {
		hasVirga |= layout.virgaDepthMeters > 0.f && layout.virgaDensity > 0.f;
		if (!layout.paintedMap.empty() && layout.paintedWeight > 0.f) {
			const auto it = textures.registrations.find(TextureManager::Key(std::filesystem::u8path(layout.paintedMap)));
			if (it != textures.registrations.end()) {
				finitePaint |= it->second.finiteOrdinary;
				hasVirga |= !it->second.materialMap.empty();
			}
		}
	}
}

void MidCloudMapManager::PublishWindows()
{
	outputs = {
		.nearGeo = nearWindow.geo[nearWindow.activeIndex]->srv.get(),
		.nearMat = nearWindow.mat[nearWindow.activeIndex]->srv.get(),
		.farGeo = farWindow.geo[farWindow.activeIndex]->srv.get(),
		.farMat = farWindow.mat[farWindow.activeIndex]->srv.get(),
		.nearVirga = nearWindow.virga[nearWindow.activeIndex]->srv.get(),
		.farVirga = farWindow.virga[farWindow.activeIndex]->srv.get()
	};
	outputResources[0].copy_from(outputs.nearGeo);
	outputResources[1].copy_from(outputs.nearMat);
	outputResources[2].copy_from(outputs.farGeo);
	outputResources[3].copy_from(outputs.farMat);
	outputResources[4].copy_from(outputs.nearVirga);
	outputResources[5].copy_from(outputs.farVirga);
	valid = true;
}

bool MidCloudMapManager::AdvanceGeneration(TextureManager& textures)
{
	static_assert(kNearSize % (kGenerationStrips * 8u) == 0 && kFarSize % (kGenerationStrips * 4u) == 0);
	auto& pending = *generation;
	constexpr uint32_t nearRows = kNearSize / kGenerationStrips;
	constexpr uint32_t farRows = kFarSize / kGenerationStrips;
	const uint32_t stripIndex = pending.strip / 2u;
	const bool doFar = (pending.strip & 1u) != 0u;
	globals::profiler->BeginPass("PhysicalSky::MidCloudWeather");
	if (!doFar) {
		DispatchWindow(buildingNear, kNearSize, false, pending.nearOrigin, { kNearSpanMeters, kNearSpanMeters },
			pending.settings, pending.states, textures, pending.phase, pending.region, {}, stripIndex * nearRows, nearRows);
	} else {
		DispatchWindow(buildingFar, kFarSize, true, pending.farOrigin, { kFarSpanMeters, kFarSpanMeters },
			pending.settings, pending.states, textures, pending.phase, pending.region, {}, stripIndex * farRows, farRows);
	}
	globals::profiler->EndPass();
	// Any texture loaded by DispatchWindow was also used in this strip.
	pending.textureRevision = textures.revision;
	if (++pending.strip < 2u * kGenerationStrips)
		return false;

	// Publish both windows after their final strip. Shadows, bounds and
	// reprojection continue reading the prior complete maps during the build.
	std::swap(nearWindow, buildingNear);
	std::swap(farWindow, buildingFar);
	nearOrigin = pending.nearOrigin;
	farOrigin = pending.farOrigin;
	generatedPhase = pending.phase;
	textureRevision = pending.textureRevision;
	weatherKey = std::move(pending.key);
	UpdateLayoutFlags(pending.states, textures);
	PublishWindows();
	generation.reset();
	return true;
}

void MidCloudMapManager::CaptureOutflow(const CloudWeatherManager& lowWeather, double phase, float2 layerWindDelta, float2 lowBasesMeters, float altitude)
{
	constexpr double sampleInterval = 0.10;
	constexpr uint32_t size = 512;
	auto* columns = lowWeather.OutflowColumns();
	auto* storm = lowWeather.Convection();
	if (!sourceShader || !sourceParameters || (!columns && !storm))
		return;
	const auto& latest = outflowSamples.front();
	if (latest.phase >= 0.0 && phase - latest.phase < sampleInterval && std::abs(altitude - latest.baseMeters) < 350.f)
		return;

	auto& oldest = outflowSamples.back();
	if (!oldest.supply) {
		try {
			oldest.supply = CreateWeatherTexture(size, DXGI_FORMAT_R16G16_FLOAT, "PhysicalSky::CumulusOutflowHistory", true);
		} catch (const std::exception& e) {
			logger::warn("Physical Sky cumulus outflow snapshot unavailable: {}", e.what());
			return;
		}
	}

	// The storm field uses the larger profile window. Capture both sources
	// there when present, with a separate transform for the rolling Cu body.
	SourceParameters data{};
	auto* body = columns ? lowWeather.BodyMaterial() : nullptr;
	if (columns) {
		const auto frequency = lowWeather.ColumnFrequency();
		const auto origin = lowWeather.ColumnOriginUV();
		data.columnRect = { 0.5f - origin.x, 0.5f - origin.y, frequency.x, frequency.y };
	}
	if (storm) {
		const auto span = lowWeather.SpanMeters();
		const auto origin = lowWeather.ProfileOriginUV();
		data.stormRect = { 0.5f - origin.x, 0.5f - origin.y, 1.f / span.x, 1.f / span.y };
	}
	data.contactHeight = { altitude - lowBasesMeters.x, altitude - lowBasesMeters.y };
	data.hasBody = body != nullptr;
	data.hasStorm = storm != nullptr;
	sourceParameters->Update(data);

	auto* context = globals::d3d::context;
	ScopedCSSampler0 sampler(context, clampSampler.get());
	winrt::com_ptr<ID3D11ComputeShader> shader;
	winrt::com_ptr<ID3D11Buffer> constants;
	winrt::com_ptr<ID3D11UnorderedAccessView> output;
	ID3D11ShaderResourceView* inputs[3]{};
	context->CSGetShader(shader.put(), nullptr, nullptr);
	context->CSGetConstantBuffers(1, 1, constants.put());
	context->CSGetShaderResources(0, 3, inputs);
	context->CSGetUnorderedAccessViews(0, 1, output.put());
	ID3D11ShaderResourceView* srvs[]{ columns, body, storm };
	auto* cb = sourceParameters->CB();
	auto* uav = oldest.supply->uav.get();
	context->CSSetShader(sourceShader.get(), nullptr, 0);
	context->CSSetConstantBuffers(1, 1, &cb);
	context->CSSetShaderResources(0, 3, srvs);
	context->CSSetUnorderedAccessViews(0, 1, &uav, nullptr);
	context->Dispatch(size / 8u, size / 8u, 1);
	uav = output.get();
	context->CSSetUnorderedAccessViews(0, 1, &uav, nullptr);
	context->CSSetShaderResources(0, 3, inputs);
	for (auto* input : inputs)
		if (input)
			input->Release();
	cb = constants.get();
	context->CSSetConstantBuffers(1, 1, &cb);
	context->CSSetShader(shader.get(), nullptr, 0);
	context->GenerateMips(oldest.supply->srv.get());

	const auto& r = storm ? data.stormRect : data.columnRect;
	oldest.rect = { r.x + layerWindDelta.x * r.z, r.y + layerWindDelta.y * r.w, r.z, r.w };
	oldest.texelsPerMeter = size * std::max(r.z, r.w);
	oldest.baseMeters = altitude;
	oldest.phase = phase;
	std::rotate(outflowSamples.rbegin(), outflowSamples.rbegin() + 1, outflowSamples.rend());
}

bool MidCloudMapManager::Update(const MidCloudSettings& settings, TextureManager& textures, double phase, float2 airPositionMeters,
	const RegionalWeatherSettings& regionSettings, float2 layerWindDelta, const CloudWeatherManager& lowWeather,
	float2 lowBasesMeters, std::string_view worldspace)
{
	if (!settings.enabled || !nearShader || !farShader || !parameters || !wrapSampler || !clampSampler) {
		valid = false;
		generation.reset();
		return false;
	}

	auto states = ExtractWeightedStates<MidCloudLayout>(settings.weather.states, textures,
		[](const MidCloudLayout& s) -> const std::string& { return s.paintedMap; });
	const bool wantsOutflow = std::ranges::any_of(states, [&](const auto& state) {
		const auto& layout = state.first;
		return layout.cumulusOutflow > 0.f &&
		       !(layout.paintedWeight >= 1.f && CloudWeatherManager::IsLinearTexture(textures.Query(layout.paintedMap), 4));
	});
	// Clear stale history before the zero-coverage fast path, including
	// switching out of a tower-only scene and rewinding the weather clock.
	if (outflowWorldspace != worldspace || outflowPhase > phase || (!wantsOutflow && outflowSamples.front().phase >= 0.0)) {
		if (outflowSamples.front().phase >= 0.0)
			generation.reset();
		outflowSamples = {};
		outflowWorldspace = worldspace;
	}
	if (FiniteClamp(settings.coverage, 0.f, 1.f, 0.58f) == 0.f) {
		const bool hasPaint = std::ranges::any_of(states, [&](const auto& state) {
			const auto& layout = state.first;
			return FiniteClamp(layout.paintedWeight, 0.f, 1.f, 1.f) > 0.f &&
			       CloudWeatherManager::IsLinearTexture(textures.Query(layout.paintedMap), 4);
		});
		// Regional modulation preserves zero coverage. Use the absent middle
		// layer so neither its generation nor its transport needs to run.
		const auto& latest = outflowSamples.front();
		const bool retained = latest.phase >= 0.0 && phase - latest.phase < 0.30;
		const bool feeding = sourceShader && (lowWeather.OutflowColumns() || lowWeather.Convection());
		if (!hasPaint && !(wantsOutflow && (retained || feeding))) {
			generation.reset();
			return std::exchange(valid, false);
		}
	}

	// Quantize continuous evolution phase gently so clouds breathe smoothly without regenerating every frame.
	constexpr double kPhaseStep = 0.025;
	const float quantizedPhase = static_cast<float>(std::floor(phase / kPhaseStep) * kPhaseStep);

	// Snap rolling window origins to exact integer world-grid multiples (zero boiling on camera motion).
	const float2 nextNearOrigin = {
		std::round(airPositionMeters.x / kNearSnapMeters) * kNearSnapMeters,
		std::round(airPositionMeters.y / kNearSnapMeters) * kNearSnapMeters
	};
	const float2 nextFarOrigin = {
		std::round(airPositionMeters.x / kFarSnapMeters) * kFarSnapMeters,
		std::round(airPositionMeters.y / kFarSnapMeters) * kFarSnapMeters
	};

	const bool fullyPainted = !states.empty() && std::ranges::all_of(states, [&](const auto& state) {
		return state.first.paintedWeight >= 1.f && CloudWeatherManager::IsLinearTexture(textures.Query(state.first.paintedMap), 4);
	});
	const auto region = fullyPainted ? RegionalWeatherParameters{} : MakeRegionalWeather(regionSettings, layerWindDelta);
	const float altitude = FiniteClamp(settings.altitude, 1000.f, 12000.f, 3800.f);
	auto sharedWeatherKey = nlohmann::json{
		settings.weather,
		FiniteClamp(settings.coverage, 0.f, 1.f, 0.58f),
		FiniteClamp(settings.cloudForm, 0.f, 1.f, 0.62f),
		FiniteClamp(settings.thicknessScale, 0.25f, 2.5f, 1.f),
		wantsOutflow ? altitude : 0.f,
		fullyPainted ? 0.f : quantizedPhase, region.strength, region.fronts, region.normal.x, region.normal.y, region.displacement,
		region.inverseScale, region.windDelta.x, region.windDelta.y, region.seed
	}
	                            .dump();

	const bool texChanged = textureRevision != textures.revision;
	const bool weatherChanged = !valid || texChanged || weatherKey != sharedWeatherKey;
	if (generation) {
		if (generation->textureRevision == textures.revision)
			return AdvanceGeneration(textures);
		generation.reset();
	}
	outflowPhase = phase;
	if (wantsOutflow)
		CaptureOutflow(lowWeather, phase, layerWindDelta, lowBasesMeters, altitude);
	if (weatherChanged && !fullyPainted && !states.empty() && !generationBuffersUnavailable) {
		const bool blend = states.size() > 1;
		try {
			generationBuffersUnavailable = !EnsureWindow(buildingNear, kNearSize, blend, "NearBuild") ||
			                               !EnsureWindow(buildingFar, kFarSize, blend, "FarBuild");
		} catch (const std::exception& e) {
			generationBuffersUnavailable = true;
			logger::warn("Physical Sky middle cloud staging allocation failed: {}", e.what());
		}
		if (!generationBuffersUnavailable) {
			generation.emplace(Generation{ settings, std::move(states), std::move(sharedWeatherKey), region,
				nextNearOrigin, nextFarOrigin, quantizedPhase, textures.revision });
			return AdvanceGeneration(textures);
		}
		buildingNear = {};
		buildingFar = {};
	}

	const bool rebuildNear = weatherChanged || nearOrigin != nextNearOrigin;
	const bool rebuildFar = weatherChanged || farOrigin != nextFarOrigin;
	if (!rebuildNear && !rebuildFar)
		return false;
	auto getShift = [&](float2 previous, float2 next, uint32_t size, float span, uint32_t tile) -> std::array<int32_t, 2> {
		// A fully painted window is already a cheap texture resample.
		if (weatherChanged || states.empty() || fullyPainted)
			return {};
		const float2 delta = (next - previous) * (static_cast<float>(size) / span);
		const float limit = static_cast<float>(size);
		if (!(std::abs(delta.x) < limit && std::abs(delta.y) < limit))
			return {};
		const auto dx = static_cast<int32_t>(std::round(delta.x));
		const auto dy = static_cast<int32_t>(std::round(delta.y));
		if (std::abs(dx) >= static_cast<int32_t>(size) || std::abs(dy) >= static_cast<int32_t>(size) ||
			dx % static_cast<int32_t>(tile) != 0 || dy % static_cast<int32_t>(tile) != 0)
			return {};
		// Verify the offset in metres, where the snapped origins are exact.
		const float metres = span / static_cast<float>(size);
		if (float(dx) * metres != next.x - previous.x || float(dy) * metres != next.y - previous.y)
			return {};
		return { dx, dy };
	};
	auto nearShift = getShift(nearOrigin, nextNearOrigin, kNearSize, kNearSpanMeters, 8u);
	auto farShift = getShift(farOrigin, nextFarOrigin, kFarSize, kFarSpanMeters, 4u);
	const std::array<int32_t, 2> noShift{};
	const bool scroll = nearShift != noShift || farShift != noShift;
	const bool blendStates = states.size() > 1;
	if (scroll && !blendStates && !scrollBuffersUnavailable) {
		try {
			scrollBuffersUnavailable = !EnsureTextures(true);
		} catch (const std::exception& e) {
			scrollBuffersUnavailable = true;
			logger::warn("Physical Sky rolling middle cloud map allocation failed: {}", e.what());
		}
	}
	if (scrollBuffersUnavailable && !blendStates) {
		nearShift = {};
		farShift = {};
	}
	if (!EnsureTextures(blendStates)) {
		valid = false;
		return false;
	}

	globals::profiler->BeginPass("PhysicalSky::MidCloudWeather");
	if (rebuildNear) {
		DispatchWindow(nearWindow, kNearSize, false, nextNearOrigin, { kNearSpanMeters, kNearSpanMeters },
			settings, states, textures, quantizedPhase, region, nearShift);
		nearOrigin = nextNearOrigin;
		nearSpan = { kNearSpanMeters, kNearSpanMeters };
	}
	if (rebuildFar) {
		DispatchWindow(farWindow, kFarSize, true, nextFarOrigin, { kFarSpanMeters, kFarSpanMeters },
			settings, states, textures, quantizedPhase, region, farShift);
		farOrigin = nextFarOrigin;
		farSpan = { kFarSpanMeters, kFarSpanMeters };
	}
	globals::profiler->EndPass();

	generatedPhase = quantizedPhase;
	textureRevision = textures.revision;
	weatherKey = std::move(sharedWeatherKey);
	UpdateLayoutFlags(states, textures);
	PublishWindows();
	return true;
}

bool MidCloudMapManager::SaveSnapshot(const std::array<double, 2>& windOffsetMeters, float baseAltitudeMeters) const
{
	if (!valid || !outputs)
		return false;

	auto captureTexture = [](ID3D11ShaderResourceView* srv, DirectX::ScratchImage& out) {
		winrt::com_ptr<ID3D11Resource> resource;
		srv->GetResource(resource.put());
		return SUCCEEDED(DirectX::CaptureTexture(globals::d3d::device, globals::d3d::context, resource.get(), out));
	};

	DirectX::ScratchImage geoImg, matImg, virgaImg;
	if (!captureTexture(outputs.nearGeo, geoImg) || !captureTexture(outputs.nearMat, matImg) || !captureTexture(outputs.nearVirga, virgaImg))
		return false;

	const auto path = std::filesystem::path(kWeatherMapDirectory) /
	                  std::format("MidSnapshot {}", std::chrono::system_clock::now().time_since_epoch().count());
	std::error_code ec;
	if (!std::filesystem::create_directories(path, ec))
		return false;

	const auto geoFile = path / "MidWeather.dds";
	const auto matFile = path / "MidWeatherMaterial.dds";
	const auto virgaFile = path / "MidWeatherVirga.dds";
	const auto regFile = path / "MidWeather.json";
	const json metadata = {
		{ "encoding", "mid-column-v2" },
		{ "spanMeters", { nearSpan.x, nearSpan.y } },
		{ "originMeters", { nearOrigin.x, nearOrigin.y } },
		{ "address", "finite" },
		{ "baseAltitudeMeters", baseAltitudeMeters },
		{ "windOffsetMeters", windOffsetMeters },
		{ "generatorPhase", generatedPhase },
		{ "materialMap", "MidWeatherMaterial.dds" },
		{ "virgaDepthMap", "MidWeatherVirga.dds" }
	};
	std::ofstream output(regFile);
	output << metadata.dump(2);
	output.close();

	const bool okGeo = SUCCEEDED(DirectX::SaveToDDSFile(*geoImg.GetImage(0, 0, 0), DirectX::DDS_FLAGS_FORCE_DX10_EXT, geoFile.c_str()));
	const bool okMat = SUCCEEDED(DirectX::SaveToDDSFile(*matImg.GetImage(0, 0, 0), DirectX::DDS_FLAGS_FORCE_DX10_EXT, matFile.c_str()));
	const bool okVirga = SUCCEEDED(DirectX::SaveToDDSFile(*virgaImg.GetImage(0, 0, 0), DirectX::DDS_FLAGS_FORCE_DX10_EXT, virgaFile.c_str()));
	if (output && okGeo && okMat && okVirga)
		return true;

	std::filesystem::remove(geoFile, ec);
	std::filesystem::remove(matFile, ec);
	std::filesystem::remove(virgaFile, ec);
	std::filesystem::remove(regFile, ec);
	std::filesystem::remove(path, ec);
	return false;
}

void CirrusMapManager::SetupResources()
{
	generationCb = eastl::make_unique<ConstantBuffer>(ConstantBufferDesc<GenerationParameters>());
	for (auto& texture : texWeather)
		texture = CreateWeatherTexture(kDimension, DXGI_FORMAT_R16G16_FLOAT, "PhysicalSky::CirrusWeather", true);
	sampler = CreateLinearSampler(D3D11_TEXTURE_ADDRESS_WRAP, "PhysicalSky::CirrusWeatherSampler");
}

void CirrusMapManager::CompileShaders(Util::AsyncShaderSet& a_shaders)
{
	generatedValid = false;
	outputs = {};
	for (auto& resource : outputResources)
		resource = nullptr;
	patternSource = nullptr;
	a_shaders.Add(patternProgram, L"Data\\Shaders\\PhysicalSky\\CirrusGenerate.cs.hlsl", {}, "generatePatternMoments");
	a_shaders.Add(weatherProgram, L"Data\\Shaders\\PhysicalSky\\CirrusGenerate.cs.hlsl", {}, "generateWeather");
}

bool CirrusMapManager::ShadersReady(const CirrusSettings&) const
{
	return weatherProgram && patternProgram && generationCb && sampler && texWeather[0] && texWeather[1];
}

CirrusTextureSet CirrusMapManager::GetTextures() const
{
	return outputs;
}

bool CirrusMapManager::Update(const CirrusSettings& settings, TextureManager& textures, const CloudWeatherManager& weatherMap)
{
	if (!ShadersReady(settings))
		return false;
	const std::string patternPath = "Data/Textures/PhysicalSky/cirrus.dds";
	textures.EnsureLoaded(patternPath);
	const auto states = ExtractWeightedStates<CirrusWeatherState>(settings.weather.states, textures,
		[](const CirrusWeatherState& s) -> const std::string& { return s.localMap; });
	const float uvSize = settings.GetUvSize();
	const auto key = nlohmann::json{ { "weather", settings.weather.states }, { "uvSize", uvSize } }.dump();
	if (generatedValid && generatedKey == key && generatedRevision == textures.revision && noiseRevision == weatherMap.GetWeatherNoiseRevision())
		return false;
	const bool hadOutputs = bool(outputs);
	outputs = {};
	for (auto& resource : outputResources)
		resource = nullptr;
	auto* patterns = textures.Query(patternPath);
	if (!CloudWeatherManager::IsLinearTexture(patterns, 3)) {
		generatedValid = false;
		return hadOutputs;
	}
	if (std::ranges::any_of(weatherMap.GetNoiseInputs(), [](auto* input) { return !input; })) {
		generatedValid = false;
		return hadOutputs;
	}
	auto* context = globals::d3d::context;
	if (patternSource.get() != patterns) {
		const auto [width, height] = GetSrvDimensions2D(patterns);
		patternMoments = CreateWeatherTexture(width, DXGI_FORMAT_R16G16B16A16_FLOAT, "PhysicalSky::CirrusPatternMoments", true, height);
		auto* target = patternMoments->uav.get();
		context->CSSetShaderResources(4, 1, &patterns);
		context->CSSetUnorderedAccessViews(0, 1, &target, nullptr);
		context->CSSetShader(patternProgram.get(), nullptr, 0);
		context->Dispatch((width + 7u) / 8u, (height + 7u) / 8u, 1);
		ID3D11ShaderResourceView* noSource = nullptr;
		target = nullptr;
		context->CSSetShaderResources(4, 1, &noSource);
		context->CSSetUnorderedAccessViews(0, 1, &target, nullptr);
		context->GenerateMips(patternMoments->srv.get());
		patternSource.copy_from(patterns);
	}
	ID3D11ShaderResourceView* previous = nullptr;
	{
		ScopedCSSampler0 scopedSampler(context, sampler.get());
		auto* cb = generationCb->CB();
		context->CSSetConstantBuffers(1, 1, &cb);
		context->CSSetShader(weatherProgram.get(), nullptr, 0);
		ID3D11ShaderResourceView* nullSrvs[6] = {};
		uint32_t target = 0;
		for (const auto& [state, weight] : states) {
			auto* local = textures.Query(state.localMap);
			if (!CloudWeatherManager::IsLinearTexture(local, 3))
				local = nullptr;
			GenerationParameters data{
				.weather = state.layers,
				.windOffset = {},
				.localWeight = local ? FiniteClamp(state.localWeight, 0.f, 1.f, 0.f) : 0.f,
				.localWindScale = FiniteClamp(state.localWindScale, 0.f, 16.f, 1.f),
				.localBlendMode = std::min(state.localBlendMode, 1u),
				.weight = weight,
				.hasPrevious = previous ? 1u : 0u
			};
			SanitizeCirrusNoiseLayers(data.weather, true);
			generationCb->Update(data);
			std::array<ID3D11ShaderResourceView*, 6> sources = {};
			std::copy(weatherMap.GetNoiseInputs().begin(), weatherMap.GetNoiseInputs().end(), sources.begin());
			sources[4] = local;
			sources[5] = previous;
			context->CSSetShaderResources(0, 6, sources.data());
			auto* uav = texWeather[target]->uav.get();
			context->CSSetUnorderedAccessViews(0, 1, &uav, nullptr);
			context->Dispatch((kDimension + 7u) >> 3, (kDimension + 7u) >> 3, 1);
			uav = nullptr;
			context->CSSetUnorderedAccessViews(0, 1, &uav, nullptr);
			context->CSSetShaderResources(0, 6, nullSrvs);
			previous = texWeather[target]->srv.get();
			target ^= 1u;
		}
		if (!previous) {
			const float empty[4] = {};
			context->ClearUnorderedAccessViewFloat(texWeather[0]->uav.get(), empty);
			previous = texWeather[0]->srv.get();
		}
		context->GenerateMips(previous);
		cb = nullptr;
		context->CSSetConstantBuffers(1, 1, &cb);
		context->CSSetShader(nullptr, nullptr, 0);
	}
	outputs = { previous, patternMoments->srv.get() };
	outputResources[0].copy_from(outputs.weather);
	outputResources[1].copy_from(outputs.patterns);
	generatedKey = key;

	generatedRevision = textures.revision;
	noiseRevision = weatherMap.GetWeatherNoiseRevision();
	generatedValid = true;
	return true;
}

#define I18N_KEY_PREFIX "feature.physical_sky."

static bool DrawWeatherNoise(const char* label, CirrusNoiseLayer& layer, bool normalizedOutput = true)
{
	if (!ImGui::TreeNode(label))
		return false;
	bool changed = ImGui::DragFloat2(T(TKEY("ndf_input_interval"), "Input interval"), &layer.range.x, 0.01f, -1.f, 1.f);
	changed |= ImGui::DragFloat2(T(TKEY("ndf_output_interval"), "Output interval"), &layer.range.z, 0.01f, 0.f, normalizedOutput ? 1.f : 0.f);
	changed |= ImGui::DragFloat(T(TKEY("ndf_frequency"), "Frequency"), &layer.frequency, 0.05f, 0.f, 64.f);
	changed |= ImGui::DragFloat2(T(TKEY("ndf_offset"), "Offset"), &layer.offset.x, 0.005f);
	const char* slots[] = { "0", "1", "2", "3", T(TKEY("ndf_noise_slot_zero"), "Zero") };
	int slot = static_cast<int>(std::min(layer.noise, 4u));
	if (ImGui::Combo(T(TKEY("ndf_noise_slot"), "Noise slot"), &slot, slots, IM_ARRAYSIZE(slots))) {
		layer.noise = static_cast<uint32_t>(slot);
		changed = true;
	}
	ImGui::TreePop();
	return changed;
}

template <class WeatherState, class DrawState>
static void DrawSceneWeatherState(const char* sectionLabel, SceneBlend& weather, DrawState draw)
{
	SceneWidgetInterceptor::InterceptBlendSection(sectionLabel, weather, [&](SceneBlend& bound) -> bool {
		WeatherState state;
		if (bound.states.is_array() && !bound.states.empty()) {
			const auto endpoint = std::max_element(bound.states.begin(), bound.states.end(), [](const auto& lhs, const auto& rhs) {
				return lhs["weight"].template get<float>() < rhs["weight"].template get<float>();
			});
			try {
				state = (*endpoint)["value"].template get<WeatherState>();
			} catch (const nlohmann::json::exception&) {
			}
			if (bound.states.size() > 1)
				ImGui::TextWrapped("%s", T(TKEY("cirrus_edit_mixed"), "A transition is active. Editing captures the strongest endpoint as a single weather state."));
		}
		if (!draw(state))
			return false;
		SceneBlend selection;
		selection.states.push_back({ { "value", state }, { "weight", 1.f } });
		bound = std::move(selection);
		return true;
	});
}

void CloudWeatherManager::DrawLayout(CloudWeatherSettings& settings, TextureManager& textures)
{
	DrawSceneWeatherState<CloudWeatherLayout>(T(TKEY("weather_cloud_layout"), "Cloud distribution"), settings.layout,
		[&](CloudWeatherLayout& layout) {
			bool changed = ImGui::InputScalar(T(TKEY("weather_cloud_base_seed"), "Low cloud pattern seed"), ImGuiDataType_U32, &layout.baseSeed);
			changed |= ImGui::InputFloat2(T(TKEY("weather_cloud_spacing"), "Ordinary cell spacing X / Y (m)"), layout.cellSpacingMeters.data(), "%.0f");
			changed |= ImGui::SliderFloat(T(TKEY("weather_cloud_base_edge"), "Low cloud coverage transition"), &layout.baseEdge, .01f, 1.f);
			changed |= ImGui::SliderFloat(T(TKEY("weather_cloud_regional_coverage"), "Regional coverage contrast"), &layout.regionalCoverageStrength, 0.f, 1.f);
			Util::AddTooltip(T(TKEY("weather_cloud_regional_coverage_desc"), "Controls the contrast between cloudy banks and clear regions. In mixed columns, thermals are more likely to produce clouds in humid regions."));
			changed |= ImGui::SliderInt(T(TKEY("weather_cloud_regional_cells"), "Number of cloud regions"), &layout.regionalCells, 2, 8);
			Util::AddTooltip(T(TKEY("weather_cloud_regional_cells_desc"), "More regions give smaller cloud banks. Mixed columns use the count across a fixed 39 km reference."));
			if (layout.mixedColumns) {
				changed |= ImGui::SliderFloat(T(TKEY("weather_cloud_thermal_supply"), "Thermal moisture supply"), &layout.peakCoverage, 0.f, 1.f);
				changed |= ImGui::SliderFloat(T(TKEY("weather_cloud_inversion_height"), "Inversion height above cloud base (m)"), &layout.inversionHeightMeters, 0.f, 5700.f, "%.0f", ImGuiSliderFlags_AlwaysClamp);
				Util::AddTooltip(T(TKEY("weather_cloud_inversion_height_hint"), "Limits the rise of thermals. Zero uses the height implied by local stability."));
				changed |= ImGui::SliderFloat(T(TKEY("weather_cloud_lifted_layer_depth"), "Depth from widespread ascent (m)"), &layout.liftedLayerDepthMeters, 0.f, 5700.f, "%.0f", ImGuiSliderFlags_AlwaysClamp);
				Util::AddTooltip(T(TKEY("weather_cloud_lifted_layer_depth_hint"), "Deepens and connects moist regions. Regional instability still controls where towers grow. Zero leaves only the boundary layer and local updrafts."));
				Util::Text::WrappedSecondary("%s", T(TKEY("weather_cloud_column_controls"), "Cloud Type Index sets regional instability. Cloud Type Variation sets its spatial contrast. Cell spacing controls the width available to rising thermals."));
			} else {
				if (layout.cellSpacingMeters[0] <= 0.f || layout.cellSpacingMeters[1] <= 0.f)
					changed |= ImGui::SliderInt2(T(TKEY("weather_cloud_base_cells"), "Low cloud cells across map (X / Y)"), layout.baseCells.data(), 1, 64);
				changed |= ImGui::SliderFloat(T(TKEY("weather_cloud_tower_growth"), "Congestus tower development"), &layout.towerGrowth, 0.f, 1.f);
				if (layout.towerGrowth > 0.f) {
					changed |= ImGui::SliderFloat(T(TKEY("weather_cloud_crown_diameter"), "Main turret diameter (m)"), &layout.crownDiameter, 500.f, 4000.f, "%.0f");
					changed |= ImGui::SliderFloat(T(TKEY("weather_cloud_secondary_diameter"), "Secondary turret diameter (m)"), &layout.secondaryDiameter, 200.f, 2000.f, "%.0f");
				}
				if (ImGui::TreeNode(T(TKEY("weather_cloud_coverage_mix"), "Low cloud noise weights"))) {
					changed |= ImGui::InputFloat3(T(TKEY("weather_cloud_wavelengths"), "System / cluster / fragment wavelength (m)"), layout.noiseWavelengthMeters.data(), "%.0f");
					const char* roles[] = { T(TKEY("weather_cloud_system_weight"), "Weather systems"), T(TKEY("weather_cloud_cluster_weight"), "Cloud clusters"), T(TKEY("weather_cloud_fragment_weight"), "Small fragments"), T(TKEY("weather_cloud_storm_noise"), "Storm organization noise") };
					const char* algorithms[] = { T(TKEY("weather_cloud_shared_noise"), "Shared noise input"), T(TKEY("ndf_noise_alligator"), "Alligator"), T(TKEY("ndf_noise_perlin_fbm"), "Perlin fBm"), T(TKEY("ndf_noise_perlin_worley"), "Perlin-Worley") };
					changed |= ImGui::InputFloat(T(TKEY("weather_cloud_storm_wavelength"), "Storm noise wavelength (m)"), &layout.stormNoiseWavelengthMeters, 0.f, 0.f, "%.0f");
					for (int i = 0; i < IM_ARRAYSIZE(roles); ++i) {
						auto& noiseType = i == 3 ? layout.stormNoiseType : layout.noiseTypes[i];
						int algorithm = std::clamp(noiseType, -1, 2) + 1;
						ImGui::PushID(i);
						if (ImGui::Combo(roles[i], &algorithm, algorithms, IM_ARRAYSIZE(algorithms))) {
							noiseType = algorithm - 1;
							changed = true;
						}
						ImGui::PopID();
					}
					changed |= ImGui::SliderFloat(T(TKEY("weather_cloud_system_weight"), "Weather systems"), &layout.coverageWeights[0], 0.f, 1.f);
					changed |= ImGui::SliderFloat(T(TKEY("weather_cloud_cluster_weight"), "Cloud clusters"), &layout.coverageWeights[1], 0.f, 1.f);
					changed |= ImGui::SliderFloat(T(TKEY("weather_cloud_fragment_weight"), "Small fragments"), &layout.coverageWeights[2], 0.f, 1.f);
					changed |= ImGui::SliderFloat(T(TKEY("weather_cloud_secondary_coverage"), "Secondary cloud patches"), &layout.secondaryCoverage, 0.f, 1.f);
					Util::Text::WrappedSecondary("%s", T(TKEY("weather_cloud_coverage_mix_hint"), "Relative weights for procedural noise inputs 0, 1 and 3. Secondary patches can fill gaps in the primary coverage."));
					ImGui::TreePop();
				}
				changed |= ImGui::SliderFloat(T(TKEY("weather_cloud_peak_coverage"), "Peak generated coverage (R)"), &layout.peakCoverage, 0.f, 1.f);
				changed |= ImGui::SliderFloat(T(TKEY("weather_cloud_fragment_shear"), "Wind-shaped fragments"), &layout.fragmentShear, 0.f, 1.f);
				changed |= ImGui::SliderFloat(T(TKEY("weather_cloud_updraft"), "Concentrate growth in updrafts"), &layout.updraftOrganization, 0.f, 1.f);
				changed |= ImGui::SliderFloat(T(TKEY("weather_cloud_cellular"), "Stratocumulus organization"), &layout.cellular, 0.f, 1.f);
				if (layout.cellular > 0.f) {
					changed |= ImGui::SliderFloat(T(TKEY("weather_cloud_cellular_opening"), "Cellular opening"), &layout.cellularOpening, -1.f, 1.f, "%.2f", ImGuiSliderFlags_AlwaysClamp);
					Util::AddTooltip(T(TKEY("weather_cloud_cellular_opening_hint"), "From 0 to 1, transfers the core of each cell from its centre to its rim. Negative values use the selected pattern."));
					const char* patterns[]{ T(TKEY("weather_cloud_closed_cells"), "Closed cells"),
						T(TKEY("weather_cloud_open_cells"), "Open cells"), T(TKEY("weather_cloud_rolls"), "Wave rolls") };
					int pattern = static_cast<int>(std::min(layout.stratocumulusPattern, 2u));
					if (ImGui::Combo(T(TKEY("weather_cloud_stratocumulus_pattern"), "Stratocumulus pattern"), &pattern, patterns, IM_ARRAYSIZE(patterns))) {
						layout.stratocumulusPattern = static_cast<uint32_t>(pattern);
						changed = true;
					}
				}
			}
			changed |= ImGui::InputScalar(T(TKEY("weather_cloud_storm_seed"), "Cumulonimbus pattern seed"), ImGuiDataType_U32, &layout.stormSeed);
			changed |= ImGui::SliderInt2(T(TKEY("weather_cloud_storm_cells"), "Cumulonimbus cells across map (X / Y)"), layout.stormCells.data(), 1, 64);
			if (auto tooltip = Util::HoverTooltipWrapper())
				ImGui::TextUnformatted(T(TKEY("weather_cloud_storm_cells_desc"), "1 × 1 generates one main cell and lower clouds around it. Larger grids distribute storm candidates within the same finite weather region."));
			changed |= ImGui::SliderFloat(T(TKEY("weather_cloud_storm_edge"), "Cumulonimbus coverage transition"), &layout.stormEdge, .01f, 1.f);
			changed |= ImGui::SliderFloat(T(TKEY("weather_cloud_storm_width"), "Parent storm diameter (m)"), &layout.stormWidthMeters, 1000.f, 30000.f, "%.0f");
			changed |= ImGui::SliderFloat(T(TKEY("weather_cloud_anvil_length"), "Downwind anvil length (m)"), &layout.anvilLengthMeters, 1000.f, 60000.f, "%.0f");
			changed |= ImGui::SliderFloat(T(TKEY("weather_cloud_core_fraction"), "Cumulonimbus core width"), &layout.coreFraction, 0.f, 1.f);
			changed |= ImGui::SliderFloat(T(TKEY("weather_cloud_storm_outflow"), "Anvil outflow reach"), &layout.stormOutflow, 0.f, 1.f);
			if (auto tooltip = Util::HoverTooltipWrapper())
				ImGui::TextUnformatted(T(TKEY("weather_cloud_storm_outflow_desc"), "Spreads the anvil along the upper wind relative to the low wind. Equal winds produce an outflow around the core."));
			const auto selected = std::filesystem::u8path(layout.paintedMap);
			const auto selectedKey = TextureManager::Key(selected);
			const auto* none = T(TKEY("ndf_none"), "None");
			const auto label = TextureManager::Key(selected.parent_path().parent_path()) == TextureManager::Key(kWeatherMapDirectory) ?
			                       Util::PathHelpers::ToUtf8(selected.parent_path().filename()) :
			                       layout.paintedMap;
			if (ImGui::BeginCombo(T(TKEY("weather_cloud_painted_map"), "Painted weather map"), label.empty() ? none : label.c_str())) {
				static std::vector<std::filesystem::path> assets;
				if (ImGui::IsWindowAppearing())
					assets = ScanPaintedWeather();
				if (ImGui::Selectable(none, selected.empty()) && !selected.empty()) {
					layout.paintedMap.clear();
					changed = true;
				}
				for (const auto& file : assets) {
					const auto name = Util::PathHelpers::ToUtf8(file.parent_path().filename());
					const auto key = TextureManager::Key(file);
					ImGui::PushID(key.c_str());
					if (ImGui::Selectable(name.c_str(), selectedKey == key)) {
						layout.paintedMap = Util::PathHelpers::ToUtf8(file);
						textures.LoadTexture(file);
						if (layout.paintedWeight <= 0.f)
							layout.paintedWeight = 1.f;
						changed = true;
					}
					ImGui::PopID();
				}
				ImGui::EndCombo();
			}
			changed |= ImGui::SliderFloat(T(TKEY("weather_cloud_painted_weight"), "Painted map influence"), &layout.paintedWeight, 0.f, 1.f);
			Util::Text::WrappedSecondary("%s", T(TKEY("weather_cloud_painted_map_hint"), "Install a linear Weather.dds in Data/Textures/PhysicalSky/WeatherMaps/<name>/. Legacy maps use R/G for low cloud coverage/type and B/A for cumulonimbus. Column maps use a Weather.json sidecar to select their encoding."));
			textures.EnsureLoaded(layout.paintedMap);
			if (!layout.paintedMap.empty() && !IsLinearTexture(textures.Query(layout.paintedMap), 4))
				Util::Text::WrappedWarning("%s", T(TKEY("weather_cloud_painted_map_missing"), "Missing or incompatible RGBA DDS. Using procedural coverage and cloud types."));
			return changed;
		});
}

static void DrawCirrusWeatherState(SceneBlend& weather, TextureManager& textures)
{
	DrawSceneWeatherState<CirrusWeatherState>(T(TKEY("cirrus_weather_settings"), "Cirrus weather"), weather,
		[&](CirrusWeatherState& state) {
			ImGui::TextWrapped("%s", T(TKEY("cirrus_scene_hint"), "Each scene stores coverage, type and an optional local map. Weather and time transitions blend the generated maps, including changes of noise input or local texture."));
			ImGui::TextWrapped("%s", T(TKEY("cirrus_shared_noise"), "Uses the four inputs under Shared Noise & Textures > Weather Noise."));
			bool changed = DrawWeatherNoise(T(TKEY("cirrus_coverage"), "Cirrus Coverage"), state.layers[0], true);
			changed |= DrawWeatherNoise(T(TKEY("cirrus_type"), "Cirrus Type"), state.layers[1]);
			changed |= ImGui::InputText(T(TKEY("cirrus_local_map"), "Local coverage / type / mask RGB"), &state.localMap);
			ImGui::TextWrapped("%s", T(TKEY("cirrus_local_hint"), "Optional linear RGB DDS: R coverage, G type, B blend mask. Repeats every 16384 m multiplied by Cirrus UV Size. Leave the path empty to use no local map."));
			changed |= ImGui::SliderFloat(T(TKEY("cirrus_local_weight"), "Local map influence"), &state.localWeight, 0.f, 1.f);
			changed |= ImGui::SliderFloat(T(TKEY("cirrus_local_wind"), "Local map wind scale"), &state.localWindScale, 0.f, 16.f);
			const char* modes[] = { T(TKEY("local_ndf_interpolate"), "Interpolate"), T(TKEY("local_ndf_maximum"), "Maximum") };
			int mode = static_cast<int>(std::min(state.localBlendMode, 1u));
			if (ImGui::Combo(T(TKEY("cirrus_local_blend"), "Local map blend"), &mode, modes, 2)) {
				state.localBlendMode = static_cast<uint32_t>(mode);
				changed = true;
			}
			textures.EnsureLoaded(state.localMap);
			if (!state.localMap.empty() && !CloudWeatherManager::IsLinearTexture(textures.Query(state.localMap), 3))
				Util::Text::WrappedWarning("%s", T(TKEY("cirrus_local_missing"), "Missing or incompatible local map; using the generated coverage and type."));
			return changed;
		});
}

static void DrawMiddleCloudLayout(SceneBlend& weather, TextureManager& textures)
{
	DrawSceneWeatherState<MidCloudLayout>(T(TKEY("middle_cloud_layout"), "Middle cloud distribution"), weather,
		[&](MidCloudLayout& layout) {
			bool changed = ImGui::InputScalar(T(TKEY("middle_seed"), "Middle cloud pattern seed"), ImGuiDataType_U32, &layout.seed);
			if (ImGui::TreeNode(T(TKEY("middle_synoptic_section"), "Synoptic systems & thickness"))) {
				changed |= ImGui::SliderFloat(T(TKEY("middle_system_wl"), "System wavelength (m)"), &layout.systemWavelengthMeters, 12000.f, 140000.f, "%.0f", ImGuiSliderFlags_AlwaysClamp);
				changed |= ImGui::SliderFloat(T(TKEY("middle_patch_wl"), "Patch wavelength (m)"), &layout.patchWavelengthMeters, 3000.f, 50000.f, "%.0f", ImGuiSliderFlags_AlwaysClamp);
				changed |= ImGui::SliderFloat(T(TKEY("middle_regional_contrast"), "Regional coverage contrast"), &layout.regionalContrast, 0.f, 1.f);
				changed |= ImGui::SliderFloat(T(TKEY("middle_edge_softness"), "Coverage transition width"), &layout.edgeSoftness, 0.02f, 0.8f);
				changed |= ImGui::SliderFloat(T(TKEY("middle_base_thickness"), "Generating layer thickness (m)"), &layout.baseThicknessMeters, 100.f, 3500.f, "%.0f", ImGuiSliderFlags_AlwaysClamp);
				changed |= ImGui::SliderFloat(T(TKEY("middle_layer_lift"), "Broad layer displacement (m)"), &layout.layerLiftMeters, -400.f, 800.f, "%.0f", ImGuiSliderFlags_AlwaysClamp);
				Util::AddTooltip(T(TKEY("middle_layer_lift_hint"), "Lifts or lowers the same moist layer. Broad uplift fills more of the layer before local waves and turrets shape it."));
				changed |= ImGui::SliderFloat(T(TKEY("middle_cumulus_outflow"), "Cloud from rising towers"), &layout.cumulusOutflow, 0.f, 1.f, "%.2f", ImGuiSliderFlags_AlwaysClamp);
				Util::AddTooltip(T(TKEY("middle_cumulus_outflow_hint"), "Cumulus tops and cumulonimbus towers reaching the middle layer feed patches of altocumulus. The patches drift with the middle wind. Set coverage to zero to isolate them."));
				changed |= ImGui::SliderFloat(T(TKEY("middle_stability_bias"), "Layer stability (unstable to stable)"), &layout.stabilityBias, -1.f, 1.f, "%.2f", ImGuiSliderFlags_AlwaysClamp);
				changed |= ImGui::SliderFloat(T(TKEY("middle_optical_density"), "Optical density factor"), &layout.opticalDensity, 0.05f, 2.f, "%.2f", ImGuiSliderFlags_AlwaysClamp);
				ImGui::TreePop();
			}
			if (ImGui::TreeNode(T(TKEY("middle_cells_section"), "Cellular Ac / Lacunosus / Floccus"))) {
				const char* patterns[] = {
					T(TKEY("middle_cell_closed"), "Closed cells (Stratiformis / Mackerel)"),
					T(TKEY("middle_cell_lacunosus"), "Perforated holes (Lacunosus)"),
					T(TKEY("middle_cell_floccus"), "Isolated tufts (Floccus)")
				};
				int pattern = static_cast<int>(std::min(layout.cellPattern, 2u));
				if (ImGui::Combo(T(TKEY("middle_cell_pattern"), "Cellular pattern"), &pattern, patterns, IM_ARRAYSIZE(patterns))) {
					layout.cellPattern = static_cast<uint32_t>(pattern);
					changed = true;
				}
				changed |= ImGui::SliderFloat(T(TKEY("middle_cell_strength"), "Cellular organization"), &layout.cellStrength, 0.f, 1.f);
				changed |= ImGui::SliderFloat(T(TKEY("middle_cell_spacing"), "Element spacing (m)"), &layout.cellSpacingMeters, 180.f, 4000.f, "%.0f", ImGuiSliderFlags_AlwaysClamp);
				ImGui::TreePop();
			}
			if (ImGui::TreeNode(T(TKEY("middle_waves_section"), "Gravity waves & Lenticularis"))) {
				changed |= ImGui::SliderFloat(T(TKEY("middle_band_direction"), "Wavefront normal"), &layout.bandDirection, 0.f, 180.f, "%.0f deg");
				changed |= ImGui::SliderFloat(T(TKEY("middle_band_wavelength"), "Crest-to-crest spacing (m)"), &layout.bandWavelengthMeters, 300.f, 24000.f, "%.0f", ImGuiSliderFlags_AlwaysClamp);
				changed |= ImGui::SliderFloat(T(TKEY("middle_band_bend"), "Wavefront bend"), &layout.bandBend, 0.f, 1.f);
				changed |= ImGui::SliderFloat(T(TKEY("middle_band_coverage"), "Wave band organization"), &layout.bandStrength, 0.f, 1.f);
				changed |= ImGui::SliderFloat(T(TKEY("middle_band_displacement"), "Vertical wave undulation"), &layout.bandUndulation, 0.f, 0.5f);
				changed |= ImGui::SliderFloat(T(TKEY("middle_cross_wave"), "Cross-wave interference"), &layout.crossWaveStrength, 0.f, 1.f);
				changed |= ImGui::SliderFloat(T(TKEY("middle_lenticular_strength"), "Lenticularis standing wave"), &layout.lenticularStrength, 0.f, 1.f);
				if (layout.lenticularStrength > 0.f) {
					changed |= ImGui::SliderFloat(T(TKEY("middle_lenticular_length"), "Lens length (m)"), &layout.lenticularLengthMeters, 1500.f, 16000.f, "%.0f", ImGuiSliderFlags_AlwaysClamp);
					changed |= ImGui::SliderFloat(T(TKEY("middle_lenticular_aspect"), "Lens elongation ratio"), &layout.lenticularAspect, 1.4f, 6.f, "%.1f");
					changed |= ImGui::SliderFloat(T(TKEY("middle_laminar_stacking"), "Laminar stacking (duplicatus)"), &layout.laminarStacking, 0.f, 1.f);
				}
				ImGui::TreePop();
			}
			if (ImGui::TreeNode(T(TKEY("middle_convection_virga_section"), "Turrets, Virga & Mixed-Phase"))) {
				changed |= ImGui::SliderFloat(T(TKEY("middle_turret_strength"), "Castellanus turret emergence"), &layout.turretStrength, 0.f, 1.f);
				if (layout.turretStrength > 0.f) {
					changed |= ImGui::SliderFloat(T(TKEY("middle_turret_spacing"), "Turret spacing (m)"), &layout.turretSpacingMeters, 300.f, 6000.f, "%.0f", ImGuiSliderFlags_AlwaysClamp);
					changed |= ImGui::SliderFloat(T(TKEY("middle_turret_height"), "Turret height above base (m)"), &layout.turretHeightMeters, 200.f, 2800.f, "%.0f", ImGuiSliderFlags_AlwaysClamp);
				}
				changed |= ImGui::SliderFloat(T(TKEY("middle_erosion"), "Turbulence / 3D erosion"), &layout.erosion, 0.f, 1.f);
				changed |= ImGui::SliderFloat(T(TKEY("middle_virga_depth"), "Sub-cloud ice virga depth (m)"), &layout.virgaDepthMeters, 0.f, 2000.f, "%.0f", ImGuiSliderFlags_AlwaysClamp);
				changed |= ImGui::SliderFloat(T(TKEY("middle_virga_density"), "Ice virga intensity"), &layout.virgaDensity, 0.f, 1.f);
				changed |= ImGui::SliderFloat(T(TKEY("middle_glaciation"), "Main-layer glaciation (liquid to ice)"), &layout.glaciation, 0.f, 1.f);
				changed |= ImGui::SliderFloat(T(TKEY("middle_wind_advection"), "Wind advection (0 = stationary lee wave)"), &layout.windAdvectionScale, 0.f, 1.f);
				ImGui::TreePop();
			}

			// Painted middle weather map selector (mirrors low-cloud WeatherMaps workflow).
			const auto selected = std::filesystem::u8path(layout.paintedMap);
			const auto selectedKey = TextureManager::Key(selected);
			const auto* none = T(TKEY("ndf_none"), "None");
			const auto label = TextureManager::Key(selected.parent_path().parent_path()) == TextureManager::Key(kWeatherMapDirectory) ?
			                       Util::PathHelpers::ToUtf8(selected.parent_path().filename()) :
			                       layout.paintedMap;
			if (ImGui::BeginCombo(T(TKEY("middle_painted_map"), "Painted middle weather map"), label.empty() ? none : label.c_str())) {
				static std::vector<std::filesystem::path> assets;
				if (ImGui::IsWindowAppearing())
					assets = ScanPaintedMidWeather();
				if (ImGui::Selectable(none, selected.empty()) && !selected.empty()) {
					layout.paintedMap.clear();
					changed = true;
				}
				for (const auto& file : assets) {
					const auto name = Util::PathHelpers::ToUtf8(file.parent_path().filename());
					const auto key = TextureManager::Key(file);
					ImGui::PushID(key.c_str());
					if (ImGui::Selectable(name.c_str(), selectedKey == key)) {
						layout.paintedMap = Util::PathHelpers::ToUtf8(file);
						textures.LoadTexture(file);
						if (layout.paintedWeight <= 0.f)
							layout.paintedWeight = 1.f;
						changed = true;
					}
					ImGui::PopID();
				}
				ImGui::EndCombo();
			}
			changed |= ImGui::SliderFloat(T(TKEY("middle_painted_weight"), "Painted map influence"), &layout.paintedWeight, 0.f, 1.f);
			Util::Text::WrappedSecondary("%s", T(TKEY("middle_painted_map_hint"), "Install a linear MidWeather.dds (and optional MidWeatherMaterial.dds + MidWeather.json) in Data/Textures/PhysicalSky/WeatherMaps/<name>/."));
			textures.EnsureLoaded(layout.paintedMap);
			if (!layout.paintedMap.empty() && !CloudWeatherManager::IsLinearTexture(textures.Query(layout.paintedMap), 4))
				Util::Text::WrappedWarning("%s", T(TKEY("middle_painted_map_missing"), "Missing or incompatible RGBA DDS. Using procedural middle cloud field."));
			return changed;
		});
}

void CirrusMapManager::DrawSettings(CirrusSettings& cirrus, CloudLightingSettings& lighting, TextureManager& textures)
{
	ImGui::Checkbox(T(TKEY("enable_cirrus"), "Enable Cirrus"), &cirrus.enabled);
	ImGui::SliderFloat(T(TKEY("cirrus_density_scale"), "Cirrus Density Scale"), &cirrus.densityScale, 0.f, 4.f, "%.3f");
	if (auto _tt = Util::HoverTooltipWrapper())
		ImGui::TextWrapped("%s", T(TKEY("cloud_layer_fade_hint"), "Set density to zero to hide this layer in a scene. Density blends smoothly between weathers; keep the layer enabled in the global settings."));
	ImGui::SliderFloat(T(TKEY("cirrus_altitude"), "Cirrus Altitude"), &cirrus.altitude, 1.f, 24000.f, "%.0f m");
	if (auto _tt = Util::HoverTooltipWrapper())
		ImGui::TextWrapped("%s", T(TKEY("cirrus_altitude_hint"), "Height controls the cloud sheet and its atmospheric lighting. It does not extend the low-cloud ray march."));
	if (!SceneWidgetInterceptor::IsArmed()) {
		textures.EnsureLoaded("Data/Textures/PhysicalSky/cirrus.dds");
		if (!CloudWeatherManager::IsLinearTexture(textures.Query("Data/Textures/PhysicalSky/cirrus.dds"), 3))
			Util::Text::WrappedWarning("%s", T(TKEY("cirrus_patterns_missing"), "Cirrus requires a linear RGB cirrus.dds. If it is missing or incompatible, only cirrus is disabled."));
	}
	DrawCirrusWeatherState(cirrus.weather, textures);
	if (ImGui::TreeNode(T(TKEY("cloud_cirrus_phase"), "Cirrus Phase and Scattering"))) {
		ImGui::SliderFloat(T(TKEY("cloud_corona_diameter"), "Corona particle diameter (µm)"), &cirrus.coronaDiameter, 0.f, 60.f, "%.1f", ImGuiSliderFlags_AlwaysClamp);
		if (auto _tt = Util::HoverTooltipWrapper())
			ImGui::TextWrapped("%s", T(TKEY("cloud_corona_diameter_hint"), "Effective particle diameter for diffraction around the sun and moons. Smaller particles produce wider rings. Set to zero to disable the corona for this layer."));
		ImGui::TextWrapped("%s", T(TKEY("cloud_cirrus_phase_desc"), "Cirrus uses an equally weighted, normalized dual-HG phase approximation. Positive G favors forward scattering; negative G favors backward scattering. These parameters affect only cirrus."));
		ImGui::SliderFloat(T(TKEY("cloud_phase_forward"), "Cirrus Forward Phase G"), &lighting.phaseForwardG, 0.f, 0.95f, "%.3f");
		ImGui::SliderFloat(T(TKEY("cloud_phase_backward"), "Cirrus Backward Phase G"), &lighting.phaseBackwardG, -0.95f, 0.f, "%.3f");
		ImGui::SliderFloat(T(TKEY("cloud_cirrus_light_thickness"), "Cirrus Lighting Thickness (m)"), &lighting.cirrusLightThickness, 1.f, 1000.f, "%.3f");
		if (auto _tt = Util::HoverTooltipWrapper())
			ImGui::TextWrapped("%s", T(TKEY("cloud_cirrus_thickness_desc"), "Effective geometric thickness used to estimate the sunlight path through cirrus and its attenuation, especially at grazing angles."));
		ImGui::TreePop();
	}
	if (!SceneWidgetInterceptor::IsArmed() && ImGui::TreeNode(T(TKEY("cirrus_pattern_settings"), "Pattern Scale & Texture"))) {
		ImGui::SliderFloat(T(TKEY("cirrus_uv_size"), "Cirrus UV Size"), &cirrus.uvSize, 0.1f, 32.f, "%.2f x", ImGuiSliderFlags_Logarithmic);
		Util::Text::WrappedSecondary("%s", T(TKEY("cirrus_uv_size_hint"), "Larger values enlarge both weather and detail patterns without changing wind speed. At 1x, weather repeats every 16.384 km and details every 4.29 km. This is a global setting; scenes cannot override it."));
		ImGui::TextUnformatted("Data/Textures/PhysicalSky/cirrus.dds");  // i18n-ignore: file path
		ImGui::TreePop();
	}
}

void MidCloudMapManager::DrawSettings(MidCloudSettings& settings, TextureManager& textures)
{
	ImGui::Checkbox(T(TKEY("middle_enabled"), "Enable middle clouds"), &settings.enabled);
	globals::features::physicalSky.DrawMiddleCloudSpeciesPresets();
	ImGui::SliderFloat(T(TKEY("middle_coverage"), "Middle cloud coverage"), &settings.coverage, 0.f, 1.f, "%.2f");
	ImGui::SliderFloat(T(TKEY("middle_cloud_form"), "Cloud form (As to Ac)"), &settings.cloudForm, 0.f, 1.f, "%.2f");
	ImGui::SliderFloat(T(TKEY("middle_thickness_scale"), "Thickness scale"), &settings.thicknessScale, 0.25f, 2.5f, "%.2f x");
	ImGui::SliderFloat(T(TKEY("middle_density"), "Middle cloud extinction (1/m)"), &settings.densityScale, 0.f, 0.12f, "%.4f");
	if (auto _tt = Util::HoverTooltipWrapper())
		ImGui::TextWrapped("%s", T(TKEY("cloud_layer_fade_hint"), "Set density to zero to hide this layer in a scene. Density blends smoothly between weathers; keep the layer enabled in the global settings."));
	ImGui::SliderFloat(T(TKEY("middle_altitude"), "Middle cloud base"), &settings.altitude, 1000.f, 12000.f, "%.0f m");
	ImGui::SliderFloat(T(TKEY("middle_nvdf_detail"), "Surface detail (NVDF)"), &settings.nvdfDetail, 0.f, 1.f, "%.2f");
	ImGui::SliderFloat(T(TKEY("cloud_corona_diameter"), "Corona particle diameter (µm)"), &settings.coronaDiameter, 0.f, 60.f, "%.1f", ImGuiSliderFlags_AlwaysClamp);
	if (auto _tt = Util::HoverTooltipWrapper())
		ImGui::TextWrapped("%s", T(TKEY("cloud_corona_diameter_hint"), "Effective particle diameter for diffraction around the sun and moons. Smaller particles produce wider rings. Set to zero to disable the corona for this layer."));
	globals::features::physicalSky.DrawCloudWeatherPreview(true);
	DrawMiddleCloudLayout(settings.weather, textures);
}

#undef I18N_KEY_PREFIX
