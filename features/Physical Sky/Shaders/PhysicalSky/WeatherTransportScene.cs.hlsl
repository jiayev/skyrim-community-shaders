#include "PhysicalSky/Volumetrics.cs.hlsl"
#include "PhysicalSky/WeatherTransportCommon.hlsli"

Texture2D<float4> SolveGrid : register(t46);
Texture3D<float2> TransportWaterDensity : register(t43);
RWTexture3D<float4> NewWater : register(u1);
RWTexture2D<float> NewNarrowPhase : register(u2);
RWTexture2D<float4> NewSkyBoundary : register(u3);
#ifdef WEATHER_STORE_TRANSPORT_WATER
RWTexture3D<float2> NewWaterDensity : register(u7);
#endif

// Sample reduced vertical optical depth (tauZ = ext * stepZ * reduced) and external
// solar transmission into the toroidal water ring buffer for the active region rect.
// Handles full level init, toroidal scroll strips, and background cloud evolution.
[numthreads(4, 4, 4)] void SampleWaterRegion(uint3 tid : SV_DispatchThreadID) {
	if (tid.x >= TransportRegionRect.z || tid.y >= TransportRegionRect.w || tid.z >= TransportDims.z)
		return;
	const uint3 local = uint3(TransportRegionRect.x + tid.x, TransportRegionRect.y + tid.y, tid.z);
	if (any(local >= TransportDims))
		return;

	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	const float4 layout = SolveGrid.Load(int3(TransportLevel, 0, 0));  // originX_m, originY_m, zMin_m, stepXY_m
	const float4 zMeta = SolveGrid.Load(int3(3, 0, 0));                // stepZ_m, zMin_m, zMax_m, curvatureRadius
	const float4 frame = SolveGrid.Load(int3(5, 0, 0));                // windOffsetXY_gu, curvatureRadius, 0
	const float stepXY = layout.w;
	const float stepZ = zMeta.x;
	const float2 move = info.noiseWindOffset - frame.xy;
	const float sampleMip = clamp(log2(max(1.0, min(stepXY, stepZ) / 48.0)), 0.0, 2.5);
	const bool checkBounds = TransportLevel == 0u;

	// 2x2x2 stratified integration captures thin cloud tops, bases, and sub-cell clumping variance.
	float total = 0.0;
	float totalSq = 0.0;
	[unroll] for (uint i = 0u; i < 8u; ++i)
	{
		const float3 fracCell = (float3(i & 1u, (i >> 1u) & 1u, i >> 2u) + 0.5) * 0.5;
		const float2 xyM = layout.xy + (float2(local.xy) + fracCell.xy) * stepXY;
		const float altM = zMeta.y + (float(local.z) + fracCell.z) * stepZ;
		const float2 xyGU = xyM * GAME_UNITS_PER_METER + move;
		const float3 pos = float3(xyGU, WeatherCloudWorldHeight(xyGU, altM * GAME_UNITS_PER_METER, info.cloudCurvatureRadius));
		const float e = WeatherCacheExtinction(pos, 3u, sampleMip, checkBounds);
		total += e;
		totalSq += e * e;
	}

	float3 lit = 0.0;
	if (total > 0.0) {
		const float2 xyM = layout.xy + (float2(local.xy) + 0.5) * stepXY;
		const float altM = zMeta.y + (float(local.z) + 0.5) * stepZ;
		const float2 xyGU = xyM * GAME_UNITS_PER_METER + move;
		const float3 cpos = float3(xyGU, WeatherCloudWorldHeight(xyGU, altM * GAME_UNITS_PER_METER, info.cloudCurvatureRadius));
		const float3 color = GetCloudDirectionalLightColor();
		const float3 normalized = color / max(dot(color, TransportLumaWeights), 1e-15);
		lit = CloudExternalSunTransmission(cpos) * normalized * sampleExternalSunTransmittance(cpos, TransportEmitter.xyz);
	}

	const float meanE = total * 0.125;
	const float nu = meanE > 1e-6 ? clamp((totalSq * 0.125) / max(meanE * meanE, 1e-12) - 1.0, 0.0, 6.0) : 0.0;
	const float tauZ = meanE * (stepZ * TransportEmitter.w * info.viewExtinction);
	const uint2 wrapXY = WrapTransportXY(int2(local.xy), TransportLevel);
	const uint3 at = uint3(wrapXY.x + TransportLevel * TransportWidth, wrapXY.y, local.z);
	NewWater[at] = float4(tauZ, lit);
#ifdef WEATHER_STORE_TRANSPORT_WATER
	NewWaterDensity[at] = float2(tauZ, nu);
#endif
}

	// Recompute external solar transmission for occupied toroidal water cells when sun angle
	// changes without re-evaluating 3D cloud density noise.
	[numthreads(4, 4, 4)] void RelightWater(uint3 local : SV_DispatchThreadID)
{
	if (any(local >= TransportDims))
		return;
	const uint2 wrapXY = WrapTransportXY(int2(local.xy), TransportLevel);
	const uint3 at = uint3(wrapXY.x + TransportLevel * TransportWidth, wrapXY.y, local.z);
	const float tauZ = TransportWaterDensity.Load(int4(at, 0)).x;
	if (tauZ <= 0.0) {
		NewWater[at] = 0.0;
		return;
	}

	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	const float4 layout = SolveGrid.Load(int3(TransportLevel, 0, 0));
	const float4 zMeta = SolveGrid.Load(int3(3, 0, 0));
	const float4 frame = SolveGrid.Load(int3(5, 0, 0));
	const float2 move = info.noiseWindOffset - frame.xy;
	const float2 xyM = layout.xy + (float2(local.xy) + 0.5) * layout.w;
	const float altM = zMeta.y + (float(local.z) + 0.5) * zMeta.x;
	const float2 xyGU = xyM * GAME_UNITS_PER_METER + move;
	const float3 cpos = float3(xyGU, WeatherCloudWorldHeight(xyGU, altM * GAME_UNITS_PER_METER, info.cloudCurvatureRadius));
	const float3 color = GetCloudDirectionalLightColor();
	const float3 normalized = color / max(dot(color, TransportLumaWeights), 1e-15);
	const float3 lit = CloudExternalSunTransmission(cpos) * normalized * sampleExternalSunTransmittance(cpos, TransportEmitter.xyz);
	NewWater[at] = float4(tauZ, lit);
}

// Conditional on k additional narrow HG collisions the cosine moments are g^((k+1)l).
// The distance coordinate is native sun plus view optical thickness.
[numthreads(8, 8, 1)] void BuildNarrowPhase(uint2 p : SV_DispatchThreadID) {
	uint w, h;
	NewNarrowPhase.GetDimensions(w, h);
	if (any(p >= uint2(w, h)))
		return;
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	const float u = float(p.x) / (w - 1);
	const float cosine = (u <= 0.5 ? 1.0 : -1.0) * (1.0 - pow(2.0 * min(u, 1.0 - u), 4.0));
	const float narrow = 1.0 - info.lowCloudPhase.w;
	const float lambda = p.y * narrow * info.msAlbedo;
	float probability = exp(-lambda), g = info.lowCloudPhase.x, sum = 0;
	[loop] for (uint k = 1; k <= 100; ++k)
	{
		probability *= lambda / k;
		g *= info.lowCloudPhase.x;
		// Sun plus view depth lets any of the k+1 identical narrow collisions
		// be the receiver. Count the path once in the view integral.
		sum += probability * Phase::HG(cosine, g) / float(k + 1u);
		if (float(k) > lambda && probability < 1e-8)
			break;
	}
	NewNarrowPhase[p] = narrow * sum;
}

float SkyBoundarySampleAltitude(float sliceZ, int axisZ, float baseZ, float topZ)
{
	const float shellSpan = topZ - baseZ;
	if (axisZ > 0)
		return clamp(sliceZ, baseZ, baseZ + min(1200.0, 0.35 * shellSpan));
	if (axisZ < 0)
		return clamp(sliceZ, baseZ, baseZ + min(600.0, 0.20 * shellSpan));
	return clamp(sliceZ, baseZ, topZ);
}

float3 SampleAmbientBoundaryBand(uint band, bool hasBoundary, float3 boundaryUvw, uint shHeight, float skyCoord)
{
	if (hasBoundary)
		return WeatherAmbientBoundaryBand(boundaryUvw, band);
	if (shHeight > 1u)
		return WeatherAmbientClear(WeatherAmbientPaletteStart + band, skyCoord);
	return TexCloudAmbientSH.Load(int3(WeatherAmbientPaletteStart + band, 0, 0)).rgb;
}

// Project the 8-band ambient sky/ground boundary onto the 14 transport ordinates by
// exact Voronoi solid-angle averaging across the tight cloud-shell vertical slices.
[numthreads(14, 1, 1)] void BuildSkyBoundary(uint2 tid : SV_DispatchThreadID) {
	const uint ray = tid.x;
	const uint slice = tid.y;
	if (ray >= TransportDirections || slice >= TransportSkyDims.z)
		return;
	static const float4 basis0[TransportDirections] = {
		float4(0.000000, 0.000000, 0.000000, 0.000000),
		float4(0.000000, 0.000000, 0.015836, 0.015836),
		float4(0.000000, 0.008729, 0.076962, 0.008729),
		float4(0.000000, 0.000000, 0.000000, 0.000000),
		float4(0.000000, 0.015836, 0.015836, 0.000000),
		float4(0.008729, 0.000000, 0.008729, 0.076962),
		float4(0.000000, 0.000000, 0.000000, 0.000000),
		float4(0.000001, 0.000001, 0.000001, 0.000001),
		float4(0.008729, 0.076962, 0.008729, 0.000000),
		float4(0.000000, 0.000000, 0.000000, 0.000000),
		float4(0.015836, 0.000000, 0.000000, 0.015836),
		float4(0.076962, 0.008729, 0.000000, 0.008729),
		float4(0.000000, 0.000000, 0.000000, 0.000000),
		float4(0.015836, 0.015836, 0.000000, 0.000000)
	};
	static const float4 basis1[TransportDirections] = {
		float4(0.000000, 0.000000, 0.986375, 0.013625),
		float4(0.149823, 0.818505, 0.000000, 0.000000),
		float4(0.153464, 0.252115, 0.450396, 0.049604),
		float4(0.000000, 0.000000, 0.986375, 0.013625),
		float4(0.149823, 0.818505, 0.000000, 0.000000),
		float4(0.153464, 0.252115, 0.450396, 0.049604),
		float4(0.000000, 0.000000, 1.000000, 0.000000),
		float4(0.024571, 0.975427, 0.000000, 0.000000),
		float4(0.153464, 0.252115, 0.450396, 0.049604),
		float4(0.000000, 0.000000, 0.986375, 0.013625),
		float4(0.149823, 0.818505, 0.000000, 0.000000),
		float4(0.153464, 0.252115, 0.450396, 0.049604),
		float4(0.000000, 0.000000, 0.986375, 0.013625),
		float4(0.149823, 0.818505, 0.000000, 0.000000)
	};
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	const float4 root = SolveGrid.Load(int3(0, 0, 0));
	const float4 zMeta = SolveGrid.Load(int3(3, 0, 0));
	const float baseZ = info.lowCloudBaseAltitude * GAME_UNIT_TO_M;
	const float topZ = max(info.lowCloudTopAltitude * GAME_UNIT_TO_M, baseZ + 100.0);
	const float sliceZ = zMeta.y + (float(slice) + 0.5) * (2.0 * zMeta.x);
	const float sampleZ = SkyBoundarySampleAltitude(sliceZ, TransportAxis[ray].z, baseZ, topZ);
	const float2 centerXY = (root.xy + 0.5 * float2(TransportDims.xy) * root.w) * GAME_UNITS_PER_METER;
	const float3 pos = float3(centerXY, WeatherCloudWorldHeight(centerXY, sampleZ * GAME_UNITS_PER_METER, info.cloudCurvatureRadius));
	uint bw, bh, bd;
	TexWeatherAmbientBoundary.GetDimensions(bw, bh, bd);
	const bool hasBoundary = bw > 0u;
	uint shW, shH;
	TexCloudAmbientSH.GetDimensions(shW, shH);
	const float3 boundaryUvw = hasBoundary ? WeatherAmbientBoundaryUVW(pos) : 0.0;
	const float skyCoord = hasBoundary ? 0.0 : WeatherAmbientCoordinate(WeatherCloudAltitude(pos, info.cloudCurvatureRadius), info, true);
	const float4 w0 = basis0[ray];
	const float4 w1 = basis1[ray];
	float3 radiance = 0.0;
	[unroll] for (uint b = 0u; b < 4u; ++b)
	{
		radiance += w0[b] * SampleAmbientBoundaryBand(b, hasBoundary, boundaryUvw, shH, skyCoord);
		radiance += w1[b] * SampleAmbientBoundaryBand(4u + b, hasBoundary, boundaryUvw, shH, skyCoord);
	}
	NewSkyBoundary[uint2(ray, slice)] = float4(max(radiance, 0.0), 0.0);
}
