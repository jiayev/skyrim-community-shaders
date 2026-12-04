#ifndef PHYSICAL_SKY_MID_CLOUD_BOUNDS_HLSLI
#define PHYSICAL_SKY_MID_CLOUD_BOUNDS_HLSLI

Texture2D<float4> TexMiddleBounds : register(t105);

float2 MiddleBoundsQueryWindow(float2 aUV, float2 bUV, uint2 dims, uint levels, bool nearWindow)
{
	const float2 loUV = min(aUV, bUV);
	const float2 hiUV = max(aUV, bUV);
	if (any(hiUV < 0.0) || any(loUV > 1.0))
		return float2(1e30, -1e30);
	const float2 clampedLo = saturate(loUV);
	const float2 clampedHi = saturate(hiUV);
	const float2 span = (clampedHi - clampedLo) * float2(dims);
	const uint mip = min(uint(ceil(log2(max(max(span.x, span.y), 1.0)))), levels - 1u);
	const int2 size = max(int2(dims) >> mip, 1);
	const int2 p = clamp(int2(floor(clampedLo * size)), 0, size - 1);
	const int2 q = clamp(int2(floor(clampedHi * size)), 0, size - 1);
	const float4 aa = TexMiddleBounds.Load(int3(p, mip));
	const float4 bb = TexMiddleBounds.Load(int3(q, mip));
	const float4 ab = TexMiddleBounds.Load(int3(p.x, q.y, mip));
	const float4 ba = TexMiddleBounds.Load(int3(q.x, p.y, mip));
	if (nearWindow)
		return float2(min(min(aa.x, bb.x), min(ab.x, ba.x)), max(max(aa.y, bb.y), max(ab.y, ba.y)));
	return float2(min(min(aa.z, bb.z), min(ab.z, ba.z)), max(max(aa.w, bb.w), max(ab.w, ba.w)));
}

// Returns conservative altitude bounds [minAlt, maxAlt] in game units for the segment [start, end],
// or (+1e30, -1e30) if the segment is guaranteed clear of middle clouds.
float2 MiddleIntervalAltitudeBounds(float3 start, float3 end)
{
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	uint width, height, levels;
	TexMiddleBounds.GetDimensions(0u, width, height, levels);
	if (levels == 0u)
		return info.middleLayer.xy;

	const float2 airStartM = (start.xy - MiddleWindAndFlags.xy) * GAME_UNIT_TO_M;
	const float2 airEndM = (end.xy - MiddleWindAndFlags.xy) * GAME_UNIT_TO_M;
	// Pad horizontal query conservatively for curved sub-cloud wind-sheared virga (max 2 km fall).
	const float2 shearPadM = abs(MiddleOptics.zw) * 3000.0;
	const float2 airLoM = min(airStartM, airEndM) - shearPadM;
	const float2 airHiM = max(airStartM, airEndM) + shearPadM;

	const float2 nearLo = (airLoM - info.middleNearWindow.xy) * info.middleNearWindow.zw + 0.5;
	const float2 nearHi = (airHiM - info.middleNearWindow.xy) * info.middleNearWindow.zw + 0.5;

	// Inside inner 87.5% of Near window -> Near map only. Otherwise union with Far map.
	const bool fullyInsideNear = all(nearLo >= 0.0625) && all(nearHi <= 0.9375);
	const bool touchesNear = all(nearHi >= 0.0) && all(nearLo <= 1.0);

	float2 relM = float2(1e30, -1e30);
	if (touchesNear) {
		const float2 nb = MiddleBoundsQueryWindow(nearLo, nearHi, uint2(width, height), levels, true);
		relM = float2(min(relM.x, nb.x), max(relM.y, nb.y));
	}
	if (!fullyInsideNear) {
		const float2 farLo = (airLoM - MiddleFarWindow.xy) * MiddleFarWindow.zw + 0.5;
		const float2 farHi = (airHiM - MiddleFarWindow.xy) * MiddleFarWindow.zw + 0.5;
		const float2 fb = MiddleBoundsQueryWindow(farLo, farHi, uint2(width, height), levels, false);
		relM = float2(min(relM.x, fb.x), max(relM.y, fb.y));
	}
	if (relM.y < relM.x)
		return float2(1e30, -1e30);
	return float2(
		max(info.middleLayer.x, info.middleLayer.w + relM.x * GAME_UNITS_PER_METER),
		min(info.middleLayer.y, info.middleLayer.w + relM.y * GAME_UNITS_PER_METER));
}

bool MiddleIntervalEmpty(float3 start, float3 end)
{
#ifdef DISABLE_MIDDLE_BOUNDS
	return false;
#else
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	const float2 altitude = MiddleIntervalAltitudeBounds(start, end);
	if (altitude.y < altitude.x)
		return true;
	const float3 delta = end - start;
	const float3 radialStart = start + float3(0.0, 0.0, 0.5 * info.cloudCurvatureRadius);
	const float vertex = saturate(-dot(radialStart, delta) / max(dot(delta, delta), 1e-20));
	const float h0 = WeatherCloudAltitude(start, info.cloudCurvatureRadius);
	const float h1 = WeatherCloudAltitude(end, info.cloudCurvatureRadius);
	const float minimum = min(min(h0, h1), WeatherCloudAltitude(start + vertex * delta, info.cloudCurvatureRadius));
	return max(h0, h1) < altitude.x || minimum > altitude.y;
#endif
}

#endif
