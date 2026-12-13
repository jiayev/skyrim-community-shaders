#pragma once

#include "Buffer.h"
#include "CloudTransportRefresh.h"
#include "Utils/AsyncShaderSet.h"
#include "WeatherTransportPhase.h"

// A sky-only solver on a frozen medium. It prepares one response at a time
// and can suspend preparation to solve a new boundary on the same medium.
class CloudSkyResponse
{
public:
	struct Grid
	{
		UINT width, height, levels, solveSlot;
		UINT previousSlot, flightSlot, diagonalX, diagonalY, diagonalZ, horizontalX;
	};

	struct Solver
	{
		ID3D11ComputeShader* boundary;
		ID3D11ComputeShader* seed;
		ID3D11ComputeShader* diagonal;
		ID3D11ComputeShader* horizontal;
		ID3D11ComputeShader* scatter;
		ID3D11ComputeShader* publish;
		ID3D11ComputeShader* publishBasis;
	};

	void Compile(Util::AsyncShaderSet& shaders, const std::filesystem::path& directory, Grid grid);
	void Reset();
	bool Matches(const CloudTransportMedium& medium, const float2& phase) const;
	void StartCapture(const CloudTransportMedium& medium, const float2& phase, const WeatherAngular::Operator& angular);
	void CaptureLevel(UINT level, const Texture3D& medium);
	void FinishCapture(const Texture2D& layout, const Texture2D& sky, const CloudTransportMedium& medium);
	void Update(const Solver& shaders, const CloudTransportMedium& medium, const float2& phase, bool refresh,
		const Texture3D& publishedSky, ID3D11Buffer* normalSolve);
	void ClearPreview(uint64_t exactVersion);
	uint64_t Version() const { return skyVersion; }
	ID3D11ShaderResourceView* Preview() const
	{
		// Fit and mix run before the view dispatch. A rejected fit leaves
		// the copied or previously mixed sky in place while readback is pending.
		return previewVisible || fitPending ? preview->srv.get() : nullptr;
	}

private:
	static constexpr UINT BasisCount = 8;
	enum class Stage
	{
		Seed,
		Scatter,
		SweepForPublish,
		Publish
	};
	struct SolveConstants
	{
		WeatherAngular::Operator angular;
		UINT level, reserved, extrapolate;
		float sunScale;
	};

	bool Allocate();
	void StartSolve(bool shortSolve);
	void Step(const Solver& shaders);
	void Sweep(const Solver& shaders);
	void Project(const Texture3D& publishedSky);

	Grid grid{};
	CloudTransportMedium anchor;
	float2 phaseKey{};
	WeatherAngular::Operator angular{};
	std::unique_ptr<Texture2D> layout, boundary, requestedBoundary, referenceBoundary, lastBoundary, weights;
	std::array<std::unique_ptr<Texture3D>, 2> source;
	std::unique_ptr<Texture3D> medium, capturedMedium, flight, parent, bases, preview, partialSky;
	std::unique_ptr<ConstantBuffer> solveConstants, basisConstants;
	winrt::com_ptr<ID3D11Texture2D> readback;
	winrt::com_ptr<ID3D11ComputeShader> buildBasis, fitBoundary, mixBasis;
	UINT capturedLevels = 0, basis = 0, level = 0, iteration = 0, tick = 0;
	uint64_t skyVersion = 0;
	Stage stage = Stage::Seed;
	bool allocationFailed = false;
	bool capturing = false, frozen = false, running = false, shortSolve = false;
	bool fitPending = false, previewVisible = false;
};
