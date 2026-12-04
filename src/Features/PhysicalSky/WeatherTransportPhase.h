#pragma once

#include <algorithm>
#include <array>
#include <cmath>
#include <numbers>

namespace WeatherAngular
{
	inline constexpr size_t kDirections = 14;
	inline constexpr size_t kCapPhaseLutSize = 64;
	inline constexpr double kDefaultCapDegrees = 28.0;

	using Row = std::array<double, 4>;
	struct Sample
	{
		Row moment;
		double density;
	};

	struct Operator
	{
		float scatter[kDirections][16]{};
		float material[kDirections][4]{};
		float emitter[4]{};
	};

	inline double DraineNorm(double g, double alpha)
	{
		return 1.0 + alpha * (1.0 + 2.0 * g * g) / 3.0;
	}

	inline double DrainePhase(double mu, double g, double alpha, double norm)
	{
		const double d = 1.0 + g * g - 2.0 * g * mu;
		return (1.0 - g * g) * (1.0 + alpha * mu * mu) / (d * std::sqrt(d) * norm);
	}

	inline double BroadMeanCosine(double g, double alpha)
	{
		return g * (1.0 + alpha * (3.0 + 2.0 * g * g) / 5.0) / DraineNorm(g, alpha);
	}

	// Exponentially tilt positive quadrature weights until they reproduce the
	// continuous phase function's mass and first angular moment.
	template <size_t N>
	void MatchMoments(std::array<Sample, N>& samples, const Row& target)
	{
		for (unsigned iteration = 0; iteration < 32; ++iteration) {
			Row residual = target;
			std::array<Row, 4> jacobian{};
			for (const auto& [moment, density] : samples) {
				for (unsigned i = 0; i < 4; ++i) {
					const double dm = density * moment[i];
					residual[i] -= dm;
					for (unsigned j = 0; j <= i; ++j)
						jacobian[i][j] += dm * moment[j];
				}
			}
			if (std::all_of(residual.begin(), residual.end(), [](double x) { return std::abs(x) < 1e-10; }))
				break;
			// Cholesky factorization of the positive-definite moment matrix.
			for (unsigned i = 0; i < 4; ++i) {
				for (unsigned j = 0; j <= i; ++j) {
					for (unsigned k = 0; k < j; ++k)
						jacobian[i][j] -= jacobian[i][k] * jacobian[j][k];
					jacobian[i][j] = (i == j) ? std::sqrt(jacobian[i][j]) : (jacobian[i][j] / jacobian[j][j]);
				}
				for (unsigned j = 0; j < i; ++j)
					residual[i] -= jacobian[i][j] * residual[j];
				residual[i] /= jacobian[i][i];
			}
			for (int i = 3; i >= 0; --i) {
				for (int j = i + 1; j < 4; ++j)
					residual[i] -= jacobian[j][i] * residual[j];
				residual[i] /= jacobian[i][i];
			}
			double limit = 1.0;
			std::array<double, N> change{};
			for (size_t i = 0; i < N; ++i) {
				for (unsigned j = 0; j < 4; ++j)
					change[i] += residual[j] * samples[i].moment[j];
				limit = std::max(limit, std::abs(change[i]));
			}
			for (size_t i = 0; i < N; ++i)
				samples[i].density *= std::exp(change[i] / limit);
		}
	}

	inline Operator MakeOperator(double g, double alpha, double broad, double albedo, const std::array<float, 3>& sun)
	{
		Operator result{};
		const double reduced = 1.0 - albedo * (1.0 - broad);
		std::copy(sun.begin(), sun.end(), result.emitter);
		result.emitter[3] = static_cast<float>(reduced);
		const double norm = DraineNorm(g, alpha);
		const double mean = BroadMeanCosine(g, alpha);

		std::array<Row, kDirections> dirs{};
		std::array<Sample, kDirections> incident{};
		std::array<Sample, kDirections * kDirections> pairs{};
		size_t index = 0;
		for (int x = -1; x <= 1; ++x)
			for (int y = -1; y <= 1; ++y)
				for (int z = -1; z <= 1; ++z) {
					const int length2 = x * x + y * y + z * z;
					if (length2 != 1 && length2 != 3)
						continue;
					const double scale = 1.0 / std::sqrt(length2);
					const double w = length2 == 1 ? 1.0 / 15.0 : 0.075;
					dirs[index] = { x * scale, y * scale, z * scale, w };
					const Row moment{ 1.0, x * scale, y * scale, z * scale };
					const double sunMu = scale * (x * sun[0] + y * sun[1] + z * sun[2]);
					incident[index++] = { moment, w * DrainePhase(sunMu, g, alpha, norm) };
				}
		for (size_t i = 0; i < kDirections; ++i) {
			for (size_t j = 0; j < kDirections; ++j) {
				const auto& a = dirs[i];
				const auto& b = dirs[j];
				const double mu = a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
				// Axis/corner symmetry reduces all 28 row constraints to four.
				const double axes = (a[3] < 0.07) + (b[3] < 0.07), corners = 2.0 - axes;
				pairs[kDirections * i + j] = { { axes, corners, axes * mu, corners * mu }, a[3] * b[3] * DrainePhase(mu, g, alpha, norm) };
			}
		}
		MatchMoments(pairs, { 0.8, 1.2, 0.8 * mean, 1.2 * mean });
		MatchMoments(incident, { 1.0, mean * sun[0], mean * sun[1], mean * sun[2] });
		for (size_t i = 0; i < kDirections; ++i) {
			const double w = dirs[i][3];
			for (size_t j = 0; j < kDirections; ++j)
				result.scatter[i][j] = static_cast<float>(pairs[kDirections * i + j].density / w);
			result.material[i][0] = result.scatter[i][i];
			result.scatter[i][i] = 0.f;
			result.material[i][1] = static_cast<float>(incident[i].density / (4.0 * std::numbers::pi * w));
			result.material[i][2] = static_cast<float>(albedo * broad / reduced);
			result.material[i][3] = static_cast<float>(w);
		}
		return result;
	}

	// Average the continuous Draine phase function over a circular spherical cap of half-angle
	// capDegrees so each of the 14 incoming flight ordinates contributes over its solid angle
	// without discrete ray-direction aliasing.
	inline std::array<float, kCapPhaseLutSize> MakeCapPhaseLut(double g, double alpha, double capDegrees = kDefaultCapDegrees)
	{
		std::array<float, kCapPhaseLutSize> lut{};
		const double cosCap = std::cos(capDegrees * std::numbers::pi / 180.0);
		const double norm = DraineNorm(g, alpha);
		constexpr int kPolarSteps = 24;
		constexpr int kAzimuthSteps = 32;
		for (size_t i = 0; i < lut.size(); ++i) {
			const double mu = -1.0 + 2.0 * static_cast<double>(i) / static_cast<double>(lut.size() - 1);
			const double sinMu = std::sqrt(std::max(0.0, 1.0 - mu * mu));
			double sum = 0.0;
			for (int it = 0; it < kPolarSteps; ++it) {
				const double t = cosCap + (it + 0.5) * (1.0 - cosCap) / kPolarSteps;
				const double sinT = std::sqrt(std::max(0.0, 1.0 - t * t));
				for (int ip = 0; ip < kAzimuthSteps; ++ip) {
					const double phi = (ip + 0.5) * std::numbers::pi / kAzimuthSteps;
					const double c = std::clamp(mu * t + sinMu * sinT * std::cos(phi), -1.0, 1.0);
					sum += DrainePhase(c, g, alpha, norm);
				}
			}
			lut[i] = static_cast<float>(sum / (kPolarSteps * kAzimuthSteps));
		}
		return lut;
	}
}
