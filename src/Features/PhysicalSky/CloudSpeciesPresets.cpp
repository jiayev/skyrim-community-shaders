#include "Features/PhysicalSky.h"

#include "CSEditor/EditorWindow.h"
#include "CSEditor/SceneManager/SceneWidgetInterceptor.h"
#include "I18n/I18n.h"
#include "Util.h"

#define I18N_KEY_PREFIX "feature.physical_sky."

namespace
{
	struct CloudSpeciesPreset
	{
		float coverage, cloudType, typeVariation;
		std::array<float, 2> spacing;
		std::array<float, 3> wavelengths;
		std::array<int, 3> noiseTypes;
		float regional = .45f;
		int regionalCells = 3;
		float peakCoverage = 1.f;
		float baseEdge = .18f;
		float inversionHeightMeters = 0.f;
		std::array<float, 3> coverageWeights;
		float secondaryCoverage, updraftOrganization;
		float cellular = 0.f;
		float convection = 0.f;
		float coreFraction = .35f;
		float stormOutflow = .65f;
		std::array<int, 2> stormCells = { 4, 4 };
		uint32_t stratocumulusPattern = 0;
		bool mixedColumns = false;
	};

	// Coverage selects how much of the field condenses. Peak coverage is the
	// amplitude written to R, so a shallow deck can still cover most of the sky.
	constexpr CloudSpeciesPreset stratus{
		.coverage = .94f,
		.cloudType = 0.f,
		.typeVariation = .010f,
		.spacing = { 30000, 38000 },
		.wavelengths = { 36000, 7000, 1600 },
		.noiseTypes = { 1, 1, 0 },
		.regional = .24f,
		.peakCoverage = .54f,
		.coverageWeights = { .78f, .18f, .04f },
		.secondaryCoverage = .06f,
		.updraftOrganization = 0.f,
	};
	constexpr CloudSpeciesPreset stratocumulus{
		.coverage = .87f,
		.cloudType = .028f,
		.typeVariation = .030f,
		.spacing = { 32000, 32000 },
		.wavelengths = { 22000, 2400, 700 },
		.noiseTypes = { 1, 2, 0 },
		.regional = .14f,
		.peakCoverage = .96f,
		.coverageWeights = { .42f, .50f, .08f },
		.secondaryCoverage = 0.f,
		.updraftOrganization = 0.f,
		.cellular = 1.f
	};
	constexpr CloudSpeciesPreset stratocumulusOpen = [] {
		auto preset = stratocumulus;
		preset.coverage = .765f;
		preset.cloudType = .033f;
		preset.typeVariation = .044f;
		preset.peakCoverage = .73f;
		preset.regional = .32f;
		preset.spacing = { 28000, 28000 };
		preset.stratocumulusPattern = 1u;
		return preset;
	}();
	constexpr CloudSpeciesPreset stratocumulusRolls = [] {
		auto preset = stratocumulus;
		preset.coverage = .56f;
		preset.cloudType = .026f;
		preset.typeVariation = .025f;
		preset.peakCoverage = .91f;
		preset.spacing = { 6800, 6800 };
		preset.noiseTypes = { 1, 1, 1 };
		preset.stratocumulusPattern = 2u;
		return preset;
	}();
	constexpr CloudSpeciesPreset nimbostratus{
		.coverage = .97f,
		.cloudType = -.82f,
		.typeVariation = .32f,
		.spacing = { 28000, 30000 },
		.wavelengths = { 45000, 12000, 2400 },
		.noiseTypes = { 1, 1, 0 },
		.regional = .20f,
		.peakCoverage = .96f,
		.coverageWeights = { .86f, .12f, .02f },
		.secondaryCoverage = .05f,
		.updraftOrganization = 0.f,
	};
	// All cumulus species share one physical world spacing and mesoscale
	// organization so clouds grow continuously in place from fractus through
	// humilis and mediocris into towering congestus as moisture and instability rise.
	constexpr CloudSpeciesPreset CumulusStage(float coverage, float instability, float typeVar, float supply, float baseEdge = .17f, float inversionHeightMeters = 0.f)
	{
		return { .coverage = coverage, .cloudType = instability, .typeVariation = typeVar, .spacing = { 2100.f, 1950.f }, .regional = .61f, .regionalCells = 5, .peakCoverage = supply, .baseEdge = baseEdge, .inversionHeightMeters = inversionHeightMeters, .mixedColumns = true };
	}
	constexpr auto fractus = CumulusStage(.50f, .065f, .14f, .42f, .32f);
	constexpr auto humilis = CumulusStage(.55f, .13f, .08f, .80f);
	// A shallow inversion limits feeder ascent in moderately developed cumulus.
	constexpr auto mediocris = CumulusStage(.57f, .37f, .11f, .90f, .17f, 1650.f);
	constexpr auto congestus = CumulusStage(.58f, .90f, .16f, 1.f);
	constexpr CloudSpeciesPreset cumulonimbus{
		.convection = .52f,
		.coreFraction = .48f,
		.stormOutflow = .92f,
		.stormCells = { 1, 1 }
	};
	constexpr CloudSpeciesPreset mixedLowClouds{
		.coverage = .72f,
		.cloudType = 0.f,
		.typeVariation = 1.f,
		.spacing = { 3200.f, 2800.f },
		.mixedColumns = true,
	};

	SceneBlend PresetLayout(const CloudSpeciesPreset& preset, SceneBlend layout)
	{
		// Preserve each endpoint's seed, paint asset and blend weight, including inherited weather transitions.
		if (layout.states.empty() || std::ranges::none_of(layout.states, [](const json& state) { return state.at("weight") > 0.f; }))
			layout.states = json::array({ { { "weight", 1.f }, { "value", CloudWeatherLayout{} } } });
		json shape;
		if (preset.convection > 0.f) {
			shape = { { "stormCells", preset.stormCells }, { "stormEdge", .24f }, { "coreFraction", preset.coreFraction }, { "stormOutflow", preset.stormOutflow },
				{ "stormWidthMeters", 8000.f }, { "anvilLengthMeters", 20000.f }, { "stormNoiseWavelengthMeters", 18000.f }, { "stormNoiseType", -1 } };
		} else if (preset.mixedColumns) {
			shape = { { "mixedColumns", true }, { "cellSpacingMeters", preset.spacing }, { "peakCoverage", preset.peakCoverage },
				{ "baseEdge", preset.baseEdge }, { "regionalCoverageStrength", preset.regional }, { "regionalCells", preset.regionalCells },
				{ "liftedLayerDepthMeters", 0.f }, { "inversionHeightMeters", preset.inversionHeightMeters } };
		} else {
			shape = { { "mixedColumns", preset.mixedColumns }, { "cellSpacingMeters", preset.spacing }, { "noiseWavelengthMeters", preset.wavelengths },
				{ "noiseTypes", preset.noiseTypes }, { "baseEdge", preset.baseEdge }, { "coverageWeights", preset.coverageWeights }, { "regionalCells", preset.regionalCells },
				{ "secondaryCoverage", preset.secondaryCoverage }, { "regionalCoverageStrength", preset.regional }, { "peakCoverage", preset.peakCoverage },
				{ "fragmentShear", 0.f },
				{ "cellular", preset.cellular }, { "stratocumulusPattern", preset.stratocumulusPattern }, { "cellularOpening", -1.f },
				{ "updraftOrganization", preset.updraftOrganization }, { "towerGrowth", 0.f } };
		}
		for (auto& state : layout.states)
			state.at("value").update(shape);
		return layout;
	}

	bool ApplyCloudSpecies(PhysicalSky::Settings& settings, const CloudSpeciesPreset& preset)
	{
		using Identity = SceneSettingsManager::SettingIdentity;
		static const Identity layoutId{ "PhysicalSky", { "cloudWeather" }, "layout" };
		auto* manager = SceneSettingsManager::GetSingleton();
		const auto* armed = SceneWidgetInterceptor::GetArmedContext();
		const bool scene = armed && !armed->baseline;
		auto& weather = settings.cloudWeather;
		SceneBlend layout;
		if (scene) {
			const auto current = manager->GetContextValueForEdit(armed->contextId, layoutId);
			if (!current || !SceneBlend::IsValid(*current))
				return false;
			layout = current->get<SceneBlend>();
		} else {
			const auto* base = manager->FindAppliedBaseline(layoutId);
			layout = base ? base->get<SceneBlend>() : weather.layout;
		}
		layout = PresetLayout(preset, std::move(layout));

		std::map<Identity, json> values;
		const auto set = [&](Identity id, float& member, float value) {
			if (scene) {
				values.emplace(std::move(id), value);
			} else {
				member = value;
				manager->RecordBaselineEdit(id, value);
			}
		};
		if (preset.convection > 0.f) {
			set({ "PhysicalSky", { "cloudWeather" }, "convection" }, weather.convection, preset.convection);
		} else {
			set({ "PhysicalSky", { "cloudWeather" }, "coverage" }, weather.coverage, preset.coverage);
			set({ "PhysicalSky", { "cloudWeather" }, "cloudType" }, weather.cloudType, preset.cloudType);
			set({ "PhysicalSky", { "cloudWeather" }, "typeVariation" }, weather.typeVariation, preset.typeVariation);
		}
		if (scene) {
			values.emplace(layoutId, layout);
			return manager->ApplyContextPreset(armed->contextId, values);
		}
		weather.layout = std::move(layout);
		manager->RecordBaselineEdit(layoutId, weather.layout);
		return true;
	}
}

void PhysicalSky::DrawCloudSpeciesPresets()
{
	if (!ImGui::BeginCombo(T(TKEY("cloud_species_preset"), "Cloud species preset"),
			T(TKEY("cloud_species_choose"), "Choose a species to apply…"), ImGuiComboFlags_HeightLarge)) {
		Util::AddTooltip(T(TKEY("cloud_species_hint"), "Applies the species to the low cloud generator. Preserves the pattern seeds, selected map and its influence. You can edit the parameters afterwards."));
		return;
	}
	const auto option = [&](const char* name, const CloudSpeciesPreset& preset) {
		if (ImGui::Selectable(name) && !ApplyCloudSpecies(settings, preset))
			EditorWindow::GetSingleton()->ShowNotification(T(TKEY("cloud_species_apply_failed"), "Could not apply the cloud species to this scene."));
	};
	option(T(TKEY("cloud_species_mixed_low"), "Mixed low clouds"), mixedLowClouds);
	option(T(TKEY("cloud_species_stratus"), "Stratus"), stratus);
	option(T(TKEY("cloud_species_stratocumulus"), "Stratocumulus (closed cells)"), stratocumulus);
	option(T(TKEY("cloud_species_stratocumulus_open"), "Stratocumulus (open cells)"), stratocumulusOpen);
	option(T(TKEY("cloud_species_stratocumulus_rolls"), "Stratocumulus undulatus"), stratocumulusRolls);
	option(T(TKEY("cloud_species_nimbostratus"), "Nimbostratus"), nimbostratus);
	option(T(TKEY("cloud_species_fractus"), "Cumulus fractus"), fractus);
	option(T(TKEY("cloud_species_humilis"), "Cumulus humilis"), humilis);
	option(T(TKEY("cloud_species_mediocris"), "Cumulus mediocris"), mediocris);
	option(T(TKEY("cloud_species_congestus"), "Cumulus congestus"), congestus);
	option(T(TKEY("cloud_species_cumulonimbus"), "Cumulonimbus"), cumulonimbus);
	ImGui::EndCombo();
}

namespace
{
	struct MidCloudSpeciesPreset
	{
		float coverage = 0.58f;
		float cloudForm = 0.62f;
		float thicknessScale = 1.f;
		float coronaDiameter = 14.f;
		float systemWavelengthMeters = 48000.f;
		float patchWavelengthMeters = 14000.f;
		float regionalContrast = 0.45f;
		float edgeSoftness = 0.22f;
		float cellSpacingMeters = 850.f;
		float cellStrength = 0.45f;
		uint32_t cellPattern = 0;
		float bandWavelengthMeters = 2600.f;
		float bandBend = 0.30f;
		float bandStrength = 0.30f;
		float bandUndulation = 0.12f;
		float crossWaveStrength = 0.f;
		float lenticularStrength = 0.f;
		float lenticularLengthMeters = 6500.f;
		float lenticularAspect = 2.8f;
		float laminarStacking = 0.f;
		float turretStrength = 0.f;
		float turretSpacingMeters = 2000.f;
		float turretHeightMeters = 1800.f;
		float baseThicknessMeters = 480.f;
		float opticalDensity = 0.55f;
		float erosion = 0.42f;
		float virgaDepthMeters = 250.f;
		float virgaDensity = 0.15f;
		float glaciation = 0.18f;
		float windAdvectionScale = 1.f;
		float cumulusOutflow = 0.f;
	};

	// Distances are in metres. Observational references for the elements, wave
	// trains and moist layers are collected in docs/physical-sky/middle-cloud-observations.md.
	constexpr MidCloudSpeciesPreset midMixed{
		.coverage = 0.52f,
		.cloudForm = 0.72f,
		.coronaDiameter = 14.f,
		.systemWavelengthMeters = 42000.f,
		.patchWavelengthMeters = 13000.f,
		.regionalContrast = 0.72f,
		.edgeSoftness = 0.14f,
		.cellSpacingMeters = 540.f,
		.cellStrength = 0.54f,
		.bandWavelengthMeters = 1500.f,
		.bandBend = 0.42f,
		.bandStrength = 0.22f,
		.bandUndulation = 0.12f,
		.baseThicknessMeters = 320.f,
		.opticalDensity = 0.64f,
		.erosion = 0.48f,
		.virgaDepthMeters = 320.f,
		.virgaDensity = 0.16f,
		.glaciation = 0.14f,
		.cumulusOutflow = 0.58f,
	};

	// Independent moisture is off. Only active parents and their advected
	// remnants supply this layer, even when regional weather is disabled.
	constexpr MidCloudSpeciesPreset midAcFromTowers{
		.coverage = 0.f,
		.cloudForm = 0.82f,
		.cellSpacingMeters = 420.f,
		.baseThicknessMeters = 260.f,
		.virgaDepthMeters = 0.f,
		.virgaDensity = 0.f,
		.cumulusOutflow = 1.f,
	};

	constexpr MidCloudSpeciesPreset midAsTranslucidus{
		.coverage = 0.86f,
		.cloudForm = 0.06f,
		.coronaDiameter = 18.f,
		.systemWavelengthMeters = 64000.f,
		.patchWavelengthMeters = 20000.f,
		.regionalContrast = 0.48f,
		.edgeSoftness = 0.32f,
		.cellSpacingMeters = 1800.f,
		.cellStrength = 0.00f,
		.bandWavelengthMeters = 7500.f,
		.bandBend = 0.42f,
		.bandStrength = 0.14f,
		.bandUndulation = 0.06f,
		.baseThicknessMeters = 1050.f,
		.opticalDensity = 0.075f,
		.erosion = 0.12f,
		.virgaDepthMeters = 360.f,
		.virgaDensity = 0.14f,
		.glaciation = 0.68f,
	};

	constexpr MidCloudSpeciesPreset midAsOpacus{
		.coverage = 0.96f,
		.cloudForm = 0.10f,
		.coronaDiameter = 0.f,
		.systemWavelengthMeters = 68000.f,
		.patchWavelengthMeters = 18000.f,
		.regionalContrast = 0.44f,
		.edgeSoftness = 0.26f,
		.cellSpacingMeters = 1800.f,
		.cellStrength = 0.00f,
		.bandWavelengthMeters = 6200.f,
		.bandBend = 0.44f,
		.bandStrength = 0.18f,
		.bandUndulation = 0.12f,
		.baseThicknessMeters = 2200.f,
		.opticalDensity = 0.36f,
		.erosion = 0.18f,
		.virgaDepthMeters = 1100.f,
		.virgaDensity = 0.52f,
		.glaciation = 0.80f,
	};

	constexpr MidCloudSpeciesPreset midAcPerlucidus{
		.coverage = 0.65f,
		.cloudForm = 0.86f,
		.coronaDiameter = 14.f,
		.systemWavelengthMeters = 40000.f,
		.patchWavelengthMeters = 12500.f,
		.regionalContrast = 0.64f,
		.edgeSoftness = 0.13f,
		.cellSpacingMeters = 390.f,
		.cellStrength = 0.90f,
		.cellPattern = 0u,
		.bandWavelengthMeters = 1050.f,
		.bandBend = 0.40f,
		.bandStrength = 0.28f,
		.bandUndulation = 0.10f,
		.baseThicknessMeters = 260.f,
		.opticalDensity = 0.76f,
		.erosion = 0.52f,
		.virgaDepthMeters = 0.f,
		.virgaDensity = 0.f,
		.glaciation = 0.05f,
	};

	constexpr MidCloudSpeciesPreset midAcOpacus{
		.coverage = 0.82f,
		.cloudForm = 0.82f,
		.coronaDiameter = 16.f,
		.systemWavelengthMeters = 46000.f,
		.patchWavelengthMeters = 14000.f,
		.regionalContrast = 0.76f,
		.edgeSoftness = 0.13f,
		.cellSpacingMeters = 680.f,
		.cellStrength = 0.68f,
		.cellPattern = 0u,
		.bandWavelengthMeters = 2400.f,
		.bandBend = 0.65f,
		.bandStrength = 0.06f,
		.bandUndulation = 0.14f,
		.baseThicknessMeters = 660.f,
		.opticalDensity = 0.66f,
		.erosion = 0.58f,
		.virgaDepthMeters = 420.f,
		.virgaDensity = 0.20f,
		.glaciation = 0.15f,
	};

	constexpr MidCloudSpeciesPreset midAcUndulatus{
		.coverage = 0.56f,
		.cloudForm = 0.78f,
		.coronaDiameter = 14.f,
		.systemWavelengthMeters = 48000.f,
		.patchWavelengthMeters = 16000.f,
		.regionalContrast = 0.66f,
		.edgeSoftness = 0.14f,
		.cellSpacingMeters = 360.f,
		.cellStrength = 0.64f,
		.cellPattern = 0u,
		.bandWavelengthMeters = 2400.f,  // Landsat 2 banded Ac: about 10-15 bands across 30 km.
		.bandBend = 0.56f,
		.bandStrength = 0.80f,
		.bandUndulation = 0.24f,
		.crossWaveStrength = 0.08f,
		.baseThicknessMeters = 230.f,
		.opticalDensity = 0.68f,
		.erosion = 0.44f,
		.virgaDepthMeters = 0.f,
		.virgaDensity = 0.f,
		.glaciation = 0.05f,
	};

	constexpr MidCloudSpeciesPreset midAcLacunosus{
		.coverage = 0.66f,
		.cloudForm = 0.68f,
		.coronaDiameter = 14.f,
		.systemWavelengthMeters = 42000.f,
		.patchWavelengthMeters = 13500.f,
		.regionalContrast = 0.62f,
		.edgeSoftness = 0.13f,
		.cellSpacingMeters = 520.f,
		.cellStrength = 0.92f,
		.cellPattern = 1u,
		.bandWavelengthMeters = 1600.f,
		.bandBend = 0.38f,
		.bandStrength = 0.12f,
		.bandUndulation = 0.06f,
		.baseThicknessMeters = 170.f,
		.opticalDensity = 0.44f,
		.erosion = 0.56f,
		.virgaDepthMeters = 440.f,
		.virgaDensity = 0.24f,
		.glaciation = 0.14f,
	};

	constexpr MidCloudSpeciesPreset midAcLenticularis{
		.coverage = 0.54f,
		.cloudForm = 0.46f,
		.coronaDiameter = 12.f,
		.systemWavelengthMeters = 48000.f,
		.patchWavelengthMeters = 18000.f,
		.regionalContrast = 0.52f,
		.edgeSoftness = 0.15f,
		.cellSpacingMeters = 900.f,
		.cellStrength = 0.f,
		.bandWavelengthMeters = 10000.f,  // PYREX IOP3 horizontal lee-wave wavelengths of 7-14 km.
		.bandBend = 0.42f,
		.bandStrength = 0.f,
		.bandUndulation = 0.34f,
		.lenticularStrength = 0.98f,
		.lenticularLengthMeters = 13500.f,
		.lenticularAspect = 3.5f,
		.laminarStacking = 0.88f,
		.baseThicknessMeters = 460.f,
		.opticalDensity = 0.46f,
		.erosion = 0.03f,
		.virgaDepthMeters = 0.f,
		.virgaDensity = 0.f,
		.glaciation = 0.f,
		.windAdvectionScale = 0.05f,
	};

	constexpr MidCloudSpeciesPreset midAcCastellanus{
		.coverage = 0.54f,
		.cloudForm = 0.94f,
		.coronaDiameter = 16.f,
		.systemWavelengthMeters = 44000.f,
		.patchWavelengthMeters = 13500.f,
		.regionalContrast = 0.64f,
		.edgeSoftness = 0.13f,
		.cellSpacingMeters = 480.f,
		.cellStrength = 0.14f,
		.bandWavelengthMeters = 2800.f,
		.bandBend = 0.38f,
		.bandStrength = 0.12f,
		.bandUndulation = 0.04f,
		.turretStrength = 0.96f,
		.turretSpacingMeters = 560.f,
		.turretHeightMeters = 800.f,
		.baseThicknessMeters = 220.f,
		.opticalDensity = 0.72f,
		.erosion = 0.86f,
		.virgaDepthMeters = 720.f,
		.virgaDensity = 0.36f,
		.glaciation = 0.12f,
	};

	constexpr MidCloudSpeciesPreset midAcFloccus{
		.coverage = 0.54f,
		.cloudForm = 0.88f,
		.coronaDiameter = 14.f,
		.systemWavelengthMeters = 42000.f,
		.patchWavelengthMeters = 13000.f,
		.regionalContrast = 0.66f,
		.edgeSoftness = 0.13f,
		.cellSpacingMeters = 460.f,
		.cellStrength = 0.94f,
		.cellPattern = 2u,
		.bandWavelengthMeters = 1800.f,
		.bandBend = 0.38f,
		.bandStrength = 0.10f,
		.bandUndulation = 0.05f,
		.baseThicknessMeters = 280.f,
		.opticalDensity = 0.72f,
		.erosion = 0.82f,
		.virgaDepthMeters = 1400.f,
		.virgaDensity = 0.85f,
		.glaciation = 0.24f,
	};

	SceneBlend MidPresetLayout(const MidCloudSpeciesPreset& preset, SceneBlend weather)
	{
		if (weather.states.empty() || std::ranges::none_of(weather.states, [](const json& state) { return state.at("weight") > 0.f; }))
			weather.states = json::array({ { { "weight", 1.f }, { "value", MidCloudLayout{} } } });
		// Preserve each endpoint's seed, bandDirection, paintedMap and blend weight.
		const json shape = {
			{ "systemWavelengthMeters", preset.systemWavelengthMeters },
			{ "patchWavelengthMeters", preset.patchWavelengthMeters },
			{ "regionalContrast", preset.regionalContrast },
			{ "edgeSoftness", preset.edgeSoftness },
			{ "cellSpacingMeters", preset.cellSpacingMeters },
			{ "cellStrength", preset.cellStrength },
			{ "cellPattern", preset.cellPattern },
			{ "stabilityBias", 0.f },
			{ "cumulusOutflow", preset.cumulusOutflow },
			{ "bandWavelengthMeters", preset.bandWavelengthMeters },
			{ "bandBend", preset.bandBend },
			{ "bandStrength", preset.bandStrength },
			{ "bandUndulation", preset.bandUndulation },
			{ "crossWaveStrength", preset.crossWaveStrength },
			{ "lenticularStrength", preset.lenticularStrength },
			{ "lenticularLengthMeters", preset.lenticularLengthMeters },
			{ "lenticularAspect", preset.lenticularAspect },
			{ "laminarStacking", preset.laminarStacking },
			{ "turretStrength", preset.turretStrength },
			{ "turretSpacingMeters", preset.turretSpacingMeters },
			{ "turretHeightMeters", preset.turretHeightMeters },
			{ "baseThicknessMeters", preset.baseThicknessMeters },
			{ "opticalDensity", preset.opticalDensity },
			{ "erosion", preset.erosion },
			{ "virgaDepthMeters", preset.virgaDepthMeters },
			{ "virgaDensity", preset.virgaDensity },
			{ "glaciation", preset.glaciation },
			{ "windAdvectionScale", preset.windAdvectionScale },
		};
		for (auto& state : weather.states)
			state.at("value").update(shape);
		return weather;
	}

	bool ApplyMidCloudSpecies(PhysicalSky::Settings& settings, const MidCloudSpeciesPreset& preset)
	{
		using Identity = SceneSettingsManager::SettingIdentity;
		static const Identity weatherId{ "PhysicalSky", { "cloudLayer", "middle" }, "weather" };
		auto* manager = SceneSettingsManager::GetSingleton();
		const auto* armed = SceneWidgetInterceptor::GetArmedContext();
		const bool scene = armed && !armed->baseline;
		auto& middle = settings.cloudLayer.middle;
		SceneBlend weather;
		if (scene) {
			const auto current = manager->GetContextValueForEdit(armed->contextId, weatherId);
			if (!current || !SceneBlend::IsValid(*current))
				return false;
			weather = current->get<SceneBlend>();
		} else {
			const auto* base = manager->FindAppliedBaseline(weatherId);
			weather = base ? base->get<SceneBlend>() : middle.weather;
		}
		weather = MidPresetLayout(preset, std::move(weather));

		std::map<Identity, json> values;
		const auto set = [&](Identity id, float& member, float value) {
			if (scene) {
				values.emplace(std::move(id), value);
			} else {
				member = value;
				manager->RecordBaselineEdit(id, value);
			}
		};
		set({ "PhysicalSky", { "cloudLayer", "middle" }, "coverage" }, middle.coverage, preset.coverage);
		set({ "PhysicalSky", { "cloudLayer", "middle" }, "cloudForm" }, middle.cloudForm, preset.cloudForm);
		set({ "PhysicalSky", { "cloudLayer", "middle" }, "thicknessScale" }, middle.thicknessScale, preset.thicknessScale);
		set({ "PhysicalSky", { "cloudLayer", "middle" }, "coronaDiameter" }, middle.coronaDiameter, preset.coronaDiameter);
		if (scene) {
			values.emplace(weatherId, weather);
			return manager->ApplyContextPreset(armed->contextId, values);
		}
		middle.weather = std::move(weather);
		manager->RecordBaselineEdit(weatherId, middle.weather);
		return true;
	}
}

void PhysicalSky::DrawMiddleCloudSpeciesPresets()
{
	if (!ImGui::BeginCombo(T(TKEY("middle_species_preset"), "Middle cloud species preset"),
			T(TKEY("cloud_species_choose"), "Choose a species to apply…"), ImGuiComboFlags_HeightLarge)) {
		Util::AddTooltip(T(TKEY("middle_species_hint"), "Applies a meteorological middle-cloud species to the generator. Preserves the seed, wave direction, painted map and blend weight. You can edit all parameters afterwards."));
		return;
	}
	const auto option = [&](const char* name, const MidCloudSpeciesPreset& preset) {
		if (ImGui::Selectable(name) && !ApplyMidCloudSpecies(settings, preset))
			EditorWindow::GetSingleton()->ShowNotification(T(TKEY("cloud_species_apply_failed"), "Could not apply the cloud species to this scene."));
	};
	option(T(TKEY("middle_species_mixed"), "Mixed middle clouds"), midMixed);
	option(T(TKEY("middle_species_as_translucidus"), "Altostratus translucidus"), midAsTranslucidus);
	option(T(TKEY("middle_species_as_opacus"), "Altostratus opacus"), midAsOpacus);
	option(T(TKEY("middle_species_ac_from_towers"), "Altocumulus from cumulus or storm towers"), midAcFromTowers);
	option(T(TKEY("middle_species_ac_perlucidus"), "Altocumulus stratiformis (perlucidus)"), midAcPerlucidus);
	option(T(TKEY("middle_species_ac_opacus"), "Altocumulus stratiformis (opacus)"), midAcOpacus);
	option(T(TKEY("middle_species_ac_undulatus"), "Altocumulus undulatus (waves)"), midAcUndulatus);
	option(T(TKEY("middle_species_ac_lacunosus"), "Altocumulus lacunosus (perforated)"), midAcLacunosus);
	option(T(TKEY("middle_species_ac_lenticularis"), "Altocumulus lenticularis (standing wave)"), midAcLenticularis);
	option(T(TKEY("middle_species_ac_castellanus"), "Altocumulus castellanus (turrets)"), midAcCastellanus);
	option(T(TKEY("middle_species_ac_floccus"), "Altocumulus floccus (with virga)"), midAcFloccus);
	ImGui::EndCombo();
}
