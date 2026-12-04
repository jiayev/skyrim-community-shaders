#include "PhysicalSky/Volumetrics.cs.hlsl"
#include "PhysicalSky/WeatherTransportCommon.hlsli"

Texture2D<float4> SolveGrid : register(t46);
Texture2D<float4> CloudReceivers : register(t44);
RWTexture2D<float4> NewGrid : register(u0);
RWTexture2D<float4> NewCloudReceivers : register(u0);
RWTexture3D<float4> NewWater : register(u1);
RWTexture2D<float> NewNarrowPhase : register(u2);
RWTexture2D<float4> NewSkyBoundary : register(u3);
Texture3D<float> TransportWaterDensity : register(t43);
#ifdef WEATHER_STORE_TRANSPORT_WATER
RWTexture3D<float> NewWaterDensity : register(u7);
#endif

void StoreTransportWater(uint3 p, float depth, float3 lit)
{
	NewWater[p] = float4(depth, lit);
#ifdef WEATHER_STORE_TRANSPORT_WATER
	uint3 size;
	NewWaterDensity.GetDimensions(size.x, size.y, size.z);
	if (p.x < size.x)
		NewWaterDensity[p] = depth;
#endif
}

groupshared float4 observations[128];
groupshared float4 reduction[128];
groupshared float4 parentGrid;
groupshared float3 gridCenter;

static const uint ReceiverStrataPerGroup = 32u;
groupshared float4 ReceiverStrata[ReceiverStrataPerGroup];
groupshared float ReceiverChunkEnd;
groupshared float2 ReceiverMassAndDepth;

float ReceiverStep(float distance, float end)
{
	return min(end - distance, (16.0 + 0.015 * distance * GAME_UNIT_TO_M) * GAME_UNITS_PER_METER);
}

// Evaluate a batch of consecutive strata in parallel. Apply their opacity in
// ray order so the focus and the early termination match the serial integral.
[numthreads(ReceiverStrataPerGroup, 1, 1)] void ObserveReceivers(uint rayIndex : SV_GroupID, uint lane : SV_GroupIndex) {
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	const float3 eye = FrameBuffer::CameraPosAdjust.xyz - float3(0, 0, info.bottomZ);
	const float z = 1.0 - 2.0 * (rayIndex + 0.5) / 128.0;
	float sn, cs;
	sincos(rayIndex * 2.39996323, sn, cs);
	const float3 ray = float3(sqrt(saturate(1.0 - z * z)) * float2(cs, sn), z);
	const CloudRaySegments bounds = GetWeatherRaySegments(eye, ray, info);
	if (lane == 0u)
		ReceiverMassAndDepth = 0.0;
	GroupMemoryBarrierWithGroupSync();
	[loop] for (uint j = 0u; j < 2u; ++j)
	{
		const float2 span = j == 0u ? bounds.nearSegment : bounds.farSegment;
		[loop] for (float begin = span.x; begin < span.y && ReceiverMassAndDepth.x < 0.999;)
		{
			float t = begin;
			[loop] for (uint k = 0u; k < lane && t < span.y; ++k)
				t += ReceiverStep(t, span.y);
			float4 stratum = 0.0;
			if (t < span.y) {
				const float dt = ReceiverStep(t, span.y);
				const float3 pos = eye + (t + 0.5 * dt) * ray;
				const float extinction = WeatherCacheExtinction(pos, 3u, 0.0) * info.viewExtinction;
				const float tau = extinction * dt * GAME_UNIT_TO_M;
				const float opacity = CloudOpacity(tau);
				stratum = float4(t, dt, opacity, WeatherAbsorptionCentroid(tau, exp(-tau), max(opacity, 1e-20)));
				t += dt;
			}
			ReceiverStrata[lane] = stratum;
			if (lane == ReceiverStrataPerGroup - 1u)
				ReceiverChunkEnd = t;
			GroupMemoryBarrierWithGroupSync();
			if (lane == 0u) {
				float2 sum = ReceiverMassAndDepth;
				[loop] for (uint k = 0u; k < ReceiverStrataPerGroup && sum.x < 0.999; ++k)
				{
					const float4 s = ReceiverStrata[k];
					const float dm = (1.0 - sum.x) * s.z;
					sum.y += dm * (s.x + s.y * s.w);
					sum.x += dm;
				}
				ReceiverMassAndDepth = sum;
			}
			GroupMemoryBarrierWithGroupSync();
			begin = ReceiverChunkEnd;
			// Finish reading the shared cursor before reusing it.
			GroupMemoryBarrierWithGroupSync();
		}
	}
	if (lane == 0u) {
		const float2 sum = ReceiverMassAndDepth;
		NewCloudReceivers[uint2(rayIndex, 0)] = float4((eye + ray * (sum.y / max(sum.x, 1e-20))) * GAME_UNIT_TO_M, sum.x);
	}
}

// Use the closest wind-relative lattice origin that still covers the new focus.
// Moving a brick needlessly changes the resolution of stationary receivers.
float3 RetainTransportOrigin(float3 desired, float step, uint level, float3 wind, float3 guardCells)
{
	const float4 previous = WeatherTransportGrid.Load(int3(level, 0, 0));
	if (previous.w != step)
		return desired;
	const float3 previousWind = float3(WeatherTransportGrid.Load(int3(5, 0, 0)).xy * GAME_UNIT_TO_M, 0.0);
	const float3 origin = wind + round((previous.xyz - previousWind) / step) * step;
	const float3 movement = desired - origin;
	// The two broad refinements hand off most visible cloud lighting. Slide
	// overlapping domains one cell per solve toward the same target at rest.
	// A large relocation needs a new domain immediately.
	if ((level == 1u || level == 2u) && all(abs(movement) < 0.5 * float3(TransportDims) * step))
		return origin + clamp(movement, -step, step);
	return clamp(origin, desired - guardCells * step, desired + guardCells * step);
}

// Local refinements follow the receiver density. Only the wide refinement tracks the view.
[numthreads(128, 1, 1)] void SelectGrid(uint lane : SV_GroupIndex) {
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	const float3 eye = FrameBuffer::CameraPosAdjust.xyz - float3(0, 0, info.bottomZ);
	const float3 meters = eye * GAME_UNIT_TO_M;
	const float3 wind = float3(info.noiseWindOffset * GAME_UNIT_TO_M, 0);
	const float3 dims = float3(TransportDims);
	const float3 halfN = 0.5 * dims;
	// Reserve room for both the trace radius and the cloud shell when snapping the root.
	const float horizontalStep = 2.0 * info.rayMarchRange * GAME_UNIT_TO_M / (dims.x - 4.0);
	const float verticalStep = (info.lowCloudTopAltitude - info.lowCloudBaseAltitude) * GAME_UNIT_TO_M / (dims.z - 2.0);
	const float rootStep = max(64.0, ceil(max(horizontalStep, verticalStep) / 64.0) * 64.0);
	const float baseZ = info.lowCloudBaseAltitude * GAME_UNIT_TO_M;
	const float topZ = info.lowCloudTopAltitude * GAME_UNIT_TO_M;
	// A coarse solar-cache column can bridge a clear gap beside the eye.
	// Estimate visible receivers from the same density used by the solver.
	const float4 receiver = CloudReceivers.Load(int3(lane, 0, 0));
	// A small bank touching the eye can fill almost half the directional samples.
	// Give the other banks room in the same hierarchy by weighting receiver distance.
	const float relevance = 1.0 - exp(-length(receiver.xyz - meters) / (1.5 * rootStep));
	observations[lane] = float4(receiver.xyz, receiver.w * relevance * relevance);
	if (lane == 0) {
		gridCenter = float3(meters.xy, 0.5 * (baseZ + topZ));
		parentGrid = float4(wind + (round((gridCenter - wind) / rootStep) - halfN) * rootStep, rootStep);
		// Reserve the trace radius plus half a cell for rounding the new focus.
		const float guardXY = max(0.0, floor(halfN.x - info.rayMarchRange * GAME_UNIT_TO_M / rootStep - 0.5));
		const float guardZ = max(0.0, floor(halfN.z - 0.5 * (topZ - baseZ) / rootStep - 1.0));
		parentGrid.xyz = RetainTransportOrigin(parentGrid.xyz, rootStep, 0u, wind, float3(guardXY, guardXY, guardZ));
		NewGrid[uint2(0, 0)] = parentGrid;
		NewGrid[uint2(5, 0)] = float4(info.noiseWindOffset, info.cloudCurvatureRadius, 0);
		NewGrid[uint2(6, 0)] = float4(meters, 0);
	}
	GroupMemoryBarrierWithGroupSync();
	static const float divisor[4] = { 4.0, 8.0, 16.0, 32.0 };
	[loop] for (uint i = 1; i < TransportLevels; ++i)
	{
		// A wider first refinement keeps distant receivers out of the root.
		// Grazing light retains the tighter brick used for directional relief.
		const float step = rootStep / (i == 1u && TransportDetailStrength == 0.0 ? 2.0 : divisor[i - 1]);
		const float3 delta = observations[lane].xyz - gridCenter;
		const float3 dist = delta / (halfN * step);
		// Subtract the nearest squared distance before taking exponentials. A gap between banks may be empty.
		reduction[lane].x = observations[lane].w > 0 ? dot(dist, dist) : 1e30;
		GroupMemoryBarrierWithGroupSync();
		[unroll] for (uint k = 64; k > 0; k >>= 1)
		{
			if (lane < k)
				reduction[lane].x = min(reduction[lane].x, reduction[lane + k].x);
			GroupMemoryBarrierWithGroupSync();
		}
		const float nearest = reduction[0].x;
		GroupMemoryBarrierWithGroupSync();
		const float w = observations[lane].w * (i == 1 ? 1.0 : exp(-0.5 * max(0.0, dot(dist, dist) - nearest)));
		reduction[lane] = float4(delta * w, w);
		GroupMemoryBarrierWithGroupSync();
		[unroll] for (uint stride = 64; stride > 0; stride >>= 1)
		{
			if (lane < stride)
				reduction[lane] += reduction[lane + stride];
			GroupMemoryBarrierWithGroupSync();
		}
		if (lane == 0) {
			if (reduction[0].w > 0)
				gridCenter += reduction[0].xyz / reduction[0].w;
			float3 corner = wind + (round((gridCenter - wind) / (2.0 * step)) * 2.0 - halfN) * step;
			float3 guardCells = float3(WeatherTransportGuardCells, WeatherTransportGuardCells, min(WeatherTransportGuardCells, 0.125 * dims.z));
			if (i == 1u) {
				const float3 sun = TransportEmitter.xyz;
				if (TransportDetailStrength == 0.0) {
					const float4 look = mul(FrameBuffer::CameraViewProjInverse, float4(0, 0, 1, 1));
					const float2 advance = normalize(look.xyz).xy * (0.12 * rootStep * dims.x);
					corner.xy += round(advance / (2.0 * step)) * (2.0 * step);
				}
				const float2 shadowCells = abs(sun.xy) * (0.5 * parentGrid.w / max(abs(sun.z), 1e-5)) / step;
				const float reserve = 0.5 * halfN.x;
				// At grazing light keep the fine cells over the receivers.
				// The root still carries their distant incoming transport.
				const float2 support = (1.0 - TransportDetailStrength) * saturate((shadowCells - guardCells.xy) / reserve);
				const float2 sunwardCorner = meters.xy - halfN.x * step + sign(sun.xy) * (reserve * step);
				corner.xy += round(support * (sunwardCorner - corner.xy) / step) * step;
				guardCells.xy = floor(guardCells.xy * (1.0 - support));
			}
			// Keep vertical refinement aligned to the cloud shell instead of wasting slices below cloud base.
			const float minCloudZ = wind.z + floor((baseZ - (guardCells.z + 0.5) * step - wind.z) / (2.0 * step)) * (2.0 * step);
			if (corner.z < minCloudZ && gridCenter.z > baseZ)
				corner.z = min(minCloudZ, wind.z + round((topZ - dims.z * step - wind.z) / (2.0 * step)) * (2.0 * step));
			corner = RetainTransportOrigin(corner, step, i, wind, guardCells);
			parentGrid = float4(clamp(corner, parentGrid.xyz, parentGrid.xyz + dims * (parentGrid.w - step)), step);
			NewGrid[uint2(i, 0)] = parentGrid;
		}
		GroupMemoryBarrierWithGroupSync();
	}
}

	[numthreads(4, 4, 4)] void SampleWater(uint3 p : SV_DispatchThreadID)
{
	if (any(p >= 2u * TransportDims))
		return;
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	const float4 grid = SolveGrid.Load(int3(TransportLevel, 0, 0));
	const float4 frame = SolveGrid.Load(int3(5, 0, 0));
	const float width = 0.5 * grid.w;
	const float3 center = grid.xyz + (float3(p) + 0.5) * width;
	const float2 move = info.noiseWindOffset - frame.xy;
	const float3 color = GetCloudDirectionalLightColor();
	const float3 normalized = color / max(dot(color, TransportLumaWeights), 1e-15);
	// Average extinction and incident flux over the same subcells. Coarse cells
	// span both clear and cloudy columns, even at a fixed altitude.
	const bool coarse = grid.w >= 192.0;
	const uint strata = coarse ? 2u : 1u;
	const float sampleMip = clamp(log2(max(1.0, width / 40.0)), 0.0, 2.5);
	float total = 0.0;
	[loop] for (uint i = 0; i < strata; ++i)
	{
		// Opposite samples average a coarse subcell without a fixed directional bias.
		const uint j = ((p.x ^ p.y ^ p.z) & 3u) ^ (i == 0u ? 0u : 7u);
		const uint3 id = uint3(j & 1u, (j >> 1u) & 1u, j >> 2u);
		const float3 offset = coarse ? (float3(id) - 0.5) * 0.5 : 0.0;
		float3 pos = (center + width * offset) * GAME_UNITS_PER_METER;
		if (any(move != 0.0) || frame.z != info.cloudCurvatureRadius)
			pos = ShiftWeatherCloudPosition(pos, move, frame.z, info.cloudCurvatureRadius);
		// Only the broad root covers enough empty weather tiles to justify a bounds lookup.
		total += WeatherCacheExtinction(pos, 3u, sampleMip, TransportLevel == 0u);
	}
	float3 lit = 0.0;
	if (total > 0.0) {
		float3 cpos = center * GAME_UNITS_PER_METER;
		if (any(move != 0.0) || frame.z != info.cloudCurvatureRadius)
			cpos = ShiftWeatherCloudPosition(cpos, move, frame.z, info.cloudCurvatureRadius);
		lit = CloudExternalSunTransmission(cpos) * normalized * sampleExternalSunTransmittance(cpos, TransportEmitter.xyz);
	}
	const float depth = total * (width * TransportEmitter.w * info.viewExtinction / strata);
	StoreTransportWater(p + uint3(2u * TransportDims.x * TransportLevel, 0, 0), depth, lit);
}

// The root's eight subcells have independent density and lighting probes.
// Reuse each XY tile across slices of the quadrature and sum in the original
// subcell order. Keep the beam separate until the accumulation multiply-add.
static const uint RootWaterTile = 4u;
static const uint RootWaterTileArea = RootWaterTile * RootWaterTile;
groupshared float RootWaterSamples[RootWaterTileArea * 8u];

[numthreads(RootWaterTile, RootWaterTile, 8)] void SampleRootWater(uint2 xy : SV_DispatchThreadID, uint3 group : SV_GroupID, uint3 local : SV_GroupThreadID, uint lane : SV_GroupIndex) {
	const uint3 p = uint3(xy, group.z);
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	const float4 grid = SolveGrid.Load(int3(0, 0, 0));
	const float4 frame = SolveGrid.Load(int3(5, 0, 0));
	const float width = 0.5 * grid.w;
	const float3 center = grid.xyz + (float3(p) + 0.5) * width;
	const float2 move = info.noiseWindOffset - frame.xy;
	const bool coarse = grid.w >= 192.0;
	float density = 0.0;
	if (coarse || local.z == 0u) {
		const uint3 id = uint3(local.z & 1u, (local.z >> 1u) & 1u, local.z >> 2u);
		const float3 offset = coarse ? (float3(id) - 0.5) * 0.5 : 0.0;
		float3 pos = (center + width * offset) * GAME_UNITS_PER_METER;
		if (any(move != 0.0) || frame.z != info.cloudCurvatureRadius)
			pos = ShiftWeatherCloudPosition(pos, move, frame.z, info.cloudCurvatureRadius);
		density = WeatherCacheExtinction(pos, 3u, 2.5);
	}
	RootWaterSamples[lane] = density;
	GroupMemoryBarrierWithGroupSync();
	if (local.z == 0u) {
		const uint strata = coarse ? 8u : 1u;
		float total = 0.0;
		[loop] for (uint i = 0u; i < strata; ++i)
			total += RootWaterSamples[lane + i * RootWaterTileArea];
		float3 lit = 0.0;
		if (total > 0.0) {
			float3 cpos = center * GAME_UNITS_PER_METER;
			if (any(move != 0.0) || frame.z != info.cloudCurvatureRadius)
				cpos = ShiftWeatherCloudPosition(cpos, move, frame.z, info.cloudCurvatureRadius);
			const float3 color = GetCloudDirectionalLightColor();
			const float3 normalized = color / max(dot(color, TransportLumaWeights), 1e-15);
			lit = CloudExternalSunTransmission(cpos) * normalized * sampleExternalSunTransmittance(cpos, TransportEmitter.xyz);
		}
		const float depth = total * (width * TransportEmitter.w * info.viewExtinction / strata);
		StoreTransportWater(p, depth, lit);
	}
}

	[numthreads(8, 4, 2)] void RelightWater(uint3 p : SV_DispatchThreadID)
{
	const uint3 at = p + uint3(2u * TransportDims.x * TransportLevel, 0, 0);
	const float depth = TransportWaterDensity.Load(int4(at, 0));
	float3 lit = 0.0;
	[branch] if (depth > 0.0)
	{
		const VolumetricCloudData info = VolumetricCloudBuffer[0];
		const float4 grid = SolveGrid.Load(int3(TransportLevel, 0, 0));
		const float4 frame = SolveGrid.Load(int3(5, 0, 0));
		float3 pos = (grid.xyz + (float3(p) + 0.5) * (0.5 * grid.w)) * GAME_UNITS_PER_METER;
		const float2 move = info.noiseWindOffset - frame.xy;
		if (any(move != 0.0) || frame.z != info.cloudCurvatureRadius)
			pos = ShiftWeatherCloudPosition(pos, move, frame.z, info.cloudCurvatureRadius);
		const float3 color = GetCloudDirectionalLightColor();
		const float3 normalized = color / max(dot(color, TransportLumaWeights), 1e-15);
		lit = CloudExternalSunTransmission(pos) * normalized * sampleExternalSunTransmittance(pos, TransportEmitter.xyz);
	}
	NewWater[at] = float4(depth, lit);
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
		sum += probability * Phase::HG(cosine, g);
		if (float(k) > lambda && probability < 1e-8)
			break;
	}
	NewNarrowPhase[p] = narrow * sum;
}

// Empty L0 voxels carry no atmospheric in-scattering; evaluate sky/ground boundary
// radiance at cloud-shell altitude rather than stratospheric L0 top/bottom faces.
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
// exact Voronoi solid-angle averaging so the 14-direction sky solver preserves both
// zenith/nadir and horizon-blocked energy across day, sunset, cirrus, and night.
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
	const float baseZ = info.lowCloudBaseAltitude * GAME_UNIT_TO_M;
	const float topZ = max(info.lowCloudTopAltitude * GAME_UNIT_TO_M, baseZ + 100.0);
	const float sliceZ = root.z + (float(slice) + 0.5) * (2.0 * root.w);
	const float sampleZ = SkyBoundarySampleAltitude(sliceZ, TransportAxis[ray].z, baseZ, topZ);
	const float3 pos = float3(root.xy + 0.5 * float2(TransportDims.xy) * root.w, sampleZ) * GAME_UNITS_PER_METER;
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
