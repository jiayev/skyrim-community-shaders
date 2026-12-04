#include "Common/Game.hlsli"
#include "PhysicalSky/WeatherTransportCommon.hlsli"

// Each diffuse solar cell contains eight solar water subcells (2x2x2); each sky cell
// spans 2x2x2 solar cells (4x4x4 water subcells) so both fields share one water brick.
Texture3D<float4> Water : register(t43);
Texture3D<float4> Previous : register(t44);  // RGB angular source and previous luminance residual.
Texture3D<float4> Flight : register(t45);    // RGB incoming flight per ordinate.
Texture2D<float4> Grid : register(t46);
Texture3D<float4> RootField : register(t48);
Texture3D<float4> DetailMoments : register(t49);
Texture2D<float4> SkyBoundary : register(t51);
Texture3D<uint> Deposits : register(t52);
Texture3D<float4> Medium : register(t53);  // Reduced optical depth and (for solar) collision-weighted RGB beam.
Texture3D<float4> Parent : register(t54);  // RGB incoming flight and scalar seed at the enclosing level.
SamplerState LinearClamp : register(s3);

RWTexture3D<uint> NewDeposits : register(u0);
RWTexture3D<float4> NewMedium : register(u1);
RWTexture3D<float4> NewSource : register(u2);
RWTexture3D<float4> NewFlight : register(u3);
RWTexture3D<float4> NewParent : register(u4);
RWTexture3D<float4> Solved : register(u5);
RWTexture3D<float4> NewDetailMoments : register(u6);  // Root mirror during level-zero publication.
#ifdef CLOUD_SKY_UNIT_RESPONSE
cbuffer SkyUnitParameters : register(b7) { uint SkyUnitIndex; };
#endif

static const float FixedPower = 1048576.0;
static const float TransportHorizontalSpread = 0.25;
static const uint TransportNonHorizRays[10] = { 0u, 1u, 3u, 4u, 6u, 7u, 9u, 10u, 12u, 13u };
static const uint TransportHorizRays[4] = { 2u, 5u, 8u, 11u };

// ============================================================================
// Shared Grid, Radiative Transport, and Scattering Primitives
// ============================================================================

float4 LevelGrid(uint i) { return Grid.Load(int3(i, 0, 0)); }

float4 WaterCell(int3 p, uint level)
{
	return Water.Load(int4(p + int3(level * 2u * TransportDims.x, 0, 0), 0));
}

float MeanTransmission(float tau, float transmission)
{
	return tau < 0.006 ? 1.0 - tau * (0.5 - tau / 6.0) : (1.0 - transmission) / tau;
}

// Sample the enclosing parent level at fine cell coordinate p. stepScale is 1 for
// solar and 2 for sky, so both map identically onto LevelGrid.
float4 SampleParent(float3 p, uint ray, uint3 dims, float stepScale)
{
	const float4 child = LevelGrid(TransportLevel), parent = LevelGrid(max(1u, TransportLevel) - 1u);
	const float3 size = float3(dims);
	float3 uv = (child.xyz - parent.xyz + p * (stepScale * child.w)) / (size * (stepScale * parent.w));
	uv = clamp(uv, 0.5 / size, 1.0 - 0.5 / size);
	uv.z = (uv.z + ray) / TransportDirections;
	return Parent.SampleLevel(LinearClamp, uv, 0);
}

float4 LoadFlightCell(int3 p, uint ray, float scale, float chord, uint zStride)
{
	return float4(Medium.Load(int4(p, 0)).x * chord,
		Previous.Load(int4(p + int3(0, 0, int(ray * zStride)), 0)).rgb * scale);
}

struct AngularFlight
{
	float4 r[4];
	float4 g[4];
	float4 b[4];
};

float3 FlightDirection(AngularFlight f, uint i)
{
	return float3(f.r[i / 4][i % 4], f.g[i / 4][i % 4], f.b[i / 4][i % 4]);
}

struct SolarAtlasCell
{
	float4 strips[4];
};

struct SkyAtlasCell
{
	float4 upper, lower;
};

SolarAtlasCell PackSolarCell(AngularFlight incoming)
{
	SolarAtlasCell result;
	float2 meanRB = 0.0;
	[unroll] for (uint j = 0; j < 4; ++j)
	{
		result.strips[j] = incoming.r[j] * TransportLumaWeights.r +
		                   incoming.g[j] * TransportLumaWeights.g + incoming.b[j] * TransportLumaWeights.b;
		const float4 w = float4(TransportMaterial[4 * j].w, TransportMaterial[4 * j + 1].w,
			j < 3u ? TransportMaterial[min(4 * j + 2, 13u)].w : 0.0,
			j < 3u ? TransportMaterial[min(4 * j + 3, 13u)].w : 0.0);
		meanRB += float2(dot(w, incoming.r[j]), dot(w, incoming.b[j]));
	}
	result.strips[3].zw = meanRB;
	return result;
}

SkyAtlasCell PackSkyCell(AngularFlight incoming)
{
	float3 upperRgb = 0.0, lowerRgb = 0.0;
	float upperW = 0.0, lowerW = 0.0;
	float2 fluxXY = 0.0;
	float meanLuma = 0.0;
	[unroll] for (uint j = 0; j < TransportDirections; ++j)
	{
		const float3 incidence = FlightDirection(incoming, j);
		const float w = TransportMaterial[j].w;
		const int3 ax = TransportAxis[j];
		if (ax.z > 0) {
			upperRgb += w * incidence;
			upperW += w;
		} else if (ax.z < 0) {
			lowerRgb += w * incidence;
			lowerW += w;
		} else {
			upperRgb += (0.5 * w) * incidence;
			lowerRgb += (0.5 * w) * incidence;
			upperW += 0.5 * w;
			lowerW += 0.5 * w;
		}
		const float luma = dot(incidence, TransportLumaWeights);
		fluxXY += (w * luma) * normalize(float3(ax)).xy;
		meanLuma += w * luma;
	}
	const float2 flux = clamp(fluxXY / max(meanLuma, 1e-8), -0.95, 0.95);
	SkyAtlasCell result;
	result.upper = float4(upperRgb / max(upperW, 1e-8), flux.x);
	result.lower = float4(lowerRgb / max(lowerW, 1e-8), flux.y);
	return result;
}

AngularFlight ReadAngularFlight(uint3 p, uint zStride)
{
	AngularFlight incoming = (AngularFlight)0;
	[unroll] for (uint i = 0; i < TransportDirections; ++i)
	{
		const float3 value = Flight.Load(int4(p + uint3(0, 0, i * zStride), 0)).rgb;
		incoming.r[i / 4][i % 4] = value.r;
		incoming.g[i / 4][i % 4] = value.g;
		incoming.b[i / 4][i % 4] = value.b;
	}
	return incoming;
}

float3 ScatterRow(uint ray, AngularFlight incoming)
{
	float3 scattered = 0.0;
	[unroll] for (uint j = 0; j < 4; ++j)
	{
		const float4 weights = TransportScatter[4 * ray + j];
		scattered += float3(dot(weights, incoming.r[j]), dot(weights, incoming.g[j]), dot(weights, incoming.b[j]));
	}
	return scattered;
}

// World-anchored two-segment lattice state: in refined levels, far radiance is refreshed
// from the parent on planes fixed to the wind-relative lattice so moving the brick does
// not shift nearby scattering origins.
struct TransportLattice
{
	int period;
	int phase;
	float3 priorDifference;
};

TransportLattice InitTransportLattice(int3 p, int3 dir, uint axis, float stepScale)
{
	TransportLattice lat;
	const float4 grid = LevelGrid(TransportLevel);
	const float cellStep = stepScale * grid.w;
	const float parentStep = stepScale * LevelGrid(max(TransportLevel, 1u) - 1u).w;
	lat.period = max(1, 2 * int(round(parentStep / cellStep)));
	const float3 wind = float3(Grid.Load(int3(5, 0, 0)).xy * GAME_UNIT_TO_M, 0.0);
	const int worldCell = int(round((grid[axis] - wind[axis]) / cellStep)) + p[axis];
	const int faceIndex = -(worldCell + int(dir[axis] > 0)) * dir[axis];
	lat.phase = (faceIndex % lat.period + lat.period) % lat.period;
	lat.priorDifference = 0.0;
	return lat;
}

float3 StepTransportLattice(inout TransportLattice lat, int3 p, int3 dir, uint ray, uint3 dims, float stepScale, float through, inout float3 incoming)
{
	float3 incident = incoming;
	if (TransportLevel > 0u) {
		if (lat.phase == 0) {
			const float3 far = SampleParent(float3(p) + 0.5 + 0.5 * dir, ray, dims, stepScale).rgb;
			lat.priorDifference = incoming - far;
			incoming = far;
		}
		// Both segments receive the same local emission; only their boundary
		// difference propagates, attenuated by the intervening water.
		incident = incoming + (1.0 - (lat.phase + 0.5) / lat.period) * lat.priorDifference;
		lat.priorDifference *= through;
		if (++lat.phase == lat.period)
			lat.phase = 0;
	}
	return incident;
}

// Piecewise-quadratic nonnegative cell transport preserving exact optical mean.
void IntegrateTransportCell(float4 last, float4 current, float4 next, float t, float through, float mean,
	float3 incident, inout float3 incoming, out float3 meanFlight)
{
	const float3 source = current.yzw;
	const float3 left = last.x > 0 ? (t * last.yzw + last.x * source) / max(t + last.x, 1e-20) : source;
	const float3 right = next.x > 0 ? (t * next.yzw + next.x * source) / max(t + next.x, 1e-20) : source;
	const float3 limited = min(1.0, source / max(left + right - 2.0 * source, 1e-20));
	const float linearMoment = t < 0.08 ? t * t * (1.0 - t * (0.5 - 0.15 * t)) / 12.0 : 0.5 * (1.0 + through) - mean;
	const float quadratic = t < 0.3 ? -t * t * t * (1.0 - t * (0.5 - t / 7.0)) / 360.0 : (mean - through) * (1.0 - 2.0 / max(t, 1e-12)) + through - (1.0 - through) / 6.0;
	const float3 correction = limited * (linearMoment * (right - left) + quadratic * (6.0 * source - 3.0 * (left + right)));
	meanFlight = max(0.0, lerp(source, incident, mean) - correction / max(t, 1e-15));
	incoming = max(0.0, lerp(source, incoming, through) + correction);
}

bool DecodeNonHorizEntry(uint2 tid, uint3 dims, out uint ray, out int3 dir, out int3 p)
{
	const uint f0 = dims.y * dims.z;
	const uint f1 = dims.x * dims.z;
	const uint f2 = dims.x * dims.y;
	ray = 0u;
	dir = 0;
	p = 0;
	if (tid.x >= f0 + f1 + f2 || tid.y >= 10u)
		return false;
	ray = TransportNonHorizRays[tid.y];
	dir = TransportAxis[ray];
	const int3 entry = int3(dir > 0) * (int3(dims) - 1);
	uint face;
	if (tid.x < f0) {
		face = 0u;
		p = int3(entry.x, int(tid.x % dims.y), int(tid.x / dims.y));
	} else if (tid.x < f0 + f1) {
		face = 1u;
		const uint k = tid.x - f0;
		p = int3(int(k % dims.x), entry.y, int(k / dims.x));
	} else {
		face = 2u;
		const uint k = tid.x - f0 - f1;
		p = int3(int(k % dims.x), int(k / dims.x), entry.z);
	}
	return !(dir[face] == 0 || (face > 0 && dir.x && p.x == entry.x) || (face > 1 && dir.y && p.y == entry.y));
}

void SweepNonHoriz(uint2 tid, uint3 dims, float stepScale, bool useSkyBoundary)
{
	uint ray;
	int3 dir, p;
	if (!DecodeNonHorizEntry(tid, dims, ray, dir, p))
		return;
	// Remove self-scatter along the swept ray from the extinction chord.
	const float a = TransportMaterial[ray].z;
	const float escape = 1.0 - a * TransportMaterial[ray].x;
	const float scale = a / escape, chord = escape * length(float3(dir));
	float3 incoming = TransportLevel ? SampleParent(float3(p) + 0.5 + 0.5 * dir, ray, dims, stepScale).rgb : (useSkyBoundary ? SkyBoundary.Load(int3(ray, p.z, 0)).rgb : 0.0);
	const uint axis = dir.x != 0 ? 0u : (dir.y != 0 ? 1u : 2u);
	TransportLattice lat = InitTransportLattice(p, dir, axis, stepScale);
	precise float4 current = LoadFlightCell(p, ray, scale, chord, dims.z);
	precise float4 last = float4(0.0, current.yzw);
	[loop] while (all(uint3(p) < dims))
	{
		const int3 nextCell = p - dir;
		const float4 next = all(uint3(nextCell) < dims) ? LoadFlightCell(nextCell, ray, scale, chord, dims.z) : float4(0.0, current.yzw);
		const float t = current.x, through = exp(-t), mean = MeanTransmission(t, through);
		const float3 incident = StepTransportLattice(lat, p, dir, ray, dims, stepScale, through, incoming);
		float3 meanFlight;
		IntegrateTransportCell(last, current, next, t, through, mean, incident, incoming, meanFlight);
		NewFlight[p + int3(0, 0, ray * int(dims.z))] = float4(meanFlight, 0.0);
		p = nextCell;
		last = current;
		current = next;
	}
}

// Rebalance the isotropic part of the cell residual before advancing all 14 ordinates
// with Aitken relaxation across alternating iterations.
void SolveScatterCell(uint3 p, uint3 dims, float tau0, float3 directBeam)
{
	const AngularFlight incoming = ReadAngularFlight(p, dims.z);
	float3 residual[TransportDirections], meanResidual = 0.0;
	float diagonal = 0.0;
	[unroll] for (uint j = 0; j < TransportDirections; ++j)
	{
		const float4 m = TransportMaterial[j];
		const int4 at = int4(p + uint3(0, 0, j * dims.z), 0);
		residual[j] = directBeam * m.y + ScatterRow(j, incoming) - Previous.Load(at).rgb;
		const float weight = m.w;
		meanResidual += weight * residual[j];
		const float escape = 1.0 - m.z * m.x;
		const float t = tau0 * escape * length(float3(TransportAxis[j]));
		diagonal += weight * m.z * (1.0 - m.x) / escape * (1.0 - MeanTransmission(t, exp(-t)));
	}
	const float3 common = meanResidual * (diagonal / max(1.0 - diagonal, 1e-6));
	float2 product = 0;
	float luminanceResidual[TransportDirections];
	[unroll] for (uint ray = 0; ray < TransportDirections; ++ray)
	{
		const float4 prior = Previous.Load(int4(p + uint3(0, 0, ray * dims.z), 0));
		residual[ray] = max(-prior.rgb, residual[ray] + common);
		luminanceResidual[ray] = dot(residual[ray], TransportLumaWeights);
		const float change = luminanceResidual[ray] - prior.a;
		product += TransportMaterial[ray].w * change * float2(-prior.a, change);
	}
	const float relaxation = TransportExtrapolate && product.y > 1e-16 ? clamp(product.x / product.y, 1.0, 4.0) : 1.0;
	[unroll] for (uint outgoing = 0; outgoing < TransportDirections; ++outgoing)
	{
		const uint3 at = p + uint3(0, 0, outgoing * dims.z);
		const float3 prior = Previous.Load(int4(at, 0)).rgb;
		NewSource[at] = float4(max(0.0, prior + relaxation * residual[outgoing]), luminanceResidual[outgoing]);
	}
}

// ============================================================================
// Solar Beam Injection and Solar Transport Passes (84x84x32)
// ============================================================================

struct TransportWalker
{
	int3 cell, advance;
	float3 next, stride;
	float distance;
};

TransportWalker StartWalk(float3 origin, float3 dir)
{
	TransportWalker w;
	w.cell = clamp(int3(floor(origin)), 0, int3(2u * TransportDims) - 1);
	w.advance = int3(sign(dir));
	w.stride = rcp(max(abs(dir), 1e-20));
	w.next = max(0.0, (float3(w.cell) + float3(dir > 0.0) - origin) * sign(dir)) * w.stride;
	w.next = float3(dir.x == 0 ? 1e30 : w.next.x, dir.y == 0 ? 1e30 : w.next.y, dir.z == 0 ? 1e30 : w.next.z);
	w.distance = 0;
	return w;
}

void Advance(inout TransportWalker w, float end)
{
	const bool3 face = w.next <= end;
	w.next += float3(face) * w.stride;
	w.cell += int3(face) * w.advance;
	w.distance = end;
}

// Integrate the enclosing levels beyond this brick's sunward face.
float ParentDepth(float3 world, float3 sun)
{
	float depth = 0;
	const uint3 subDims = 2u * TransportDims;
	[loop] for (int i = int(TransportLevel) - 1; i >= 0 && depth < 20.0; --i)
	{
		const float4 grid = LevelGrid(i);
		const float width = 0.5 * grid.w;
		const float3 origin = (world - grid.xyz) / width;
		TransportWalker w = StartWalk(origin, sun);
		[loop] while (all(uint3(w.cell) < subDims) && depth < 20.0)
		{
			const float end = min(w.next.x, min(w.next.y, w.next.z));
			depth += (end - w.distance) * WaterCell(w.cell, i).x * TransportSunScale;
			Advance(w, end);
		}
		world += sun * (w.distance * width);
	}
	return depth;
}

// Trace parallel solar beams on a world-anchored lattice. Moving a grid
// moves cells across the same beams instead of shifting the beam pattern.
[numthreads(8, 8, 1)] void Inject(uint2 tid : SV_DispatchThreadID) {
	const float3 sun = TransportEmitter.xyz;
	const float3 mag = abs(sun);
	const uint axis = mag.x >= mag.y && mag.x >= mag.z ? 0 : (mag.y >= mag.z ? 1 : 2);
	const uint u = (axis + 1) % 3, v = (axis + 2) % 3;
	const float2 slope = float2(sun[u], sun[v]) / sun[axis];
	const float4 grid = LevelGrid(TransportLevel);
	const float width = 0.5 * grid.w;
	const float3 origin = grid.xyz / width;
	const float2 phase = float2(origin[u], origin[v]) - slope * origin[axis];
	const float3 n = 2.0 * float3(TransportDims);
	const float2 low = min(0.0, -n[axis] * slope);
	const float2 high = float2(n[u], n[v]) + max(0.0, -n[axis] * slope);
	const float2 uv = (floor((phase + low) * 2.0) + tid + 0.5) * 0.5 - phase;
	if (any(uv < low) || any(uv >= high))
		return;
	const float3 q = axis == 0 ? float3(0, uv) : (axis == 1 ? float3(uv.y, 0, uv.x) : float3(uv, 0));
	float near = -1e25, far = 1e25;
	[unroll] for (uint a = 0; a < 3; ++a)
	{
		if (abs(sun[a]) < 1e-7) {
			if (q[a] < 0 || q[a] >= n[a])
				return;
		} else {
			const float2 t = (float2(0, n[a]) - q[a]) / sun[a];
			near = max(near, min(t.x, t.y));
			far = min(far, max(t.x, t.y));
		}
	}
	if (far <= near)
		return;
	const float3 entry = clamp(q + sun * far, 0.0, n);
	float transmission = exp(-ParentDepth(grid.xyz + entry * width, sun));
	const float area = mag[axis] / 16.0;
	const uint3 subDims = 2u * TransportDims;
	TransportWalker w = StartWalk(entry, -sun);
	[loop] while (all(uint3(w.cell) < subDims) && transmission > 1e-8)
	{
		const float end = min(w.next.x, min(w.next.y, w.next.z));
		const float4 water = WaterCell(w.cell, TransportLevel);
		const float distanceDepth = (end - w.distance) * water.x;
		const float tau = distanceDepth * TransportSunScale;
		const float through = exp(-tau);
		const float absorbed = tau < 0.01 ? distanceDepth * (1.0 - 0.5 * tau) : (1.0 - through) / TransportSunScale;
		const uint3 power = uint3(round((FixedPower * area * transmission * absorbed) * water.yzw));
		const uint3 cell = uint3(w.cell) >> 1u;
		[unroll] for (uint channel = 0u; channel < 3u; ++channel)
		{
			if (power[channel])
				InterlockedAdd(NewDeposits[cell + uint3(channel * TransportDims.x, 0, 0)], power[channel]);
		}
		transmission *= through;
		Advance(w, end);
	}
}

	[numthreads(4, 4, 4)] void Material(uint3 p : SV_DispatchThreadID)
{
	if (any(p >= TransportDims))
		return;
	float tau = 0.0;
	[unroll] for (uint i = 0; i < 8; ++i)
		tau += 0.25 * WaterCell(2u * p + uint3(i & 1u, (i >> 1u) & 1u, i >> 2u), TransportLevel).x;
	const float3 beam = float3(
		Deposits.Load(int4(p, 0)),
		Deposits.Load(int4(p + uint3(TransportDims.x, 0, 0), 0)),
		Deposits.Load(int4(p + uint3(2u * TransportDims.x, 0, 0), 0)));
	NewMedium[p] = float4(tau, beam / (FixedPower * max(tau, 1e-12)));
}

[numthreads(4, 4, 4)] void Seed(uint3 p : SV_DispatchThreadID) {
	if (any(p >= TransportDims))
		return;
	const float3 beam = Medium.Load(int4(p, 0)).yzw;
	[unroll] for (uint i = 0; i < TransportDirections; ++i)
	{
		float3 value = beam * TransportMaterial[i].y;
		if (TransportLevel != 0u) {
			const float4 parent = SampleParent(float3(p) + 0.5, i, TransportDims, 1.0);
			const float luminance = dot(parent.rgb, TransportLumaWeights);
			// Seed with the parent flight's color at the existing source luminance.
			value = luminance > 0.0 ? parent.rgb * (parent.a / luminance) : parent.a;
		}
		NewSource[p + uint3(0, 0, i * TransportDims.z)] = float4(value, 0.0);
	}
}

	// Diagonal and vertical ordinates sweep straight lines from entry faces without shared memory.
	[numthreads(64, 1, 1)] void Sweep(uint2 tid : SV_DispatchThreadID)
{
	SweepNonHoriz(tid, TransportDims, 1.0, false);
}

groupshared float3 sweepHorizPing[2][TransportHeight];

// Horizontal ordinates (dir.z == 0): one group sweeps an entire vertical column
// in lockstep and applies conservative free-space vertical spreading (proportional to
// cell transmission) to represent the finite elevation aperture of the horizontal bin.
[numthreads(TransportHeight, 1, 1)] void SweepHorizontal(uint2 gid : SV_GroupID, uint gtid : SV_GroupIndex) {
	const uint3 dims = TransportDims;
	if (gid.y >= 4u)
		return;
	const uint ray = TransportHorizRays[gid.y];
	const int3 dir = TransportAxis[ray];
	const bool xAxis = dir.x != 0;
	const uint cols = xAxis ? dims.y : dims.x;
	if (gid.x >= cols)
		return;
	const uint steps = xAxis ? dims.x : dims.y;
	const int3 entry = int3(dir > 0) * (int3(dims) - 1);
	int3 p = xAxis ? int3(entry.x, int(gid.x), int(gtid)) : int3(int(gid.x), entry.y, int(gtid));
	const float a = TransportMaterial[ray].z;
	const float escape = 1.0 - a * TransportMaterial[ray].x;
	const float scale = a / escape, chord = escape;
	float3 incoming = TransportLevel ? SampleParent(float3(p) + 0.5 + 0.5 * dir, ray, dims, 1.0).rgb : 0.0;
	TransportLattice lat = InitTransportLattice(p, dir, xAxis ? 0u : 1u, 1.0);
	precise float4 current = LoadFlightCell(p, ray, scale, chord, dims.z);
	precise float4 last = float4(0.0, current.yzw);
	[loop] for (uint s = 0u; s < steps; ++s)
	{
		const int3 nextCell = p - dir;
		const float4 next = (s + 1u < steps) ? LoadFlightCell(nextCell, ray, scale, chord, dims.z) : float4(0.0, current.yzw);
		const float t = current.x, through = exp(-t), mean = MeanTransmission(t, through);
		const float3 incident = StepTransportLattice(lat, p, dir, ray, dims, 1.0, through, incoming);
		float3 meanFlight;
		IntegrateTransportCell(last, current, next, t, through, mean, incident, incoming, meanFlight);
		NewFlight[p + int3(0, 0, ray * int(dims.z))] = float4(meanFlight, 0.0);

		const uint buf = s & 1u;
		sweepHorizPing[buf][gtid] = incoming;
		GroupMemoryBarrierWithGroupSync();
		const float3 below = gtid > 0u ? sweepHorizPing[buf][gtid - 1u] : (TransportLevel > 0u ? SampleParent(float3(p) + float3(0.5, 0.5, -0.5), ray, dims, 1.0).rgb : 0.0);
		const float3 above = gtid + 1u < dims.z ? sweepHorizPing[buf][gtid + 1u] : (TransportLevel > 0u ? SampleParent(float3(p) + float3(0.5, 0.5, 1.5), ray, dims, 1.0).rgb : 0.0);
		const float c = TransportHorizontalSpread * through;
		incoming = (1.0 - 2.0 * c) * incoming + c * (below + above);

		p = nextCell;
		last = current;
		current = next;
	}
}

	[numthreads(4, 4, 4)] void Scatter(uint3 p : SV_DispatchThreadID)
{
	if (any(p >= TransportDims))
		return;
	const float4 medium = Medium.Load(int4(p, 0));
	SolveScatterCell(p, TransportDims, medium.x, medium.yzw);
}

// Keep both channels on the same coarse lattice, with two coarse cells per
// root cell at the broad refinements. The last brick keeps three vertical blocks.
uint DetailBlockSize(bool sky)
{
	return sky ? (1u << (min(TransportLevel, 3u) - 1u)) : (1u << min(TransportLevel, 3u));
}

float3 RootUV(float3 p, uint3 dims)
{
	const float4 child = LevelGrid(TransportLevel);
	const float4 root = LevelGrid(0);
	const float stepScale = float(TransportDims.x / dims.x);
	const float3 size = float3(dims);
	return clamp((child.xyz - root.xyz + p * (stepScale * child.w)) / (size * (stepScale * root.w)),
		0.5 / size, 1.0 - 0.5 / size);
}

float3 StripUV(float3 uv, uint strip, uint stripCount)
{
	return float3((uv.x + strip) / stripCount, uv.yz);
}

float DetailWeight(float tau, uint3 p, uint3 dims, float3 eyeInCells, float cellWidth)
{
	// Weight the cloud that can contribute to the view. Dense interiors
	// otherwise dominate this average while being hidden by the near surface.
	const float3 center = float3(p) + 0.5;
	const float3 toEye = eyeInCells - center;
	const float escapeStepMeters = 112.0;
	const float step = escapeStepMeters / cellWidth;
	const float3 offset = (step * rsqrt(max(dot(toEye, toEye), 1e-8))) * toEye;
	float depth = 0.0;
	[unroll] for (uint i = 0; i < 4; ++i)
		depth += Medium.SampleLevel(LinearClamp, (center + (i + 0.5) * offset) / float3(dims), 0).x;
	const float escape = rcp(1.0 + step * depth);
	return tau * (0.02 + 0.98 * escape * escape);
}

groupshared float4 detailPositions[64];
groupshared float4 detailRadiance[4][64];

void GatherDetail(uint3 group, uint lane, bool sky)
{
	const uint3 dims = sky ? TransportSkyDims : TransportDims;
	const uint strips = sky ? 2u : 4u;
	const uint block = DetailBlockSize(sky);
	const uint volume = block * block * block;
	// Share each group across several coarse cells when a block has fewer than 64 voxels.
	const uint lanes = min(volume, 64u);
	const uint offset = lane % lanes;
	const uint3 coarse = uint3(group.x * (64u / lanes) + lane / lanes, group.yz);
	const bool valid = all(coarse < dims / block);
	const float4 child = LevelGrid(TransportLevel);
	const float cellWidth = child.w * (sky ? 2.0 : 1.0);
	const float3 eye = (LevelGrid(6).xyz - child.xyz) / cellWidth;
	float4 position = 0.0;
	SolarAtlasCell power = (SolarAtlasCell)0;
	if (valid) {
		[loop] for (uint i = offset; i < volume; i += lanes)
		{
			const uint3 p = coarse * block + uint3(i % block, (i / block) % block, i / (block * block));
			const float tau = Medium.Load(int4(p, 0)).x;
			[branch] if (tau > 0.0)
			{
				const float w = DetailWeight(tau, p, dims, eye, cellWidth);
				position += w * float4(float3(p) + 0.5, 1.0);
				const AngularFlight incoming = ReadAngularFlight(p, dims.z);
				if (sky) {
					const SkyAtlasCell value = PackSkyCell(incoming);
					power.strips[0] += w * float4(value.upper.rgb, 0.0);
					power.strips[1] += w * float4(value.lower.rgb, 0.0);
				} else {
					const SolarAtlasCell value = PackSolarCell(incoming);
					[unroll] for (uint s = 0; s < strips; ++s)
						power.strips[s] += w * value.strips[s];
				}
			}
		}
	}

	detailPositions[lane] = position;
	[unroll] for (uint s = 0; s < strips; ++s)
		detailRadiance[s][lane] = power.strips[s];
	GroupMemoryBarrierWithGroupSync();
	[loop] for (uint stride = lanes / 2u; stride > 0u; stride >>= 1u)
	{
		if (offset < stride) {
			detailPositions[lane] += detailPositions[lane + stride];
			[unroll] for (uint s = 0; s < strips; ++s)
				detailRadiance[s][lane] += detailRadiance[s][lane + stride];
		}
		GroupMemoryBarrierWithGroupSync();
	}
	if (valid && offset == 0u) {
		const float4 moment = detailPositions[lane];
		const float weight = moment.w / volume;
		const float3 rootUV = RootUV(moment.xyz / max(moment.w, 1e-12), dims);
		[unroll] for (uint s = 0; s < strips; ++s)
		{
			// The root is smooth at this scale. Sample it once at the optical centroid.
			const float4 root = RootField.SampleLevel(LinearClamp, StripUV(rootUV, s, strips), 0);
			NewDetailMoments[coarse + uint3(s * TransportSkyDims.x, 0, 0)] =
				detailRadiance[s][lane] / volume - weight * root;
		}
		NewDetailMoments[coarse + uint3(strips * TransportSkyDims.x, 0, 0)] = weight;
	}
}

[numthreads(64, 1, 1)] void GatherSolarDetail(uint3 g : SV_GroupID, uint lane : SV_GroupIndex) {
	GatherDetail(g, lane, false);
}

	[numthreads(64, 1, 1)] void GatherSkyDetail(uint3 g : SV_GroupID, uint lane : SV_GroupIndex)
{
	GatherDetail(g, lane, true);
}

float3 DetailUV(float3 p, uint3 coarseDims, uint strip)
{
	const float3 coord = clamp(p, 0.5, float3(coarseDims) - 0.5);
	return (coord + float3(strip * TransportSkyDims.x, 0, 0)) / (float3(5, 1, 1) * float3(TransportSkyDims));
}

void SmoothDetail(uint3 p, uint stripCount)
{
	// Both channels pool to the same physical spacing and use the same scratch texture.
	const uint3 dims = TransportDims / DetailBlockSize(false);
	const uint strip = p.x / dims.x;
	const uint3 at = uint3(p.x % dims.x, p.yz);
	if (strip >= stripCount || any(at >= dims))
		return;

	const float width = LevelGrid(TransportLevel).w * DetailBlockSize(false);
	const float adjacent = exp(-0.5 * (width / 140.0) * (width / 140.0));
	const float shift = 2.0 * adjacent / (1.0 + 2.0 * adjacent);
	float4 value = 0.0;
	[unroll] for (uint i = 0; i < 8; ++i)
	{
		const float3 signXYZ = 2.0 * float3(i & 1u, (i >> 1u) & 1u, i >> 2u) - 1.0;
		value += DetailMoments.SampleLevel(LinearClamp, DetailUV(float3(at) + 0.5 + shift * signXYZ, dims, strip), 0);
	}
	NewDetailMoments[at + uint3(strip * TransportSkyDims.x, 0, 0)] = value * 0.125;
}

[numthreads(4, 4, 4)] void SmoothSolarDetail(uint3 p : SV_DispatchThreadID) {
	SmoothDetail(p, 5u);
}

	[numthreads(4, 4, 4)] void SmoothSkyDetail(uint3 p : SV_DispatchThreadID)
{
	SmoothDetail(p, 3u);
}

float4 AnchorDetail(float4 fine, float4 root, float3 coarse, uint3 coarseDims, uint strip, float invWeight)
{
	const float4 mean = DetailMoments.SampleLevel(LinearClamp, DetailUV(coarse, coarseDims, strip), 0) * invWeight;
	// Keep the locally varying part of the correction around the root energy.
	const float4 anchored = max(0.1 * root, root + 0.75 * (fine - root - mean));
	return lerp(fine, anchored, TransportDetailStrength);
}

float SolarMeanLuminance(SolarAtlasCell cell)
{
	float luminance = 0.0;
	[unroll] for (uint j = 0; j < TransportDirections; ++j)
		luminance += TransportQuadWeights[j] * cell.strips[j / 4u][j % 4u];
	return luminance;
}

// Publish all 14 incoming flight luminances together with quadrature-weighted linear R and B
// across 4 RGBA16F strips so the view evaluates the continuous cap-averaged Draine phase
// per pixel without low-order angular compression and reconstructs the cell's RGB spectrum.
[numthreads(4, 4, 4)] void Publish(uint3 p : SV_DispatchThreadID) {
	if (any(p >= TransportDims))
		return;
	const AngularFlight incoming = ReadAngularFlight(p, TransportDims.z);
	SolarAtlasCell value = PackSolarCell(incoming);
	// Seed the next refinement with the physical solution before shaping the display atlas.
	[unroll] for (uint j = 0; j < TransportDirections; ++j)
	{
		const uint3 at = p + uint3(0, 0, j * TransportDims.z);
		const float3 incidence = FlightDirection(incoming, j);
		NewParent[at] = float4(incidence, dot(Previous.Load(int4(at, 0)).rgb, TransportLumaWeights));
	}
	[branch] if (TransportLevel > 0u && TransportDetailStrength > 0.0)
	{
		const uint block = DetailBlockSize(false);
		const float3 center = float3(p) + 0.5;
		const float3 rootUV = RootUV(center, TransportDims);
		const float3 coarse = center / block;
		const uint3 dims = TransportDims / block;
		const float invWeight = rcp(max(DetailMoments.SampleLevel(LinearClamp, DetailUV(coarse, dims, 4u), 0).x, 5e-5));
		const float fineLuminance = SolarMeanLuminance(value);
		const float2 fineRB = value.strips[3].zw;
		SolarAtlasCell root;
		[unroll] for (uint s = 0; s < 4; ++s)
		{
			root.strips[s] = RootField.SampleLevel(LinearClamp, StripUV(rootUV, s, 4u), 0);
			value.strips[s] = AnchorDetail(value.strips[s], root.strips[s], coarse, dims, s, invWeight);
		}
		// The view reconstructs G from mean luminance and the packed R and B.
		// Scale the original spectrum with the corrected mean. Independent
		// residuals and clamping would turn excess luminance into green light.
		const float anchoredLuminance = SolarMeanLuminance(value);
		if (fineLuminance > 0.0) {
			value.strips[3].zw = (fineRB / fineLuminance) * anchoredLuminance;
		} else {
			const float rootLuminance = SolarMeanLuminance(root);
			if (rootLuminance > 0.0) {
				value.strips[3].zw = (root.strips[3].zw / rootLuminance) * anchoredLuminance;
			} else {
				value = (SolarAtlasCell)0;
			}
		}
	}
	const uint3 base = uint3(p.x, p.y, p.z + TransportLevel * TransportDims.z);
	[unroll] for (uint s = 0; s < 4; ++s)
	{
		const uint3 at = base + uint3(s * TransportDims.x, 0, 0);
		Solved[at] = value.strips[s];
		if (TransportLevel == 0u && TransportDetailStrength > 0.0)
			NewDetailMoments[at] = value.strips[s];
	}
}

	// ============================================================================
	// Multi-Scale 14-Direction Sky Ambient Transport Passes
	// ============================================================================

	// Restrict 4x4x4 fine water subcells (width = 0.25 * skyCell) into one sky cell's reduced optical depth.
	[numthreads(4, 4, 4)] void SkyMaterial(uint3 p : SV_DispatchThreadID)
{
	if (any(p >= TransportSkyDims))
		return;
	float sum = 0.0;
	const int3 base = int3(4u * p);
	[loop] for (int dz = 0; dz < 4; ++dz)
		[unroll] for (int dy = 0; dy < 4; ++dy)
			[unroll] for (int dx = 0; dx < 4; ++dx)
				sum += WaterCell(base + int3(dx, dy, dz), TransportLevel).x;
	NewMedium[p] = float4(0.0625 * sum, 0.0, 0.0, 0.0);
}

[numthreads(4, 4, 4)] void SeedSky(uint3 p : SV_DispatchThreadID) {
	if (any(p >= TransportSkyDims))
		return;
	if (TransportLevel == 0u) {
		[unroll] for (uint j = 0; j < TransportDirections; ++j)
			NewSource[p + uint3(0, 0, j * TransportSkyDims.z)] = 0.0;
		return;
	}
	AngularFlight incoming = (AngularFlight)0;
	[unroll] for (uint i = 0; i < TransportDirections; ++i)
	{
		const float3 value = SampleParent(float3(p) + 0.5, i, TransportSkyDims, 2.0).rgb;
		incoming.r[i / 4][i % 4] = value.r;
		incoming.g[i / 4][i % 4] = value.g;
		incoming.b[i / 4][i % 4] = value.b;
	}
	[unroll] for (uint j = 0; j < TransportDirections; ++j)
		NewSource[p + uint3(0, 0, j * TransportSkyDims.z)] = float4(max(0.0, ScatterRow(j, incoming)), 0.0);
}

	[numthreads(64, 1, 1)] void SweepSky(uint2 tid : SV_DispatchThreadID)
{
	SweepNonHoriz(tid, TransportSkyDims, 2.0, true);
}

groupshared float3 skyHorizPing[2][2][TransportSkyHeight];

// Sweep two sky columns per group, with a separate neighbor exchange for each column.
[numthreads(TransportSkyHeight, 2, 1)] void SweepSkyHorizontal(uint2 gid : SV_GroupID, uint2 ltid : SV_GroupThreadID) {
	const uint3 dims = TransportSkyDims;
	const uint col = gid.x * 2u + ltid.y;
	const uint z = ltid.x;
	if (gid.y >= 4u)
		return;
	const uint ray = TransportHorizRays[gid.y];
	const int3 dir = TransportAxis[ray];
	const bool xAxis = dir.x != 0;
	const uint cols = xAxis ? dims.y : dims.x;
	const bool active = col < cols;
	const uint steps = xAxis ? dims.x : dims.y;
	const int3 entry = int3(dir > 0) * (int3(dims) - 1);
	int3 p = xAxis ? int3(entry.x, int(min(col, cols - 1u)), int(z)) : int3(int(min(col, cols - 1u)), entry.y, int(z));
	const float a = TransportMaterial[ray].z;
	const float escape = 1.0 - a * TransportMaterial[ray].x;
	const float scale = a / escape, chord = escape;
	float3 incoming = active ? (TransportLevel ? SampleParent(float3(p) + 0.5 + 0.5 * dir, ray, dims, 2.0).rgb : SkyBoundary.Load(int3(ray, p.z, 0)).rgb) : 0.0;
	const float3 rootBelow = SkyBoundary.Load(int3(6u, 0, 0)).rgb;
	const float3 rootAbove = SkyBoundary.Load(int3(7u, int(dims.z) - 1, 0)).rgb;
	TransportLattice lat = InitTransportLattice(p, dir, xAxis ? 0u : 1u, 2.0);
	precise float4 current = active ? LoadFlightCell(p, ray, scale, chord, dims.z) : 0.0;
	precise float4 last = float4(0.0, current.yzw);
	[loop] for (uint s = 0u; s < steps; ++s)
	{
		const int3 nextCell = p - dir;
		const float4 next = (active && s + 1u < steps) ? LoadFlightCell(nextCell, ray, scale, chord, dims.z) : float4(0.0, current.yzw);
		const float t = current.x, through = exp(-t), mean = MeanTransmission(t, through);
		const float3 incident = StepTransportLattice(lat, p, dir, ray, dims, 2.0, through, incoming);
		float3 meanFlight;
		IntegrateTransportCell(last, current, next, t, through, mean, incident, incoming, meanFlight);
		if (active)
			NewFlight[p + int3(0, 0, ray * int(dims.z))] = float4(meanFlight, 0.0);

		const uint buf = s & 1u;
		skyHorizPing[buf][ltid.y][z] = incoming;
		GroupMemoryBarrierWithGroupSync();
		const float3 below = z > 0u ? skyHorizPing[buf][ltid.y][z - 1u] : (TransportLevel > 0u ? SampleParent(float3(p) + float3(0.5, 0.5, -0.5), ray, dims, 2.0).rgb : rootBelow);
		const float3 above = z + 1u < dims.z ? skyHorizPing[buf][ltid.y][z + 1u] : (TransportLevel > 0u ? SampleParent(float3(p) + float3(0.5, 0.5, 1.5), ray, dims, 2.0).rgb : rootAbove);
		const float c = TransportHorizontalSpread * through;
		incoming = (1.0 - 2.0 * c) * incoming + c * (below + above);

		p = nextCell;
		last = current;
		current = next;
	}
}

	[numthreads(4, 4, 4)] void ScatterSky(uint3 p : SV_DispatchThreadID)
{
	if (any(p >= TransportSkyDims))
		return;
	SolveScatterCell(p, TransportSkyDims, Medium.Load(int4(p, 0)).x, 0.0);
}

// Pack the 14-direction sky field into 2 RGBA16F strips per level:
//   Strip 0: (UpperHemisphere.rgb, horizontal flux dipole gx)
//   Strip 1: (LowerHemisphere.rgb, horizontal flux dipole gy)
// Preserves blue-sky vs warm-ground color separation and horizontal anisotropy at 2 fetches.
[numthreads(4, 4, 4)] void PublishSky(uint3 p : SV_DispatchThreadID) {
	if (any(p >= TransportSkyDims))
		return;
	const AngularFlight incoming = ReadAngularFlight(p, TransportSkyDims.z);
	SkyAtlasCell value = PackSkyCell(incoming);
	[unroll] for (uint j = 0; j < TransportDirections; ++j)
	{
		const uint3 at = p + uint3(0, 0, j * TransportSkyDims.z);
		NewParent[at] = float4(FlightDirection(incoming, j), 0.0);
	}
#ifdef CLOUD_SKY_UNIT_RESPONSE
	float2 flux = 0.0;
	[unroll] for (uint k = 0; k < TransportDirections; ++k)
		flux += TransportQuadWeights[k] * FlightDirection(incoming, k).r * normalize(float3(TransportAxis[k])).xy;
	const uint3 basisCell = p + uint3(SkyUnitIndex * TransportSkyDims.x, 0, TransportLevel * TransportSkyDims.z);
	Solved[basisCell] = float4(value.upper.r, value.lower.r, flux);
#else
	[branch] if (TransportLevel > 0u && TransportDetailStrength > 0.0)
	{
		const uint block = DetailBlockSize(true);
		const uint3 dims = TransportSkyDims / block;
		const float3 center = float3(p) + 0.5;
		const float3 rootUV = RootUV(center, TransportSkyDims);
		const float3 coarse = center / block;
		const float invWeight = rcp(max(DetailMoments.SampleLevel(LinearClamp, DetailUV(coarse, dims, 2u), 0).x, 5e-5));
		const float4 rootUpper = RootField.SampleLevel(LinearClamp, StripUV(rootUV, 0u, 2u), 0);
		const float4 rootLower = RootField.SampleLevel(LinearClamp, StripUV(rootUV, 1u, 2u), 0);
		const float3 meanUpper = DetailMoments.SampleLevel(LinearClamp, DetailUV(coarse, dims, 0u), 0).rgb * invWeight;
		const float3 meanLower = DetailMoments.SampleLevel(LinearClamp, DetailUV(coarse, dims, 1u), 0).rgb * invWeight;
		const float4 upper = float4(max(0.1 * rootUpper.rgb, rootUpper.rgb + 0.75 * (value.upper.rgb - rootUpper.rgb - meanUpper)), rootUpper.a);
		const float4 lower = float4(max(0.1 * rootLower.rgb, rootLower.rgb + 0.75 * (value.lower.rgb - rootLower.rgb - meanLower)), rootLower.a);
		value.upper = lerp(value.upper, upper, TransportDetailStrength);
		value.lower = lerp(value.lower, lower, TransportDetailStrength);
	}
	const uint3 base = uint3(p.x, p.y, p.z + TransportLevel * TransportSkyDims.z);
	Solved[base] = value.upper;
	Solved[base + uint3(TransportSkyDims.x, 0, 0)] = value.lower;
	if (TransportLevel == 0u && TransportDetailStrength > 0.0) {
		NewDetailMoments[base] = value.upper;
		NewDetailMoments[base + uint3(TransportSkyDims.x, 0, 0)] = value.lower;
	}
#endif
}
