#include "Features/PhysicalSky.h"

#include "Deferred.h"
#include "Features/CloudShadows.h"
#include "Features/PostProcessing/RasterPass.h"
#include "Features/TerrainShadows.h"
#include "Features/ViewAtmosphere.h"
#include "State.h"
#include "Util.h"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <imgui.h>
#include <limits>
#include <numbers>
#include <vector>

namespace
{
	constexpr float KilometersToGameUnits(float value) { return value / Util::Units::GAME_UNIT_TO_KM; }

	bool WeatherEmitterBelowHorizon(const float3& a_eye, const float3& a_direction, float a_range, float a_planetRadius, float a_discRadius)
	{
		// Bound every point in the traced region using a sphere around the eye.
		// When the upper projection is negative, the largest possible radius
		// gives the largest light cosine and the weakest horizon occlusion.
		const float maxRadius = std::max(a_eye.Length() + a_range, 1.f);
		const float maxProjection = a_eye.Dot(a_direction) + a_range * a_direction.Length();
		const float sinHorizon = std::clamp(a_planetRadius / maxRadius, 0.f, 1.f);
		const float cosHorizon = -std::sqrt(std::max(0.f, 1.f - sinHorizon * sinHorizon));
		const float discWidth = std::max(std::sin(a_discRadius), 1e-6f);
		// Keep a margin for floating-point error in the shader's horizon test.
		return maxProjection < (cosHorizon - discWidth - 1e-5f) * maxRadius;
	}

	struct CloudMsQuadrature
	{
		std::array<double, 32> nodes, weights;

		CloudMsQuadrature()
		{
			for (uint32_t i = 0; i < nodes.size(); ++i) {
				double x = std::cos(std::numbers::pi * (i + 0.75) / (nodes.size() + 0.5));
				double derivative = 0.0;
				for (uint32_t iteration = 0; iteration < 16; ++iteration) {
					double previous = 1.0, current = x;
					for (uint32_t degree = 2; degree <= nodes.size(); ++degree) {
						const double next = ((2.0 * degree - 1.0) * x * current - (degree - 1.0) * previous) / degree;
						previous = current;
						current = next;
					}
					derivative = nodes.size() * (x * current - previous) / (x * x - 1.0);
					const double step = current / derivative;
					x -= step;
					if (std::abs(step) < 1e-14)
						break;
				}
				nodes[i] = 0.5 * (x + 1.0);
				weights[i] = 1.0 / ((1.0 - x * x) * derivative * derivative);
			}
		}
	};

	struct CloudMiePhase
	{
		float4 coefficients;

		explicit CloudMiePhase(float diameter)
		{
			const float d = std::isfinite(diameter) ? std::clamp(diameter, 5.f, 50.f) : 20.f;
			// Jendersie and d'Eon (2023), mean water-droplet diameter in micrometers.
			coefficients = {
				std::exp(-0.0990567f / (d - 1.67154f)),
				std::exp(-2.20679f / (d + 3.91029f) - 0.428934f),
				std::exp(3.62489f - 8.29288f / (d + 5.52825f)),
				std::exp(-0.599085f / (d - 0.641583f) - 0.665888f)
			};
		}

		double MeanCosine() const
		{
			const double g = coefficients.y;
			const double alpha = coefficients.z;
			const double meanDraine = g * (1.0 + alpha * (3.0 + 2.0 * g * g) / 5.0) /
			                          (1.0 + alpha * (1.0 + 2.0 * g * g) / 3.0);
			return std::lerp(static_cast<double>(coefficients.x), meanDraine, static_cast<double>(coefficients.w));
		}

		float4 AmbientPhase(float albedo) const
		{
			const double g = coefficients.y;
			const double g2 = g * g;
			const double alpha = coefficients.z;
			const double secondDraine = (g2 + alpha * (2.0 / 15.0 + 11.0 * g2 / 21.0 + 12.0 * g2 * g2 / 35.0)) /
			                            (1.0 + alpha * (1.0 + 2.0 * g2) / 3.0);
			const double first = MeanCosine();
			const double second = std::lerp(double(coefficients.x) * coefficients.x, secondDraine, double(coefficients.w));
			double fraction = first * first;
			double a = (first - fraction) / (1.0 - fraction);
			double b = (second - fraction) / (1.0 - fraction);
			const double vertex = b > 0.0 ? std::clamp(-a / (5.0 * b), -1.0, 1.0) : -1.0;
			if (b < 0.0 || 1.0 + 3.0 * a * vertex + 2.5 * b * (3.0 * vertex * vertex - 1.0) < 0.0) {
				fraction = std::max(0.0, (3.0 * first - 1.0) / 2.0);
				a = (first - fraction) / (1.0 - fraction);
				b = 0.0;
			}
			const double extinction = 1.0 - albedo * fraction;
			return { float(extinction), float(albedo * (1.0 - fraction) / extinction), float(std::sqrt(a)), float(std::sqrt(b)) };
		}

		double Evaluate4Pi(double cosine) const
		{
			const auto hg = [cosine](double g) {
				const double complement = 1.0 - g;
				const double denominator = complement * complement + 2.0 * g * (1.0 - cosine);
				return complement * (1.0 + g) / (denominator * std::sqrt(denominator));
			};
			const double g = coefficients.y;
			const double alpha = coefficients.z;
			const double draine = hg(g) * (1.0 + alpha * cosine * cosine) /
			                      (1.0 + alpha * (1.0 + 2.0 * g * g) / 3.0);
			return std::lerp(hg(coefficients.x), draine, static_cast<double>(coefficients.w));
		}
	};

	const std::array<float4, PhysicalSky::kCloudMsCalibrationSize>& CloudMsCoefficients(float albedo, const CloudMiePhase& phase)
	{
		static const CloudMsQuadrature quadrature;
		struct Integral
		{
			double depth, densityScale;
			std::array<double, 32> powers, weights, depths;
		};
		// Integrate a power-law boundary profile with finite-slab escape.
		static const auto integrals = [] {
			std::array<std::array<Integral, 4>, PhysicalSky::kCloudMsCalibrationSize> result{};
			for (uint32_t i = 0; i < result.size(); ++i) {
				const double referenceDepth = std::exp2(-12.0 + 0.5 * i);
				for (uint32_t j = 0; j < 4; ++j) {
					const double exponent = 0.35 + 0.1 * j;
					auto& integral = result[i][j];
					integral.depth = referenceDepth * std::tgamma(0.5) * std::tgamma(exponent + 1.0) / std::tgamma(exponent + 1.5);
					integral.densityScale = std::pow(referenceDepth / (exponent + 1.0), exponent / (exponent + 1.0));
					const double range = std::min(integral.depth, 40.0);
					for (uint32_t n = 0; n < quadrature.nodes.size(); ++n) {
						const double u = quadrature.nodes[n];
						const double depth = range * u * u;
						double escape = 0.0;
						for (uint32_t m = 0; m < quadrature.nodes.size(); ++m)
							escape += quadrature.weights[m] * std::exp(-depth / quadrature.nodes[m]);
						integral.depths[n] = depth;
						integral.powers[n] = std::pow(depth, exponent / (exponent + 1.0));
						integral.weights[n] = quadrature.weights[n] * range * u * escape;
					}
				}
			}
			return result;
		}();
		static std::array<float, 5> previous = { -1.f, 0.f, 0.f, 0.f, 0.f };
		static std::array<float4, PhysicalSky::kCloudMsCalibrationSize> coefficients{};
		const auto& fit = phase.coefficients;
		const std::array<float, 5> parameters = { albedo, fit.x, fit.y, fit.z, fit.w };
		if (parameters == previous)
			return coefficients;
		previous = parameters;
		const double omega = albedo;
		const double transport = 1.0 - omega * phase.MeanCosine();
		const double ratio = std::sqrt((1.0 - omega) / transport);
		const double reflectance = (1.0 - ratio) / (1.0 + ratio);
		const double attenuation = std::sqrt((1.0 - omega) * transport);
		std::array<double, 32> singleWeights{};
		for (uint32_t n = 0; n < quadrature.nodes.size(); ++n) {
			const double mu = quadrature.nodes[n];
			singleWeights[n] = quadrature.weights[n] * 0.5 * omega * phase.Evaluate4Pi(-mu) * mu / (1.0 + mu);
		}
		for (uint32_t i = 0; i < coefficients.size(); ++i) {
			std::array<float, 4> row{};
			for (uint32_t j = 0; j < row.size(); ++j) {
				const auto& integral = integrals[i][j];
				std::array<double, 32> transportWeights{};
				for (uint32_t n = 0; n < quadrature.nodes.size(); ++n)
					transportWeights[n] = integral.weights[n] * std::exp(-transport * integral.depths[n]);
				const double loss = -std::expm1(-2.0 * attenuation * integral.depth);
				const double total = reflectance * loss / (1.0 - reflectance * reflectance * (1.0 - loss));
				double single = 0.0;
				for (uint32_t n = 0; n < quadrature.nodes.size(); ++n) {
					const double mu = quadrature.nodes[n];
					single += singleWeights[n] * -std::expm1(-(1.0 + 1.0 / mu) * integral.depth);
				}
				if (total <= single)
					continue;
				double lower = 0.0, upper = 20.0;
				double maximum = 0.0;
				for (uint32_t n = 0; n < quadrature.nodes.size(); ++n) {
					const double transmission = std::exp(-upper * integral.powers[n]);
					maximum += omega * transportWeights[n] * omega * (1.0 - transmission) / (1.0 - omega + omega * transmission);
				}
				// Strong absorption can put the two-flux target outside the local closure's range.
				if (total - single >= maximum) {
					row[j] = static_cast<float>(upper * integral.densityScale);
					continue;
				}
				double amplitude = 1.0;
				for (uint32_t iteration = 0; iteration < 20; ++iteration) {
					double multiple = 0.0, derivative = 0.0;
					for (uint32_t n = 0; n < quadrature.nodes.size(); ++n) {
						const double transmission = std::exp(-amplitude * integral.powers[n]);
						const double denominator = 1.0 - omega + omega * transmission;
						const double gain = omega * (1.0 - transmission) / denominator;
						multiple += omega * transportWeights[n] * gain;
						derivative += omega * transportWeights[n] * omega * transmission * integral.powers[n] / (denominator * denominator);
					}
					const double error = multiple - (total - single);
					if (std::abs(error) < 1e-9)
						break;
					if (error < 0.0)
						lower = amplitude;
					else
						upper = amplitude;
					const double candidate = amplitude - error / std::max(derivative, 1e-20);
					amplitude = candidate > lower && candidate < upper ? candidate : 0.5 * (lower + upper);
				}
				row[j] = static_cast<float>(amplitude * integral.densityScale);
			}
			coefficients[i] = { row[0], row[1], row[2], row[3] };
		}
		return coefficients;
	}

	float2 CloudVelocity(float2 velocity)
	{
		const float speed = std::hypot(velocity.x, velocity.y);
		if (!std::isfinite(speed))
			return {};
		return velocity * (speed > 80.f ? 80.f / speed : 1.f);
	}

	float CloudUnitParameter(float value)
	{
		return std::isfinite(value) ? std::clamp(value, 0.f, 1.f) : 0.f;
	}

	bool IsVolumeTexture(ID3D11ShaderResourceView* srv)
	{
		if (!srv)
			return false;
		D3D11_SHADER_RESOURCE_VIEW_DESC desc{};
		srv->GetDesc(&desc);
		return desc.ViewDimension == D3D11_SRV_DIMENSION_TEXTURE3D && CloudWeatherManager::IsLinearFormat(desc.Format, 4);
	}

	constexpr DXGI_FORMAT kHistoryRadianceFormat = DXGI_FORMAT_R16G16B16A16_FLOAT;
	constexpr UINT kWeatherAmbientBands = 8, kWeatherAmbientSkyHeights = 5;
	constexpr UINT kWeatherAmbientBoundaryWidth = 32, kWeatherAmbientBoundaryDepth = 8;
	constexpr UINT kWeatherSunWidth = 224;
	constexpr UINT kSunColumnWidth = 128, kSunColumnHeight = 96, kSunColumnDepth = 128;
	constexpr UINT kSunColumnFineWidth = 64;
	constexpr UINT kSunColumnRowBatches = 16;
	constexpr UINT kSunColumnBlendFrames = 8;
	constexpr float kSunColumnSpacing = 128.f;  // metres
	constexpr float kSunColumnFineSpacing = 32.f;
	static_assert(kSunColumnHeight % kSunColumnRowBatches == 0);
	static_assert(kSunColumnDepth == 128);  // One lane per depth slice in buildWeatherSunColumns.
	constexpr UINT kWeatherSeedStride = 2;
	static_assert(kWeatherSunWidth % (8 * kWeatherSeedStride) == 0);
	constexpr UINT kWeatherCloudBoundsSize = CloudWeatherManager::kMapSize / 4u;
	static_assert(kWeatherCloudBoundsSize == 128);

	namespace Slots
	{
		constexpr UINT kWeatherCloudBounds = 5;
		constexpr UINT kCloudWeather = 6;
		constexpr UINT kAmbientSH = 13;
		constexpr UINT kShadowVolume = 14;
		constexpr UINT kHistoryBase = 17;
		constexpr UINT kLowTraceBase = 20;
		constexpr UINT kCubeTemporalBase = 23;
		constexpr UINT kFilterInputBase = 29;
		constexpr UINT kFilterAux = 31;
		constexpr UINT kApShadowBase = 36;
		constexpr UINT kGroundReflection = 39;
		constexpr UINT kStormBase = 55;
		constexpr UINT kStormMotion = 58;
		constexpr UINT kCubeStormMotion = 59;
		constexpr UINT kShadowMean = 69;
		constexpr UINT kCloudFields = 72;  // Storm volume and mask, cumulus material and parent PW
		constexpr UINT kVoxelNoise = 76;
		constexpr UINT kWeatherColumns = 86;
		constexpr UINT kUpperTiles = 87;
		constexpr UINT kStormTiles = 88;
		constexpr UINT kAmbientPartial = 90;
		constexpr UINT kLightningTrace = 90;
		constexpr UINT kLightningCubeBase = 92;
		constexpr UINT kLightningSegments = 94;
		constexpr UINT kLightningCubeMask = 95;
		constexpr UINT kSunColumnsPrevious = 95;
		constexpr UINT kSunColumns = 96;
		constexpr UINT kWeatherSun = 97;
		constexpr UINT kSunColumnConstants = 13;
		constexpr UINT kDirShadowLights = 98;
		constexpr UINT kMiddleGeoNear = 99;
		constexpr UINT kUpperSunDepth = 100;
		constexpr UINT kMiddleMatNear = 101;
		constexpr UINT kMiddleGeoFar = 102;
		constexpr UINT kMiddleMatFar = 103;
		constexpr UINT kWeatherCurl = 104;
		constexpr UINT kMiddleBounds = 105;
		constexpr UINT kDiskPhaseLut = 106;
		constexpr UINT kWeatherShapeBase = 107;
		constexpr UINT kConvectiveTransport = 116;
		constexpr UINT kCloudBody = 117;
		constexpr UINT kFilteredCloudColumns = 118;
		constexpr UINT kMiddleVirga = 119;  // Near and far
		constexpr UINT kWeatherViewGuide = 121;
		constexpr UINT kWeatherAmbientResponse = 122;
		constexpr UINT kWeatherAmbientBoundary = 123;
		constexpr UINT kWeatherAmbientRadiance = 124;

		constexpr UINT kPsLightningCube = 109;
		constexpr UINT kPsCloudOutputBase = 110;
		constexpr UINT kPsShadowVolume = 112;
		constexpr UINT kPsLightningChannels = 113;
		constexpr UINT kPsCubeOutputBase = 114;
		constexpr UINT kPsCubeReserved = 116;
	}

	/** @brief Creates a single-mip 2D texture with an SRV and a UAV. */
	eastl::unique_ptr<Texture2D> CreateCloudTexture(uint32_t a_width, uint32_t a_height, DXGI_FORMAT a_format, const char* a_name)
	{
		D3D11_TEXTURE2D_DESC tex_desc = {
			.Width = a_width,
			.Height = a_height,
			.MipLevels = 1,
			.ArraySize = 1,
			.Format = a_format,
			.SampleDesc = { .Count = 1, .Quality = 0 },
			.Usage = D3D11_USAGE_DEFAULT,
			.BindFlags = D3D11_BIND_SHADER_RESOURCE | D3D11_BIND_UNORDERED_ACCESS,
			.CPUAccessFlags = 0,
			.MiscFlags = 0
		};
		D3D11_SHADER_RESOURCE_VIEW_DESC srv_desc = {
			.Format = tex_desc.Format,
			.ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D,
			.Texture2D = { .MostDetailedMip = 0, .MipLevels = 1 }
		};
		D3D11_UNORDERED_ACCESS_VIEW_DESC uav_desc = {
			.Format = tex_desc.Format,
			.ViewDimension = D3D11_UAV_DIMENSION_TEXTURE2D,
			.Texture2D = { .MipSlice = 0 }
		};

		auto texture = eastl::make_unique<Texture2D>(tex_desc, a_name);
		texture->CreateSRV(srv_desc);
		texture->CreateUAV(uav_desc);
		return texture;
	}

	/** @brief Creates a single-mip 3D volume texture with an SRV and a UAV. */
	eastl::unique_ptr<Texture3D> CreateCloudVolume(uint32_t a_width, uint32_t a_height, uint32_t a_depth, DXGI_FORMAT a_format, const char* a_name)
	{
		D3D11_TEXTURE3D_DESC tex_desc = {
			.Width = a_width,
			.Height = a_height,
			.Depth = a_depth,
			.MipLevels = 1,
			.Format = a_format,
			.Usage = D3D11_USAGE_DEFAULT,
			.BindFlags = D3D11_BIND_SHADER_RESOURCE | D3D11_BIND_UNORDERED_ACCESS,
			.CPUAccessFlags = 0,
			.MiscFlags = 0
		};
		D3D11_SHADER_RESOURCE_VIEW_DESC srv_desc = {
			.Format = a_format,
			.ViewDimension = D3D11_SRV_DIMENSION_TEXTURE3D,
			.Texture3D = { .MostDetailedMip = 0, .MipLevels = 1 }
		};
		D3D11_UNORDERED_ACCESS_VIEW_DESC uav_desc = {
			.Format = a_format,
			.ViewDimension = D3D11_UAV_DIMENSION_TEXTURE3D,
			.Texture3D = { .MipSlice = 0, .FirstWSlice = 0, .WSize = a_depth }
		};

		auto volume = eastl::make_unique<Texture3D>(tex_desc, a_name);
		volume->CreateSRV(srv_desc);
		volume->CreateUAV(uav_desc);
		return volume;
	}
}

float2 CloudWindSettings::VelocityShear() const
{
	return CloudVelocity(highVelocity) - CloudVelocity(lowVelocity);
}

float2 CloudWindSettings::LowVelocity() const
{
	return CloudVelocity(lowVelocity);
}

CloudWindSettings CloudWindSettings::Interpolate(const CloudWindSettings& from, const CloudWindSettings& to, float weight)
{
	const float blend = CloudUnitParameter(weight);
	const float2 lowFrom = CloudVelocity(from.lowVelocity);
	const float2 highFrom = CloudVelocity(from.highVelocity);
	return {
		.lowVelocity = lowFrom + (CloudVelocity(to.lowVelocity) - lowFrom) * blend,
		.highVelocity = highFrom + (CloudVelocity(to.highVelocity) - highFrom) * blend,
		.development = std::lerp(CloudUnitParameter(from.development), CloudUnitParameter(to.development), blend),
		.disturbance = std::lerp(CloudUnitParameter(from.disturbance), CloudUnitParameter(to.disturbance), blend)
	};
}

float2 LowCloudSettings::GetLayerRangeKm(bool storm) const
{
	const float height = storm ? stormBaseAltitude : baseAltitude;
	const float base = std::isfinite(height) ? std::clamp(height, 0.f, 20000.f) : referenceBase;
	return { base * .001f, (base + (storm ? 9700.f : 5700.f)) * .001f };
}

float2 LowCloudSettings::GetAltitudeRangeKm(float cumulusBaseAllowanceKm) const
{
	const auto ordinary = GetLayerRangeKm(false);
	const auto storm = GetLayerRangeKm(true);
	return { std::min(ordinary.x - cumulusBaseAllowanceKm, storm.x), std::max(ordinary.y, storm.y) };
}

float LowCloudSettings::GetShadowBottomKm(float bottomKm, float rangeKm, uint32_t resolution, float2 cameraXY, float radiusKm) const
{
	const float cell = rangeKm / static_cast<float>(resolution);
	const float x = std::abs(std::floor((cameraXY.x * Util::Units::GAME_UNIT_TO_KM) / cell) * cell) + 0.5f * rangeKm;
	const float y = std::abs(std::floor((cameraXY.y * Util::Units::GAME_UNIT_TO_KM) / cell) * cell) + 0.5f * rangeKm;
	const float distanceSquared = x * x + y * y;
	const float curvature = 2.f * std::max(radiusKm, 1.f);
	const float shell = std::max(0.5f * curvature + bottomKm, 0.001f);
	const float shellDrop = std::min(distanceSquared, shell * shell) /
	                        (shell + std::sqrt(std::max(shell * shell - distanceSquared, 0.f)));
	return bottomKm - std::max(shellDrop, distanceSquared / curvature);
}

float CirrusSettings::GetAltitudeKm() const
{
	return (std::isfinite(altitude) ? std::clamp(altitude, 1.f, 24000.f) : 8000.f) * 0.001f;
}

float CirrusSettings::GetUvSize() const
{
	return std::isfinite(uvSize) ? std::clamp(uvSize, 0.1f, 32.f) : 1.f;
}

void PhysicalSky::LoadCloudTextures()
{
	volMainHistoryValid = false;
	auto loadDDS = [&](const wchar_t* path, winrt::com_ptr<ID3D11ShaderResourceView>& srv, bool required = false) {
		srv = nullptr;
		const auto key = TextureManager::Key(path);
		std::error_code error;
		if (!std::filesystem::exists(path, error) && !error && !required) {
			if (cloudTextures.texList.erase(key))
				++cloudTextures.revision;
			cloudTextures.loadResults.erase(key);
			return;
		}
		cloudTextures.EnsureLoaded(key);
		srv.copy_from(cloudTextures.Query(key));
	};

	loadDDS(L"Data\\Textures\\PhysicalSky\\NubisCloudShapeNoise.dds", importedShapeNoiseSrv, !settings.cloudNoise.procedural);
	if (importedShapeNoiseSrv && !IsVolumeTexture(importedShapeNoiseSrv.get())) {
		logger::warn("Ignoring Nubis noise composite because it is not a linear RGBA 3D texture.");
		importedShapeNoiseSrv = nullptr;
	}

	loadDDS(L"Data\\Textures\\PhysicalSky\\NubisVerticalProfile.dds", cloudProfileLutSrv, true);
	loadDDS(L"Data\\Textures\\PhysicalSky\\NubisVerticalAdjustment.dds", importedAdjustmentLutSrv, true);
	if (cloudProfileLutSrv && !CloudWeatherManager::IsLinearTexture(cloudProfileLutSrv.get(), 2)) {
		logger::warn("Cloud profile DDS must be a linear 2D texture with at least RG channels.");
		cloudProfileLutSrv = nullptr;
	}
	if (importedAdjustmentLutSrv && !CloudWeatherManager::IsLinearTexture(importedAdjustmentLutSrv.get(), 3)) {
		logger::warn("Cloud adjustment DDS must be a linear 2D texture with at least RGB channels.");
		importedAdjustmentLutSrv = nullptr;
	}
	loadDDS(L"Data\\Textures\\PhysicalSky\\CloudWorley.dds", weatherWorleySrv);
	loadDDS(L"Data\\Textures\\PhysicalSky\\CloudTypeProfiles.dds", weatherProfilesSrv);
	loadDDS(L"Data\\Textures\\PhysicalSky\\CloudCurl.dds", weatherCurlSrv);
	loadDDS(L"Data\\Textures\\PhysicalSky\\CloudTransport.dds", convectiveTransportSrv);
	if (convectiveTransportSrv) {
		winrt::com_ptr<ID3D11Resource> resource;
		convectiveTransportSrv->GetResource(resource.put());
		D3D11_TEXTURE3D_DESC desc{};
		if (auto texture = resource.try_as<ID3D11Texture3D>())
			texture->GetDesc(&desc);
		if (desc.Format != DXGI_FORMAT_R8G8B8A8_UNORM || desc.Width != 64 || desc.Height != 64 || desc.Depth != 32 * 24) {
			logger::warn("Ignoring invalid convective transport texture.");
			convectiveTransportSrv = nullptr;
		}
	}
	weatherProfileBoundsValid = false;
	cloudWeatherBoundsValid = false;
	if (weatherWorleySrv) {
		D3D11_SHADER_RESOURCE_VIEW_DESC noiseDesc;
		weatherWorleySrv->GetDesc(&noiseDesc);
		if (noiseDesc.ViewDimension != D3D11_SRV_DIMENSION_TEXTURE3D || noiseDesc.Format != DXGI_FORMAT_R8_UNORM) {
			logger::warn("Ignoring cloud noise: expected a 3D R8 texture.");
			weatherWorleySrv = nullptr;
		}
	}
	if (weatherProfilesSrv) {
		winrt::com_ptr<ID3D11Resource> resource;
		weatherProfilesSrv->GetResource(resource.put());
		D3D11_TEXTURE2D_DESC profilesDesc{};
		if (auto texture = resource.try_as<ID3D11Texture2D>())
			texture->GetDesc(&profilesDesc);
		if (weatherWorleySrv && profilesDesc.Width == 256 && profilesDesc.Height == 258 &&
			profilesDesc.ArraySize == 1 && profilesDesc.Format == DXGI_FORMAT_R16G16B16A16_FLOAT) {
			logger::info("Loaded cloud type profiles and Worley noise.");
		} else {
			logger::warn("Ignoring incomplete or invalid cloud profiles.");
			weatherProfilesSrv = nullptr;
		}
	}
	baseShapeNoiseSrv = importedShapeNoiseSrv;
	cloudAdjustmentLutSrv = importedAdjustmentLutSrv;
	cloudCrossSectionDirty = true;
}

void PhysicalSky::SetupVolumetricResources()
{
	auto device = globals::d3d::device;
	auto context = globals::d3d::context;

	logger::debug("Setting up volumetric cloud resources...");

	debugCubeFaceSrvs.clear();
	texturePreview.ClearShaderCache();
	// Tileable sampler (wrap all axes)
	{
		D3D11_SAMPLER_DESC desc = {};
		desc.Filter = D3D11_FILTER_MIN_MAG_MIP_LINEAR;
		desc.AddressU = D3D11_TEXTURE_ADDRESS_WRAP;
		desc.AddressV = D3D11_TEXTURE_ADDRESS_WRAP;
		desc.AddressW = D3D11_TEXTURE_ADDRESS_WRAP;
		desc.MaxAnisotropy = 1;
		desc.MinLOD = 0;
		desc.MaxLOD = D3D11_FLOAT32_MAX;
		DX::ThrowIfFailed(device->CreateSamplerState(&desc, sampTileable.put()));
		desc.Filter = D3D11_FILTER_ANISOTROPIC;
		desc.MaxAnisotropy = 8;
		DX::ThrowIfFailed(device->CreateSamplerState(&desc, sampCirrus.put()));
		Util::SetResourceName(sampCirrus.get(), "PhysicalSky::CirrusSampler");
	}

	// Volumetric cloud constants
	{
		volCloudCb = eastl::make_unique<ConstantBuffer>(ConstantBufferDesc<VolumetricCloudCB>());
		cloudDispatchCb = eastl::make_unique<ConstantBuffer>(ConstantBufferDesc<std::array<uint32_t, 4>>(), "PhysicalSky::CloudDispatch");
	}

	// Static low-cloud cross-section shown in the Clouds page.
	texCloudCrossSection = CreateCloudTexture(kCloudCrossSectionW, kCloudCrossSectionH, DXGI_FORMAT_R8G8B8A8_UNORM, "PhysicalSky::CloudCrossSection");
	cloudCrossSectionCB = eastl::make_unique<ConstantBuffer>(ConstantBufferDesc<CloudCrossSectionCB>());
	cloudCrossSectionReady = false;
	cloudCrossSectionDirty = true;

	texVolCloudAmbientSH = CreateCloudTexture(15, 1 + kWeatherAmbientSkyHeights, DXGI_FORMAT_R16G16B16A16_FLOAT, "PhysicalSky::VolumetricCloudAmbientSH");
	texCloudAmbientPartial = CreateCloudTexture(18, 8 * (1 + kWeatherAmbientSkyHeights), DXGI_FORMAT_R32G32B32A32_FLOAT, "PhysicalSky::CloudAmbientPartial");

	// Get main render target dimensions for TR/Lum textures
	auto renderer = RE::BSGraphics::Renderer::GetSingleton();
	auto& mainTex = renderer->GetRuntimeData().renderTargets[RE::RENDER_TARGETS::kMAIN];

	D3D11_TEXTURE2D_DESC mainDesc;
	REX::W32::AsReal(mainTex.texture)->GetDesc(&mainDesc);

	cloudAmbientVolumeCB = eastl::make_unique<ConstantBuffer>(ConstantBufferDesc<CloudAmbientVolumeCB>(), "PhysicalSky::CloudAmbientVolumeConstants");

	const uint32_t lowW = std::max(1u, (mainDesc.Width + 3u) / 4u);
	const uint32_t lowH = std::max(1u, (mainDesc.Height + 3u) / 4u);
	texVolLowTr = CreateCloudTexture(lowW, lowH, DXGI_FORMAT_R16_FLOAT, "PhysicalSky::CloudTraceTr");
	texVolLowLum = CreateCloudTexture(lowW, lowH, kHistoryRadianceFormat, "PhysicalSky::CloudTraceLum");
	texVolLowAux = CreateCloudTexture(lowW, lowH, DXGI_FORMAT_R16G16B16A16_FLOAT, "PhysicalSky::CloudTraceAux");
	texLightningTrace = CreateCloudTexture(lowW, lowH, DXGI_FORMAT_R16G16_FLOAT, "PhysicalSky::LightningTrace");
	texVolStormMotion = CreateCloudTexture(lowW, lowH, DXGI_FORMAT_R16G16B16A16_FLOAT, "PhysicalSky::CloudStormMotion");
	texStormTiles = CreateCloudTexture((lowW + 7u) / 8u, (lowH + 7u) / 8u, DXGI_FORMAT_R32_UINT, "PhysicalSky::StormTiles");
	// The split distances are dead by the time upper-cloud classification writes its tile mask.
	texViewScratch = CreateCloudTexture(lowW, lowH, DXGI_FORMAT_R32_UINT, "PhysicalSky::CloudViewScratch");
	texUpperSunDepth = CreateCloudTexture(256, 256, DXGI_FORMAT_R16G16B16A16_FLOAT, "PhysicalSky::UpperSunDepth");
	{
		D3D11_TEXTURE2D_DESC desc{};
		desc.Width = desc.Height = kMiddleBoundsSize;
		desc.MipLevels = kMiddleBoundsLevels;
		desc.ArraySize = desc.SampleDesc.Count = 1;
		desc.Format = DXGI_FORMAT_R32G32B32A32_FLOAT;
		desc.BindFlags = D3D11_BIND_SHADER_RESOURCE | D3D11_BIND_UNORDERED_ACCESS;
		texMiddleBounds = eastl::make_unique<Texture2D>(desc, "PhysicalSky::MiddleCloudBounds");
		D3D11_SHADER_RESOURCE_VIEW_DESC srv{};
		srv.Format = desc.Format;
		srv.ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D;
		srv.Texture2D.MipLevels = kMiddleBoundsLevels;
		texMiddleBounds->CreateSRV(srv);
		for (uint32_t mip = 0; mip < kMiddleBoundsLevels; ++mip) {
			srv.Texture2D.MostDetailedMip = mip;
			srv.Texture2D.MipLevels = 1;
			middleBoundsSrvs[mip] = nullptr;
			DX::ThrowIfFailed(device->CreateShaderResourceView(texMiddleBounds->resource.get(), &srv, middleBoundsSrvs[mip].put()));
			Util::SetResourceName(middleBoundsSrvs[mip].get(), "PhysicalSky::MiddleCloudBounds Mip%u SRV", mip);
			D3D11_UNORDERED_ACCESS_VIEW_DESC uav{};
			uav.Format = desc.Format;
			uav.ViewDimension = D3D11_UAV_DIMENSION_TEXTURE2D;
			uav.Texture2D.MipSlice = mip;
			middleBoundsUavs[mip] = nullptr;
			DX::ThrowIfFailed(device->CreateUnorderedAccessView(texMiddleBounds->resource.get(), &uav, middleBoundsUavs[mip].put()));
			Util::SetResourceName(middleBoundsUavs[mip].get(), "PhysicalSky::MiddleCloudBounds Mip%u UAV", mip);
		}
		middleBoundsDirty = true;
	}
	texVoxelTraceTr = CreateCloudTexture(lowW, lowH, DXGI_FORMAT_R16_FLOAT, "PhysicalSky::VoxelTraceTr");
	texVoxelTraceLum = CreateCloudTexture(lowW, lowH, kHistoryRadianceFormat, "PhysicalSky::VoxelTraceLum");
	texVoxelTraceAux = CreateCloudTexture(lowW, lowH, DXGI_FORMAT_R16G16B16A16_FLOAT, "PhysicalSky::VoxelTraceAux");
	texVoxelTraceMotion = CreateCloudTexture(lowW, lowH, DXGI_FORMAT_R16G16B16A16_FLOAT, "PhysicalSky::VoxelTraceMotion");
	texVoxelTraceLightning = CreateCloudTexture(lowW, lowH, DXGI_FORMAT_R16G16_FLOAT, "PhysicalSky::VoxelTraceLightning");

	auto createCube = [](uint32_t size, DXGI_FORMAT format, const char* name) {
		D3D11_TEXTURE2D_DESC desc = {
			.Width = size,
			.Height = size,
			.MipLevels = 1,
			.ArraySize = 6,
			.Format = format,
			.SampleDesc = { .Count = 1, .Quality = 0 },
			.Usage = D3D11_USAGE_DEFAULT,
			.BindFlags = D3D11_BIND_SHADER_RESOURCE | D3D11_BIND_UNORDERED_ACCESS,
			.CPUAccessFlags = 0,
			.MiscFlags = D3D11_RESOURCE_MISC_TEXTURECUBE
		};
		D3D11_SHADER_RESOURCE_VIEW_DESC srv = {
			.Format = desc.Format,
			.ViewDimension = D3D11_SRV_DIMENSION_TEXTURECUBE,
			.TextureCube = { .MostDetailedMip = 0, .MipLevels = 1 }
		};
		D3D11_UNORDERED_ACCESS_VIEW_DESC uav = {
			.Format = desc.Format,
			.ViewDimension = D3D11_UAV_DIMENSION_TEXTURE2DARRAY,
			.Texture2DArray = { .MipSlice = 0, .FirstArraySlice = 0, .ArraySize = 6 }
		};
		auto texture = eastl::make_unique<Texture2D>(desc, name);
		texture->CreateSRV(srv);
		texture->CreateUAV(uav);
		return texture;
	};
	texVolCubeTr = createCube(kVolCubeSize, DXGI_FORMAT_R16_FLOAT, "PhysicalSky::VolCubeTr");
	texVolCubeLum = createCube(kVolCubeSize, DXGI_FORMAT_R16G16B16A16_FLOAT, "PhysicalSky::VolCubeLum");
	texVolCubeAux = createCube(kVolCubeSize, DXGI_FORMAT_R16G16B16A16_FLOAT, "PhysicalSky::VolCubeAux");
	texVolCubeHistoryTr = createCube(kVolCubeSize, DXGI_FORMAT_R16_FLOAT, "PhysicalSky::VolCubeHistoryTr");
	texVolCubeHistoryLum = createCube(kVolCubeSize, DXGI_FORMAT_R16G16B16A16_FLOAT, "PhysicalSky::VolCubeHistoryLum");
	texVolCubeHistoryAux = createCube(kVolCubeSize, DXGI_FORMAT_R16G16B16A16_FLOAT, "PhysicalSky::VolCubeHistoryAux");
	texVolCubeTraceTr = createCube(kVolCubeSize / 4u, DXGI_FORMAT_R16_FLOAT, "PhysicalSky::VolCubeTraceTr");
	texVolCubeTraceLum = createCube(kVolCubeSize / 4u, DXGI_FORMAT_R16G16B16A16_FLOAT, "PhysicalSky::VolCubeTraceLum");
	texVolCubeTraceAux = createCube(kVolCubeSize / 4u, DXGI_FORMAT_R16G16B16A16_FLOAT, "PhysicalSky::VolCubeTraceAux");
	texLightningCubeTrace = createCube(kVolCubeSize / 4u, DXGI_FORMAT_R16G16_FLOAT, "PhysicalSky::LightningCubeTrace");
	texLightningCubeMask = createCube(kVolCubeSize, DXGI_FORMAT_R16G16_FLOAT, "PhysicalSky::LightningCubeMask");
	texLightningCubeHistory = createCube(kVolCubeSize, DXGI_FORMAT_R16G16_FLOAT, "PhysicalSky::LightningCubeHistory");
	texLightningCubeLum = createCube(kVolCubeSize, DXGI_FORMAT_R16G16B16A16_FLOAT, "PhysicalSky::LightningCubeRadiance");
	texVolCubeStormMotion = createCube(kVolCubeSize / 4u, DXGI_FORMAT_R16G16B16A16_FLOAT, "PhysicalSky::VolCubeStormMotion");
	for (auto* texture : { texLightningTrace.get(), texLightningCubeTrace.get(), texLightningCubeMask.get(), texLightningCubeHistory.get(), texLightningCubeLum.get() })
		context->ClearUnorderedAccessViewFloat(texture->uav.get(), kClearLuminance);
	lightning.SetupResources();
	context->ClearUnorderedAccessViewFloat(texVolCubeTr->uav.get(), kClearTransmittance);
	context->ClearUnorderedAccessViewFloat(texVolCubeLum->uav.get(), kClearLuminance);
	context->ClearUnorderedAccessViewFloat(texVolCubeAux->uav.get(), kClearLuminance);
	volMainHistoryValid = false;

	// Shadow and weather light 3D volumes
	{
		texShadowVolume = CreateCloudVolume(kShadowVolW, kShadowVolH, kShadowVolD, DXGI_FORMAT_R16_FLOAT, "PhysicalSky::VolumetricCloudShadowVolume");
		texShadowVolumeRaw = CreateCloudVolume(kShadowVolW, kShadowVolH, kShadowVolD, DXGI_FORMAT_R16_FLOAT, "PhysicalSky::CloudShadowIntegration");

		weatherLightVolume = CreateCloudVolume(kWeatherSunWidth, kWeatherSunWidth, kWeatherSunSlices, DXGI_FORMAT_R16G16_FLOAT, "PhysicalSky::WeatherDirectLight");
		weatherLightHistory = CreateCloudVolume(kWeatherSunWidth, kWeatherSunWidth, kWeatherSunSlices, DXGI_FORMAT_R16G16_FLOAT, "PhysicalSky::WeatherDirectLightHistory");
		try {
			weatherSunColumnCB = eastl::make_unique<ConstantBuffer>(ConstantBufferDesc<WeatherSunColumnView>(), "PhysicalSky::SunColumnConstants");
			weatherSunColumns = CreateCloudVolume(kSunColumnWidth + kSunColumnFineWidth, kSunColumnHeight, kSunColumnDepth, DXGI_FORMAT_R16_FLOAT, "PhysicalSky::SunColumns");
			weatherSunColumnsNext = CreateCloudVolume(kSunColumnWidth + kSunColumnFineWidth, kSunColumnHeight, kSunColumnDepth, DXGI_FORMAT_R16_FLOAT, "PhysicalSky::SunColumnsNext");
			weatherSunColumnsPrevious = CreateCloudVolume(kSunColumnWidth + kSunColumnFineWidth, kSunColumnHeight, kSunColumnDepth, DXGI_FORMAT_R16_FLOAT, "PhysicalSky::SunColumnsPrevious");
		} catch (const std::exception& e) {
			weatherSunColumns.reset();
			weatherSunColumnsNext.reset();
			weatherSunColumnsPrevious.reset();
			logger::warn("Weather sun columns unavailable: {}", e.what());
		}
		InvalidateWeatherSunColumns();
		constexpr UINT ambientWidth = kWeatherSunWidth / 2, ambientSlices = kWeatherSunSlices / 2;
		weatherAmbientResponse = CreateCloudVolume(2 * ambientWidth, ambientWidth, ambientSlices, kHistoryRadianceFormat, "PhysicalSky::WeatherAmbientResponse");
		weatherAmbientHistory = CreateCloudVolume(2 * ambientWidth, ambientWidth, ambientSlices, kHistoryRadianceFormat, "PhysicalSky::WeatherAmbientHistory");
		weatherAmbientBoundary = CreateCloudVolume(kWeatherAmbientBoundaryWidth * kWeatherAmbientBands, kWeatherAmbientBoundaryWidth, kWeatherAmbientBoundaryDepth,
			kHistoryRadianceFormat, "PhysicalSky::WeatherAmbientBoundary");
		weatherAmbientRadiance = CreateCloudVolume(ambientWidth, ambientWidth, ambientSlices, kHistoryRadianceFormat, "PhysicalSky::WeatherAmbientRadiance");
		weatherLightValid = false;
		weatherAmbientValid = false;

		context->ClearUnorderedAccessViewFloat(texShadowVolume->uav.get(), kClearShadowVolume);
		context->ClearUnorderedAccessViewFloat(texShadowVolumeRaw->uav.get(), kClearShadowVolume);
		// Metadata row plus endpoint-inclusive vertical mean transmittance profile.
		texCloudShadowMean = CreateCloudTexture(kProjectedShadowWidth + 1u, kShadowMeanHeights + 1u, DXGI_FORMAT_R32G32B32A32_FLOAT, "PhysicalSky::CloudShadowMean");
		context->ClearUnorderedAccessViewFloat(texCloudShadowMean->uav.get(), kClearLuminance);

		texProjectedAPShadow = CreateCloudVolume(kProjectedShadowWidth, kShadowMeanHeights, kProjectedAPShadowDepth, DXGI_FORMAT_R32_FLOAT, "PhysicalSky::ProjectedAPShadow");
		projectedAPShadowFrame = UINT32_MAX;
	}

	// Load cloud textures and initialize weather generation.
	LoadCloudTextures();
	weatherMap.SetupResources();
	texWeatherProfileBounds = CreateCloudTexture(32, 64, DXGI_FORMAT_R16G16_FLOAT, "PhysicalSky::WeatherProfileBounds");
	// Column masks, regional-storm mask column, profile-presence tiles and profile masks.
	texWeatherCloudBounds = CreateCloudTexture(3u * kWeatherCloudBoundsSize + 1u, kWeatherCloudBoundsSize, DXGI_FORMAT_R32_UINT, "PhysicalSky::WeatherCloudBounds");
	try {
		constexpr UINT weatherDispatchArgs = 6u * 3u;
		D3D11_BUFFER_DESC args{};
		args.ByteWidth = weatherDispatchArgs * sizeof(UINT);
		args.Usage = D3D11_USAGE_DEFAULT;
		args.BindFlags = D3D11_BIND_UNORDERED_ACCESS;
		args.MiscFlags = D3D11_RESOURCE_MISC_DRAWINDIRECT_ARGS | D3D11_RESOURCE_MISC_BUFFER_ALLOW_RAW_VIEWS;
		auto buffer = std::make_unique<Buffer>(args, nullptr, "PhysicalSky::WeatherViewArguments");
		D3D11_UNORDERED_ACCESS_VIEW_DESC uav{};
		uav.Format = DXGI_FORMAT_R32_TYPELESS;
		uav.ViewDimension = D3D11_UAV_DIMENSION_BUFFER;
		uav.Buffer.NumElements = weatherDispatchArgs;
		uav.Buffer.Flags = D3D11_BUFFER_UAV_FLAG_RAW;
		buffer->CreateUAV(uav);
		weatherViewArguments = std::move(buffer);
	} catch (const std::exception& e) {
		logger::warn("Weather view dispatch selection unavailable: {}", e.what());
	}
	try {
		// Match the trace tile size and depth word count in WeatherViewGuide.hlsli.
		const UINT guideWidth = (lowW + 3u) / 4u;
		const UINT guideHeight = (lowH + 3u) / 4u;
		weatherViewGuideRaw = CreateCloudVolume(guideWidth, guideHeight, 32u, DXGI_FORMAT_R32_UINT, "PhysicalSky::WeatherViewGuideRaw");
		weatherViewGuide = CreateCloudVolume(guideWidth, guideHeight, 32u, DXGI_FORMAT_R32_UINT, "PhysicalSky::WeatherViewGuide");
	} catch (const std::exception& e) {
		logger::warn("Weather view guide unavailable: {}", e.what());
	}
	cirrusMapManager.SetupResources();
	midCloudMapManager.SetupResources();
	cloudStormManager.SetupResources();
	cloudNoiseGenerator.SetupResources();
}

/** @brief Full-resolution cloud targets, created together on first use. */
static constexpr struct
{
	eastl::unique_ptr<Texture2D> PhysicalSky::* texture;
	DXGI_FORMAT format;
	const char* name;
} kScreenTargets[] = {
	{ &PhysicalSky::texLightningMask, DXGI_FORMAT_R16G16_FLOAT, "PhysicalSky::LightningMask" },
	{ &PhysicalSky::texLightningHistory, DXGI_FORMAT_R16G16_FLOAT, "PhysicalSky::LightningHistory" },
	{ &PhysicalSky::texLightningChannels, kHistoryRadianceFormat, "PhysicalSky::LightningChannels" },
	{ &PhysicalSky::texVolFilteredTr, DXGI_FORMAT_R16_FLOAT, "PhysicalSky::CloudFilteredTr" },
	{ &PhysicalSky::texVolFilteredLum, kHistoryRadianceFormat, "PhysicalSky::CloudFilteredLum" },
	{ &PhysicalSky::texVolTr, DXGI_FORMAT_R16_FLOAT, "PhysicalSky::CloudTr" },
	{ &PhysicalSky::texVolLum, kHistoryRadianceFormat, "PhysicalSky::CloudLum" },
	{ &PhysicalSky::texVolAux, DXGI_FORMAT_R16G16B16A16_FLOAT, "PhysicalSky::CloudAux" },
	{ &PhysicalSky::texVolHistoryTr, DXGI_FORMAT_R16_FLOAT, "PhysicalSky::CloudHistoryTr" },
	{ &PhysicalSky::texVolHistoryLum, kHistoryRadianceFormat, "PhysicalSky::CloudHistoryLum" },
	{ &PhysicalSky::texVolHistoryAux, DXGI_FORMAT_R16G16B16A16_FLOAT, "PhysicalSky::CloudHistoryAux" },
};

bool PhysicalSky::EnsureVolumetricScreenResources()
{
	if (texVolTr) {
		assert(std::ranges::all_of(kScreenTargets, [this](const auto& target) { return this->*target.texture != nullptr; }));
		return true;
	}

	D3D11_TEXTURE2D_DESC mainDesc;
	REX::W32::AsReal(globals::game::renderer->GetRuntimeData().renderTargets[RE::RENDER_TARGETS::kMAIN].texture)->GetDesc(&mainDesc);
	try {
		for (const auto& target : kScreenTargets)
			this->*target.texture = CreateCloudTexture(mainDesc.Width, mainDesc.Height, target.format, target.name);
	} catch (const std::exception& e) {
		logger::error("[PhysicalSky] Failed to create the volumetric cloud screen targets ({}), disabling volumetric clouds for this session", e.what());
		for (const auto& target : kScreenTargets)
			(this->*target.texture).reset();
		volumetricScreenResourcesFailed = true;
		return false;
	}

	// New targets are read before the first cloud pass writes them.
	ClearVolumetricToNeutral();
	volMainHistoryValid = false;
	return true;
}

void PhysicalSky::ReleaseVolumetricScreenResources()
{
	// Cloud transmittance and luminance sit on t110-t111, the lightning channels on t113 (see Reset and
	// RenderVolumetricClouds) and the aux target on t116 (ViewAtmosphere::CompositeAfterWater):
	// unbind them so the freed targets are not held by the pixel shader stage.
	ID3D11ShaderResourceView* nullViews[2] = {};
	globals::d3d::context->PSSetShaderResources(110, 2, nullViews);
	globals::d3d::context->PSSetShaderResources(113, 1, nullViews);
	globals::d3d::context->PSSetShaderResources(116, 1, nullViews);
	for (const auto& target : kScreenTargets)
		(this->*target.texture).reset();
	volMainHistoryValid = false;
	volHistoryFrameDim = {};
}

void PhysicalSky::CompileVolumetricShaders()
{
	volMainHistoryValid = false;
	InvalidateWeatherSunColumns();
	weatherProfileBoundsValid = false;
	cloudWeatherBoundsValid = false;
	logger::debug("Queueing volumetric cloud shaders...");
	cloudStormManager.CompileShaders(shaders);
	weatherTransport.CompileShaders(shaders, kShaderDir);
	middleTransport.CompileShaders(shaders, kShaderDir);

	struct ShaderInfo
	{
		winrt::com_ptr<ID3D11ComputeShader>* csPtr;
		const char* filename;
		Util::AsyncShaderSet::Defines defines;
		std::string entry = "main";
	};

	const Util::AsyncShaderSet::Defines boundedWeather{ { "NO_CLOUD_STORMS", "" }, { "WEATHER_EMPTY_BOUNDS", "" } };
	std::array shaderInfos = {
		ShaderInfo{ &csVolAmbientSH, "Volumetrics.cs.hlsl", {}, "buildCloudAmbientSH" },
		ShaderInfo{ &csCloudAmbientReduce, "Volumetrics.cs.hlsl", {}, "reduceCloudAmbientSH" },
		ShaderInfo{ &csVolMainView, "Volumetrics.cs.hlsl", { { "CLOUD_AP_SHADOW", "" }, { "CLOUD_MAIN_DISPATCH", "" } } },
		ShaderInfo{ &csUpperSunDepth, "Volumetrics.cs.hlsl", { { "NO_CLOUD_STORMS", "" } }, "buildUpperSunDepth" },
		ShaderInfo{ &csUpperView, "Volumetrics.cs.hlsl", { { "NO_CLOUD_STORMS", "" } }, "renderUpperView" },
		ShaderInfo{ &csUpperTiles, "Volumetrics.cs.hlsl", { { "NO_CLOUD_STORMS", "" } }, "classifyUpperTiles" },
		ShaderInfo{ &csUpperViewTiles, "Volumetrics.cs.hlsl", { { "NO_CLOUD_STORMS", "" } }, "renderUpperTiles" },
		ShaderInfo{ &csMiddleBounds, "MidCloudBounds.cs.hlsl", {} },
		ShaderInfo{ &csMiddleBoundsReduce, "MidCloudBounds.cs.hlsl", {}, "reduceBounds" },
		ShaderInfo{ &csStormTiles, "Volumetrics.cs.hlsl", {}, "classifyStormTiles" },
		ShaderInfo{ &csWeatherProfileBounds, "Volumetrics.cs.hlsl", { { "NO_CLOUD_STORMS", "" }, { "BUILD_WEATHER_BOUNDS", "" } }, "buildWeatherProfileBounds" },
		ShaderInfo{ &csWeatherCloudBounds, "Volumetrics.cs.hlsl", { { "NO_CLOUD_STORMS", "" }, { "BUILD_WEATHER_BOUNDS", "" } }, "buildWeatherCloudBounds" },
		ShaderInfo{ &csWeatherViewArguments, "Volumetrics.cs.hlsl", { { "NO_CLOUD_STORMS", "" }, { "WEATHER_EMPTY_BOUNDS", "" }, { "WEATHER_VIEW_DISPATCH", "" }, { "WEATHER_VIEW_GUIDE_ARGUMENTS", "" } }, "selectWeatherTrace" },
		ShaderInfo{ &csVolMainVolcanic, "Volumetrics.cs.hlsl", { { "CLOUD_AP_SHADOW", "" }, { "CLOUD_MAIN_DISPATCH", "" }, { "VOLCANIC_STORMS_ONLY", "" } } },
		ShaderInfo{ &csVolMainSingleVolcanic, "Volumetrics.cs.hlsl", { { "CLOUD_AP_SHADOW", "" }, { "CLOUD_MAIN_DISPATCH", "" }, { "VOLCANIC_STORMS_ONLY", "" }, { "SINGLE_CLOUD_STORM", "" } } },
		ShaderInfo{ &csVolCubemapVolcanic, "Volumetrics.cs.hlsl", { { "CLOUD_REFLECTION", "" }, { "VOLCANIC_STORMS_ONLY", "" } }, "renderCubemap" },
		ShaderInfo{ &csVolShadowVolcanic, "Volumetrics.cs.hlsl", { { "VOLCANIC_STORMS_ONLY", "" } }, "renderShadowVolume" },
		ShaderInfo{ &csVoxelView, "Volumetrics.cs.hlsl", { { "CLOUD_AP_SHADOW", "" }, { "CLOUD_VOXELS", "" }, { "CLOUD_VOXEL_VIEW", "" }, { "NO_CLOUD_STORMS", "" } }, "renderVoxelView" },
		ShaderInfo{ &csVoxelViewSingle, "Volumetrics.cs.hlsl", { { "CLOUD_AP_SHADOW", "" }, { "CLOUD_VOXELS", "" }, { "CLOUD_VOXEL_SINGLE", "" }, { "CLOUD_VOXEL_VIEW", "" }, { "NO_CLOUD_STORMS", "" } }, "renderVoxelView" },
		ShaderInfo{ &csVoxelLighting, "Volumetrics.cs.hlsl", { { "CLOUD_VOXELS", "" } }, "buildVoxelLighting" },
		ShaderInfo{ &csVolCubemapVoxel, "Volumetrics.cs.hlsl", { { "CLOUD_REFLECTION", "" }, { "CLOUD_VOXELS", "" }, { "CLOUD_VOXEL_COARSE", "" } }, "renderCubemap" },
		ShaderInfo{ &csVolShadowVoxel, "Volumetrics.cs.hlsl", { { "CLOUD_VOXELS", "" } }, "renderShadowVolume" },
		ShaderInfo{ &csVolFilter, "Volumetrics.cs.hlsl", {}, "filterCloud" },
		ShaderInfo{ &csVolFilterWide, "Volumetrics.cs.hlsl", { { "CLOUD_BLUR_RADIUS", "2" } }, "filterCloud" },
		ShaderInfo{ &csVolFilterWideFast, "Volumetrics.cs.hlsl", {}, "filterCloudWideFast" },
		ShaderInfo{ &csVolReproject, "Volumetrics.cs.hlsl", { { "CLOUD_REPROJECT", "" } }, "reproject" },
		ShaderInfo{ &csVolReprojectFast, "Volumetrics.cs.hlsl", { { "CLOUD_REPROJECT", "" }, { "CLOUD_FAST_RECONSTRUCTION", "" } }, "reproject" },
		ShaderInfo{ &csVolReprojectClear, "Volumetrics.cs.hlsl", { { "CLOUD_REPROJECT", "" }, { "CLOUD_REPROJECT_NO_TRANSIENTS", "" } }, "reproject" },
		ShaderInfo{ &csVolReprojectFastClear, "Volumetrics.cs.hlsl", { { "CLOUD_REPROJECT", "" }, { "CLOUD_FAST_RECONSTRUCTION", "" }, { "CLOUD_REPROJECT_NO_TRANSIENTS", "" } }, "reproject" },
		ShaderInfo{ &csVolCubeReproject, "Volumetrics.cs.hlsl", { { "CLOUD_REPROJECT", "" } }, "reprojectCubemap" },
		ShaderInfo{ &csVolShadowVolume, "Volumetrics.cs.hlsl", {}, "renderShadowVolume" },
		ShaderInfo{ &csVolShadowWeather, "Volumetrics.cs.hlsl", boundedWeather, "renderShadowVolume" },
		ShaderInfo{ &csWeatherLightSlices, "Volumetrics.cs.hlsl", boundedWeather, "buildWeatherDirectLight" },
		ShaderInfo{ &csWeatherSunColumns, "Volumetrics.cs.hlsl", boundedWeather, "buildWeatherSunColumns" },
		ShaderInfo{ &csWeatherSunColumnsOnly, "Volumetrics.cs.hlsl", { { "NO_CLOUD_STORMS", "" }, { "WEATHER_EMPTY_BOUNDS", "" }, { "WEATHER_COLUMNS_ONLY", "" } }, "buildWeatherSunColumns" },
		ShaderInfo{ &csWeatherAmbientSlices, "Volumetrics.cs.hlsl", boundedWeather, "buildWeatherAmbientLight" },
		ShaderInfo{ &csWeatherAmbientBoundary, "Volumetrics.cs.hlsl", {}, "buildWeatherAmbientBoundary" },
		ShaderInfo{ &csWeatherAmbientResolve, "Volumetrics.cs.hlsl", {}, "resolveWeatherAmbientLight" },
		ShaderInfo{ &csWeatherLightReproject, "Volumetrics.cs.hlsl", boundedWeather, "reprojectWeatherDirectLight" },
		ShaderInfo{ &csVolShadowColumns, "Volumetrics.cs.hlsl", boundedWeather, "renderShadowColumns" },
		ShaderInfo{ &csVolShadowResample, "Volumetrics.cs.hlsl", {}, "resampleShadowVolume" },
		ShaderInfo{ &csCloudShadowMean, "Volumetrics.cs.hlsl", {}, "buildCloudShadowMean" },
		ShaderInfo{ &csCloudShadowMeanWeather, "Volumetrics.cs.hlsl", boundedWeather, "buildCloudShadowMean" },
		ShaderInfo{ &csCloudShadowMeanVolcanic, "Volumetrics.cs.hlsl", { { "VOLCANIC_STORMS_ONLY", "" } }, "buildCloudShadowMean" },
		ShaderInfo{ &csCloudShadowMeanVoxel, "Volumetrics.cs.hlsl", { { "CLOUD_VOXELS", "" } }, "buildCloudShadowMean" },
		ShaderInfo{ &csVolCubemap, "Volumetrics.cs.hlsl", { { "CLOUD_REFLECTION", "" } }, "renderCubemap" },
		ShaderInfo{ &csCloudCrossSection, "CloudCrossSection.cs.hlsl", {} },
		ShaderInfo{ &csLightningQuery, "Volumetrics.cs.hlsl", { { "CLOUD_VOXELS", "" } }, "findLightningSource" },
		ShaderInfo{ &csLightningComposite, "Volumetrics.cs.hlsl", { { "CLOUD_VOXELS", "" } }, "compositeLightning" },
		ShaderInfo{ &csLightningCubeComposite, "Volumetrics.cs.hlsl", { { "CLOUD_VOXELS", "" } }, "compositeLightningCube" }
	};

	for (auto& info : shaderInfos) {
		const auto path = (std::filesystem::path(kShaderDir) / info.filename).wstring();
		shaders.Add(*info.csPtr, path, std::move(info.defines), std::move(info.entry));
	}
	const auto weatherPath = (std::filesystem::path(kShaderDir) / "Volumetrics.cs.hlsl").wstring();
	Util::AsyncShaderSet::Defines weatherDefines{ { "CLOUD_MAIN_DISPATCH", "" }, { "CLOUD_AP_SHADOW", "" }, { "NO_CLOUD_STORMS", "" } };
	shaders.Add(weatherViewShaders.general, weatherPath, weatherDefines);
	weatherDefines.emplace_back("WEATHER_EMPTY_BOUNDS", "");
	shaders.Add(weatherViewShaders.bounds, weatherPath, weatherDefines);
	const auto addBoundedWeather = [&](auto& shader, const char* define) {
		auto defines = weatherDefines;
		defines.emplace_back(define, "");
		shaders.Add(shader, weatherPath, std::move(defines));
	};
	addBoundedWeather(weatherViewShaders.columns, "WEATHER_COLUMNS_ONLY");
	auto selectedColumns = weatherDefines;
	selectedColumns.emplace_back("WEATHER_COLUMNS_ONLY", "");
	selectedColumns.emplace_back("WEATHER_KEEP_VIEW_PHASE", "");
	shaders.Add(weatherViewShaders.columnsSelected, weatherPath, selectedColumns);
	auto cachedColumns = selectedColumns;
	cachedColumns.emplace_back("WEATHER_COLUMN_CACHE", "");
	shaders.Add(weatherViewShaders.columnsCached, weatherPath, cachedColumns);
	auto fastColumns = cachedColumns;
	fastColumns.emplace_back("WEATHER_CUMULUS_FAST", "");
	shaders.Add(weatherViewShaders.columnsCachedFast, weatherPath, std::move(fastColumns));
	auto guidedColumns = cachedColumns;
	guidedColumns.emplace_back("WEATHER_VIEW_GUIDED", "");
	auto cumulusView = cachedColumns;
	cumulusView.emplace_back("WEATHER_CUMULUS_QUALITY", "");
	shaders.Add(weatherViewShaders.cumulusQuality, weatherPath, std::move(cumulusView));
	shaders.Add(weatherViewShaders.columnsGuided, weatherPath, std::move(guidedColumns));
	cachedColumns.emplace_back("WEATHER_VIEW_GUIDE_PASSES", "");
	shaders.Add(weatherViewShaders.buildGuide, weatherPath, cachedColumns, "buildWeatherViewGuide");
	shaders.Add(weatherViewShaders.dilateGuide, weatherPath, std::move(cachedColumns), "dilateWeatherViewGuide");
	auto mixedGuide = weatherDefines;
	mixedGuide.emplace_back("WEATHER_VIEW_GUIDE_PASSES", "");
	shaders.Add(weatherViewShaders.buildMixedGuide, weatherPath, std::move(mixedGuide), "buildWeatherViewGuide");
	auto guidedMixed = weatherDefines;
	guidedMixed.emplace_back("WEATHER_VIEW_GUIDED", "");
	guidedMixed.emplace_back("WEATHER_MIXED_VIEW_GUIDED", "");
	shaders.Add(weatherViewShaders.mixedGuided, weatherPath, std::move(guidedMixed));
	addBoundedWeather(weatherViewShaders.profiles, "WEATHER_PROFILES_ONLY");
	addBoundedWeather(weatherViewShaders.deck, "WEATHER_DECK_ONLY");
	addBoundedWeather(weatherViewShaders.unlit, "WEATHER_NO_DIRECTIONAL_LIGHT");
	weatherMap.CompileShaders(shaders);
	cirrusMapManager.CompileShaders(shaders);
	midCloudMapManager.CompileShaders(shaders);
	middleBoundsDirty = true;
	cloudNoiseGenerator.CompileShaders(shaders);
}

bool PhysicalSky::UpdateWeatherCloudBounds(const VolumetricCloudCB& a_cloudData)
{
	if (!csWeatherProfileBounds || !csWeatherCloudBounds || !texWeatherProfileBounds || !texWeatherCloudBounds)
		return false;
	const std::array boundsKey{ a_cloudData.lowCloudBaseAltitude, a_cloudData.lowCloudTopAltitude,
		a_cloudData.weatherBaseDeltaMeters, a_cloudData.weatherBaseTopAltitude, a_cloudData.weatherStormTopAltitude, a_cloudData.baseHeightVariation, a_cloudData.weatherDetail.z };
	if (cloudWeatherBoundsValid && cloudWeatherBoundsKey == boundsKey)
		return true;

	auto* context = globals::d3d::context;
	ID3D11UnorderedAccessView* nullUav = nullptr;
	globals::profiler->BeginPass("PhysicalSky::WeatherCloudBounds");
	if (!weatherProfileBoundsValid) {
		auto* output = texWeatherProfileBounds->uav.get();
		context->CSSetUnorderedAccessViews(0, 1, &output, nullptr);
		context->CSSetShader(csWeatherProfileBounds.get(), nullptr, 0);
		context->Dispatch(4, 8, 1);
		context->CSSetUnorderedAccessViews(0, 1, &nullUav, nullptr);
		weatherProfileBoundsValid = true;
	}
	auto* profiles = texWeatherProfileBounds->srv.get();
	context->CSSetShaderResources(Slots::kWeatherCloudBounds, 1, &profiles);
	auto* output = texWeatherCloudBounds->uav.get();
	// The shared column holds both the regional storm masks and the
	// reduction over low cloud types, including maps without distant storms.
	constexpr UINT zero[4]{};
	context->ClearUnorderedAccessViewUint(output, zero);
	context->CSSetUnorderedAccessViews(0, 1, &output, nullptr);
	context->CSSetShader(csWeatherCloudBounds.get(), nullptr, 0);
	context->Dispatch(kWeatherCloudBoundsSize, kWeatherCloudBoundsSize, 1);
	context->CSSetUnorderedAccessViews(0, 1, &nullUav, nullptr);
	ID3D11ShaderResourceView* nullSrv = nullptr;
	context->CSSetShaderResources(Slots::kWeatherCloudBounds, 1, &nullSrv);
	globals::profiler->EndPass();
	cloudWeatherBoundsKey = boundsKey;
	cloudWeatherBoundsValid = true;
	return true;
}

void PhysicalSky::RenderCloudCrossSection()
{
	auto* weather = weatherMap.Weather();
	if (!texCloudCrossSection || !csCloudCrossSection || !cloudCrossSectionCB || !weather || !weatherCurlSrv || !weatherWorleySrv || !weatherProfilesSrv ||
		!baseShapeNoiseSrv || !cloudProfileLutSrv || !cloudAdjustmentLutSrv)
		return;

	const auto& low = VisibleLow();
	const float2 base = low.GetLayerRangeKm(false);
	const float2 storm = low.GetLayerRangeKm(true);
	const auto span = weatherMap.SpanMeters();
	const float spanX = span.x, spanY = span.y;
	const auto camera = globals::game::frameBufferCached.GetCameraPosAdjust();
	const float2 cameraMeters{ camera.x * Util::Units::GAME_UNIT_TO_M, camera.y * Util::Units::GAME_UNIT_TO_M };

	const auto range = low.GetAltitudeRangeKm(weatherMap.CumulusBaseAllowanceKm());
	auto* detailNoise = low.nvdfDetail > 0.f ? voxelCloudManager.Noise() : nullptr;
	const std::array cloudFields{ weatherMap.Convection(), weatherMap.ConvectionMask(), weatherMap.BodyMaterial(), CumulusParentNoise() };
	auto* shapeNoise = baseShapeNoiseSrv.get();
	const std::array verticalLuts{ cloudProfileLutSrv.get(), cloudAdjustmentLutSrv.get() };
	const CloudCrossSectionCB data{
		.field = { 1.f / spanX, 1.f / spanY, range.x * 1000.f, range.y * 1000.f },
		.cameraSpan = { cameraMeters.x, cameraMeters.y, spanX, spanY },
		.shape = { base.x * 1000.f, storm.x * 1000.f, TransportPhase(), std::clamp(low.baseFadeMeters, 0.f, 450.f) },
		.extinction = { std::clamp(low.stratusExtinction, 0.f, .75f), std::clamp(low.cumulusExtinction, 0.f, .75f), std::clamp(low.stormExtinction, 0.f, .75f), volWind.disturbance },
		.wind = { static_cast<float>(volWind.lowOffset[0]), static_cast<float>(volWind.lowOffset[1]),
			detailNoise ? std::clamp(low.nvdfDetail, 0.f, 1.f) : 0.f, std::clamp(low.baseHeightVariation, 0.f, 450.f) },
		.skipShapeNoise = settings.cloudNoise.skipShapeNoise ? 1u : 0u,
		.finiteCloudWeather = weatherMap.AddressFlags(),
		.columnOriginUV = weatherMap.ColumnOriginUV(),
		.columnFrequency = weatherMap.ColumnFrequency(),
		.profileOriginUV = weatherMap.ProfileOriginUV(),
	};
	cloudCrossSectionCB->Update(data);

	auto* context = globals::d3d::context;
	auto* cb = cloudCrossSectionCB->CB();
	ID3D11ShaderResourceView* profiles[] = { weatherWorleySrv.get(), weatherProfilesSrv.get() };
	ID3D11SamplerState* samplers[] = { sampTileable.get(), sampTr.get() };
	auto* uav = texCloudCrossSection->uav.get();
	context->CSSetConstantBuffers(0, 1, &cb);
	context->CSSetSamplers(2, 2, samplers);
	context->CSSetShaderResources(Slots::kCloudWeather, 1, &weather);
	auto* columns = weatherMap.Columns();
	context->CSSetShaderResources(Slots::kWeatherColumns, 1, &columns);
	auto* cloudBody = weatherMap.Body();
	context->CSSetShaderResources(Slots::kCloudBody, 1, &cloudBody);
	auto* transport = convectiveTransportSrv.get();
	context->CSSetShaderResources(Slots::kConvectiveTransport, 1, &transport);
	context->CSSetShaderResources(Slots::kVoxelNoise, 1, &detailNoise);
	context->CSSetShaderResources(4, 1, &shapeNoise);
	context->CSSetShaderResources(11, 2, verticalLuts.data());
	context->CSSetShaderResources(Slots::kCloudFields, 4, cloudFields.data());
	context->CSSetShaderResources(Slots::kWeatherShapeBase, 2, profiles);
	auto* curl = weatherCurlSrv.get();
	context->CSSetShaderResources(Slots::kWeatherCurl, 1, &curl);
	context->CSSetUnorderedAccessViews(0, 1, &uav, nullptr);
	context->CSSetShader(csCloudCrossSection.get(), nullptr, 0);
	globals::profiler->BeginPass("PhysicalSky::CloudCrossSection");
	context->Dispatch((kCloudCrossSectionW + 7u) >> 3, (kCloudCrossSectionH + 7u) >> 3, 1);
	globals::profiler->EndPass();

	ID3D11ShaderResourceView* nullSrvs[4] = {};
	ID3D11UnorderedAccessView* nullUav = nullptr;
	ID3D11Buffer* nullCb = nullptr;
	ID3D11SamplerState* nullSamplers[2] = {};
	context->CSSetShaderResources(Slots::kCloudWeather, 1, nullSrvs);
	context->CSSetShaderResources(Slots::kWeatherColumns, 1, nullSrvs);
	context->CSSetShaderResources(Slots::kCloudBody, 1, nullSrvs);
	context->CSSetShaderResources(Slots::kConvectiveTransport, 1, nullSrvs);
	context->CSSetShaderResources(Slots::kVoxelNoise, 1, nullSrvs);
	context->CSSetShaderResources(4, 1, nullSrvs);
	context->CSSetShaderResources(11, 2, nullSrvs);
	context->CSSetShaderResources(Slots::kCloudFields, 4, nullSrvs);
	context->CSSetShaderResources(Slots::kWeatherShapeBase, 2, nullSrvs);
	context->CSSetShaderResources(Slots::kWeatherCurl, 1, nullSrvs);
	context->CSSetUnorderedAccessViews(0, 1, &nullUav, nullptr);
	context->CSSetConstantBuffers(0, 1, &nullCb);
	context->CSSetSamplers(2, 2, nullSamplers);
	context->CSSetShader(nullptr, nullptr, 0);

	cloudCrossSectionCamera = cameraMeters;
	cloudCrossSectionDirty = false;
	cloudCrossSectionReady = true;
}

void PhysicalSky::UpdateCloudWind()
{
	auto* ui = globals::game::ui;
	const double frame = ui && !ui->GameIsPaused() ? RE::GetSecondsSinceLastFrame() : 0.0;
	double elapsed = std::isfinite(frame) && frame > 0.0 ? frame : 0.0;
	// Pausing freezes ordinary advection, but a wait, a load or a console
	// time edit must not wait for unpause to replace the previous sky.
	if (const auto* calendar = globals::game::calendar) {
		const float hours = calendar->GetHoursPassed();
		const float hourOfDay = calendar->GetHour();
		const double scale = calendar->timeScale ? calendar->GetTimescale() : 0.;
		if (std::isfinite(hours) && std::isfinite(hourOfDay)) {
			// GameHour can change independently of GameDaysPassed. Use the
			// latter to disambiguate midnight and multi-day waits.
			const double clockDelta = double(hourOfDay) - lastCloudHourOfDay;
			const double days = std::round((hours - lastCloudHours - clockDelta) / 24.0);
			const double delta = (clockDelta + 24.0 * days) * 3600.0;
			// Paused clock edits have no normal frame increment. When running,
			// allow for the calendar and render hooks landing one frame apart.
			const double expected = std::isfinite(scale) && scale > 0. ? elapsed * scale : 0.;
			const double tolerance = elapsed == 0. ? .01 : std::max(1., 2. * expected);
			if (lastCloudHours >= 0.f && std::abs(delta - expected) > tolerance) {
				cloudTimeCut = true;
				elapsed = std::isfinite(scale) && scale > 0. ? delta / scale : delta;
			}
			lastCloudHours = hours;
			lastCloudHourOfDay = hourOfDay;
		}
	}
	if (elapsed == 0.0)
		return;

	const auto& layer = settings.cloudLayer;
	const float2 lowVelocity = CloudVelocity(layer.wind.lowVelocity);
	const float2 highVelocity = CloudVelocity(layer.wind.highVelocity);
	const float midAdvect = layer.middle.GetWindAdvectionScale();
	volWind.lowOffset[0] += lowVelocity.x * elapsed;
	volWind.lowOffset[1] += lowVelocity.y * elapsed;
	volWind.highOffset[0] += highVelocity.x * elapsed;
	volWind.highOffset[1] += highVelocity.y * elapsed;
	volWind.middleOffset[0] += highVelocity.x * midAdvect * elapsed;
	volWind.middleOffset[1] += highVelocity.y * midAdvect * elapsed;
	// Loading a save can advance the calendar by years. At that distance
	// the float wind passed to the shaders can stand still for dozens of
	// frames, then jump several metres. Rebase only when the map and
	// checkerboard history are already being invalidated. The procedural
	// fields are not periodic, so never wrap a continuously moving sky.
	if (cloudTimeCut) {
		for (auto* offset : { &volWind.lowOffset, &volWind.middleOffset, &volWind.highOffset }) {
			for (double& metres : *offset)
				metres = std::remainder(metres, 131072.0);
		}
	}
	volWind.phase += CloudUnitParameter(layer.wind.development) * 0.03 * elapsed;
	// The 24-frame velocity cycle, 4096-unit weather cycle (rate 1.5)
	// and middle layer all repeat after 8192 phase units.
	if (volWind.phase < 0.0)
		volWind.phase -= 8192.0 * std::floor(volWind.phase / 8192.0);
	volWind.stormTime += std::max(0.0, frame);
	volWind.disturbance = std::lerp(volWind.disturbance, CloudUnitParameter(layer.wind.disturbance), static_cast<float>(-std::expm1(-std::abs(elapsed) / 2.0)));
}

static float CoronaDiameter(float value)
{
	return std::isfinite(value) ? std::clamp(value, 0.f, 60.f) : 0.f;
}

static float CoronaWeight(float diameter)
{
	const float fade = std::min(CoronaDiameter(diameter) / 5.f, 1.f);
	return fade * fade;
}

void PhysicalSky::UpdateDiskPhaseLut()
{
	if (!csDiskPhaseLutGen || !texDiskPhaseLut || !diskPhaseCb)
		return;
	const auto& lighting = settings.cloudLayer.lighting;
	const auto fit = CloudMiePhase(lighting.dropletDiameter).coefficients;
	const decltype(diskPhaseParameters) parameters = {
		fit.x, fit.y, fit.z, fit.w,
		cbData.diskAngularRadius.x, cbData.diskAngularRadius.y, cbData.diskAngularRadius.z, 0.f,
		std::clamp(lighting.phaseForwardG, 0.f, .95f), std::clamp(lighting.phaseBackwardG, -.95f, 0.f),
		std::clamp(settings.aerosolPhaseG, -.999f, .999f), std::lerp(.82f, .94f, std::clamp(1.f - std::abs(settings.silverLiningSpread), 0.f, 1.f)),
		std::max(5.f, CoronaDiameter(settings.cloudLayer.middle.coronaDiameter)),
		std::max(5.f, CoronaDiameter(settings.cloudLayer.cirrus.coronaDiameter)), 0.f, 0.f
	};
	auto* context = globals::d3d::context;
	const auto unchanged = [&](size_t first, size_t end) {
		return diskPhaseValid && std::equal(parameters.begin() + first, parameters.begin() + end, diskPhaseParameters.begin() + first);
	};
	const bool discChanged = !unchanged(4, 7);
	const bool baseChanged = discChanged || !unchanged(0, 12);
	const bool coronaChanged = discChanged || !unchanged(12, 14);
	if (baseChanged || coronaChanged) {
		ID3D11ShaderResourceView* nullSrv = nullptr;
		context->PSSetShaderResources(Slots::kDiskPhaseLut, 1, &nullSrv);
		context->CSSetShaderResources(Slots::kDiskPhaseLut, 1, &nullSrv);
		auto dispatchParameters = parameters;
		const uint32_t firstRow = baseChanged ? 0u : 3u;
		// Each base row also writes the corresponding multiple-scatter row.
		const uint32_t lastRow = coronaChanged ? 9u : 3u;
		const uint32_t width = baseChanged ? kDiskPhaseLutSize : kCloudCoronaLutSize;
		dispatchParameters[14] = static_cast<float>(firstRow);
		diskPhaseCb->Update(dispatchParameters);
		auto* constants = diskPhaseCb->CB();
		winrt::com_ptr<ID3D11Buffer> previousConstants;
		context->CSGetConstantBuffers(0, 1, previousConstants.put());
		context->CSSetConstantBuffers(0, 1, &constants);
		auto* uav = texDiskPhaseLut->uav.get();
		context->CSSetUnorderedAccessViews(0, 1, &uav, nullptr);
		context->CSSetShader(csDiskPhaseLutGen.get(), nullptr, 0);
		globals::profiler->BeginPass("PhysicalSky::DiskPhaseLut");
		context->Dispatch((width + 63u) / 64u, lastRow - firstRow, 1);
		globals::profiler->EndPass();
		uav = nullptr;
		context->CSSetUnorderedAccessViews(0, 1, &uav, nullptr);
		context->CSSetShader(nullptr, nullptr, 0);
		constants = previousConstants.get();
		context->CSSetConstantBuffers(0, 1, &constants);
		diskPhaseParameters = parameters;
		diskPhaseValid = true;
	}
	auto* srv = texDiskPhaseLut->srv.get();
	context->CSSetShaderResources(Slots::kDiskPhaseLut, 1, &srv);
}

float3 PhysicalSky::ResolveCloudLightDirection() const
{
	float3 cloudLightDir = cbData.sunDir;
	if (auto* shaderManager = globals::game::smState) {
		if (auto* shadowSceneNode = shaderManager->shadowSceneNode[0]) {
			auto shadowSunLight = shadowSceneNode->GetRuntimeData().sunLight;
			if (shadowSunLight && shadowSunLight->light) {
				if (auto* dirLight = skyrim_cast<RE::NiDirectionalLight*>(shadowSunLight->light.get())) {
					const auto& direction = dirLight->GetWorldDirection();
					cloudLightDir = { -direction.x, -direction.y, -direction.z };
					const float lengthSq = cloudLightDir.x * cloudLightDir.x + cloudLightDir.y * cloudLightDir.y + cloudLightDir.z * cloudLightDir.z;
					if (lengthSq > 1e-6f) {
						const float invLength = 1.0f / std::sqrt(lengthSq);
						cloudLightDir.x *= invLength;
						cloudLightDir.y *= invLength;
						cloudLightDir.z *= invLength;
					} else {
						cloudLightDir = cbData.sunDir;
					}
				}
			}
		}
	}
	// Ground shadow directions may be elevation-clamped or switched to a moon
	// while elevated clouds are still sunlit. Trace their actual solar column.
	if (cbData.volCloudUseSun != 0)
		cloudLightDir = cbData.sunDir;
	return cloudLightDir;
}

PhysicalSky::VolumetricCloudCB PhysicalSky::BuildVolumetricCloudCB(const float3& a_cloudLightDir, const float2& a_frameDim,
	uint32_t a_lowW, uint32_t a_lowH, const MidCloudTextureSet& a_middleTextures, bool a_renderCirrus,
	ID3D11ShaderResourceView* a_voxelNoise, float4& a_outAmbientPhase)
{
	const float2 textureDim = { static_cast<float>(texVolTr->desc.Width), static_cast<float>(texVolTr->desc.Height) };
	const uint32_t renderW = static_cast<uint32_t>(a_frameDim.x);
	const uint32_t renderH = static_cast<uint32_t>(a_frameDim.y);

	const auto& low = VisibleLow();
	const auto& cirrus = settings.cloudLayer.cirrus;
	const auto& middle = VisibleMiddle();
	const auto& lighting = settings.cloudLayer.lighting;
	const auto middleAltitude = middle.GetAltitudeRange(VisibleWeather().region.strength);
	const float middleRefAltM = std::isfinite(middle.altitude) ? std::clamp(middle.altitude, 1000.f, 12000.f) : 3800.f;
	const float2 windShear = settings.cloudLayer.wind.VelocityShear();
	const float2 upperWind = CloudVelocity(settings.cloudLayer.wind.highVelocity);
	const float invWind = 1.f / std::sqrt(4.f + upperWind.x * upperWind.x + upperWind.y * upperWind.y);
	// Convert wind shear (m/s) across ~3 km layer separation into horizontal trail slope (m horizontal / m fall),
	// assuming ~0.8 m/s ice-crystal fall speed, clamped cleanly for conservative bounds.
	const float2 virgaShear = {
		std::clamp(windShear.x / 30.f, -0.75f, 0.75f),
		std::clamp(windShear.y / 30.f, -0.75f, 0.75f)
	};
	const uint32_t middleFlags = midCloudMapManager.AddressFlags() |
	                             (a_voxelNoise ? 8u : 0u);

	const auto& previousWind = volMainHistoryValid ? volHistoryWind : volWind;
	const auto toGameOffset = [](const std::array<double, 2>& value) -> float2 {
		return { static_cast<float>(value[0] / Util::Units::GAME_UNIT_TO_M), static_cast<float>(value[1] / Util::Units::GAME_UNIT_TO_M) };
	};
	const auto toGameDelta = [](const std::array<double, 2>& current, const std::array<double, 2>& previous) -> float2 {
		return { static_cast<float>((current[0] - previous[0]) / Util::Units::GAME_UNIT_TO_M), static_cast<float>((current[1] - previous[1]) / Util::Units::GAME_UNIT_TO_M) };
	};
	const float2 noiseWindOffset = toGameOffset(volWind.lowOffset);
	const float2 windDelta = toGameDelta(volWind.lowOffset, previousWind.lowOffset);
	const float2 lowAltitudeRange = low.GetAltitudeRangeKm(weatherMap.CumulusBaseAllowanceKm());
	const float lowCloudBaseKm = lowAltitudeRange.x;
	const float lowCloudTopKm = lowAltitudeRange.y;
	const float cloudCurvatureRadius = KilometersToGameUnits(2.f * settings.cloudLayer.curvatureRadius);
	const auto stormAltitude = cloudStormManager.Altitude();
	const bool stormActive = cloudStormManager.Count() > 0;
	float volumeBottomKm = stormActive ? std::min(lowCloudBaseKm, stormAltitude.x * 0.001f) : lowCloudBaseKm;
	float volumeTopKm = stormActive ? std::max(lowCloudTopKm, stormAltitude.y * 0.001f) : lowCloudTopKm;
	if (middle.enabled) {
		volumeBottomKm = std::min(volumeBottomKm, middleAltitude.x * .001f);
		volumeTopKm = std::max(volumeTopKm, middleAltitude.y * .001f);
	}
	if (voxelCloudManager.Count() > 0) {
		const auto altitude = voxelCloudManager.Altitude();
		volumeBottomKm = std::min(volumeBottomKm, altitude.x * .001f);
		volumeTopKm = std::max(volumeTopKm, altitude.y * .001f);
	}

	const auto cameraPosition = globals::game::frameBufferCached.GetCameraPosAdjust();
	const CloudMiePhase lowCloudPhase(lighting.dropletDiameter);
	const float shadowBottomKm = low.GetShadowBottomKm(volumeBottomKm, settings.shadowVolumeRange, kShadowVolW, { cameraPosition.x, cameraPosition.y }, settings.cloudLayer.curvatureRadius);

	VolumetricCloudCB cloudData = {
		.rayMarchRange = KilometersToGameUnits(std::clamp(settings.rayMarchRange, 1.f, 64.f)),
		.shadowVolumeRange = KilometersToGameUnits(settings.shadowVolumeRange),
		.marchStepScale = std::clamp(settings.marchStepScale, 0.0625f, 4.f),
		.cloudFrameIndex = volFrameIndex,

		.rcpFrameDim = float2(1.0f) / textureDim,
		.activeFrameDim = { static_cast<float>(renderW), static_cast<float>(renderH) },
		.lowFrameDim = { static_cast<float>(a_lowW), static_cast<float>(a_lowH) },
		.previousFrameDim = volHistoryFrameDim,

		.dirlightDir = a_cloudLightDir,
		.bottomZ = cbData.zBottom,
		.previousCamera = volHistoryCamera,
		.planetRadius = cbData.rPlanet,

		.lowestCloudAltitude = KilometersToGameUnits(volumeBottomKm),
		.highestCloudAltitude = KilometersToGameUnits(volumeTopKm),
		.lowCloudBaseAltitude = KilometersToGameUnits(lowCloudBaseKm),
		.lowCloudTopAltitude = KilometersToGameUnits(lowCloudTopKm),

		.weatherBaseTopAltitude = KilometersToGameUnits(low.GetLayerRangeKm(false).y),
		.weatherStormTopAltitude = KilometersToGameUnits(low.GetLayerRangeKm(true).y),
		.cloudCurvatureRadius = cloudCurvatureRadius,
		.weatherBaseDeltaMeters = (low.GetLayerRangeKm(true).x - low.GetLayerRangeKm(false).x) * 1000.f,

		.shadowVolumeBottom = KilometersToGameUnits(shadowBottomKm),
		.shadowVolumeTop = KilometersToGameUnits(volumeTopKm),
		.historyValid = volMainHistoryValid ? 1u : 0u,
		.cirrusEnabled = a_renderCirrus ? 1u : 0u,

		.weatherFrequency = { Util::Units::GAME_UNIT_TO_M / weatherMap.SpanMeters().x, Util::Units::GAME_UNIT_TO_M / weatherMap.SpanMeters().y },
		.noiseWindOffset = noiseWindOffset,
		.cloudWindDelta = windDelta,
		.cirrusWindOffset = toGameOffset(volWind.highOffset),

		.cirrusWindDelta = toGameDelta(volWind.highOffset, previousWind.highOffset),
		.cirrusAltitude = KilometersToGameUnits(cirrus.GetAltitudeKm()),
		.cirrusUvInvSize = 1.f / cirrus.GetUvSize(),

		.cirrusDensityScale = std::max(cirrus.densityScale, 0.f),
		.cirrusLightThickness = std::max(lighting.cirrusLightThickness, 1.f),
		.phaseForwardG = std::clamp(lighting.phaseForwardG, 0.f, 0.95f),
		.phaseBackwardG = std::clamp(lighting.phaseBackwardG, -0.95f, 0.f),

		.cumulusExtinction = std::clamp(low.cumulusExtinction, 0.f, .75f),
		.coverageBottomPower = 0.4375f,
		.coverageHeightRange = 0.3f,
		.bottomDensityPower = 4.6f,
		.bottomDensityWidth = 6.8f,
		.topExpansion = 0.f,
		.scatterDensityThreshold = std::max(lighting.scatterDensityThreshold, 0.001f),
		.scatterDensityPower = std::max(lighting.scatterDensityPower, 0.01f),

		.cloudLightingScale = std::max(lighting.brightness, 0.f),
		.sunExtinction = std::max(lighting.sunExtinction, 0.f),
		.viewExtinction = std::max(lighting.viewExtinction, 0.f),
		.ambientStrength = std::max(lighting.ambientStrength, 0.f),

		.msAlbedo = std::clamp(lighting.msAlbedo, 0.f, 0.9999f),
		.msStrength = std::max(lighting.msStrength, 0.f),

		.weatherDetail = { a_voxelNoise ? std::clamp(low.nvdfDetail, 0.f, 1.f) : 0.f, 0.f, std::clamp(low.baseFadeMeters, 0.f, 450.f), volWind.disturbance },
		.previousViewProj = volHistoryViewProj,

		.lowCloudPhase = lowCloudPhase.coefficients,
		.stormCount = cloudStormManager.Count(),
		.voxelCount = voxelCloudManager.Count(),
		.voxelAltitude = voxelCloudManager.Altitude(),
		.skipShapeNoise = settings.cloudNoise.skipShapeNoise ? 1u : 0u,
		.useVoxelNoise = middleFlags,
		.noisePadding = { volMainHistoryValid ? volHistoryCurvatureRadius : cloudCurvatureRadius, cloudSettingsChanged ? .25f : 0.f },
		.middleLayer = { KilometersToGameUnits(middleAltitude.x * .001f), KilometersToGameUnits(middleAltitude.y * .001f),
			bool(a_middleTextures) && std::isfinite(middle.densityScale) ? std::clamp(middle.densityScale, 0.f, 1.f) : 0.f,
			KilometersToGameUnits(middleRefAltM * .001f) },
		.middleNearWindow = { midCloudMapManager.NearOriginMeters().x, midCloudMapManager.NearOriginMeters().y,
			1.f / std::max(midCloudMapManager.NearSpanMeters().x, 1.f), 1.f / std::max(midCloudMapManager.NearSpanMeters().y, 1.f) },
		.middleFarWindow = { midCloudMapManager.FarOriginMeters().x, midCloudMapManager.FarOriginMeters().y,
			1.f / std::max(midCloudMapManager.FarSpanMeters().x, 1.f), 1.f / std::max(midCloudMapManager.FarSpanMeters().y, 1.f) },
		.middleWindAndFlags = { toGameOffset(volWind.middleOffset).x, toGameOffset(volWind.middleOffset).y,
			toGameDelta(volWind.middleOffset, previousWind.middleOffset).x, toGameDelta(volWind.middleOffset, previousWind.middleOffset).y },
		.middleOptics = { a_voxelNoise && std::isfinite(middle.nvdfDetail) ? std::clamp(middle.nvdfDetail, 0.f, 1.f) : 0.f,
			middle.GetLaminarStacking(), virgaShear.x, virgaShear.y },
		.stormExtinction = std::clamp(low.stormExtinction, 0.f, .75f),
		.stratusExtinction = std::clamp(low.stratusExtinction, 0.f, .75f),
		.usePerformanceCloudSteps = settings.usePerformanceCloudSteps ? 1u : 0u,
		.weatherLightFirstSlice = (volFrameIndex * kWeatherSlicesPerFrame) % kWeatherSunSlices,
		.baseHeightVariation = std::clamp(low.baseHeightVariation, 0.f, 450.f),
		.transportPhase = TransportPhase(),
		.finiteCloudWeather = weatherMap.AddressFlags(),
		.cloudCascadeShadows = settings.cloudCascadeShadows ? 1u : 0u,
		// A narrow distribution contributes only a fraction of the layer's
		// single scattering. Irregular ice has a smaller coherent fraction.
		.upperCloudCorona = { 0.12f * CoronaWeight(middle.coronaDiameter), 0.05f * CoronaWeight(cirrus.coronaDiameter) },
		.middleFilamentAxis = { upperWind.x * invWind, upperWind.y * invWind },
		.columnOriginUV = weatherMap.ColumnOriginUV(),
		.columnFrequency = weatherMap.ColumnFrequency(),
		.profileOriginUV = weatherMap.ProfileOriginUV(),
		.regionalViewRange = KilometersToGameUnits(weatherMap.RegionalViewKm()),
	};
	cloudStormManager.UpdateMotion(volWind.stormTime, previousWind.stormTime,
		CloudVelocity(settings.cloudLayer.wind.lowVelocity), CloudVelocity(settings.cloudLayer.wind.highVelocity),
		low.GetLayerRangeKm(false).x * 1000.f, settings.cloudLayer.cirrus.GetAltitudeKm() * 1000.f);
	cloudData.msTransportExtinction = 1.f - cloudData.msAlbedo * static_cast<float>(lowCloudPhase.MeanCosine());
	cloudData.msBoundaryWidth = std::clamp(lighting.msBoundaryWidth, 1.f, 200.f);
	cloudData.msCalibration = CloudMsCoefficients(cloudData.msAlbedo, lowCloudPhase);
	a_outAmbientPhase = lowCloudPhase.AmbientPhase(cloudData.msAlbedo);
	return cloudData;
}

PhysicalSky::WeatherLightPlan PhysicalSky::PlanWeatherLightUpdate(VolumetricCloudCB& a_cloudData, const float3& a_cloudLightDir, bool a_mainView, bool a_updateAmbient)
{
	// Both light grids scroll by whole texels.
	// Reserve the 12 km diffuse flight plus half a tile for center rounding.
	constexpr UINT kLightTiles = 16u;
	static_assert(kWeatherSunWidth % (2 * kLightTiles) == 0);
	constexpr float kCellSize = 4096.f;  // Skyrim exterior cell in game units
	const float reach = a_cloudData.rayMarchRange + 12000.f / Util::Units::GAME_UNIT_TO_M;
	const float tile = kCellSize * std::ceil(reach / (0.5f * (kLightTiles - 1u) * kCellSize));
	const auto cameraPosition = globals::game::frameBufferCached.GetCameraPosAdjust();
	const auto gridCenter = [tile](float camera, float wind) { return std::round((camera - wind) / tile) * tile + wind; };
	const float4 nextGrid{ gridCenter(cameraPosition.x, a_cloudData.noiseWindOffset.x),
		gridCenter(cameraPosition.y, a_cloudData.noiseWindOffset.y), 0.f, 0.5f * kLightTiles * tile };

	WeatherLightPlan plan{};
	if (a_mainView) {
		if (weatherLightValid) {
			weatherLightGrid.x += a_cloudData.noiseWindOffset.x - weatherLightLastWind.x;
			weatherLightGrid.y += a_cloudData.noiseWindOffset.y - weatherLightLastWind.y;
		}
		a_cloudData.weatherPreviousLightGrid = weatherLightGrid;
		const float scroll = std::max(std::abs(nextGrid.x - weatherLightGrid.x), std::abs(nextGrid.y - weatherLightGrid.y));
		// Continuous weather blends change the settings key every frame. Refresh their
		// slices in rotation; rebuild on a cut or a layer shift larger than one slice.
		const float sliceHeight = (a_cloudData.lowCloudTopAltitude - a_cloudData.lowCloudBaseAltitude) / kWeatherSunSlices;
		// At each handoff the near probes point at the current disc, while
		// the far column can retain light from a whole update cycle ago.
		constexpr float kMaxSolarShiftCos = 0.9999619f;  // 0.5 degrees
		const bool solarShift = weatherLightValid && std::ranges::any_of(weatherLightSliceDirections, [&](const float3& direction) {
			return direction.x * a_cloudLightDir.x + direction.y * a_cloudLightDir.y + direction.z * a_cloudLightDir.z < kMaxSolarShiftCos;
		});
		const bool rebuildGrid = !weatherLightValid || !volMainHistoryValid || nextGrid.w != weatherLightGrid.w || scroll > 2.5f * tile ||
		                         std::abs(weatherLightAltitudes.x - a_cloudData.lowCloudBaseAltitude) > sliceHeight ||
		                         std::abs(weatherLightAltitudes.y - a_cloudData.lowCloudTopAltitude) > sliceHeight;
		plan.rebuildAmbient = a_updateAmbient && (rebuildGrid || !weatherAmbientValid || !a_cloudData.historyValid);
		plan.rebuildSun = rebuildGrid || plan.rebuildAmbient || solarShift;
		plan.reprojectSun = !plan.rebuildSun && scroll > 0.5f * tile;
		weatherLightGrid = nextGrid;
		weatherLightLastWind = a_cloudData.noiseWindOffset;
		weatherLightAltitudes = { a_cloudData.lowCloudBaseAltitude, a_cloudData.lowCloudTopAltitude };
	}
	a_cloudData.weatherLightGrid = weatherLightGrid;
	a_cloudData.weatherLightSeedStride = plan.rebuildSun ? kWeatherSeedStride : 1u;
	a_cloudData.updateAmbientMip = a_updateAmbient ? (plan.rebuildAmbient ? 2u : 1u) : 0u;
	if (plan.rebuildAmbient)
		weatherAmbientUpdates = 0;
	a_cloudData.weatherAmbientUpdate = weatherAmbientUpdates;
	return plan;
}

void PhysicalSky::UpdateWeatherLightVolumes(const VolumetricCloudCB& a_cloudData, const float3& a_cloudLightDir, const WeatherLightPlan& a_plan, bool a_updateAmbient)
{
	auto* context = globals::d3d::context;
	ID3D11ShaderResourceView* nullInput = nullptr;
	ID3D11UnorderedAccessView* nullOutput = nullptr;
	globals::profiler->BeginPass("PhysicalSky::WeatherDirectLight");
	const auto buildSlices = [&](UINT width, UINT slices) {
		auto* output = weatherLightVolume->uav.get();
		context->CSSetUnorderedAccessViews(0, 1, &output, nullptr);
		context->CSSetShader(csWeatherLightSlices.get(), nullptr, 0);
		context->Dispatch(width / 8, width / 8, slices);
		context->CSSetUnorderedAccessViews(0, 1, &nullOutput, nullptr);
	};
	constexpr UINT ambientWidth = kWeatherSunWidth / 2, ambientSlices = kWeatherSunSlices / 2;
	const auto buildAmbient = [&](Texture3D& volume, UINT width, UINT slices) {
		auto* output = volume.uav.get();
		context->CSSetUnorderedAccessViews(1, 1, &output, nullptr);
		context->CSSetShader(csWeatherAmbientSlices.get(), nullptr, 0);
		context->Dispatch((width + 7u) / 8u, (width + 7u) / 8u, slices);
		context->CSSetUnorderedAccessViews(1, 1, &nullOutput, nullptr);
	};
	if (a_plan.rebuildSun) {
		buildSlices(kWeatherSunWidth / kWeatherSeedStride, kWeatherSunSlices);
		weatherLightSliceDirections.fill(a_cloudLightDir);
	}
	if (a_plan.rebuildAmbient) {
		auto* coarseSun = weatherLightVolume->srv.get();
		context->CSSetShaderResources(Slots::kWeatherSun, 1, &coarseSun);
		buildAmbient(*weatherAmbientResponse, ambientWidth / 4, ambientSlices);
		context->CSSetShaderResources(Slots::kWeatherSun, 1, &nullInput);
	}
	if (a_plan.rebuildSun || a_plan.reprojectSun) {
		auto* oldVolume = weatherLightVolume->srv.get();
		auto* oldAmbient = a_updateAmbient ? weatherAmbientResponse->srv.get() : nullptr;
		ID3D11UnorderedAccessView* outputs[] = { weatherLightHistory->uav.get(), a_updateAmbient ? weatherAmbientHistory->uav.get() : nullptr };
		context->CSSetShaderResources(Slots::kWeatherSun, 1, &oldVolume);
		context->CSSetShaderResources(Slots::kWeatherAmbientResponse, 1, &oldAmbient);
		context->CSSetUnorderedAccessViews(0, 2, outputs, nullptr);
		context->CSSetShader(csWeatherLightReproject.get(), nullptr, 0);
		context->Dispatch(kWeatherSunWidth / 8, kWeatherSunWidth / 8, kWeatherSunSlices);
		ID3D11UnorderedAccessView* nullOutputs[2]{};
		context->CSSetUnorderedAccessViews(0, 2, nullOutputs, nullptr);
		context->CSSetShaderResources(Slots::kWeatherSun, 1, &nullInput);
		context->CSSetShaderResources(Slots::kWeatherAmbientResponse, 1, &nullInput);
		weatherLightVolume.swap(weatherLightHistory);
		if (a_updateAmbient)
			weatherAmbientResponse.swap(weatherAmbientHistory);
	}
	if (!a_plan.rebuildSun) {
		buildSlices(kWeatherSunWidth, kWeatherSlicesPerFrame);
		weatherLightSliceDirections[a_cloudData.weatherLightFirstSlice / kWeatherSlicesPerFrame] = a_cloudLightDir;
	}
	auto* sunVolume = weatherLightVolume->srv.get();
	context->CSSetShaderResources(Slots::kWeatherSun, 1, &sunVolume);
	if (a_updateAmbient && !a_plan.rebuildAmbient) {
		auto* ambientHistory = weatherAmbientResponse->srv.get();
		context->CSSetShaderResources(Slots::kWeatherAmbientResponse, 1, &ambientHistory);
		buildAmbient(*weatherAmbientHistory, ambientWidth, 1);
		context->CSSetShaderResources(Slots::kWeatherAmbientResponse, 1, &nullInput);
		const UINT slice = weatherAmbientUpdates % ambientSlices;
		const D3D11_BOX box{ 0, 0, slice, 2 * ambientWidth, ambientWidth, slice + 1 };
		context->CopySubresourceRegion(weatherAmbientResponse->resource.get(), 0, 0, 0, slice, weatherAmbientHistory->resource.get(), 0, &box);
		++weatherAmbientUpdates;
	}
	globals::profiler->EndPass();
	weatherLightValid = true;
	weatherAmbientValid = a_updateAmbient;
}

void PhysicalSky::UpdateCloudAmbientVolumes(const std::array<ID3D11ShaderResourceView*, 12>& a_srvs, ID3D11ShaderResourceView* a_ambientShSrv, bool a_updateAmbient)
{
	auto* context = globals::d3d::context;
	auto* renderer = RE::BSGraphics::Renderer::GetSingleton();
	globals::state->BeginPerfEvent("Volumetric Clouds: Ambient SH");
	ID3D11ShaderResourceView* nullAmbientSrv = nullptr;
	context->CSSetShaderResources(Slots::kAmbientSH, 1, &nullAmbientSrv);
	auto* groundReflection = REX::W32::AsReal(renderer->GetRendererData().cubemapRenderTargets[RE::RENDER_TARGETS_CUBEMAP::kREFLECTIONS].SRV);
	context->CSSetShaderResources(Slots::kGroundReflection, 1, &groundReflection);
	auto* partialOutput = texCloudAmbientPartial->uav.get();
	context->CSSetShaderResources(1, static_cast<UINT>(a_srvs.size()), a_srvs.data());
	context->CSSetUnorderedAccessViews(1, 1, &partialOutput, nullptr);
	context->CSSetShader(csVolAmbientSH.get(), nullptr, 0);
	globals::profiler->BeginPass("PhysicalSky::VolumetricCloudAmbientSH");
	const UINT skyRows = a_updateAmbient ? 1 + kWeatherAmbientSkyHeights : 1;
	context->Dispatch(8, 1, skyRows);
	ID3D11UnorderedAccessView* nullUav = nullptr;
	context->CSSetUnorderedAccessViews(1, 1, &nullUav, nullptr);
	auto* partialInput = texCloudAmbientPartial->srv.get();
	context->CSSetShaderResources(Slots::kAmbientPartial, 1, &partialInput);
	auto* ambientShOutput = texVolCloudAmbientSH->uav.get();
	context->CSSetUnorderedAccessViews(0, 1, &ambientShOutput, nullptr);
	context->CSSetShader(csCloudAmbientReduce.get(), nullptr, 0);
	context->Dispatch(1, 1, skyRows);
	globals::profiler->EndPass();
	context->CSSetShaderResources(Slots::kAmbientPartial, 1, &nullAmbientSrv);
	context->CSSetShaderResources(Slots::kGroundReflection, 1, &nullAmbientSrv);
	context->CSSetUnorderedAccessViews(0, 1, &nullUav, nullptr);
	if (a_updateAmbient) {
		globals::profiler->BeginPass("PhysicalSky::WeatherAmbientBoundary");
		auto* boundaryOutput = weatherAmbientBoundary->uav.get();
		context->CSSetShaderResources(Slots::kAmbientSH, 1, &a_ambientShSrv);
		context->CSSetUnorderedAccessViews(1, 1, &boundaryOutput, nullptr);
		context->CSSetShader(csWeatherAmbientBoundary.get(), nullptr, 0);
		context->Dispatch(kWeatherAmbientBoundaryWidth * kWeatherAmbientBands / 8, (kWeatherAmbientBoundaryWidth + 7) / 8, kWeatherAmbientBoundaryDepth);
		context->CSSetUnorderedAccessViews(1, 1, &nullUav, nullptr);
		auto* boundary = weatherAmbientBoundary->srv.get();
		context->CSSetShaderResources(Slots::kWeatherAmbientBoundary, 1, &boundary);
		globals::profiler->EndPass();

		globals::profiler->BeginPass("PhysicalSky::WeatherAmbientResolve");
		auto* response = weatherAmbientResponse->srv.get();
		auto* radiance = weatherAmbientRadiance->uav.get();
		context->CSSetShaderResources(Slots::kWeatherAmbientResponse, 1, &response);
		context->CSSetUnorderedAccessViews(1, 1, &radiance, nullptr);
		context->CSSetShader(csWeatherAmbientResolve.get(), nullptr, 0);
		context->Dispatch(kWeatherSunWidth / 16, kWeatherSunWidth / 16, kWeatherSunSlices / 2);
		context->CSSetUnorderedAccessViews(1, 1, &nullUav, nullptr);
		context->CSSetShaderResources(Slots::kWeatherAmbientResponse, 1, &nullAmbientSrv);
		auto* resolved = weatherAmbientRadiance->srv.get();
		context->CSSetShaderResources(Slots::kWeatherAmbientRadiance, 1, &resolved);
		globals::profiler->EndPass();
	}
	context->CSSetShader(nullptr, nullptr, 0);
	globals::state->EndPerfEvent();
}

void PhysicalSky::RenderCloudShadowPass(const VolumetricCloudCB& a_cloudData, const float3& a_cloudLightDir, bool a_voxelActive)
{
	auto* context = globals::d3d::context;
	auto* state = globals::state;
	// Shadow path: accumulate the cloud extinction column into the 3D shadow
	// volume along the light direction.
	state->BeginPerfEvent("Volumetric Clouds: Shadow Volume");
	std::array<ID3D11UnorderedAccessView*, 1> uavs = { texShadowVolumeRaw->uav.get() };
	ID3D11ShaderResourceView* nullPsShadowSrv = nullptr;
	context->PSSetShaderResources(Slots::kPsShadowVolume, 1, &nullPsShadowSrv);
	context->CSSetUnorderedAccessViews(0, static_cast<UINT>(uavs.size()), uavs.data(), nullptr);

	// Dispatch based on dominant light direction component
	const float shadowRangeGu = KilometersToGameUnits(settings.shadowVolumeRange);
	const float shadowThicknessGu = std::max(a_cloudData.shadowVolumeTop - a_cloudData.shadowVolumeBottom, 1.f);
	float3 rayPxDir = { -a_cloudLightDir.x, -a_cloudLightDir.y, -a_cloudLightDir.z };
	rayPxDir.x *= kShadowVolW / shadowRangeGu;
	rayPxDir.y *= kShadowVolH / shadowRangeGu;
	rayPxDir.z *= kShadowVolD / shadowThicknessGu;
	const float dirMaxComponent = std::max({ std::abs(rayPxDir.x), std::abs(rayPxDir.y), std::abs(rayPxDir.z) });
	const bool horizontal = std::abs(rayPxDir.x) == dirMaxComponent || std::abs(rayPxDir.y) == dirMaxComponent;
	// Use short, coherent groups of samples along each weather ray.
	// Retain the full parallel scan for horizontal single-layer rays.
	const bool tiledColumns = !a_voxelActive && a_cloudData.stormCount == 0u && (!horizontal || a_cloudData.middleLayer.z > 0.f);
	auto* shadowShader = a_voxelActive                    ? csVolShadowVoxel.get() :
	                     a_cloudData.stormCount == 0u     ? (tiledColumns ? csVolShadowColumns.get() : csVolShadowWeather.get()) :
	                     cloudStormManager.VolcanicOnly() ? csVolShadowVolcanic.get() :
	                                                        csVolShadowVolume.get();
	context->CSSetShader(shadowShader, nullptr, 0);
	globals::profiler->BeginPass("PhysicalSky::VolumetricShadowVolume");
	if (tiledColumns) {
		const uint32_t columnsY = horizontal ? kShadowVolD : kShadowVolH;
		// renderShadowColumns wraps integer coordinates with a bit mask.
		static_assert(std::has_single_bit(kShadowVolW) && std::has_single_bit(kShadowVolH) && std::has_single_bit(kShadowVolD));
		static_assert(kShadowVolW % 8u == 0 && kShadowVolH % 8u == 0 && kShadowVolD % 8u == 0);
		context->Dispatch(kShadowVolW / 8u, columnsY / 4u, 1);
	} else if (horizontal) {
		context->Dispatch(kShadowVolW, kShadowVolD, 1);
	} else {
		constexpr uint32_t columnsPerGroup = kShadowVolW / kShadowVolD;
		static_assert(kShadowVolW % kShadowVolD == 0);
		context->Dispatch(kShadowVolW / columnsPerGroup, kShadowVolH, 1);
	}
	ID3D11UnorderedAccessView* nullUav = nullptr;
	context->CSSetUnorderedAccessViews(0, 1, &nullUav, nullptr);
	auto* rawShadow = texShadowVolumeRaw->srv.get();
	context->CSSetShaderResources(Slots::kShadowVolume, 1, &rawShadow);
	auto* filteredShadow = texShadowVolume->uav.get();
	context->CSSetUnorderedAccessViews(0, 1, &filteredShadow, nullptr);
	context->CSSetShader(csVolShadowResample.get(), nullptr, 0);
	context->Dispatch((kShadowVolW + 7u) / 8u, (kShadowVolH + 7u) / 8u, (kShadowVolD + 3u) / 4u);
	context->CSSetUnorderedAccessViews(0, 1, &nullUav, nullptr);
	context->CSSetShaderResources(Slots::kShadowVolume, 1, &nullPsShadowSrv);
	globals::profiler->EndPass();

	context->CSSetShaderResources(Slots::kShadowMean, 1, &nullPsShadowSrv);
	context->PSSetShaderResources(Slots::kShadowMean, 1, &nullPsShadowSrv);
	auto* shadowInput = texShadowVolume->srv.get();
	context->CSSetShaderResources(Slots::kShadowVolume, 1, &shadowInput);
	auto* meanOutput = texCloudShadowMean->uav.get();
	const bool buildAPShadow = globals::features::viewAtmosphere.IsPrepared() && !a_voxelActive && a_cloudData.stormCount == 0u &&
	                           csCloudShadowMeanWeather && texProjectedAPShadow;
	ID3D11UnorderedAccessView* projectedOutput = buildAPShadow ? texProjectedAPShadow->uav.get() : nullptr;
	ID3D11UnorderedAccessView* shadowOutputs[] = { meanOutput, projectedOutput };
	context->CSSetUnorderedAccessViews(0, 2, shadowOutputs, nullptr);
	context->CSSetShader(a_voxelActive ? csCloudShadowMeanVoxel.get() : (a_cloudData.stormCount == 0u ? csCloudShadowMeanWeather.get() : (cloudStormManager.VolcanicOnly() ? csCloudShadowMeanVolcanic.get() : csCloudShadowMean.get())), nullptr, 0);
	globals::profiler->BeginPass("PhysicalSky::CloudShadowMean");
	// Match buildCloudShadowMean: each AP column uses sixteen of the 64 lanes.
	constexpr uint32_t columnsPerAPGroup = 4u;
	static_assert(kProjectedShadowWidth % 64u == 0u && kProjectedShadowWidth % columnsPerAPGroup == 0u);
	const uint32_t columnsPerGroup = buildAPShadow ? columnsPerAPGroup : 64u;
	context->Dispatch(1u + kProjectedShadowWidth / columnsPerGroup, kShadowMeanHeights, 1);
	globals::profiler->EndPass();
	ID3D11UnorderedAccessView* nullShadowOutputs[2]{};
	context->CSSetUnorderedAccessViews(0, 2, nullShadowOutputs, nullptr);
	if (buildAPShadow)
		projectedAPShadowFrame = state->frameCount;
	context->CSSetShaderResources(Slots::kShadowVolume, 1, &nullPsShadowSrv);
	state->EndPerfEvent();
}

void PhysicalSky::InvalidateWeatherSunColumns()
{
	weatherSunColumnPhase = 0;
	weatherSunColumnPublished.rowStride = 0;
	weatherSunColumnPublished.weight = 0.f;
	weatherSunColumnBlendFrames = 0;
}

std::array<ID3D11ShaderResourceView*, 2> PhysicalSky::UpdateWeatherSunColumns(const VolumetricCloudCB& a_cloudData, bool a_enable)
{
	auto* context = globals::d3d::context;
	auto* shader = weatherMap.ColumnsOnly() && csWeatherSunColumnsOnly ? csWeatherSunColumnsOnly.get() : csWeatherSunColumns.get();
	const bool build = a_enable && weatherSunColumns && weatherSunColumnsNext && weatherSunColumnsPrevious && shader;
	if (!build)
		InvalidateWeatherSunColumns();

	ID3D11Buffer* constants = weatherSunColumnCB ? weatherSunColumnCB->CB() : nullptr;
	context->CSSetConstantBuffers(Slots::kSunColumnConstants, 1, &constants);
	if (!build) {
		if (weatherSunColumnCB)
			weatherSunColumnCB->Update(WeatherSunColumnView{});
		return {};
	}

	constexpr float toMetres = Util::Units::GAME_UNIT_TO_M;
	constexpr float maxSolarShiftCos = CloudTransportRefresh::EmitterRefreshCosine;
	const auto light = a_cloudData.dirlightDir;
	const auto& frame = globals::game::frameBufferCached;
	const auto camera = frame.GetCameraPosAdjust();
	const float3 eye = float3{ camera.x, camera.y, camera.z - a_cloudData.bottomZ } * toMetres;
	const float3 shape{ a_cloudData.lowCloudBaseAltitude * toMetres, a_cloudData.lowCloudTopAltitude * toMetres, a_cloudData.bottomZ * toMetres };
	const float3 wind{ a_cloudData.noiseWindOffset.x * toMetres, a_cloudData.noiseWindOffset.y * toMetres, 0.f };
	const auto aligned = [&](const WeatherSunColumnData& data) {
		return light.Dot({ data.direction.x, data.direction.y, data.direction.z }) >= maxSolarShiftCos;
	};
	if (!a_cloudData.historyValid || (shape - weatherSunColumnShape).Length() > kSunColumnSpacing ||
		weatherSunColumnFlags != a_cloudData.finiteCloudWeather) {
		InvalidateWeatherSunColumns();
	}
	// Do not expose a different lighting approximation for a full checkerboard
	// cycle after a time cut. Keep a valid prior for gradual solar drift.
	const bool hasPrior = weatherSunColumnPublished.rowStride != 0;
	const bool rebuild = !hasPrior || !aligned(weatherSunColumnPublished);
	if (weatherSunColumnBlendFrames > 0)
		--weatherSunColumnBlendFrames;
	if (rebuild || (weatherSunColumnPhase != 0 && !aligned(weatherSunColumnPending)))
		weatherSunColumnPhase = 0;

	if (weatherSunColumnPhase == 0) {
		weatherSunColumnShape = shape;
		weatherSunColumnFlags = a_cloudData.finiteCloudWeather;
		// Snap the light lattice in advected world space. Turning the camera
		// should keep the same cache coverage and integration endpoints.
		float3 center = eye;
		const float heightMargin = std::min(700.f, 0.5f * (shape.y - shape.x));
		center.z = std::clamp(center.z, shape.x + heightMargin, shape.y - heightMargin);
		center -= wind;
		// Match WeatherSunColumnDepthSpacing. At grazing incidence, spend part
		// of the light-space span reaching the first cloud bank up-sun.
		const float elevation = std::abs(light.z);
		const float t = std::clamp((elevation - 0.11f) / 0.11f, 0.f, 1.f);
		const float grazing = 1.f - t * t * (3.f - 2.f * t);
		const float depthSpacing = std::lerp(kSunColumnSpacing, 192.f, grazing);
		const float depthSpan = (kSunColumnDepth - 1u) * depthSpacing;
		const float approach = std::max(shape.x - eye.z, 0.f) / std::max(elevation, 0.025f);
		const float sunwardBias = grazing * std::min(approach, depthSpan / 3.f);
		float3 across = (std::abs(light.z) < 0.9f ? float3::UnitZ : float3::UnitY).Cross(light);
		across.Normalize();
		const float3 up = light.Cross(across);
		const auto project = [&](const float3& axis, uint32_t dimension, float spacing = kSunColumnSpacing, float bias = 0.f) {
			const float snapped = std::round((center.Dot(axis) + bias) / spacing);
			return float4{ axis.x, axis.y, axis.z, (snapped - 0.5f * (dimension - 1u)) * spacing };
		};
		const auto fineStart = [&](const float3& axis) {
			const float snapped = std::round((eye - wind).Dot(axis) / kSunColumnFineSpacing);
			return (snapped - 0.5f * (kSunColumnFineWidth - 1u)) * kSunColumnFineSpacing;
		};
		weatherSunColumnPending = {
			.across = project(across, kSunColumnWidth),
			.up = project(up, kSunColumnHeight),
			.direction = project(light, kSunColumnDepth, depthSpacing, sunwardBias),
			.rowStride = rebuild ? 1u : kSunColumnRowBatches,
			.fineOrigin = { fineStart(across), fineStart(up) }
		};
	}

	const auto positionInWind = [&](WeatherSunColumnData data) {
		const float across = data.across.x * wind.x + data.across.y * wind.y;
		const float up = data.up.x * wind.x + data.up.y * wind.y;
		data.across.w += across;
		data.up.w += up;
		data.direction.w += data.direction.x * wind.x + data.direction.y * wind.y;
		data.fineOrigin += float2{ across, up };
		return data;
	};
	auto pending = positionInWind(weatherSunColumnPending);
	pending.rowPhase = weatherSunColumnPhase;
	weatherSunColumnCB->Update(WeatherSunColumnView{ .current = pending });
	auto* output = weatherSunColumnsNext->uav.get();
	context->CSSetUnorderedAccessViews(0, 1, &output, nullptr);
	context->CSSetShader(shader, nullptr, 0);
	globals::profiler->BeginPass("PhysicalSky::WeatherSunColumns");
	context->Dispatch(kSunColumnWidth + kSunColumnFineWidth, kSunColumnHeight / pending.rowStride, 1u);
	globals::profiler->EndPass();
	output = nullptr;
	context->CSSetUnorderedAccessViews(0, 1, &output, nullptr);

	// Publish only after all rows are ready. The texture and basis move together.
	if (++weatherSunColumnPhase == pending.rowStride) {
		weatherSunColumnPhase = 0;
		const auto& previous = weatherSunColumnPublished;
		const bool blend = hasPrior && (previous.across != weatherSunColumnPending.across ||
										   previous.up != weatherSunColumnPending.up ||
										   previous.direction != weatherSunColumnPending.direction ||
										   previous.fineOrigin != weatherSunColumnPending.fineOrigin);
		weatherSunColumnBlendFrames = blend ? kSunColumnBlendFrames : 0u;
		weatherSunColumnPrior = weatherSunColumnPublished;
		weatherSunColumns.swap(weatherSunColumnsPrevious);
		weatherSunColumns.swap(weatherSunColumnsNext);
		weatherSunColumnPending.weight = 1.f;
		weatherSunColumnPublished = weatherSunColumnPending;
	}
	WeatherSunColumnView view{ .current = positionInWind(weatherSunColumnPublished) };
	if (weatherSunColumnBlendFrames > 0) {
		const auto prior = positionInWind(weatherSunColumnPrior);
		view.previousAcross = prior.across;
		view.previousUp = prior.up;
		view.previousDirection = prior.direction;
		const float fade = float(weatherSunColumnBlendFrames) / kSunColumnBlendFrames;
		view.previousFineAndWeight = { prior.fineOrigin.x, prior.fineOrigin.y, fade * fade * (3.f - 2.f * fade), 0.f };
	}
	weatherSunColumnCB->Update(view);
	return { weatherSunColumnBlendFrames > 0 ? weatherSunColumnsPrevious->srv.get() : nullptr,
		weatherSunColumnPublished.rowStride != 0 ? weatherSunColumns->srv.get() : nullptr };
}

void PhysicalSky::RenderMainCloudView(const VolumetricCloudCB& a_cloudData, const float3& a_cloudLightDir, uint32_t a_renderW, uint32_t a_renderH,
	uint32_t a_lowW, uint32_t a_lowH, bool a_stormActive, bool a_renderCirrus, int a_blurRadius, const float4& a_ambientPhase,
	const std::array<ID3D11ShaderResourceView*, 12>& a_srvs, ID3D11ShaderResourceView* a_ambientShSrv,
	ID3D11ShaderResourceView* a_columns, ID3D11ShaderResourceView* a_cloudBody, std::array<ID3D11ShaderResourceView*, 3>& a_outputSrvs)
{
	auto* context = globals::d3d::context;
	auto* state = globals::state;
	const auto cameraPosition = globals::game::frameBufferCached.GetCameraPosAdjust();

	context->CSSetShaderResources(1, static_cast<UINT>(a_srvs.size()), a_srvs.data());
	ID3D11UnorderedAccessView* nullBoundsUav = nullptr;
	ID3D11ShaderResourceView* noMiddleBounds = nullptr;
	context->CSSetShaderResources(Slots::kMiddleBounds, 1, &noMiddleBounds);
	if (a_cloudData.middleLayer.z > 0.f && csMiddleBounds && csMiddleBoundsReduce) {
		if (middleBoundsDirty) {
			globals::profiler->BeginPass("PhysicalSky::MiddleCloudBounds");
			auto* output = middleBoundsUavs[0].get();
			context->CSSetUnorderedAccessViews(5, 1, &output, nullptr);
			context->CSSetShader(csMiddleBounds.get(), nullptr, 0);
			context->Dispatch(kMiddleBoundsSize, kMiddleBoundsSize, 1);
			ID3D11UnorderedAccessView* noOutput = nullptr;
			context->CSSetUnorderedAccessViews(5, 1, &noOutput, nullptr);
			context->CSSetShader(csMiddleBoundsReduce.get(), nullptr, 0);
			for (uint32_t mip = 1; mip < kMiddleBoundsLevels; ++mip) {
				auto* input = middleBoundsSrvs[mip - 1].get();
				output = middleBoundsUavs[mip].get();
				context->CSSetShaderResources(Slots::kMiddleBounds, 1, &input);
				context->CSSetUnorderedAccessViews(5, 1, &output, nullptr);
				const auto groups = ((kMiddleBoundsSize >> mip) + 7u) / 8u;
				context->Dispatch(groups, groups, 1);
				context->CSSetUnorderedAccessViews(5, 1, &noOutput, nullptr);
				context->CSSetShaderResources(Slots::kMiddleBounds, 1, &noMiddleBounds);
			}
			globals::profiler->EndPass();
			middleBoundsDirty = false;
		}
		auto* input = texMiddleBounds->srv.get();
		context->CSSetShaderResources(Slots::kMiddleBounds, 1, &input);
	}
	if (a_cloudData.middleLayer.z > 0.f || a_renderCirrus) {
		ID3D11ShaderResourceView* noSunInput = nullptr;
		context->CSSetShaderResources(Slots::kUpperSunDepth, 1, &noSunInput);
		auto* output = texUpperSunDepth->uav.get();
		context->CSSetUnorderedAccessViews(0, 1, &output, nullptr);
		context->CSSetShader(csUpperSunDepth.get(), nullptr, 0);
		globals::profiler->BeginPass("PhysicalSky::UpperSunDepth");
		context->Dispatch(32, 32, 1);
		globals::profiler->EndPass();
		context->CSSetUnorderedAccessViews(0, 1, &nullBoundsUav, nullptr);
		auto* input = texUpperSunDepth->srv.get();
		context->CSSetShaderResources(Slots::kUpperSunDepth, 1, &input);
	}

	CloudAmbientVolumeCB volumeData{ .phase = a_ambientPhase };
	cloudAmbientVolumeCB->Update(volumeData);
	auto* ambientConstants = cloudAmbientVolumeCB->CB();
	context->CSSetConstantBuffers(2, 1, &ambientConstants);

	globals::features::viewAtmosphere.Bind(true);
	ID3D11UnorderedAccessView* nullUavs[3] = {};
	ID3D11ShaderResourceView* nullTemporalSrvs[6] = {};
	ID3D11ShaderResourceView* nullOutputs[2] = {};
	context->PSSetShaderResources(Slots::kPsCloudOutputBase, 2, nullOutputs);
	context->PSSetShaderResources(Slots::kPsCubeOutputBase, 2, nullOutputs);
	context->PSSetShaderResources(Slots::kPsCubeReserved, 1, nullOutputs);
	context->PSSetShaderResources(Slots::kPsLightningChannels, 1, nullOutputs);
	context->PSSetShaderResources(Slots::kPsLightningCube, 1, nullOutputs);
	texVolCubeTr.swap(texVolCubeHistoryTr);
	const auto voxelRect = voxelCloudManager.ScreenRect(a_cloudData.bottomZ, a_lowW, a_lowH);
	const bool voxelVisible = voxelRect[2] > voxelRect[0] && voxelRect[3] > voxelRect[1] && !state->isMapMenuOpen;
	texVolCubeLum.swap(texVolCubeHistoryLum);
	texVolCubeAux.swap(texVolCubeHistoryAux);
	texLightningCubeMask.swap(texLightningCubeHistory);
	context->CSSetShaderResources(1, static_cast<UINT>(a_srvs.size()), a_srvs.data());
	context->CSSetShaderResources(Slots::kAmbientSH, 1, &a_ambientShSrv);
	lightning.QuerySource(csLightningQuery.get());

	auto runLowResComposition = [&](auto&& dispatchFn) {
		ID3D11UnorderedAccessView* nullLightning = nullptr;
		context->CSSetUnorderedAccessViews(3, 1, &nullLightning, nullptr);
		std::array<ID3D11ShaderResourceView*, 3> weatherInputs = { texVolLowTr->srv.get(), texVolLowLum->srv.get(), texVolLowAux->srv.get() };
		context->CSSetShaderResources(Slots::kLowTraceBase, static_cast<UINT>(weatherInputs.size()), weatherInputs.data());
		auto* motionInput = texVolStormMotion->srv.get();
		context->CSSetShaderResources(Slots::kStormMotion, 1, &motionInput);
		auto* maskInput = texLightningTrace->srv.get();
		context->CSSetShaderResources(Slots::kLightningTrace, 1, &maskInput);
		std::array<ID3D11UnorderedAccessView*, 4> compOutputs = {
			texVoxelTraceTr->uav.get(), texVoxelTraceLum->uav.get(), texVoxelTraceAux->uav.get(), texVoxelTraceLightning->uav.get()
		};
		context->CSSetUnorderedAccessViews(0, static_cast<UINT>(compOutputs.size()), compOutputs.data(), nullptr);
		auto* motionOutput = texVoxelTraceMotion->uav.get();
		context->CSSetUnorderedAccessViews(6, 1, &motionOutput, nullptr);
		dispatchFn();
		context->CSSetUnorderedAccessViews(0, 3, nullUavs, nullptr);
		context->CSSetUnorderedAccessViews(3, 1, &nullLightning, nullptr);
		motionOutput = nullptr;
		context->CSSetUnorderedAccessViews(6, 1, &motionOutput, nullptr);
		context->CSSetShaderResources(Slots::kLowTraceBase, 3, nullTemporalSrvs);
		context->CSSetShaderResources(Slots::kStormMotion, 1, nullOutputs);
		context->CSSetShaderResources(Slots::kLightningTrace, 1, nullOutputs);
		texVolLowTr.swap(texVoxelTraceTr);
		texVolLowLum.swap(texVoxelTraceLum);
		texVolLowAux.swap(texVoxelTraceAux);
		texVolStormMotion.swap(texVoxelTraceMotion);
		texLightningTrace.swap(texVoxelTraceLightning);
		ID3D11Buffer* nullDispatchCb = nullptr;
		context->CSSetConstantBuffers(3, 1, &nullDispatchCb);
	};

	if (!state->isMapMenuOpen) {
		const auto& weather = weatherViewShaders;
		const bool useSun = cbData.volCloudUseSun != 0;
		const auto& sceneLight = State::GetSharedDirectionalLightColor();
		const float3 emitter = useSun ? cbData.sunlightColor : float3{ sceneLight.x, sceneLight.y, sceneLight.z };
		const std::array discRadii{ cbData.diskAngularRadius.x, cbData.diskAngularRadius.y, cbData.diskAngularRadius.z, cbData.diskAngularRadius.w };
		const auto discIndex = useSun ? 0u : cbData.dirLightDiskIndex;
		const float3 planetEye{ cameraPosition.x, cameraPosition.y, (cameraPosition.z - a_cloudData.bottomZ) + a_cloudData.planetRadius };
		const bool noEmitter = (emitter.x == 0.f && emitter.y == 0.f && emitter.z == 0.f) ||
		                       (discIndex < discRadii.size() && WeatherEmitterBelowHorizon(planetEye, a_cloudLightDir,
																	a_cloudData.rayMarchRange, a_cloudData.planetRadius, discRadii[discIndex]));
		const bool useWeatherBounds = weather.bounds && UpdateWeatherCloudBounds(a_cloudData);
		auto* weatherShader = useWeatherBounds ? weather.bounds.get() : weather.general.get();
		if (useWeatherBounds) {
			if (noEmitter && weather.unlit)
				weatherShader = weather.unlit.get();
			else if (weatherMap.ColumnsOnly() && weather.columns)
				weatherShader = weather.columns.get();
			else if (!a_columns && !a_cloudBody && !a_cloudData.skipShapeNoise && weatherMap.ShallowProfilesOnly() && weather.deck)
				weatherShader = weather.deck.get();
			else if (!a_columns && !a_cloudBody && weather.profiles)
				weatherShader = weather.profiles.get();
		}
		auto& terrainShadows = globals::features::terrainShadows;
		auto& cloudShadows = globals::features::cloudShadows;
		auto* cloudShadowLayer = cloudShadows.loaded ? cloudShadows.texCloudShadowLayers[CloudShadows::kMaxCloudLayers - 1] : nullptr;
		std::array<ID3D11ShaderResourceView*, 2> apShadowSrvs = {
			terrainShadows.IsShadowMapReady() ? terrainShadows.texShadowHeight->srv.get() : nullptr,
			cloudShadowLayer ? cloudShadowLayer->srv.get() : nullptr
		};
		ID3D11ShaderResourceView* directionalShadowLights = globals::deferred->directionalShadowLights ?
		                                                        globals::deferred->directionalShadowLights->srv.get() :
		                                                        nullptr;
		auto* volumeShadow = texShadowVolume->srv.get();
		context->CSSetShaderResources(Slots::kShadowVolume, 1, &volumeShadow);
		context->CSSetShaderResources(Slots::kApShadowBase, static_cast<UINT>(apShadowSrvs.size()), apShadowSrvs.data());
		context->CSSetShaderResources(Slots::kDirShadowLights, 1, &directionalShadowLights);
		globals::features::viewAtmosphere.Bind(true);
		const bool hasTransportSolar = !noEmitter && a_cloudData.msStrength > 0.f;
		const bool hasTransportSky = a_cloudData.ambientStrength > 0.f;
		const bool canTransport = (hasTransportSolar || hasTransportSky) && a_cloudData.msAlbedo > 0.f && a_cloudData.viewExtinction > 0.f;
		const bool transportMediumCut = cloudSettingsChanged;
		const auto mediumState = [&](bool middle) {
			const auto& c = a_cloudData;
			uint64_t key = middle ? middleTransportMapRevision : lowTransportMapRevision;
			const auto add = [&key](uint64_t value) {
				key ^= value + 0x9e3779b97f4a7c15ull + (key << 6) + (key >> 2);
			};
			const auto addFloats = [&add](std::initializer_list<float> values) {
				for (const float value : values)
					add(std::bit_cast<uint32_t>(value));
			};
			add(cloudTextures.revision);
			add(c.skipShapeNoise);
			add(c.useVoxelNoise);
			addFloats({ c.cloudCurvatureRadius, c.viewExtinction, c.bottomZ, c.lowCloudPhase.w, c.msAlbedo });
			if (middle) {
				// SampleMidWater bakes transmission through the low layer. Track
				// its actual changes instead of the frame-time-dependent wind delta.
				if (hasTransportSolar)
					add(lowTransportMapRevision);
				addFloats({ c.middleLayer.x, c.middleLayer.y, c.middleLayer.z, c.middleLayer.w,
					c.middleOptics.x, c.middleOptics.y, c.middleOptics.z, c.middleOptics.w,
					c.middleFilamentAxis.x, c.middleFilamentAxis.y });
			} else {
				// SampleWaterRegion includes UpperSunTransmission.
				if (hasTransportSolar)
					add(middleTransportMapRevision);
				add(c.finiteCloudWeather);
				addFloats({ c.lowCloudBaseAltitude, c.lowCloudTopAltitude, c.weatherBaseTopAltitude, c.weatherStormTopAltitude,
					c.weatherBaseDeltaMeters, c.cumulusExtinction, c.stratusExtinction, c.stormExtinction, c.baseHeightVariation,
					c.weatherDetail.x, c.weatherDetail.z, c.weatherDetail.w, c.weatherFrequency.x, c.weatherFrequency.y,
					c.columnOriginUV.x, c.columnOriginUV.y, c.columnFrequency.x, c.columnFrequency.y,
					c.profileOriginUV.x, c.profileOriginUV.y, c.transportPhase, c.rayMarchRange, c.regionalViewRange });
			}
			const float2 wind = middle ? float2{ c.middleWindAndFlags.x, c.middleWindAndFlags.y } : c.noiseWindOffset;
			const uint64_t materialKey = key;
			key = 0;
			if (!middle)
				addFloats({ c.bottomZ, c.lowCloudBaseAltitude, c.lowCloudTopAltitude, c.cloudCurvatureRadius, c.rayMarchRange, c.regionalViewRange });
			float zMinM = (middle ? c.middleLayer.x : c.lowCloudBaseAltitude) * Util::Units::GAME_UNIT_TO_M;
			const float lowTopGU = weatherMap.ColumnsOnly() ? std::min(c.lowCloudTopAltitude, c.weatherBaseTopAltitude) : c.lowCloudTopAltitude;
			float zMaxM = (middle ? c.middleLayer.y : lowTopGU) * Util::Units::GAME_UNIT_TO_M;
			if (!middle && !c.skipShapeNoise && weatherMap.ShallowProfilesOnly()) {
				// Keep the lit cap and the shaded base in separate cells. Anchor
				// the solver's minimum 1200 m shell at the ordinary layer base,
				// even when the unused storm layer starts lower.
				zMinM += std::max(-c.weatherBaseDeltaMeters, 0.f);
				zMaxM = zMinM + 576.f;  // WeatherDeckCeiling
			}
			const float traceRadiusM = std::max(c.rayMarchRange, c.regionalViewRange) * Util::Units::GAME_UNIT_TO_M;
			return CloudTransportMedium{
				materialKey,
				key,
				float3{ cameraPosition.x - wind.x, cameraPosition.y - wind.y, cameraPosition.z - c.bottomZ } * Util::Units::GAME_UNIT_TO_M,
				float3{ cameraPosition.x, cameraPosition.y, cameraPosition.z - c.bottomZ } * Util::Units::GAME_UNIT_TO_M,
				wind,
				c.cloudCurvatureRadius,
				zMinM,
				zMaxM,
				traceRadiusM,
				true
			};
		};
		if (a_cloudData.middleLayer.z > 0.f && canTransport) {
			globals::profiler->BeginPass("PhysicalSky::MiddleTransport");
			middleTransport.Update(a_cloudData.lowCloudPhase, a_cloudData.msAlbedo, a_cloudLightDir, a_cloudData.sunExtinction, a_cloudData.viewExtinction,
				hasTransportSolar, hasTransportSky, transportMediumCut, mediumState(true));
			globals::profiler->EndPass();
		} else if (a_cloudData.middleLayer.z <= 0.f) {
			middleTransport.Invalidate();
		}
		if (canTransport) {
			// a_srvs already binds the world-space weather bounds used by the root solve.
			globals::profiler->BeginPass("PhysicalSky::WeatherTransport");
			weatherTransport.Update(a_cloudData.lowCloudPhase, a_cloudData.msAlbedo, a_cloudLightDir, a_cloudData.sunExtinction,
				a_cloudData.viewExtinction, hasTransportSolar, hasTransportSky, transportMediumCut, mediumState(false));
			globals::profiler->EndPass();
		} else {
			weatherTransport.Invalidate();
		}
		weatherTransport.Bind();
		if (a_cloudData.middleLayer.z > 0.f)
			middleTransport.Bind();
		winrt::com_ptr<ID3D11Buffer> savedSunColumnCB;
		winrt::com_ptr<ID3D11ShaderResourceView> savedSunColumnSrv, savedSunColumnPreviousSrv;
		context->CSGetConstantBuffers(Slots::kSunColumnConstants, 1, savedSunColumnCB.put());
		context->CSGetShaderResources(Slots::kSunColumns, 1, savedSunColumnSrv.put());
		context->CSGetShaderResources(Slots::kSunColumnsPrevious, 1, savedSunColumnPreviousSrv.put());
		// The transport passes can change the weather bounds slot.
		if (useWeatherBounds) {
			auto* bounds = texWeatherCloudBounds->srv.get();
			context->CSSetShaderResources(Slots::kWeatherCloudBounds, 1, &bounds);
		}
		const auto sunColumns = UpdateWeatherSunColumns(a_cloudData, useWeatherBounds && !noEmitter && a_cloudData.sunExtinction > 0.f);
		context->CSSetShaderResources(Slots::kSunColumnsPrevious, static_cast<UINT>(sunColumns.size()), sunColumns.data());
		texVolTr.swap(texVolHistoryTr);
		texVolLum.swap(texVolHistoryLum);
		texVolAux.swap(texVolHistoryAux);
		texLightningMask.swap(texLightningHistory);
		std::array<ID3D11UnorderedAccessView*, 3> uavs = { texVolLowTr->uav.get(), texVolLowLum->uav.get(), texVolLowAux->uav.get() };
		context->CSSetUnorderedAccessViews(0, static_cast<UINT>(uavs.size()), uavs.data(), nullptr);
		auto* lightningOutput = texLightningTrace->uav.get();
		context->CSSetUnorderedAccessViews(3, 1, &lightningOutput, nullptr);
		auto* stormMotionOutput = texVolStormMotion->uav.get();
		context->CSSetUnorderedAccessViews(6, 1, &stormMotionOutput, nullptr);
		auto stormRect = cloudStormManager.ScreenRect(a_cloudData.bottomZ, a_lowW, a_lowH);
		const bool stormVisible = a_stormActive && stormRect[2] > stormRect[0] && stormRect[3] > stormRect[1];
		// WeatherDispatch b3 selects plain, full with split, or foreground-only integration.
		const std::array<uint32_t, 4> weatherPass{ stormVisible ? 1u : 0u };
		cloudDispatchCb->Update(weatherPass);
		auto* dispatchConstants = cloudDispatchCb->CB();
		context->CSSetConstantBuffers(3, 1, &dispatchConstants);
		const bool canSelectColumns = weatherShader == weather.bounds.get() || weatherShader == weather.columns.get();
		const bool chooseColumnShader = useWeatherBounds && canSelectColumns && a_columns &&
		                                weather.columnsSelected && csWeatherViewArguments && weatherViewArguments;
		const bool performance = a_cloudData.usePerformanceCloudSteps != 0u;
		const bool cumulusField = chooseColumnShader && weatherMap.ColumnsOnly() && weatherMap.Body() && a_cloudData.skipShapeNoise == 0u;
		auto* cachedColumnShader = performance && cumulusField && weather.columnsCachedFast ?
		                               weather.columnsCachedFast.get() :
		                               weather.columnsCached.get();
		auto* filteredColumns = chooseColumnShader && cachedColumnShader ? weatherMap.PrepareColumnViewFilter() : nullptr;
		globals::profiler->BeginPass("PhysicalSky::VolumetricMainView");
		if (stormVisible) {
			auto* tilesOutput = texStormTiles->uav.get();
			context->CSSetUnorderedAccessViews(7, 1, &tilesOutput, nullptr);
			context->CSSetShader(csStormTiles.get(), nullptr, 0);
			context->Dispatch((a_lowW + 63u) / 64u, (a_lowH + 63u) / 64u, 1);
			context->CSSetUnorderedAccessViews(7, 1, nullUavs, nullptr);
			auto* tilesInput = texStormTiles->srv.get();
			context->CSSetShaderResources(Slots::kStormTiles, 1, &tilesInput);
		}
		// FXC otherwise inlines two copies of the entire weather integrator per
		// permutation. Replay only the selected direct/indirect dispatches, with
		// identical inputs. The second pass rejects rays without a positive split.
		const auto traceWeather = [&](auto&& dispatch) {
			if (!stormVisible) {
				dispatch();
				return;
			}
			auto* split = texViewScratch->uav.get();
			context->CSSetUnorderedAccessViews(4, 1, &split, nullptr);
			dispatch();
			cloudDispatchCb->Update(std::array<uint32_t, 4>{ 2u });
			dispatch();
			context->CSSetUnorderedAccessViews(4, 1, nullUavs, nullptr);
			cloudDispatchCb->Update(stormRect);
		};
		// Trace weather everywhere. The conservative storm mask only culls
		// local work and never selects a different background integrator.
		if (chooseColumnShader) {
			constexpr UINT columnArgs = 3u * sizeof(UINT);
			constexpr UINT columnGuideArgs = 6u * sizeof(UINT);
			constexpr UINT guidedColumnArgs = 9u * sizeof(UINT);
			constexpr UINT mixedGuideArgs = 12u * sizeof(UINT);
			constexpr UINT guidedMixedArgs = 15u * sizeof(UINT);
			const auto dispatch = [&](ID3D11ComputeShader* shader, UINT offset) {
				context->CSSetShader(shader, nullptr, 0);
				context->DispatchIndirect(weatherViewArguments->resource.get(), offset);
			};
			const bool guideAvailable = filteredColumns && weatherViewGuideRaw && weatherViewGuide;
			const bool qualityCumulus = !performance && cumulusField && filteredColumns && weather.cumulusQuality;
			const bool useGuide = performance && !cumulusField && guideAvailable &&
			                      weather.buildGuide && weather.buildMixedGuide &&
			                      weather.dilateGuide && weather.columnsGuided && weather.mixedGuided;
			if (!qualityCumulus) {
				auto* argsOutput = weatherViewArguments->uav.get();
				context->CSSetUnorderedAccessViews(7, 1, &argsOutput, nullptr);
				context->CSSetShader(csWeatherViewArguments.get(), nullptr, 0);
				context->Dispatch(1, 1, 1);
				context->CSSetUnorderedAccessViews(7, 1, nullUavs, nullptr);
			}
			if (filteredColumns)
				context->CSSetShaderResources(Slots::kFilteredCloudColumns, 1, &filteredColumns);
			if (qualityCumulus) {
				// The body march uses world-space bounds and has no screen-tile inputs.
				context->CSSetShader(weather.cumulusQuality.get(), nullptr, 0);
				traceWeather([&] { context->Dispatch((a_lowW + 7u) / 8u, (a_lowH + 3u) / 4u, 1); });
			} else if (useGuide) {
				auto* guideTarget = weatherViewGuideRaw->uav.get();
				context->CSSetUnorderedAccessViews(7, 1, &guideTarget, nullptr);
				dispatch(weather.buildGuide.get(), columnGuideArgs);
				dispatch(weather.buildMixedGuide.get(), mixedGuideArgs);
				context->CSSetUnorderedAccessViews(7, 1, nullUavs, nullptr);

				auto* guideSource = weatherViewGuideRaw->srv.get();
				guideTarget = weatherViewGuide->uav.get();
				context->CSSetShaderResources(Slots::kWeatherViewGuide, 1, &guideSource);
				context->CSSetUnorderedAccessViews(7, 1, &guideTarget, nullptr);
				dispatch(weather.dilateGuide.get(), columnGuideArgs);
				dispatch(weather.dilateGuide.get(), mixedGuideArgs);
				context->CSSetUnorderedAccessViews(7, 1, nullUavs, nullptr);

				guideSource = weatherViewGuide->srv.get();
				context->CSSetShaderResources(Slots::kWeatherViewGuide, 1, &guideSource);
				traceWeather([&] {
					dispatch(weather.columnsGuided.get(), guidedColumnArgs);
					dispatch(weather.mixedGuided.get(), guidedMixedArgs);
				});
				context->CSSetShaderResources(Slots::kWeatherViewGuide, 1, nullOutputs);
			} else {
				traceWeather([&] {
					dispatch(weatherShader, 0);
					dispatch(filteredColumns ? cachedColumnShader : weather.columnsSelected.get(), columnArgs);
				});
			}
			if (filteredColumns)
				context->CSSetShaderResources(Slots::kFilteredCloudColumns, 1, nullOutputs);
		} else {
			context->CSSetShader(weatherShader, nullptr, 0);
			traceWeather([&] { context->Dispatch((a_lowW + 7u) / 8u, (a_lowH + 7u) / 8u, 1); });
		}
		auto* previousSunColumnCB = savedSunColumnCB.get();
		const std::array previousSunColumnSrvs{ savedSunColumnPreviousSrv.get(), savedSunColumnSrv.get() };
		context->CSSetConstantBuffers(Slots::kSunColumnConstants, 1, &previousSunColumnCB);
		context->CSSetShaderResources(Slots::kSunColumnsPrevious, static_cast<UINT>(previousSunColumnSrvs.size()), previousSunColumnSrvs.data());
		if (useWeatherBounds)
			context->CSSetShaderResources(Slots::kWeatherCloudBounds, 1, nullOutputs);
		context->CSSetUnorderedAccessViews(0, 3, nullUavs, nullptr);
		stormMotionOutput = nullptr;
		context->CSSetUnorderedAccessViews(6, 1, &stormMotionOutput, nullptr);
		if (stormVisible) {
			const bool volcanic = cloudStormManager.VolcanicOnly() && csVolMainVolcanic;
			auto* singleConstants = volcanic && csVolMainSingleVolcanic ? cloudStormManager.SingleData() : nullptr;
			winrt::com_ptr<ID3D11Buffer> previousConstants;
			if (singleConstants) {
				context->CSGetConstantBuffers(0, 1, previousConstants.put());
				context->CSSetConstantBuffers(0, 1, &singleConstants);
			}
			runLowResComposition([&] {
				context->CSSetShader(singleConstants ? csVolMainSingleVolcanic.get() : (volcanic ? csVolMainVolcanic.get() : csVolMainView.get()), nullptr, 0);
				const uint32_t groupWidth = volcanic ? 16u : 8u;
				const uint32_t groupHeight = volcanic ? 4u : 8u;
				context->Dispatch((a_lowW + groupWidth - 1u) / groupWidth, (a_lowH + groupHeight - 1u) / groupHeight, 1);
			});
			if (singleConstants) {
				auto* previous = previousConstants.get();
				context->CSSetConstantBuffers(0, 1, &previous);
			}
		}
		globals::profiler->EndPass();
		context->CSSetShaderResources(Slots::kStormTiles, 1, nullOutputs);
		dispatchConstants = nullptr;
		context->CSSetConstantBuffers(3, 1, &dispatchConstants);

		if (voxelVisible) {
			cloudDispatchCb->Update(voxelRect);
			dispatchConstants = cloudDispatchCb->CB();
			context->CSSetConstantBuffers(3, 1, &dispatchConstants);
			// Weather and voxel clouds sample the same checkerboard phase. Combine their
			// low-resolution integrals before the shared temporal reconstruction.
			runLowResComposition([&] {
				context->CSSetShader(voxelCloudManager.Count() == 1 && csVoxelViewSingle ? csVoxelViewSingle.get() : csVoxelView.get(), nullptr, 0);
				globals::profiler->BeginPass("PhysicalSky::VoxelMainView");
				// Outside the voxel rectangle the shader copies the weather sample.
				context->Dispatch((a_lowW + 7u) / 8u, (a_lowH + 7u) / 8u, 1);
				globals::profiler->EndPass();
			});
		}
		if (a_cloudData.middleLayer.z > 0.f || a_renderCirrus) {
			// Reuse the free composition targets after the voxel pass. Upper
			// layers retain their own march and share only temporal reconstruction.
			runLowResComposition([&] {
				globals::profiler->BeginPass("PhysicalSky::UpperCloudMainView");
				// Below the middle layer, opaque foreground can hide whole tiles.
				// Cirrus-only and inside/above-layer views keep the direct dispatch.
				const bool classify = a_cloudData.middleLayer.z > 0.f &&
				                      cameraPosition.z - a_cloudData.bottomZ < a_cloudData.middleLayer.x && csUpperTiles && csUpperViewTiles;
				if (classify) {
					auto* tileOutput = texViewScratch->uav.get();
					context->CSSetUnorderedAccessViews(4, 1, &tileOutput, nullptr);
					context->CSSetShader(csUpperTiles.get(), nullptr, 0);
					context->Dispatch((a_lowW + 7u) / 8u, (a_lowH + 7u) / 8u, 1);
					tileOutput = nullptr;
					context->CSSetUnorderedAccessViews(4, 1, &tileOutput, nullptr);
					auto* tileInput = texViewScratch->srv.get();
					context->CSSetShaderResources(Slots::kUpperTiles, 1, &tileInput);
				}
				context->CSSetShader(classify ? csUpperViewTiles.get() : csUpperView.get(), nullptr, 0);
				// All pixels use the same phase as the low-cloud trace.
				context->Dispatch((a_lowW + 7u) / 8u, (a_lowH + 7u) / 8u, 1);
				globals::profiler->EndPass();
				context->CSSetShaderResources(Slots::kUpperTiles, 1, nullOutputs);
			});
		}
		context->CSSetShaderResources(Slots::kShadowVolume, 1, nullOutputs);
		context->CSSetShaderResources(Slots::kApShadowBase, static_cast<UINT>(apShadowSrvs.size()), nullTemporalSrvs);
		context->CSSetShaderResources(Slots::kDirShadowLights, 1, nullOutputs);

		const bool activeLightning = (cbData.lightningControl.w > 0.f && cbData.lightningPositionRadius.w > 0.f) || cbData.lightningPreparationControl.w > 0.f;
		const auto& standardReproject = settings.cloudFastReconstruction ? csVolReprojectFast : csVolReproject;
		const auto& clearReproject = settings.cloudFastReconstruction ? csVolReprojectFastClear : csVolReprojectClear;
		const bool useClearReproject = a_cloudData.stormCount == 0u && a_cloudData.voxelCount == 0u && !activeLightning && clearReproject;
		if (activeLightning) {
			volLightningMaskDirty = true;
		} else if (volLightningMaskDirty) {
			context->ClearUnorderedAccessViewFloat(texLightningMask->uav.get(), kClearLuminance);
			context->ClearUnorderedAccessViewFloat(texLightningHistory->uav.get(), kClearLuminance);
			volLightningMaskDirty = false;
		}
		std::array<ID3D11ShaderResourceView*, 3> historySrvs = {
			texVolHistoryTr->srv.get(), texVolHistoryLum->srv.get(), texVolHistoryAux->srv.get()
		};
		std::array<ID3D11ShaderResourceView*, 3> traceSrvs = {
			texVolLowTr->srv.get(), texVolLowLum->srv.get(), texVolLowAux->srv.get()
		};
		context->CSSetShaderResources(Slots::kHistoryBase, static_cast<UINT>(historySrvs.size()), historySrvs.data());
		ID3D11UnorderedAccessView* nullLightning = nullptr;
		context->CSSetUnorderedAccessViews(3, 1, &nullLightning, nullptr);
		ID3D11ShaderResourceView* lightningInputs[] = {
			useClearReproject ? nullptr : texLightningTrace->srv.get(),
			useClearReproject ? nullptr : texLightningHistory->srv.get()
		};
		context->CSSetShaderResources(Slots::kLightningTrace, 2, lightningInputs);
		lightningOutput = useClearReproject ? nullptr : texLightningMask->uav.get();
		context->CSSetUnorderedAccessViews(3, 1, &lightningOutput, nullptr);
		context->CSSetShaderResources(Slots::kLowTraceBase, static_cast<UINT>(traceSrvs.size()), traceSrvs.data());
		uavs = { texVolTr->uav.get(), texVolLum->uav.get(), texVolAux->uav.get() };
		context->CSSetUnorderedAccessViews(0, static_cast<UINT>(uavs.size()), uavs.data(), nullptr);
		auto* stormMotionInput = useClearReproject ? nullptr : texVolStormMotion->srv.get();
		context->CSSetShaderResources(Slots::kStormMotion, 1, &stormMotionInput);
		context->CSSetShader((useClearReproject ? clearReproject : standardReproject).get(), nullptr, 0);
		globals::profiler->BeginPass("PhysicalSky::VolumetricReproject");
		context->Dispatch((a_renderW + 7u) >> 3, (a_renderH + 7u) >> 3, 1);
		globals::profiler->EndPass();
		context->CSSetUnorderedAccessViews(0, 3, nullUavs, nullptr);
		context->CSSetShaderResources(Slots::kHistoryBase, static_cast<UINT>(historySrvs.size()), nullTemporalSrvs);
		context->CSSetShaderResources(Slots::kLowTraceBase, static_cast<UINT>(traceSrvs.size()), nullTemporalSrvs);
		context->CSSetShaderResources(Slots::kStormMotion, 1, nullTemporalSrvs);

		if (a_blurRadius == 0) {
			// Forward draws already hold these output identities. Keep them and
			// the unfiltered history separate without dispatching a blur shader.
			context->CopyResource(texVolFilteredTr->resource.get(), texVolTr->resource.get());
			context->CopyResource(texVolFilteredLum->resource.get(), texVolLum->resource.get());
		} else {
			std::array<ID3D11ShaderResourceView*, 3> resultSrvs = {
				texVolTr->srv.get(), texVolLum->srv.get(), texVolAux->srv.get()
			};
			context->CSSetShaderResources(Slots::kFilterInputBase, static_cast<UINT>(resultSrvs.size()), resultSrvs.data());
			std::array<ID3D11UnorderedAccessView*, 2> filteredUavs = {
				texVolFilteredTr->uav.get(), texVolFilteredLum->uav.get()
			};
			context->CSSetUnorderedAccessViews(3, static_cast<UINT>(filteredUavs.size()), filteredUavs.data(), nullptr);
			auto* filter = a_blurRadius == 1 ? csVolFilter.get() :
			                                   (settings.cloudFastReconstruction ? csVolFilterWideFast.get() : csVolFilterWide.get());
			context->CSSetShader(filter, nullptr, 0);
			globals::profiler->BeginPass("PhysicalSky::VolumetricFilter");
			context->Dispatch((a_renderW + 7u) >> 3, (a_renderH + 7u) >> 3, 1);
			globals::profiler->EndPass();
			context->CSSetUnorderedAccessViews(3, static_cast<UINT>(filteredUavs.size()), nullUavs, nullptr);
			context->CSSetShaderResources(Slots::kFilterInputBase, static_cast<UINT>(resultSrvs.size()), nullTemporalSrvs);
		}
	} else {
		context->ClearUnorderedAccessViewFloat(texVolTr->uav.get(), kClearTransmittance);
		context->ClearUnorderedAccessViewFloat(texVolLum->uav.get(), kClearLuminance);
		context->ClearUnorderedAccessViewFloat(texVolAux->uav.get(), kClearLuminance);
		context->ClearUnorderedAccessViewFloat(texVolFilteredTr->uav.get(), kClearTransmittance);
		context->ClearUnorderedAccessViewFloat(texVolFilteredLum->uav.get(), kClearLuminance);
	}
	a_outputSrvs[0] = texVolFilteredTr->srv.get();
	a_outputSrvs[1] = texVolFilteredLum->srv.get();
	if (!state->isMapMenuOpen && cbData.lightningColorIntensity.w > 0.f) {
		ID3D11ShaderResourceView* inputs[] = { lightning.Segments(), texLightningMask->srv.get() };
		context->CSSetShaderResources(Slots::kLightningSegments, 2, inputs);
		// Lightning uses the unfiltered cloud distance from Reproject.
		auto* cloudAux = texVolAux->srv.get();
		context->CSSetShaderResources(Slots::kFilterAux, 1, &cloudAux);
		ID3D11UnorderedAccessView* outputs[] = { texLightningChannels->uav.get(), texVolFilteredLum->uav.get() };
		context->CSSetUnorderedAccessViews(4, 2, outputs, nullptr);
		context->CSSetShader(csLightningComposite.get(), nullptr, 0);
		globals::profiler->BeginPass("PhysicalSky::LightningChannels");
		context->Dispatch((a_renderW + 7u) / 8u, (a_renderH + 7u) / 8u, 1);
		globals::profiler->EndPass();
		context->CSSetUnorderedAccessViews(4, 2, nullUavs, nullptr);
		context->CSSetShaderResources(Slots::kLightningSegments, 2, nullTemporalSrvs);
		context->CSSetShaderResources(Slots::kFilterAux, 1, nullTemporalSrvs);
	}
}

void PhysicalSky::RenderCloudCubemap(bool a_voxelActive)
{
	auto* context = globals::d3d::context;
	ID3D11UnorderedAccessView* nullUavs[3] = {};
	ID3D11ShaderResourceView* nullTemporalSrvs[6] = {};

	weatherTransport.Bind();
	if (VisibleMiddle().enabled && VisibleMiddle().densityScale > 0.f)
		middleTransport.Bind();
	std::array<ID3D11UnorderedAccessView*, 3> uavs = { texVolCubeTraceTr->uav.get(), texVolCubeTraceLum->uav.get(), texVolCubeTraceAux->uav.get() };
	auto* cubeLightningOutput = texLightningCubeTrace->uav.get();
	context->CSSetUnorderedAccessViews(3, 1, &cubeLightningOutput, nullptr);
	auto* stormMotionOutput = texVolCubeStormMotion->uav.get();
	context->CSSetUnorderedAccessViews(7, 1, &stormMotionOutput, nullptr);
	context->CSSetUnorderedAccessViews(0, static_cast<UINT>(uavs.size()), uavs.data(), nullptr);
	context->CSSetShader(a_voxelActive ? csVolCubemapVoxel.get() : (cloudStormManager.VolcanicOnly() && csVolCubemapVolcanic ? csVolCubemapVolcanic.get() : csVolCubemap.get()), nullptr, 0);
	globals::profiler->BeginPass("PhysicalSky::VolumetricCubemap");
	context->Dispatch(kVolCubeSize / 4u, kVolCubeSize / 4u, 6);
	globals::profiler->EndPass();
	stormMotionOutput = nullptr;
	context->CSSetUnorderedAccessViews(7, 1, &stormMotionOutput, nullptr);
	context->CSSetUnorderedAccessViews(0, 3, nullUavs, nullptr);
	std::array<ID3D11ShaderResourceView*, 6> cubeSrvs = {
		texVolCubeHistoryTr->srv.get(), texVolCubeHistoryLum->srv.get(), texVolCubeHistoryAux->srv.get(),
		texVolCubeTraceTr->srv.get(), texVolCubeTraceLum->srv.get(), texVolCubeTraceAux->srv.get()
	};
	context->CSSetShaderResources(Slots::kCubeTemporalBase, static_cast<UINT>(cubeSrvs.size()), cubeSrvs.data());
	uavs = { texVolCubeTr->uav.get(), texVolCubeLum->uav.get(), texVolCubeAux->uav.get() };
	context->CSSetUnorderedAccessViews(0, static_cast<UINT>(uavs.size()), uavs.data(), nullptr);
	auto* stormMotionInput = texVolCubeStormMotion->srv.get();
	context->CSSetShaderResources(Slots::kCubeStormMotion, 1, &stormMotionInput);
	context->CSSetShader(csVolCubeReproject.get(), nullptr, 0);
	ID3D11UnorderedAccessView* nullLightning = nullptr;
	context->CSSetUnorderedAccessViews(3, 1, &nullLightning, nullptr);
	ID3D11ShaderResourceView* lightningCubeInputs[] = { texLightningCubeTrace->srv.get(), texLightningCubeHistory->srv.get() };
	context->CSSetShaderResources(Slots::kLightningCubeBase, 2, lightningCubeInputs);
	cubeLightningOutput = texLightningCubeMask->uav.get();
	context->CSSetUnorderedAccessViews(3, 1, &cubeLightningOutput, nullptr);
	globals::profiler->BeginPass("PhysicalSky::VolumetricCubeReproject");
	context->Dispatch((kVolCubeSize + 7u) >> 3, (kVolCubeSize + 7u) >> 3, 6);
	globals::profiler->EndPass();
	context->CSSetUnorderedAccessViews(0, 3, nullUavs, nullptr);
	context->CSSetShaderResources(Slots::kCubeTemporalBase, static_cast<UINT>(cubeSrvs.size()), nullTemporalSrvs);
	context->CSSetShaderResources(Slots::kCubeStormMotion, 1, nullTemporalSrvs);
	context->CSSetUnorderedAccessViews(3, 1, &nullLightning, nullptr);
	if (lightning.HasSource()) {
		auto* mask = texLightningCubeMask->srv.get();
		auto* channel = lightning.Segments();
		context->CSSetShaderResources(Slots::kLightningSegments, 1, &channel);
		context->CSSetShaderResources(Slots::kLightningCubeMask, 1, &mask);
		auto* output = texLightningCubeLum->uav.get();
		context->CSSetUnorderedAccessViews(5, 1, &output, nullptr);
		context->CSSetShader(csLightningCubeComposite.get(), nullptr, 0);
		globals::profiler->BeginPass("PhysicalSky::LightningReflections");
		context->Dispatch((kVolCubeSize + 7u) / 8u, (kVolCubeSize + 7u) / 8u, 6);
		globals::profiler->EndPass();
		context->CSSetUnorderedAccessViews(5, 1, &nullLightning, nullptr);
	}
}

void PhysicalSky::UnbindVolumetricCloudPass(const std::array<ID3D11ShaderResourceView*, 3>& a_outputSrvs)
{
	auto* context = globals::d3d::context;
	ID3D11ShaderResourceView* nullSrvs[86] = {};
	ID3D11UnorderedAccessView* nullUavs[3] = {};
	ID3D11Buffer* nullCb[1] = {};
	ID3D11SamplerState* nullSamplers[4] = {};
	context->CSSetShaderResources(0, ARRAYSIZE(nullSrvs), nullSrvs);
	context->CSSetShaderResources(Slots::kLightningTrace, 7, nullSrvs);
	context->CSSetShaderResources(Slots::kWeatherSun, 1, nullSrvs);
	context->CSSetShaderResources(Slots::kWeatherAmbientBoundary, 1, nullSrvs);
	context->CSSetShaderResources(Slots::kWeatherAmbientRadiance, 1, nullSrvs);
	context->CSSetShaderResources(Slots::kCloudFields, 4, nullSrvs);
	middleTransport.Unbind();
	context->CSSetShaderResources(Slots::kMiddleGeoNear, 1, nullSrvs);
	context->CSSetShaderResources(Slots::kUpperSunDepth, 1, nullSrvs);
	context->CSSetShaderResources(Slots::kMiddleMatNear, 3, nullSrvs);
	context->CSSetShaderResources(Slots::kMiddleVirga, 2, nullSrvs);
	context->CSSetShaderResources(Slots::kMiddleBounds, 1, nullSrvs);
	context->CSSetShaderResources(Slots::kWeatherShapeBase, 2, nullSrvs);
	context->CSSetShaderResources(Slots::kWeatherColumns, 1, nullSrvs);
	context->CSSetShaderResources(Slots::kCloudBody, 1, nullSrvs);
	context->CSSetShaderResources(Slots::kConvectiveTransport, 1, nullSrvs);
	context->CSSetShaderResources(Slots::kWeatherCurl, 1, nullSrvs);
	context->CSSetUnorderedAccessViews(0, 3, nullUavs, nullptr);
	context->CSSetUnorderedAccessViews(3, 3, nullUavs, nullptr);
	context->CSSetConstantBuffers(1, 1, nullCb);
	context->CSSetConstantBuffers(2, 1, nullCb);
	context->CSSetSamplers(2, 4, nullSamplers);
	context->CSSetShader(nullptr, nullptr, 0);

	// Make results available to any later pixel-shader passes that sample PhysicalSky/Common.hlsli.
	context->PSSetShaderResources(Slots::kPsCloudOutputBase, static_cast<UINT>(a_outputSrvs.size()), a_outputSrvs.data());
	auto* channels = texLightningChannels->srv.get();
	auto* reflection = texLightningCubeLum->srv.get();
	context->PSSetShaderResources(Slots::kPsLightningChannels, 1, &channels);
	context->PSSetShaderResources(Slots::kPsLightningCube, 1, &reflection);
}

void PhysicalSky::RenderVolumetricClouds(VolumetricCloudPass a_pass)
{
	const bool mainView = a_pass == VolumetricCloudPass::kMainViewAndCubemap;
	if (mainView) {
		const bool unified = globals::features::viewAtmosphere.IsReady();
		if (unified != volHistoryUnifiedMedium) {
			volMainHistoryValid = false;
			volHistoryUnifiedMedium = unified;
		}
	}
	if (!ShadersOK())
		return;
	if (!weatherMap.Weather() || !weatherCurlSrv || !weatherWorleySrv || !weatherProfilesSrv || !baseShapeNoiseSrv || !cloudProfileLutSrv || !cloudAdjustmentLutSrv)
		return;
	volumetricNeutralCleared = false;

	auto* state = globals::state;
	auto* context = globals::d3d::context;
	auto* renderer = RE::BSGraphics::Renderer::GetSingleton();
	const float3 cloudLightDir = ResolveCloudLightDirection();

	const auto& frameBuffer = globals::game::frameBufferCached;
	const auto& resolutionScale = frameBuffer.GetDynamicResolutionParams1();
	const float2 textureDim = { static_cast<float>(texVolTr->desc.Width), static_cast<float>(texVolTr->desc.Height) };
	const float2 frameDim = {
		std::clamp(textureDim.x * resolutionScale.x, 1.0f, textureDim.x),
		std::clamp(textureDim.y * resolutionScale.y, 1.0f, textureDim.y)
	};
	const uint32_t renderW = static_cast<uint32_t>(frameDim.x);
	const uint32_t renderH = static_cast<uint32_t>(frameDim.y);
	// The 16 checkerboard phases must visit each display pixel exactly once.
	// Keep the same grid for weather, local volumes and the upper layers.
	constexpr uint32_t traceStride = 4u;
	const uint32_t lowW = (renderW + traceStride - 1u) / traceStride;
	const uint32_t lowH = (renderH + traceStride - 1u) / traceStride;
	const int blurRadius = std::clamp(settings.cloudBlurRadius, 0, 2);

	const auto& low = VisibleLow();
	const auto& middle = VisibleMiddle();
	const auto middleTextures = middle.enabled ? midCloudMapManager.GetTextures() : MidCloudTextureSet{};
	const auto cirrusTextures = cirrusMapManager.GetTextures();
	const bool renderCirrus = settings.cloudLayer.cirrus.enabled && bool(cirrusTextures);
	const bool stormActive = cloudStormManager.Count() > 0;
	const bool voxelActive = voxelCloudManager.Count() > 0;
	auto* voxelNoise = low.nvdfDetail > 0.f || (middle.enabled && middle.nvdfDetail > 0.f) ? voxelCloudManager.Noise() : nullptr;

	float4 ambientPhase{};
	auto cloudData = BuildVolumetricCloudCB(cloudLightDir, frameDim, lowW, lowH, middleTextures, renderCirrus, voxelNoise, ambientPhase);
	if (mainView && cloudData.historyValid) {
		// A teleport can leave the fine columns entirely. Measure motion in
		// the same advected frame as the cache, independent of camera rotation.
		const auto camera = frameBuffer.GetCameraPosAdjust();
		const float3 motion = (float3{ camera.x, camera.y, camera.z } - volHistoryCamera -
								  float3{ cloudData.cloudWindDelta.x, cloudData.cloudWindDelta.y, 0.f }) *
		                      Util::Units::GAME_UNIT_TO_M;
		constexpr float fineRadius = 0.5f * kSunColumnFineWidth * kSunColumnFineSpacing;
		if (motion.Dot(motion) > fineRadius * fineRadius || volHistoryLightDirection.Dot(cloudLightDir) < CloudTransportRefresh::EmitterCutCosine)
			cloudData.historyValid = 0u;
	}
	const bool updateAmbient = cloudData.ambientStrength > 0.f;
	const auto lightPlan = PlanWeatherLightUpdate(cloudData, cloudLightDir, mainView, updateAmbient);
	volCloudCb->Update(cloudData);

	const auto depthTarget = globals::features::viewAtmosphere.CompositeEnabled() && mainView ?
	                             RE::RENDER_TARGETS_DEPTHSTENCIL::kMAIN :
	                             RE::RENDER_TARGETS_DEPTHSTENCIL::kPOST_ZPREPASS_COPY;

	auto* cloudConstants = volCloudCb->CB();
	context->CSSetConstantBuffers(1, 1, &cloudConstants);
	context->CSSetShaderResources(Slots::kMiddleGeoNear, 1, &middleTextures.nearGeo);
	std::array<ID3D11ShaderResourceView*, 3> middleExtraSrvs = { middleTextures.nearMat, middleTextures.farGeo, middleTextures.farMat };
	context->CSSetShaderResources(Slots::kMiddleMatNear, 3, middleExtraSrvs.data());
	const std::array<ID3D11ShaderResourceView*, 2> middleVirgaSrvs = { middleTextures.nearVirga, middleTextures.farVirga };
	context->CSSetShaderResources(Slots::kMiddleVirga, 2, middleVirgaSrvs.data());
	ID3D11ShaderResourceView* weatherSrvs[] = { weatherWorleySrv.get(), weatherProfilesSrv.get() };
	const std::array cloudFields{ weatherMap.Convection(), weatherMap.ConvectionMask(), weatherMap.BodyMaterial(), CumulusParentNoise() };
	context->CSSetShaderResources(Slots::kCloudFields, 4, cloudFields.data());
	context->CSSetShaderResources(Slots::kWeatherShapeBase, 2, weatherSrvs);
	auto* columns = weatherMap.Columns();
	context->CSSetShaderResources(Slots::kWeatherColumns, 1, &columns);
	auto* cloudBody = weatherMap.Body();
	context->CSSetShaderResources(Slots::kCloudBody, 1, &cloudBody);
	auto* transport = convectiveTransportSrv.get();
	context->CSSetShaderResources(Slots::kConvectiveTransport, 1, &transport);
	auto* curl = weatherCurlSrv.get();
	context->CSSetShaderResources(Slots::kWeatherCurl, 1, &curl);
	if (voxelActive)
		voxelCloudManager.Bind();
	if (voxelNoise)
		context->CSSetShaderResources(Slots::kVoxelNoise, 1, &voxelNoise);

	std::array<ID3D11ShaderResourceView*, 12> srvs = {
		texTrLut->srv.get(),                                                                    // t1
		texApLut->srv.get(),                                                                    // t2
		REX::W32::AsReal(renderer->GetDepthStencilData().depthStencils[depthTarget].depthSRV),  // t3
		baseShapeNoiseSrv.get(),                                                                // t4 cloud shape noise
		nullptr,                                                                                // t5 weather bounds
		weatherMap.Weather(),                                                                   // t6 coverage and type pairs
		globals::deferred->GetDirectionalShadowMap(),                                           // t7
		texMsLut->srv.get(),                                                                    // t8
		renderCirrus ? cirrusTextures.weather : nullptr,                                        // t9
		renderCirrus ? cirrusTextures.patterns : nullptr,                                       // t10
		cloudProfileLutSrv.get(),                                                               // t11 vertical profile
		cloudAdjustmentLutSrv.get(),                                                            // t12 profile expansion and noise warp
	};
	ID3D11ShaderResourceView* ambientShSrv = texVolCloudAmbientSH ? texVolCloudAmbientSH->srv.get() : nullptr;
	std::array<ID3D11SamplerState*, 4> samplers = { sampTileable.get(), sampTr.get(), sampSv.get(), sampCirrus.get() };
	context->CSSetSamplers(2, static_cast<UINT>(samplers.size()), samplers.data());
	context->CSSetShaderResources(1, static_cast<UINT>(srvs.size()), srvs.data());
	// The mask describes only the background weather field. Cloud voxels
	// and local storm instances keep their independent shadow density paths.
	if ((mainView || (!voxelActive && cloudData.stormCount == 0u)) && UpdateWeatherCloudBounds(cloudData)) {
		auto* bounds = texWeatherCloudBounds->srv.get();
		srvs[Slots::kWeatherCloudBounds - 1] = bounds;
		context->CSSetShaderResources(Slots::kWeatherCloudBounds, 1, &bounds);
	}
	if (mainView)
		UpdateWeatherLightVolumes(cloudData, cloudLightDir, lightPlan, updateAmbient);
	if (voxelActive && mainView)
		voxelCloudManager.UpdateLighting(csVoxelLighting.get(), cloudData.dirlightDir);
	if (mainView && texVolCloudAmbientSH)
		UpdateCloudAmbientVolumes(srvs, ambientShSrv, updateAmbient);

	std::array<ID3D11ShaderResourceView*, 3> outputSrvs = { texVolTr->srv.get(), texVolLum->srv.get(), texShadowVolume->srv.get() };
	context->CSSetSamplers(2, static_cast<UINT>(samplers.size()), samplers.data());
	ID3D11ShaderResourceView* stormSrvs[] = { cloudStormManager.Height(), cloudStormManager.Modeling(), cloudStormManager.Data() };
	context->CSSetShaderResources(Slots::kStormBase, 3, stormSrvs);

	if (a_pass == VolumetricCloudPass::kShadowVolume) {
		RenderCloudShadowPass(cloudData, cloudLightDir, voxelActive);
	} else if (mainView) {
		winrt::com_ptr<ID3D11Buffer> savedView, savedSolve;
		context->CSGetConstantBuffers(8, 1, savedView.put());
		context->CSGetConstantBuffers(9, 1, savedSolve.put());

		RenderMainCloudView(cloudData, cloudLightDir, renderW, renderH, lowW, lowH, stormActive, renderCirrus,
			blurRadius, ambientPhase, srvs, ambientShSrv, columns, cloudBody, outputSrvs);
		RenderCloudCubemap(voxelActive);

		ID3D11Buffer* restoreTransportCBs[] = { savedView.get(), savedSolve.get() };
		context->CSSetConstantBuffers(8, 2, restoreTransportCBs);

		const auto cameraPosition = frameBuffer.GetCameraPosAdjust();
		lightning.CloudFrameComplete(volMainHistoryValid && !state->isMapMenuOpen);
		volMainHistoryValid = true;
		volHistoryWind = volWind;
		cloudStormManager.CommitMotion();
		volHistoryViewProj = frameBuffer.GetCameraViewProj();
		volHistoryCamera = { cameraPosition.x, cameraPosition.y, cameraPosition.z };
		volHistoryLightDirection = cloudLightDir;
		volHistoryCurvatureRadius = cloudData.cloudCurvatureRadius;
		volHistoryFrameDim = state->isMapMenuOpen ? float2{} : frameDim;
		++volFrameIndex;
	}

	UnbindVolumetricCloudPass(outputSrvs);
}
ID3D11ShaderResourceView* PhysicalSky::GetDebugCubeFaceSrv(Texture2D* a_texture)
{
	if (!a_texture || !a_texture->resource)
		return nullptr;

	ID3D11Resource* resource = a_texture->resource.get();
	if (auto it = debugCubeFaceSrvs.find(resource); it != debugCubeFaceSrvs.end())
		return it->second.get();
	if (debugCubeFace < 0 || static_cast<uint32_t>(debugCubeFace) >= a_texture->desc.ArraySize)
		return nullptr;

	D3D11_SHADER_RESOURCE_VIEW_DESC srvDesc = {
		.Format = a_texture->desc.Format,
		.ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2DARRAY,
		.Texture2DArray = { .MostDetailedMip = 0, .MipLevels = 1, .FirstArraySlice = static_cast<UINT>(debugCubeFace), .ArraySize = 1 }
	};

	winrt::com_ptr<ID3D11ShaderResourceView> srv;
	if (FAILED(globals::d3d::device->CreateShaderResourceView(resource, &srvDesc, srv.put())))
		return nullptr;

	return debugCubeFaceSrvs.emplace(resource, std::move(srv)).first->second.get();
}

void PhysicalSky::DrawDebugCube(Texture2D* a_texture, const char* a_label, float a_scale)
{
	if (!a_texture || !a_texture->srv)
		return;

	if (auto srv = GetDebugCubeFaceSrv(a_texture)) {
		ImGui::BulletText("%s", a_label);
		ImGui::Image(srv, { a_texture->desc.Width * a_scale, a_texture->desc.Height * a_scale });
	}
}

ID3D11ShaderResourceView* PhysicalSky::GetDebugVolumeSliceSrv(ID3D11ShaderResourceView* a_srv, eastl::unique_ptr<Texture2D>& a_target)
{
	if (!a_srv)
		return nullptr;

	winrt::com_ptr<ID3D11Resource> resource;
	a_srv->GetResource(resource.put());
	winrt::com_ptr<ID3D11Texture3D> texture;
	if (!resource || FAILED(resource->QueryInterface(IID_PPV_ARGS(texture.put()))))
		return nullptr;

	D3D11_TEXTURE3D_DESC desc;
	texture->GetDesc(&desc);

	if (!a_target || a_target->desc.Width != desc.Width || a_target->desc.Height != desc.Height || a_target->desc.Format != desc.Format) {
		D3D11_TEXTURE2D_DESC sliceDesc = {
			.Width = desc.Width,
			.Height = desc.Height,
			.MipLevels = 1,
			.ArraySize = 1,
			.Format = desc.Format,
			.SampleDesc = { .Count = 1, .Quality = 0 },
			.Usage = D3D11_USAGE_DEFAULT,
			.BindFlags = D3D11_BIND_SHADER_RESOURCE,
			.CPUAccessFlags = 0,
			.MiscFlags = 0
		};
		D3D11_SHADER_RESOURCE_VIEW_DESC srvDesc = {
			.Format = sliceDesc.Format,
			.ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D,
			.Texture2D = { .MostDetailedMip = 0, .MipLevels = 1 }
		};
		a_target = eastl::make_unique<Texture2D>(sliceDesc, "PhysicalSky::DebugVolumeSlice");
		a_target->CreateSRV(srvDesc);
	}

	// A 3D subresource covers every depth slice, so the slice is selected by the box.
	const D3D11_BOX box = { 0, 0, 0, desc.Width, desc.Height, 1 };
	globals::d3d::context->CopySubresourceRegion(a_target->resource.get(), 0, 0, 0, 0, texture.get(), 0, &box);

	return a_target->srv.get();
}

void PhysicalSky::DrawDebugVolume(ID3D11ShaderResourceView* a_srv, const char* a_label, eastl::unique_ptr<Texture2D>& a_target, float a_scale)
{
	if (!a_srv)
		return;

	if (auto srv = GetDebugVolumeSliceSrv(a_srv, a_target)) {
		ImGui::BulletText("%s", a_label);
		ImGui::Image(srv, { a_target->desc.Width * a_scale, a_target->desc.Height * a_scale });
	}
}

#define I18N_KEY_PREFIX "feature.physical_sky."

void PhysicalSky::DrawDebugCloudTexture(ID3D11ShaderResourceView* srv, const char* id, const char* label, float scale, bool scalar)
{
	texturePreview.Draw(srv, id, label, scale, scalar);
}

#undef I18N_KEY_PREFIX
