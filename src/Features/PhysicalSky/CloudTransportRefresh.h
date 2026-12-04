#pragma once

#include <algorithm>
#include <cmath>

// Positions are in metres in the medium's wind frame. The revision identifies
// map/texture contents and the parameters which determine sampled extinction.
struct CloudTransportMedium
{
	uint64_t revision = 0;
	float3 receiver{};
	float3 viewDirection{ 0.f, 0.f, 1.f };
	bool stable = false;

	bool Matches(const CloudTransportMedium& other) const
	{
		const float3 delta = receiver - other.receiver;
		return stable && other.stable && revision == other.revision && delta.Dot(delta) <= 128.f * 128.f &&
		       viewDirection.Dot(other.viewDirection) >= 0.9781476f;  // Twelve degrees.
	}
};

class CloudTransportRefresh
{
public:
	bool Observe(const float4& phase, float albedo, const float3& direction, float sunExtinction, float viewExtinction, bool mediumCut)
	{
		const auto changed = [](float a, float b) {
			return std::abs(a - b) > 0.2f * std::max({ std::abs(a), std::abs(b), 0.01f });
		};
		// Measure changes between updates. Continuous weather and movement can
		// accumulate over a solve without continuously restarting the root.
		const bool cut = valid && ((mediumCut && !mediumCutSeen) ||
									  emitter.Dot(direction) < 0.9961947f ||  // five degrees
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
