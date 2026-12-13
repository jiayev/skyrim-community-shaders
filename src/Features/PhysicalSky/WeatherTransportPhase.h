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
	using ScatterMatrix = std::array<std::array<double, kDirections>, kDirections>;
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

	inline Operator MakeOperator(double g, double alpha, double broad, double albedo, const std::array<float, 3>& sun,
		const ScatterMatrix* cellScatter = nullptr)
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
		if (!cellScatter) {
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
		}
		MatchMoments(incident, { 1.0, mean * sun[0], mean * sun[1], mean * sun[2] });
		for (size_t i = 0; i < kDirections; ++i) {
			const double w = dirs[i][3];
			for (size_t j = 0; j < kDirections; ++j)
				result.scatter[i][j] = static_cast<float>(cellScatter ? (*cellScatter)[i][j] : pairs[kDirections * i + j].density / w);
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

	// A flight cell carries mean radiance over its solid angle. Integrate the
	// scattering kernel over both cells. The collimated emitter is projected
	// separately by MakeOperator and has no incident cell footprint.
	inline ScatterMatrix MakeCellScatter(double g, double alpha)
	{
		constexpr std::array<double, 2> weights{ 1. / 15., .075 };
		std::array<std::array<float, kCapPhaseLutSize>, 2> incident;
		for (size_t i = 0; i < weights.size(); ++i)
			incident[i] = MakeCapPhaseLut(g, alpha, std::acos(1. - 2. * weights[i]) * 180. / std::numbers::pi);

		const auto average = [&](double mu, size_t from, size_t to) {
			const double sine = std::sqrt(std::max(0., 1. - mu * mu));
			double sum = 0.;
			constexpr int rings = 12, sectors = 24;
			for (int r = 0; r < rings; ++r) {
				const double z = 1. - 2. * weights[to] * (r + .5) / rings;
				const double radius = sine * std::sqrt(1. - z * z);
				for (int a = 0; a < sectors; ++a) {
					const double phi = (a + .5) * (2. * std::numbers::pi / sectors);
					const double x = (.5 + .5 * std::clamp(mu * z + radius * std::cos(phi), -1., 1.)) * (kCapPhaseLutSize - 1);
					const size_t lo = static_cast<size_t>(x);
					sum += std::lerp(double(incident[from][lo]), double(incident[from][std::min(lo + 1, kCapPhaseLutSize - 1)]), x - lo);
				}
			}
			return sum / (rings * sectors);
		};

		// All axis/corner pairs fall into nine symmetry classes.
		const std::array axis{ average(-1., 0, 0), average(0., 0, 0), average(1., 0, 0) };
		const std::array corner{ average(-1., 1, 1), average(-1. / 3., 1, 1), average(1. / 3., 1, 1), average(1., 1, 1) };
		const double mixedCosine = 1. / std::sqrt(3.);
		const std::array mixed{ average(-mixedCosine, 0, 1), average(mixedCosine, 0, 1) };
		std::array<std::array<int, 3>, kDirections> directions{};
		size_t count = 0;
		for (int x = -1; x <= 1; ++x)
			for (int y = -1; y <= 1; ++y)
				for (int z = -1; z <= 1; ++z)
					if ((x * x + y * y + z * z) % 2 != 0)
						directions[count++] = { x, y, z };

		// The circular caps approximate a spherical partition. Balance the
		// two row sums while preserving reciprocity of the mixed kernel.
		const double aa = weights[0] * (axis[0] + 4. * axis[1] + axis[2]);
		const double cc = weights[1] * (corner[0] + 3. * (corner[1] + corner[2]) + corner[3]);
		const double ac = weights[1] * 4. * (mixed[0] + mixed[1]);
		const double ca = weights[0] * 3. * (mixed[0] + mixed[1]);
		// aa*r*r + (ac-ca)*r - cc = 0 with r = axisScale/cornerScale.
		const double d = ac - ca;
		const double ratio = 2. * cc / (std::sqrt(d * d + 4. * aa * cc) + d);
		const double scale = 1. / std::sqrt(cc + ca * ratio);
		const std::array factors{ ratio * scale, scale };
		ScatterMatrix result{};
		for (size_t i = 0; i < kDirections; ++i) {
			const auto& a = directions[i];
			const bool caCell = a[0] && a[1] && a[2];
			for (size_t j = 0; j < kDirections; ++j) {
				const auto& b = directions[j];
				const bool cbCell = b[0] && b[1] && b[2];
				const int dot = a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
				const double kernel = caCell != cbCell ? mixed[dot > 0] : (caCell ? corner[(dot + 3) / 2] : axis[dot + 1]);
				result[i][j] = weights[cbCell] * factors[caCell] * factors[cbCell] * kernel;
			}
		}
		return result;
	}
}
