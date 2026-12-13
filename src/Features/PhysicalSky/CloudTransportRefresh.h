#pragma once

#include <algorithm>
#include <cmath>

// Positions are in metres in the medium's wind frame. The revision identifies
// map/texture contents and the parameters which determine sampled extinction.
struct CloudTransportMedium
{
	uint64_t revision = 0;
	uint64_t layoutRevision = 0;
	float3 receiver{};  // (camera - wind) in metres
	float3 cameraMeters{};
	float2 windOffsetGU{};
	float curvatureRadiusGU = 0.f;
	float zMinM = 0.f;
	float zMaxM = 0.f;
	float traceRadiusM = 32000.f;
	bool stable = false;

	bool CoversReceiver(const CloudTransportMedium& other) const
	{
		const float3 delta = receiver - other.receiver;
		return layoutRevision == other.layoutRevision && delta.Dot(delta) <= 128.f * 128.f;
	}

	bool Matches(const CloudTransportMedium& other) const
	{
		return stable && other.stable && revision == other.revision && CoversReceiver(other);
	}
};

class CloudTransportRefresh
{
public:
	static constexpr float EmitterRefreshCosine = 0.9999905f;  // a quarter degree since the last injection
	static constexpr float EmitterCutCosine = 0.9961947f;      // five degrees

	bool Observe(const float4& phase, float albedo, const float3& direction, float sunExtinction, float viewExtinction, bool mediumCut)
	{
		const auto changed = [](float a, float b) {
			return std::abs(a - b) > 0.2f * std::max({ std::abs(a), std::abs(b), 0.01f });
		};
		// Measure changes between updates. Continuous weather and movement can
		// accumulate over a solve without continuously restarting the root.
		const bool cut = valid && ((mediumCut && !mediumCutSeen) ||
									  emitter.Dot(direction) < EmitterCutCosine ||
									  std::abs(scatterAlbedo - albedo) > 0.025f ||
									  changed(optics.y, phase.y) || changed(optics.z, phase.z) || changed(optics.w, phase.w) ||
									  changed(sun, sunExtinction) || changed(view, viewExtinction));
		valid = true;
		mediumCutSeen = mediumCut;
		emitter = direction;
		optics = phase;
		scatterAlbedo = albedo;
		sun = sunExtinction;
		view = viewExtinction;
		return cut;
	}

private:
	float3 emitter{};
	float4 optics{};
	float scatterAlbedo = 0.f;
	float sun = 0.f;
	float view = 0.f;
	bool valid = false;
	bool mediumCutSeen = false;
};
