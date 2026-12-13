#include "PhysicalSky/CloudBody.hlsli"
#include "PhysicalSky/RegionalWeather.hlsli"

cbuffer CloudWeatherParameters : register(b1)
{
	float4 Weather;  // base coverage, base type, type variation, convection coverage
	float4 Shape;    // base edge, storm edge, core fraction, painted map weight
	uint4 Base;      // horizontal lattice dimensions, seed, stratocumulus pattern
	uint4 Storm;
	float Phase;
	float Weight;
	uint FieldFlags;
	float ShearSpeed;     // Upper minus lower wind speed magnitude (m/s).
	float4 Organization;  // upper flow, cellular organization, outflow reach
	float4 CoverageMix;   // system, clusters, fragments, secondary cover
	float UpdraftOrganization;
	float RegionalCoverageStrength;
	uint RegionalCells;
	uint GenerateStorm;
	float2 SpanMeters, PaintScale;
	float StormWidth, AnvilLength, TowerGrowth, CrownDiameter;
	float SecondaryDiameter;
	uint FinitePaint;
	float CoverageReduction;  // Zero in older layout buffers.
	float FragmentShear;
	float2 ColumnSpacing;              // World metres per weather cell or wave.
	float2 ColumnOrigin, PaintOrigin;  // Centres in wind-relative metres.
	float InversionHeightMeters, CellularOpening;
	float LiftedLayerDepthMeters;
	float2 LowWind;
	float RegionAlignment;
	RegionalWeather Region;
	float2 ProfileSpan, ProfileOrigin;
};

Texture2D<float4> PaintedMap : register(t0);
Texture2D<float4> PreviousMap : register(t1);
Texture2D<float> Systems : register(t2);
Texture2D<float> Clusters : register(t3);
Texture2D<float> Fragments : register(t4);
Texture2D<float> ConvectiveSystems : register(t5);
Texture2D<float4> StormParents : register(t6);
SamplerState WeatherSampler : register(s0);
RWTexture2D<float4> WeatherMap : register(u0);
RWTexture2D<float4> ParentOutput : register(u1);

static const uint HasPreviousWeather = 1u;
static const uint ColumnPainting = 2u;
static const uint GenerateColumns = 4u;
static const uint PaintedConvectiveDepth = 8u;
static const uint ColumnThermalNoise = 16u;
static const uint AlligatorDeckNoise = 32u;
static const float AlligatorDeckCells = 4.0;  // NDF base frequency.
static const float DeckNoiseCells = 8.0;      // Matches the generated deck textures in UpdateLayoutNoiseInputs.

Texture2D<float4> ColumnViewSource : register(t86);
SamplerState ColumnViewSampler : register(s3);
RWTexture2D<float4> FilteredColumnOutput : register(u7);

// At twice the column map's sampling rate, the knots alternate between the
// source centres and the gaps between them. Apply the cubic spline's second
// derivative correction (-B''/48) before the hardware reconstructs the result.
[numthreads(8, 8, 1)] void filterColumnWeather(uint2 pixel : SV_DispatchThreadID) {
	uint2 size;
	ColumnViewSource.GetDimensions(size.x, size.y);
	if (any(pixel >= 2u * size))
		return;
	const bool2 between = (pixel & 1u) == 0u;
	const float2 center = float2(pixel >> 1u) - float2(between) + 0.5;
	const float2 inverseSize = rcp(float2(size));
	const float2 first = 0.5 * inverseSize;
	CloudColumnFilter filter;
	filter.lowUV = clamp((center - (between ? 1.0 / 48.0 : 7.0 / 41.0)) * inverseSize, first, 1.0 - first);
	filter.highUV = clamp((center + (between ? 1.0 + 1.0 / 48.0 : 1.0)) * inverseSize, first, 1.0 - first);
	filter.highWeight = between ? 0.5 : 7.0 / 48.0;
	FilteredColumnOutput[pixel] = SampleCloudColumnMoments(ColumnViewSource, ColumnViewSampler, filter);
}

float WeatherLattice(uint2 cell, uint epoch, uint seed)
{
	uint hash = cell.x * 0x9e3779b9u ^ cell.y * 0x85ebca6bu ^ (epoch & 4095u) * 0xc2b2ae35u ^ seed;
	hash = (hash ^ (hash >> 16u)) * 0x7feb352du;
	hash = (hash ^ (hash >> 15u)) * 0x846ca68bu;
	return float(hash >> 8u) * (1.0 / 16777216.0);
}

float WeatherSlice(float2 uv, uint2 cells, uint epoch, uint seed)
{
	const float2 p = uv * cells;
	const uint2 lo = uint2(p);
	const uint2 hi = (lo + 1u) % cells;
	const float2 t = smoothstep(0.0, 1.0, frac(p));
	const float a = lerp(WeatherLattice(lo, epoch, seed), WeatherLattice(uint2(hi.x, lo.y), epoch, seed), t.x);
	const float b = lerp(WeatherLattice(uint2(lo.x, hi.y), epoch, seed), WeatherLattice(hi, epoch, seed), t.x);
	return lerp(a, b, t.y);
}

float WeatherField(float2 uv, uint2 cells, uint seed, float phase)
{
	const uint epoch = (uint)phase;
	const float t = smoothstep(0.0, 1.0, frac(phase));
	const float a = WeatherSlice(uv, cells, epoch, seed);
	const float b = WeatherSlice(uv, cells, epoch + 1u, seed);
	// Keep the field's contrast through the time transition.
	return saturate(0.5 + (lerp(a, b, t) - 0.5) * rsqrt((1.0 - t) * (1.0 - t) + t * t));
}

// Overlap tapered thermals so moving between neighbouring centres leaves
// a continuous slope in both coverage and cloud type.
float2 ThermalCentre(uint2 id, uint seed)
{
	return 0.13 + 0.74 * float2(WeatherLattice(id, 0, seed), WeatherLattice(id, 0, seed ^ 0x9e3779b9u));
}

float ThermalCoverage(float2 uv, uint2 cells, uint seed, float shallow, out float feederRadius)
{
	const float2 grid = frac(uv) * cells;
	const int2 cell = int2(grid);
	const float2 f = frac(grid);
	float clear = 1.0;
	feederRadius = 0.0;
	[unroll] for (int y = -1; y <= 1; ++y)
	{
		[unroll] for (int x = -1; x <= 1; ++x)
		{
			const int2 offset = int2(x, y);
			const uint2 id = uint2(cell + offset + int2(cells)) % cells;
			const float2 centre = ThermalCentre(id, seed);
			float2 delta = float2(offset) + centre - f;
			const float radius = lerp(0.62, 1.0, WeatherLattice(id, 0, seed ^ 0x90673u)) * lerp(1.0, 0.70, shallow);
			const float angle = 6.2831853 * WeatherLattice(id, 0u, seed ^ 0xf13d7u);
			const float2 axis = float2(cos(angle), sin(angle));
			// Shallow parcels collect along a local convergence line. Their
			// rising head occupies only part of the elongated moist footprint.
			if (shallow > 0.0) {
				const float2 normal = float2(-axis.y, axis.x);
				const float along = dot(delta, axis);
				const float across = dot(delta, normal);
				delta += shallow * (-0.16 * along * axis +
									   (0.92 * across + 0.20 * along * along / radius) * normal);
			}
			const float2 flank = delta - 0.48 * radius * axis;
			const float shoulder = lerp(0.29, 0.65, WeatherLattice(id, 0u, seed ^ 0xaf93du));
			const float a = saturate(1.0 - dot(delta, delta) / (radius * radius));
			const float b = saturate(1.0 - dot(flank, flank) / (shoulder * radius * radius));
			clear *= (1.0 - a * a) * (1.0 - 0.83 * b * b);
			if (shallow > 0.0)
				feederRadius = max(feederRadius, max(radius - length(delta), radius * sqrt(shoulder) - length(flank)));
		}
	}
	const float2 spacing = SpanMeters / float2(cells);
	feederRadius *= min(spacing.x, spacing.y) / (1.0 + 0.92 * shallow);
	return 1.0 - clear;
}

float ThermalCoverage(float2 uv, uint2 cells, uint seed)
{
	float unused;
	return ThermalCoverage(uv, cells, seed, 0.0, unused);
}

float2 WeatherWarp(Texture2D<float> source, float2 uv)
{
	return 0.09 * (float2(source.SampleLevel(WeatherSampler, uv + float2(0.31, 0.67), 0),
					   source.SampleLevel(WeatherSampler, uv + float2(0.73, 0.18), 0)) -
					  0.5);
}

float LocalDevelopment(float2 uv, uint2 cells, uint seed, float phase)
{
	return WeatherField(uv, cells, seed, phase) - WeatherSlice(uv, cells, 0u, seed);
}

float CoverageResponse(float field, float amount, float width)
{
	const float center = 0.64 + 0.44 * (0.55 - amount);
	return smoothstep(center - 0.5 * width, center + 0.5 * width, field);
}

float ColumnBand(float2 p, uint seed, uint epoch = 0u);
float ColumnMoisture(float2 p, uint seed, float phase);

// -----------------------------------------------------------------------------
// Isotropic world-space atmospheric noise primitives (zero grid alignment)
// -----------------------------------------------------------------------------
float2 WeatherHash2D(int2 cell, uint seed)
{
	const uint2 q = asuint(cell) * uint2(1597334677u, 3812015801u);
	uint h1 = (q.x ^ q.y ^ seed) * 0x27d4eb2du;
	h1 = (h1 ^ (h1 >> 15u)) * 0x85ebca6bu;
	uint h2 = (h1 ^ (q.x * 0x9e3779b9u) ^ (q.y * 0x7feb352du)) * 0xc2b2ae35u;
	h2 = h2 ^ (h2 >> 16u);
	return float2(h1 >> 8u, h2 >> 8u) * (1.0 / 16777216.0);
}

// Quintic 2D gradient noise with analytic derivative (returns value in [-1, 1], d/dx, d/dy).
// Lattice gradients rotate smoothly with phase at exact periodic harmonics of 4096.
float3 WeatherGrad2D(float2 p, uint seed, float phase)
{
	const int2 i = int2(floor(p));
	const float2 f = frac(p);
	const float2 u = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
	const float2 du = 30.0 * f * f * (f * (f - 2.0) + 1.0);
	const float phaseAngle = 6.2831853 * frac(phase * 0.0625);

	float2 g[4];
	float v[4];
	[unroll] for (uint k = 0u; k < 4u; ++k)
	{
		const int2 off = int2(k & 1u, k >> 1u);
		const float2 h = WeatherHash2D(i + off, seed);
		const float spin = h.y < 0.5 ? -1.0 : 1.0;
		const float a = 6.2831853 * h.x + spin * phaseAngle;
		g[k] = float2(cos(a), sin(a));
		v[k] = dot(g[k], f - float2(off));
	}

	const float k0 = v[0];
	const float k1 = v[1] - v[0];
	const float k2 = v[2] - v[0];
	const float k3 = v[0] - v[1] - v[2] + v[3];
	const float val = k0 + k1 * u.x + k2 * u.y + k3 * u.x * u.y;
	const float2 dG = g[0] + (g[1] - g[0]) * u.x + (g[2] - g[0]) * u.y + (g[0] - g[1] - g[2] + g[3]) * (u.x * u.y);
	const float2 grad = dG + du * float2(k1 + k3 * u.y, k2 + k3 * u.x);
	return float3(val, grad) * 1.41421356;
}

// Rotated multi-octave gradient fBm in [0, 1]. Persistence ~0.58-0.64 yields Hurst H~0.65 (fractal D~1.35).
float WeatherFbm2D(float2 p, uint seed, float phase, uint octaves, float persistence)
{
	float sum = 0.0;
	float amp = 1.0;
	float norm = 0.0;
	float2 q = p;
	[loop] for (uint o = 0u; o < octaves; ++o)
	{
		sum += amp * WeatherGrad2D(q, seed ^ (o * 0x9e3779b9u), phase * (1.0 + 0.5 * float(o))).x;
		norm += amp;
		amp *= persistence;
		q = float2(0.8 * q.x - 0.6 * q.y, 0.6 * q.x + 0.8 * q.y) * 2.03 + float2(17.3, -11.7);
	}
	return saturate(0.5 + 0.5 * (sum / max(norm, 1e-6)));
}

// Loop-free 2-octave rotated gradient fBm for fast FXC compilation inside chooseStormParent.
float WeatherFbm2Fast(float2 p, uint seed, float phase, float persistence)
{
	const float a = WeatherGrad2D(p, seed, phase).x;
	const float2 q = float2(0.8 * p.x - 0.6 * p.y, 0.6 * p.x + 0.8 * p.y) * 2.03 + float2(17.3, -11.7);
	const float b = WeatherGrad2D(q, seed ^ 0x9e3779b9u, phase * 1.5).x;
	return saturate(0.5 + 0.5 * ((a + persistence * b) / (1.0 + persistence)));
}

// Divergence-free 2D curl advection field normalized to unit-scale displacements.
float2 WeatherCurl2D(float2 p, uint seed, float phase)
{
	const float3 a = WeatherGrad2D(p, seed, phase);
	const float2 p2 = float2(0.8 * p.x - 0.6 * p.y, 0.6 * p.x + 0.8 * p.y) * 2.07 + float2(7.1, 13.4);
	const float3 b = WeatherGrad2D(p2, seed ^ 0x51a7c3u, phase * 1.5);
	const float2 gradB = float2(0.8 * b.y + 0.6 * b.z, -0.6 * b.y + 0.8 * b.z);
	const float2 totalGrad = a.yz + 0.38 * gradB;
	return float2(totalGrad.y, -totalGrad.x) * 0.26;
}

// Exact Euclidean Voronoi border metric (Inigo Quilez bisector distance).
// Returns (edgeDist, f1Dist, cellHash, tripleJunction) for cellular convection.
float4 WeatherVoronoi2D(float2 p, uint seed, float phase)
{
	const int2 n = int2(floor(p));
	const float2 f = frac(p);
	const float orbit = 6.2831853 * frac(phase * 0.015625);

	int2 bestOff = int2(0, 0);
	float2 bestR = 0.0;
	float bestD2 = 8.0;
	float bestHash = 0.5;
	[unroll] for (int j = -1; j <= 1; ++j)
	{
		[unroll] for (int i = -1; i <= 1; ++i)
		{
			const int2 off = int2(i, j);
			const float2 h = WeatherHash2D(n + off, seed);
			const float2 jitter = 0.16 + 0.68 * (0.5 + 0.5 * sin(6.2831853 * h + orbit * float2(1.0, -1.0)));
			const float2 r = float2(off) + jitter - f;
			const float d2 = dot(r, r);
			if (d2 < bestD2) {
				bestD2 = d2;
				bestR = r;
				bestOff = off;
				bestHash = h.x;
			}
		}
	}

	float dEdge = 8.0;
	float dEdge2 = 8.0;
	[unroll] for (int jj = -1; jj <= 1; ++jj)
	{
		[unroll] for (int ii = -1; ii <= 1; ++ii)
		{
			const int2 off = int2(ii, jj);
			if (all(off == bestOff))
				continue;
			const float2 h = WeatherHash2D(n + off, seed);
			const float2 jitter = 0.16 + 0.68 * (0.5 + 0.5 * sin(6.2831853 * h + orbit * float2(1.0, -1.0)));
			const float2 r = float2(off) + jitter - f;
			const float2 diff = r - bestR;
			const float len = length(diff);
			if (len > 1e-4) {
				const float d = dot(0.5 * (bestR + r), diff / len);
				if (d < dEdge) {
					dEdge2 = dEdge;
					dEdge = d;
				} else if (d < dEdge2) {
					dEdge2 = d;
				}
			}
		}
	}
	const float triple = saturate(1.0 - dEdge2 / 0.28);
	return float4(max(dEdge, 0.0), sqrt(max(bestD2, 0.0)), bestHash, triple);
}

// Sample an elongated random field in a periodic oblique lattice.
// Adjacent differences across the ridges remove the broad background.
float StratocumulusBand(float2 uv, float2 cells, float angle, float aspect, uint seed)
{
	const float2 normal = float2(cos(angle), sin(angle));
	const float2 frequency = max(cells * 2.65, 3.0);
	const int2 across = int2(round(normal * frequency));
	const int2 along = int2(round(float2(-normal.y, normal.x) * max(frequency * aspect, 2.0)));
	const int period = across.x * along.y - across.y * along.x;
	const float2 p = float2(dot(frac(uv), across), dot(frac(uv), along));
	// The adjugate maps a shift by one full UV tile to multiples of the determinant.
	const int2 cell = int2(floor(p));
	const int2 stepX = int2(along.y, -along.x);
	const int2 stepY = int2(-across.y, across.x);
	// The positive offset keeps neighbouring keys nonnegative before unsigned modulo.
	const int2 key = cell.x * stepX + cell.y * stepY + 4 * period;
	const float2 t = smoothstep(0.0, 1.0, frac(p));
	float2 slope;
	[unroll] for (uint row = 0u; row < 2u; ++row)
	{
		const int2 id = key + int(row) * stepY;
		const float a = WeatherLattice(uint2(id - stepX) % uint(period), 0u, seed);
		const float b = WeatherLattice(uint2(id) % uint(period), 0u, seed);
		const float c = WeatherLattice(uint2(id + stepX) % uint(period), 0u, seed);
		slope[row] = lerp(b - a, c - b, t.x);
	}
	// Attenuate lattice intervals approaching one texel on either output axis.
	uint2 size;
	WeatherMap.GetDimensions(size.x, size.y);
	const float2 rate = (abs(across) + abs(along)) / float2(size);
	return 2.4 * (1.0 - smoothstep(0.52, 1.0, max(rate.x, rate.y))) * lerp(slope.x, slope.y, t.y);
}

float ApplyWeatherTypeSpread(float growth)
{
	const float clamped = clamp(growth, -1.0, 1.0);
	const float typeFloor = lerp(min(0.0, floor(Weather.y)), -smoothstep(0.0, max(Weather.z, 0.001), -Weather.y), Region.strength);
	const float spread = min(Weather.z, clamped > 0.0 ? 1.0 - Weather.y : Weather.y - typeFloor);
	return Weather.y + spread * clamped;
}

float2 GenerateStratusSheet(float2 metres, float grain, float mixing, float phase, float amount, float deepSheet)
{
	const uint seed = Base.z;
	const float speed = length(LowWind);
	const float2 wind = speed > 0.05 ? LowWind / speed : float2(cos(6.2831853 * WeatherLattice(0u, 0u, seed)), sin(6.2831853 * WeatherLattice(0u, 0u, seed)));
	const float2 across = float2(-wind.y, wind.x);
	const float2 baseScale = max(ColumnSpacing, 8000.0);
	const float2 p = metres / baseScale;

	// Divergence-free synoptic advection bends stratus banks into sweeping
	// organic coastlines instead of axis-aligned grid blocks.
	const float2 advect = WeatherCurl2D(p * 1.15, seed ^ 0x66af0du, phase * 0.25);
	const float2 warped = p + lerp(0.32, 0.22, deepSheet) * advect;
	const float synoptic = WeatherFbm2D(warped * 1.35, seed ^ 0x1a93bu, phase * 0.25, 4u, 0.56);

	// Gentle wind-aligned stratus banks (1.5:1) for shallow stratus; broad
	// mesoscale rainbands for deep nimbostratus.
	const float2 aligned = float2(dot(metres, wind), dot(metres, across));
	const float2 bankCoord = lerp(aligned / float2(14000.0, 9200.0), aligned / float2(26000.0, 16500.0), deepSheet) + 0.24 * advect;
	const float bank = WeatherFbm2D(bankCoord, seed ^ 0x2bd6b1u, phase * 0.25, 4u, 0.58);
	const float fineEdge = WeatherFbm2D(metres / 2600.0 + 0.45 * advect, seed ^ 0x74c19u, phase * 0.5, 3u, 0.55);

	// Stratus maintains a smooth, serene broad overcast veil with gentle
	// optical-depth variations (no harsh dark blotches at high coverage) and
	// sweeps smoothly along curved synoptic margins as coverage decreases.
	// Nimbostratus builds a deep continuous overcast deck with broad rainbands.
	const float moisture = lerp(0.64 * synoptic + 0.28 * bank + 0.08 * fineEdge,
		0.66 * synoptic + 0.28 * bank + 0.06 * fineEdge, deepSheet);
	const float contrast = lerp(0.58, 0.85, deepSheet);
	const float smoothMoisture = 0.5 + contrast * (moisture - 0.5);
	const float surplus = smoothMoisture + 1.28 * (amount - lerp(0.70, 0.56, deepSheet)) + 0.025 * (grain - 0.5);
	const float rim = saturate(1.0 - 3.0 * abs(surplus - 0.52));
	const float localWater = surplus + (1.0 - deepSheet) * rim * (0.12 * (fineEdge - 0.5) + 0.05 * (mixing - 0.5));
	const float cover = smoothstep(lerp(0.30, 0.14, deepSheet), lerp(0.74, 0.86, deepSheet), localWater) * smoothstep(0.0, 0.20, amount);
	const float thickness = lerp(0.24 * (bank - 0.5) + 0.14 * (synoptic - 0.5),
		0.72 * (0.55 - synoptic) + 0.34 * (0.5 - bank), deepSheet);
	return float2(cover, ApplyWeatherTypeSpread(thickness));
}

float2 GenerateStratocumulus(float2 metres, float2 uv, float phase, float amount)
{
	const uint seed = Base.z ^ 0x31de7u;
	const bool wave = Base.w == 2u && CellularOpening < 0.0;
	const float2 scale = max(ColumnSpacing, 1800.0);
	// Humidity under a wave train keeps its world scale as wave spacing changes.
	const float2 p = metres / (wave ? float2(6800.0, 6800.0) : scale);
	const float2 rotated = float2(dot(p, float2(0.80, 0.60)), dot(p, float2(-0.60, 0.80)));
	const float2 detailUV = rotated / DeckNoiseCells;

	// Smooth synoptic moisture envelope (strictly 4096-periodic dyadic phase rates).
	const float2 macroWarp = WeatherCurl2D(metres / 34000.0, seed ^ 0x198d3u, phase * 0.25);
	const float bankNoise = Systems.SampleLevel(WeatherSampler, 0.39 * detailUV + float2(0.23, 0.64), 1);
	const float supply = 0.45 * bankNoise + 0.55 * WeatherFbm2D(metres / 28000.0 + 0.18 * macroWarp, seed ^ 0x4b12du, phase * 0.25, 3u, 0.55);

	float cover;
	float structure;
	[branch] if (wave)
	{
		// Gravity-wave stratocumulus undulatus: gentle wave lift displaces a
		// nearly saturated stratocumulus sheet so crests thicken into soft
		// billowing rolls while troughs stay hazy/translucent or open smoothly
		// in drier sectors (matching MISR wave trains and ground photos).
		const float offset = WeatherLattice(0u, 0u, seed ^ 0xf8593u);
		const float calmAngle = 6.2831853 * offset;
		const float2 calm = float2(cos(calmAngle), sin(calmAngle));
		const float speed = length(LowWind);
		const float2 wind = LowWind / max(0.001, speed);
		const float2 aligned = dot(calm, wind) < 0.0 ? -wind : wind;
		const float2 normal = normalize(lerp(calm, aligned, smoothstep(0.4, 3.0, speed)));
		const float2 tangent = float2(-normal.y, normal.x);
		const float2 frame = float2(dot(metres, normal), dot(metres, tangent));
		const float2 q = frame / scale;

		// Soft multi-scale cloudy texture along crests & humid sheet (no Voronoi dots).
		const float fringe = Systems.SampleLevel(WeatherSampler, frame / (float2(1500.0, 2400.0) * DeckNoiseCells) + 0.33, 0) - 0.5;
		const float localHumidity = WeatherFbm2D(frame / float2(2600.0, 3400.0) + 0.16 * macroWarp, seed ^ 0x418du, phase * 0.25, 4u, 0.58) - 0.5;

		// Smooth isotropic phase curvature + localized oblique wave packets (matching MISR).
		const float bend = WeatherFbm2D(q / float2(4.8, 3.8), seed ^ 0x582du, phase * 0.125, 3u, 0.52) - 0.5;
		const float primaryCrest = cos(6.2831853 * (q.x + 2.45 * bend + 0.16 * fringe + offset - frac(phase)));
		const float2 qRot = float2(0.94 * q.x + 0.34 * q.y, -0.34 * q.x + 0.94 * q.y);
		const float bendB = WeatherFbm2D(qRot / float2(5.4, 4.4), seed ^ 0x37c3u, phase * 0.125, 2u, 0.5) - 0.5;
		const float secondaryCrest = cos(6.2831853 * (qRot.x * 1.08 + 1.90 * bendB + 0.14 * fringe + 0.37 - frac(phase)));

		const float packetA = smoothstep(0.32, 0.78, WeatherFbm2D(q / float2(4.2, 5.2) + 0.24 * macroWarp, seed ^ 0x71e9u, phase * 0.25, 3u, 0.52));
		const float packetB = smoothstep(0.42, 0.84, WeatherFbm2D(qRot / float2(4.8, 5.8) - 0.20 * macroWarp, seed ^ 0x82b1u, phase * 0.25, 2u, 0.52));
		const float waveLift = 0.42 * lerp(packetA * primaryCrest, packetB * secondaryCrest, 0.34 * packetB);

		const float humidity = amount + 0.90 * (supply - 0.5) + 0.56 * fringe + 0.44 * localHumidity;
		cover = smoothstep(0.14, 0.88, humidity + waveLift);
		structure = clamp(1.25 * waveLift + 0.85 * (humidity - 0.54) + 0.46 * localHumidity, -0.82, 0.82);
	}
	else
	{
		const float opening = CellularOpening >= 0.0 ? saturate(CellularOpening + 0.22 * (0.5 - supply)) : float(Base.w == 1u);
		const bool hasAlligator = (FieldFlags & AlligatorDeckNoise) != 0u;
		const float2 cellWarp = WeatherCurl2D(p * 1.05, seed ^ 0x73f1u, phase * 0.25);
		const float2 fineWarp = WeatherCurl2D(p * 2.40 + 0.18 * cellWarp, seed ^ 0x29a7u, phase * 0.25);
		const float fractal = WeatherFbm2D(metres / lerp(2400.0, 2800.0, opening) + 0.26 * fineWarp, seed ^ 0x61bdu, phase * 0.25, 4u, 0.60);
		const float fineLace = WeatherFbm2D(metres / 850.0 + 0.20 * fineWarp, seed ^ 0xa451u, phase * 0.5, 4u, 0.62);

		// Multi-scale organic Alligator cloud billows provide bright puffy convective texture.
		const float2 alligUV = rotated / AlligatorDeckCells + float2(0.56, 0.29) + 0.032 * cellWarp;
		const float alligBroad = hasAlligator ? Fragments.SampleLevel(WeatherSampler, alligUV, 1.2) : fractal;
		const float alligMid = hasAlligator ? Fragments.SampleLevel(WeatherSampler, alligUV * 2.25 + float2(0.31, 0.17), 0.8) : fineLace;
		const float alligFine = hasAlligator ? Fragments.SampleLevel(WeatherSampler, alligUV * 4.5 + float2(0.73, 0.41), 0.3) : fineLace;

		// --- Closed-cell stratocumulus (MODIS tightly packed rounded cauliflower pillows) ---
		// Built from two-scale packed rounded domes (1 - f1) + multi-scale Alligator billows —
		// ZERO straight Voronoi bisector crack lines! Bright pillow domes contrast against
		// soft rounded inter-cell valleys for crisp satellite & cobblestone ground relief.
		const float2 closedPos = p * 2.85 + 0.20 * cellWarp + 0.06 * fineWarp;
		const float4 pillowA = WeatherVoronoi2D(closedPos, seed ^ 0x4d31u, phase * 0.5);
		const float4 pillowB = WeatherVoronoi2D(closedPos * 2.15 + 0.15 * fineWarp, seed ^ 0x9c83u, phase);
		const float domeA = smoothstep(0.80, 0.10, pillowA.y + 0.15 * (fractal - 0.5) + 0.08 * (fineLace - 0.5));
		const float domeB = smoothstep(0.82, 0.12, pillowB.y + 0.12 * (fineLace - 0.5));
		const float alligPillow = 0.62 * smoothstep(0.05, 0.60, alligBroad) + 0.38 * smoothstep(0.06, 0.64, alligMid);
		const float pillowHeight = saturate(0.46 * domeA + 0.26 * domeB + 0.28 * alligPillow);
		const float cellBright = 0.88 + 0.12 * pillowA.z;
		const float valleyFloor = saturate(0.22 + 0.20 * supply + 0.12 * (fractal - 0.5));
		const float closedCover = saturate(lerp(valleyFloor, 1.0, smoothstep(0.08, 0.72, pillowHeight)) * cellBright + 0.09 * (alligFine - 0.45));
		const float closedRelief = clamp(0.95 * (pillowHeight - 0.45) + 0.38 * (domeB - 0.45) + 0.26 * (alligMid - 0.45), -0.82, 0.82);

		// --- Open-cell stratocumulus (MODIS irregular cold-pool basins + beaded convective arcs) ---
		// Expanding irregular cold pools squeeze moisture into curved convergence corridors and
		// triple-junction collision clusters; high-contrast multi-scale Alligator puffs populate
		// those corridors as bright frothy beaded cumuliform walls instead of flat grey sheets.
		const float2 openFrame = float2(rotated.x * 1.18, rotated.y * 0.85);
		const float2 openPos = openFrame * 1.24 + 0.42 * cellWarp + 0.14 * fineWarp;
		const float4 poolA = WeatherVoronoi2D(openPos, seed ^ 0x51a3u, phase * 0.5);
		const float4 poolB = WeatherVoronoi2D(openPos * 1.72 + float2(4.1, -2.7), seed ^ 0xe27bu, phase * 0.5);
		const float radiusA = lerp(0.30, 0.64, poolA.z) * lerp(1.10, 0.86, supply);
		const float radiusB = lerp(0.20, 0.46, poolB.z) * lerp(1.08, 0.82, supply);
		const float coastNoise = 0.32 * (fractal - 0.5) + 0.18 * (fineLace - 0.5);
		const float distA = poolA.y + coastNoise - radiusA;
		const float distB = poolB.y + 0.85 * coastNoise - radiusB;
		const float clearA = smoothstep(0.14, -0.18, distA);
		const float clearB = smoothstep(0.12, -0.16, distB);
		const float clearing = saturate(max(clearA, 0.82 * clearB));
		const float wallCorridor = 1.0 - clearing;

		// Convergent outflow rims and triple-junction nodes intensify convective beading.
		const float wallRim = smoothstep(-0.10, 0.10, distA) * (1.0 - smoothstep(0.14, 0.38, distA));
		const float arcMod = 0.62 + 0.38 * smoothstep(0.22, 0.74, 0.60 * supply + 0.40 * fractal);
		const float beads = smoothstep(0.04, 0.56, 0.40 * alligBroad + 0.36 * alligMid + 0.24 * alligFine);
		const float junctionBoost = 0.26 * poolA.w * smoothstep(0.05, 0.45, wallCorridor + wallRim);
		const float wallSignal = (wallCorridor * 0.88 + 0.48 * wallRim + junctionBoost) * arcMod +
		                         0.50 * (beads - 0.38) + 0.22 * (fineLace - 0.50);
		const float wallCore = saturate(smoothstep(0.18, 0.68, wallSignal) * (0.56 + 0.58 * beads));
		// Shredded feathery outflow veils streaming off active arcs into the dark cold pools.
		const float outflowVeil = smoothstep(0.02, 0.32, wallCorridor + 0.5 * wallRim) * (1.0 - wallCore) *
		                          smoothstep(0.44, 0.76, 0.45 * alligMid + 0.30 * fractal + 0.25 * fineLace) * 0.56;
		// Crisp scattered small cumulus beads inside the wide open clearings.
		const float interiorPuffs = smoothstep(0.42, 0.86, clearing) *
		                            smoothstep(0.58, 0.80, 0.46 * alligFine + 0.32 * alligMid + 0.22 * fineLace);
		const float openCover = saturate(max(max(wallCore, outflowVeil), 0.82 * interiorPuffs));
		const float openRelief = clamp(wallCore * (0.28 + 0.66 * beads + 0.22 * wallRim) - 0.24 + 0.24 * interiorPuffs, -0.78, 0.78);

		const float2 deck = lerp(float2(closedCover, closedRelief), float2(openCover, openRelief), opening);
		cover = deck.x + 1.25 * (amount - lerp(0.88, 0.60, opening));
		structure = deck.y;
	}
	return float2(saturate(cover + 0.45 * (Shape.x - 0.18)) * smoothstep(0.0, 0.20, amount), ApplyWeatherTypeSpread(structure));
}

float StormAgeOffset(uint2 cell)
{
	// The single-storm preset opens on an established updraft, including
	// with development paused. Other cells can be at different life stages.
	const float offset = WeatherLattice(cell, 0u, Storm.z ^ 0x7f4a7c15u ^ 0x7491u);
	return all(cell == 0u) ? lerp(0.61, 0.71, offset) : offset;
}

float ParentProbeRadius()
{
	return min(0.075 * StormWidth, 900.0);
}

float2 StormGrid()
{
	// The last cell can be partially outside the finite map. Vary spacing
	// continuously as the requested storm diameter approaches the cell width.
	return clamp(SpanMeters / StormWidth, 1.0, float2(Storm.xy));
}

float StormSupplyFactor(uint2 id, float phase, float humidity, float isolation)
{
	const uint epoch = uint(phase);
	const uint seed = Storm.z ^ 0x7f4a7c15u;
	const float change = 0.20 * (lerp(WeatherLattice(id, epoch, seed), WeatherLattice(id, epoch + 1u, seed),
									 smoothstep(0.0, 1.0, frac(phase))) -
									WeatherLattice(id, 0u, seed));
	const float threshold = lerp(0.76, 0.26, Weather.w);
	return smoothstep(0.0, 0.34, Weather.w) * lerp(0.80, 1.10, Weather.w) *
	       lerp(smoothstep(threshold - 0.08, threshold + 0.17, humidity + change), 1.0, isolation);
}

float StormDevelopmentRate(float supply)
{
	const float sourceRadius = (0.32 + 0.28 * Shape.z) * StormWidth * sqrt(supply);
	return sqrt(smoothstep(0.015, 0.34, supply)) * smoothstep(120.0, 900.0, sourceRadius);
}

// The parent cache has a two-cell halo on all sides. The maximum core and
// downwind ice reach are smaller than two parent spacings for every layout.
float RegionalStormSpacing()
{
	return max(max(32000.0, 0.35 / Region.inverseScale), max(2.5 * StormWidth, 1.6 * AnvilLength));
}

int2 RegionalStormFirstCell(float spacing)
{
	return int2(floor((ProfileOrigin - 0.5 * ProfileSpan) / spacing)) - 2;
}

float2 StormInflow(float2 bent, float2 inflow, float2 jitter, float variation, float2 delays, float ascent, out float2 flank)
{
	// The mature core, leading flank, younger tail and crosswind neighbour
	// share a base. Only the youngest tail stays entirely in the low layer.
	const float2 side = float2(-inflow.y, inflow.x);
	const float bend = 1.45 * (jitter.y - 0.5);
	flank = bent - (1.04 + 0.48 * jitter.x) * inflow - bend * side;
	const float2 tail = bent - (2.10 + 0.63 * jitter.x) * inflow - (1.65 * bend - 0.37) * side;
	const float2 spur = bent + 0.48 * inflow + (0.9 + 0.4 * jitter.x) * side;
	const float2 lower = bent - 0.18 * dot(bent, inflow) * inflow;
	const float4 distances = float4(dot(lower, lower), dot(flank, flank), dot(tail, tail), dot(spur, spur));
	const float4 pulses = exp2(-distances * float4(0.58, 0.95, 1.42, 1.18));
	const float4 feeders = pulses * float4(1.0, delays.x * lerp(0.76, 1.0, jitter.x), delays.y * 0.79, delays.x * lerp(0.62, 0.93, jitter.y));
	const float foot = max(max(feeders.x, feeders.y), max(feeders.z, feeders.w));
	const float breadth = max(foot, 0.50 * dot(feeders, float4(1.0, 1.0, 1.0, 1.0)));
	const float feeder = ascent * smoothstep(0.19, 1.08, breadth * (1.0 + 0.42 * variation));
	const float strongest = max(0.83 * feeders.x, max(0.93 * feeders.y, 0.78 * feeders.w));
	const float depth = 0.12 + 0.44 * saturate(strongest + 0.52 * variation) * ascent;
	return float2(feeder, feeder * depth);
}

float StormIce(float2 offset, float2 wind, float2 jitter, float radius, float shear, float spreading, float fray, uint shapeSeed)
{
	// Ice spreads from the displaced summit, independently of the
	// inflow line. Wind stretches its distal edge into filaments.
	const float along = dot(offset, wind);
	const float across = dot(offset, float2(-wind.y, wind.x));
	// Until the ice is dense enough to survive mixing, keep its fringe
	// above the source. A thin early plume can otherwise break away.
	const float expansion = smoothstep(0.0, 1.0, spreading);
	// Even without differential wind, a sustained updraft diverges at
	// neutral buoyancy. Wind redistributes this outflow downshear.
	const float reach = max(0.25, AnvilLength / StormWidth * Organization.w * expansion);
	const float spread = lerp(0.36, 0.73, jitter.x) * lerp(1.0, 0.67, shear);
	const float width = radius + spread * expansion;
	const float lengthwise = along > 0.0 ? lerp(width, max(width, reach), shear) : width * (1.0 - 0.59 * shear);
	const float flare = 1.0 + 0.32 * smoothstep(0.0, reach, along) * shear;
	const float rim = length(float2(along / lengthwise, across / (width * flare)));
	// The two filament octaves are clamped to [0, 1]. Bound their
	// maximum excursion before evaluating them outside the ice front.
	const float edge = 1.04 + 0.47 * Shape.y;
	const float taper = smoothstep(0.14, 0.88, rim);
	const float front = rim + taper * fray;
	float streaks = 0.5;
	[branch] if (shear > 0.0 && taper > 0.0 && front < edge + 0.29 * shear * taper)
	{
		const float2 filaments = float2(along, across) * StormWidth / float2(5250.0, 910.0) + jitter * 4.0;
		streaks = lerp(0.5, WeatherFbm2Fast(filaments, shapeSeed ^ 0x3b71u, Phase * 0.125, 0.58), shear);
	}
	const float ice = 1.0 - smoothstep(0.22, edge, front + 0.58 * taper * (streaks - 0.5));
	const float dilute = lerp(1.0, lerp(0.62, 1.0, streaks), smoothstep(0.20, 0.83, rim));
	return ice * dilute;
}

// XY is storm coverage and signed profile type. ZW carries low-cloud
// coverage and coverage-weighted type through the local/regional blend.
float4 GenerateConvection(float2 uv, float breakup, bool regional)
{
	const float2 cells = StormGrid();
	const int2 activeCells = int2(ceil(cells));
	const float2 metres = (uv - 0.5) * SpanMeters;
	const float spacing = regional ? RegionalStormSpacing() : 1.0;
	const float2 grid = regional ? metres / spacing : uv * cells;
	const int2 firstCell = regional ? RegionalStormFirstCell(spacing) : 0;
	const int2 cell = int2(floor(grid));
	// Calm air spreads ice around the summit. A stronger differential
	// wind progressively favours a narrower, longer downwind plume.
	const float shear = smoothstep(1.0, 12.0, ShearSpeed);
	const float outflowMoisture = ConvectiveSystems.SampleLevel(WeatherSampler, uv, 0);
	float matureCover = 0.0, matureTower = 0.0;
	float youngCover = 0.0, youngType = 0.0;
	float2 root = 0.0;
	// Each anvil belongs to an active parent updraft. Sample moisture at the
	// parent centre so a displaced canopy cannot become a second tower.
	const float extent = regional ? spacing : 2.4 * StormWidth + AnvilLength * Organization.w;
	const int2 neighbors = regional ? int2(1, 1) : min(activeCells - 1, int2(ceil(extent * cells / SpanMeters)));
	[loop] for (int y = -neighbors.y; y <= neighbors.y; ++y)
	{
		[loop] for (int x = -neighbors.x; x <= neighbors.x; ++x)
		{
			const int2 candidate = cell + int2(x, y);
			if (!regional && (any(candidate < 0) || any(candidate >= activeCells)))
				continue;
			const uint2 id = uint2(candidate);
			const int2 cache = regional ? candidate - firstCell + int2(64, 0) : candidate;
			const float4 parent = StormParents.Load(int3(cache, 0));
			if ((regional ? parent.z : max(parent.z, parent.w)) <= 0.0)
				continue;
			// Taper before a parent leaves the neighbour search at a cell
			// boundary, including wide inflow lines with little outflow.
			const float2 separation = regional ? metres - parent.xy : (uv - parent.xy) * SpanMeters;
			const float support = 1.0 - smoothstep(0.82, 1.0, length(separation) / extent);
			if (support <= 0.0)
				continue;
			const float clock = regional ? parent.w : Phase * 0.125 + StormAgeOffset(id);
			const float age = frac(clock);
			const float supply = regional ? parent.z : max(parent.z, parent.w * smoothstep(0.76, 0.84, age));
			if (supply <= 0.0)
				continue;
			const float activeFraction = parent.z / supply;
			const float2 anchor = regional ? parent.xy / SpanMeters + 0.5 : parent.xy;
			const float2 delta = separation / StormWidth;
			// A weakly supplied thermal can spend its whole life below the
			// ice level. Give it time to deepen before it can export any ice.
			// A sustained moist parent can reach the inversion over a range of
			// supply strengths. Further supply broadens the core and feeds outflow.
			const float development = age * StormDevelopmentRate(supply);
			const float rise = smoothstep(0.31, 0.50, development);
			const float fall = activeFraction * (1.0 - smoothstep(0.76, 0.90, age));
			const float vigor = supply * rise * fall;
			// A persistent source feeds a line of successively younger turrets.
			// Turn the line towards inflow as shear strengthens. The transverse
			// component keeps separate cells from lining up on a single axis.
			const uint shapeSeed = regional ? (Storm.z ^ Region.seed) : (Storm.z ^ ((uint(clock) & 511u) * 0x85ebca6bu));
			const float2 jitter = float2(WeatherLattice(id, 0u, shapeSeed), WeatherLattice(id, 0u, shapeSeed ^ 0x37d91u));
			const float angle = 6.2831853 * WeatherLattice(id, 0u, shapeSeed ^ 0x90673u);
			const float2 axis = float2(cos(angle), sin(angle));
			const float2 wind = ShearSpeed >= 1.0 ? Organization.xy : axis;
			const float2 crosswind = float2(-wind.y, wind.x);
			// Turn the feeder line without shortening it. Very close to
			// opposite directions, let it contract through the reversal so
			// crossing the atan2 seam cannot flip the entire line in one frame.
			const float2 upwind = -wind + (1.65 * jitter.x - 0.825) * crosswind;
			const float turn = atan2(dot(upwind, float2(-axis.y, axis.x)), dot(upwind, axis));
			const float2 rotated = float2(cos(angle + shear * turn), sin(angle + shear * turn));
			const float2 inflow = lerp(rotated, lerp(axis, normalize(upwind), shear), smoothstep(2.75, 3.14, abs(turn)));
			const float2 side = float2(-inflow.y, inflow.x);

			// A marginal source supports a smaller family of turrets.
			const float moisture = saturate(supply);
			const float radius = lerp(0.29, 0.52, Shape.z) * lerp(0.85, 1.14, jitter.y) * sqrt(moisture) * lerp(0.76, 1.0, moisture);
			const float2 uvCell = delta / max(radius, 0.055);
			const float3 wave = WeatherGrad2D(delta * StormWidth / float2(4200.0, 3100.0) + anchor * 3.0, shapeSeed ^ 0x91c3u, Phase * 0.125);
			const float2 bent = uvCell + float2(wave.x, 0.17 * wave.y) * smoothstep(0.1, 1.1, length(uvCell)) * 0.39;
			const float2 delays = smoothstep(float2(0.14, 0.21), float2(0.38, 0.50), development);
			const float ascent = activeFraction * smoothstep(0.025, 0.28, development) * (1.0 - smoothstep(0.75, 0.98, age));
			// Reuse the transverse derivative for shorter rolls on the
			// feeder and ice front. It changes sign across the parent crest.
			const float ripple = 0.32 * wave.z;
			float2 flank;
			const float2 feeder = StormInflow(bent, inflow, jitter, wave.x + 0.58 * ripple, delays, ascent * smoothstep(0.0, 0.48, supply), flank);
			// Store coverage and its type moment together. A weak new neighbour
			// cannot borrow a tall profile from a different, drier location.
			root = max(root, support * feeder);

			const float maturity = smoothstep(0.50, 0.69, development);
			// Shear controls the aspect ratio, not whether ice can form.
			const float glaciation = maturity * lerp(0.78, 1.0, jitter.y);
			const float spreading = glaciation * smoothstep(0.0, 0.72, Organization.w) * lerp(0.68, 1.0, moisture);
			const float retainedIce = spreading * (1.0 - smoothstep(regional ? 0.90 : 0.84, 1.0, age));
			if (vigor <= 0.0 && retainedIce <= 0.0)
				continue;
			// The upper updraft lags behind its low-level source. Its youngest
			// neighbours stop in the lower layer instead of reaching ice level.
			// Differential advection over a few minutes separates the highest
			// cell from the flank. Keep intermediate thermals between the two.
			const float drift = min(1.20, ShearSpeed * 285.0 / max(1.0, radius * StormWidth));
			const float2 lean = drift * Organization.xy * rise;
			const float2 summit = lean - (0.26 + 0.38 * jitter.x) * inflow + (jitter.y - 0.5) * side;
			const float2 head = bent - summit;
			const float2 bridge = bent - 0.39 * summit + (0.36 * wave.x + 0.12) * side;
			const float2 nearFlank = flank - 0.12 * lean;
			const float2 spur = bent + 0.51 * inflow + (0.90 + 0.40 * jitter.x) * side;
			// Neighbouring pulses rise to different levels. Preserve their
			// local maxima instead of adding their water into a flat plateau.
			const float4 distance2 = float4(dot(head, head), dot(bridge, bridge), dot(nearFlank, nearFlank), dot(spur, spur));
			const float4 pulses = exp2(-distance2 * float4(1.24, 0.82, 1.33, 1.53));
			const float4 lift = pulses * float4(1.0, lerp(0.71, 0.87, jitter.y), delays.y * lerp(0.48, 0.74, jitter.x), delays.x * lerp(0.40, 0.61, jitter.y));
			const float strongest = max(max(lift.x, lift.y), max(lift.z, lift.w));
			const float corridor = 0.41 * dot(lift, 1.0);
			const float thermal = saturate(max(strongest, corridor) * (1.0 + 0.23 * wave.x));
			const float body = fall * smoothstep(0.0, 0.24, rise) * smoothstep(0.08, 0.99, thermal);

			float cap = 0.0;
			[branch] if (retainedIce > 0.0)
			{
				const float fray = 0.16 * wave.x + 0.06 * ripple + 0.34 * (0.5 - outflowMoisture) + 0.21 * (0.5 - breakup);
				const float canopy = StormIce(delta - radius * summit, wind, jitter, radius, shear, spreading, fray, shapeSeed);
				cap = retainedIce * smoothstep(0.02, 0.36, supply) * lerp(0.88, 1.0, saturate(vigor)) * canopy;
			}
			// B carries the combined coverage. The rooted fraction
			// in A lets the renderer recover lift even under opaque outflow.
			const float localCover = support * (body + (1.0 - body) * cap);
			if (maturity > 0.0) {
				matureCover = max(matureCover, localCover);
				matureTower = max(matureTower, support * body);
			} else if (localCover > youngCover) {
				const float dome = smoothstep(0.16, 0.91, thermal);
				const float top = lerp(0.32 + 0.68 * dome, 1.0, smoothstep(0.79, 1.0, rise));
				youngCover = localCover;
				youngType = -lerp(0.07, 1.0, rise * top);
			}
		}
	}
	const float cover = max(matureCover, youngCover);
	const float type = matureCover > 0.0 && matureCover >= youngCover ? 0.5 + 0.5 * matureTower / max(matureCover, 1e-8) : youngType;
	return float4(cover, type, root);
}

float2 OrdinaryCumulus(float2 uv, out float4 inputs, out float moisture, out float secondaryCoverage, out float2 thermalUV, out float feederRadius, out float evolution, float phase, float amount)
{
	const float2 field = uv + WeatherWarp(Systems, uv) * min(1.0, 6.0 / float2(Base.xy));
	const float system = Systems.SampleLevel(WeatherSampler, field, 0);
	const float cluster = Clusters.SampleLevel(WeatherSampler, field, 0);
	const float fragments = Fragments.SampleLevel(WeatherSampler, field, 0);
	inputs = float4(system, cluster, fragments, 0.0);
	evolution = 0.115 * LocalDevelopment(uv, Base.xy, Base.z ^ 0x2e5be93u, phase);
	const float3 weights = CoverageMix.xyz / dot(CoverageMix.xyz, 1.0);
	moisture = dot(weights, float3(system, cluster, fragments));
	// Coverage resolves individual condensations. The depth of their parent
	// updraft varies across a wider area than the edge of a single lobe.
	const float clusterMaturity = Clusters.SampleLevel(WeatherSampler, field, 3);
	float typeVariation = 0.7 * (clusterMaturity - 0.5) + 0.8 * (system - 0.5);
	// Keep the multiscale moisture field underneath the updrafts.
	float thermal = 0.0;
	feederRadius = 0.0;
	thermalUV = field + (clusterMaturity - 0.5) * float2(0.42, -0.27) / Base.xy;
	[branch] if (UpdraftOrganization > 0.0)
	{
		const float shallow = (1.0 - Organization.z) * (1.0 - smoothstep(0.075, 0.16, abs(Weather.y)));
		thermal = ThermalCoverage(thermalUV + shallow * (inputs.yz - 0.5) * 0.12 / Base.xy, Base.xy, Base.z, shallow, feederRadius);
		inputs.w = thermal;
		const float anomaly = thermal - 0.5;
		typeVariation += UpdraftOrganization * 0.65 * anomaly;
	}
	const float width = 0.36 + (Shape.x - 0.18) * 0.34 + 0.26 * UpdraftOrganization;
	const float primary = CoverageResponse(moisture + evolution, amount, width);
	// Moisture determines which thermals condense. The broad footprints set the
	// width of each cloud; small fluctuations in condensate break up its rim.
	const float thermalCover = sqrt(thermal) * (0.18 + 0.67 * primary);
	float coverage = lerp(primary, thermalCover, UpdraftOrganization);
	secondaryCoverage = 0.0;
	[branch] if (CoverageMix.w > 0.0)
	{
		const float patch = 0.65 * Clusters.SampleLevel(WeatherSampler, field + float2(0.39, 0.72), 0) + 0.35 * Fragments.SampleLevel(WeatherSampler, field + float2(0.84, 0.27), 0);
		const float gain = lerp(0.46, 1.0, smoothstep(0.27, 0.61, system));
		const float secondary = gain * CoverageResponse(patch + 0.7 * evolution, amount, width * 0.83);
		secondaryCoverage = CoverageMix.w * secondary;
		coverage = max(coverage, secondaryCoverage);
	}
	coverage *= 0.97 * smoothstep(0.0, 0.20, amount);
	return float2(coverage, ApplyWeatherTypeSpread(typeVariation + evolution));
}

// Large ordinary thermals provide the moist base of a developing group.
// Their spacing and footprints belong to the ordinary cloud field. The two
// turret diameters only affect the type painted on this field.
float2 CumulusGroups(float2 uv, float moisture, float phase, float amount)
{
	const float2 spacing = SpanMeters / Base.xy;
	const float parentWidth = min(spacing.x, spacing.y);
	const uint2 cells = max(1u, uint2(round(SpanMeters / (4.0 * parentWidth))));
	const float2 grid = frac(uv) * cells;
	const int2 tile = int2(grid);
	float2 group = 0.0;
	[loop] for (int y = -1; y <= 1; ++y)
	{
		[loop] for (int x = -1; x <= 1; ++x)
		{
			const int2 offset = int2(x, y);
			const uint2 id = uint2(tile + offset + int2(cells)) % cells;
			const float2 centre = 0.24 + 0.52 * float2(WeatherLattice(id, 0u, Base.z), WeatherLattice(id, 0u, Base.z ^ 0x37d91u));
			// Use the same thermals that condense in the ordinary cumulus field.
			// Keep the unwrapped coordinate for distances across a map seam.
			const int2 baseCell = int2(floor((float2(tile + offset) + centre) * Base.xy / cells));
			const uint2 baseId = uint2(baseCell + int2(Base.xy)) % Base.xy;
			const float2 anchor = (baseCell + ThermalCentre(baseId, Base.z)) / Base.xy;
			const float2 delta = (frac(uv) - anchor) * SpanMeters / parentWidth;
			if (dot(delta, delta) >= 6.25)
				continue;
			const float feed = 0.72 * Systems.SampleLevel(WeatherSampler, anchor, 2) + 0.28 * Clusters.SampleLevel(WeatherSampler, anchor, 3) +
			                   0.16 * LocalDevelopment(frac(anchor), cells, Base.z, phase);
			const float wet = smoothstep(0.28, 0.62, feed + amount - 0.55);
			const float angle = 6.2831853 * WeatherLattice(id, 0u, Base.z ^ 0x90673u);
			const float2 axis = float2(cos(angle), sin(angle)), side = float2(-axis.y, axis.x);
			const float2 local = float2(dot(delta, axis), dot(delta, side));
			const float peer = WeatherLattice(id, 0u, Base.z ^ 0x7491u);
			const float2 second = local - float2(0.78 + 0.34 * peer, 0.60 * peer - 0.29);
			const float2 young = local + float2(0.49 + 0.25 * peer, 0.55 - 0.28 * peer);
			const float skirt = 1.0 - smoothstep(1.65, 2.48, length(delta));
			// Neighbouring moist updrafts pool along a common base. Retain each
			// flank's local maximum and allow their skirts to overlap.
			const float3 thermal = float3(exp2(-1.48 * dot(local, local)),
				(0.83 + 0.15 * peer) * exp2(-1.75 * dot(second, second)), 0.85 * exp2(-2.10 * dot(young, young)));
			const float parent = 1.0 - (1.0 - thermal.x) * (1.0 - thermal.y) * (1.0 - thermal.z);
			group.x = max(group.x, wet * skirt * parent * saturate(0.95 + 0.24 * (moisture - 0.5)));
			[branch] if (TowerGrowth > 0.0)
			{
				// A broad shoulder connects successive updraft pulses; each peak
				// falls off smoothly around its own centre in world metres.
				// Mean relative wind through a linear shear profile, integrated
				// over a representative 4 km ascent at 7 m/s. Limit the offset
				// to the width of the moist parent that can feed this tower.
				const float drift = min(1.1, 0.5 * ShearSpeed * 4000.0 / (7.0 * parentWidth));
				const float2 shear = drift * float2(dot(Organization.xy, axis), dot(Organization.xy, side));
				const float clock = phase * 0.25 + WeatherLattice(id, 0, Base.z ^ 0x41f83u);
				float heads = 0.0, activity = 0.0;
				[unroll] for (uint generation = 0u; generation < 3u; ++generation)
				{
					const uint salt = Base.z ^ (0xa3c59u * (1u + generation));
					const float birth = clock + (generation + 0.6 * WeatherLattice(id, 0, salt)) / 3.0;
					const uint cycle = uint(birth) & 1023u;
					const float size = WeatherLattice(id, cycle, salt ^ 0x96de3u);
					const float angle = 6.2831853 * WeatherLattice(id, cycle, salt ^ 0x341fbu);
					const float age = saturate(frac(birth) / lerp(0.78, 1.0, size));
					const float pulse = smoothstep(0.0, 0.35, age) * (1.0 - smoothstep(0.68, 1.0, age));
					const float2 heading = float2(cos(angle), sin(angle));
					// Each pulse rises through one of the three feeding thermals. Release
					// it at a different point within that thermal on each growth cycle.
					const float2 feedCentre = generation == 0u ? 0.0 : (generation == 1u ? local - second : local - young);
					const float2 launch = feedCentre + (0.08 + 0.30 * WeatherLattice(id, cycle, salt)) * heading;
					const float2 tip = local - launch - 0.42 * age * shear;
					const float diameter = lerp(0.65 * SecondaryDiameter, 1.35 * CrownDiameter, size);
					const float radius = diameter / parentWidth * lerp(0.52, 0.88, age);
					// Neighbouring thermals can merge into a broad crest. Let each
					// have its own breadth and retain the weaker flank at confluence.
					const float aspect = lerp(0.75, 1.35, WeatherLattice(id, cycle, salt ^ 0xc53a3u));
					const float2 radial = float2(dot(tip, heading) / aspect, dot(tip, float2(-heading.y, heading.x)) * aspect);
					const float halfWidth = radius * parentWidth / max(aspect, 1.0 / aspect);
					const float strength = (0.61 + 0.39 * size) * pulse * smoothstep(180.0, 1050.0, halfWidth * wet);
					const float r2 = dot(radial, radial) / (radius * radius);
					const float head = strength * exp2(-1.15 * r2);
					heads = max(heads, head);
					activity = max(activity, strength);
				}
				// A broad moist shoulder carries the pulses. Only the last part
				// of the ascent is confined to a turret-sized footprint.
				const float2 upper = local - 0.52 * shear;
				const float2 feedingFlank = upper + 0.72 * (second - local);
				const float mantle = max(exp2(-0.68 * dot(upper, upper)), 0.88 * exp2(-1.25 * dot(feedingFlank, feedingFlank)));
				const float shoulder = lerp(0.34, 0.48, activity) * max(parent, mantle);
				group.y = max(group.y, wet * skirt * (shoulder + (1.0 - shoulder) * sqrt(heads)));
			}
		}
	}
	return group;
}

float2 GenerateBackgroundWeather(float2 uv, float2 metres, float phase, float amount, bool includeStratiformDecks = true)
{
	float4 inputs;
	float moisture, secondaryCoverage, feederRadius, evolution;
	float2 thermalUV;
	const float2 ordinary = OrdinaryCumulus(uv, inputs, moisture, secondaryCoverage, thermalUV, feederRadius, evolution, phase, amount);
	float coverage = ordinary.x, baseType = ordinary.y;
	coverage = lerp(coverage, 0.83 + 0.17 * saturate(moisture + evolution), smoothstep(0.90, 1.0, amount));
	const float deepSheet = smoothstep(0.15, 0.62, -Weather.y);
	const float sheet = UpdraftOrganization == 0.0 && FragmentShear == 0.0 ? max(1.0 - smoothstep(0.014, 0.060, abs(Weather.y)), deepSheet) : 0.0;
	[branch] if (includeStratiformDecks && sheet > 0.0 && Organization.z < 1.0)
	{
		const float grain = Fragments.SampleLevel(WeatherSampler, uv, 1);
		const float2 deck = GenerateStratusSheet(metres, grain, inputs.y, phase, amount, deepSheet);
		coverage = lerp(coverage, deck.x, sheet);
		baseType = lerp(baseType, deck.y, sheet);
	}
	[branch] if (FragmentShear > 0.0)
	{
		const float2 spacing = SpanMeters / Base.xy;
		const float width = min(spacing.x, spacing.y);
		const float aspect = width / max(spacing.x, spacing.y);
		const float angle = dot(Organization.xy, Organization.xy) > 0.001 ?
		                        atan2(Organization.y, Organization.x) + 1.5707963 :
		                        6.2831853 * WeatherLattice(0u, 0u, Base.z);
		const float2 across = SpanMeters / (2.65 * width);
		const float2 deformation = float2(LocalDevelopment(uv, Base.xy, Base.z ^ 0xbec1u, 2.0 * phase),
			LocalDevelopment(frac(uv + 0.37), Base.xy, Base.z ^ 0x2e39u, 2.0 * phase));
		const float2 bend = (1.6 * (inputs.xy - 0.5) + 0.85 * deformation) * width / SpanMeters;
		const float band = StratocumulusBand(uv + bend, across, angle, aspect, Base.z);
		const float tatters = StratocumulusBand(uv + 0.65 * bend, 2.1 * across, angle + 0.26, aspect, Base.z ^ 0x7275du);
		// Leave torn ends along the local shear. Small edge perturbations open
		// gaps in dilute strands while the thicker ribbons stay connected.
		const float residual = 0.74 * band + 0.44 * tatters + 0.80 * (inputs.z - 0.5);
		const float remnant = saturate(0.53 + 0.54 * residual);
		const float moistPatch = smoothstep(0.24, 0.73, moisture + evolution + amount - 0.55);
		coverage = lerp(coverage, remnant * moistPatch * smoothstep(0.0, 0.2, amount), FragmentShear);
		baseType *= lerp(1.0, lerp(0.80, 1.20, saturate(0.5 + 0.5 * tatters)), FragmentShear);
	}
	[branch] if (includeStratiformDecks && Organization.z > 0.0)
	{
		const float2 deck = GenerateStratocumulus(metres, uv, phase, amount);
		const float secondaryDeck = secondaryCoverage * (0.97 * smoothstep(0.0, 0.20, amount));
		coverage = lerp(coverage, max(deck.x, secondaryDeck), Organization.z);
		baseType = lerp(baseType, deck.y, Organization.z);
	}
	[branch] if (RegionalCoverageStrength > 0.0)
	{
		float regionalMoisture = WeatherField(uv, RegionalCells.xx, Base.z ^ 0x976e21b7u, phase);
		const float deckStrength = lerp(sheet, 1.0, Organization.z);
		[branch] if (deckStrength > 0.0)
		{
			const float deckMoisture = ColumnMoisture(metres / (39000.0 / max(2u, RegionalCells)), Base.z ^ 0x976e21b7u, phase);
			regionalMoisture = lerp(regionalMoisture, deckMoisture, deckStrength);
		}
		const float regionalGain = lerp(0.16, 1.35, smoothstep(0.19, 0.83, regionalMoisture));
		coverage = saturate(coverage * lerp(1.0, regionalGain, RegionalCoverageStrength));
	}

	// Regional supply controls whether an ordinary cloud can support a
	// tower. Never lay down additional coverage when tower growth is enabled.
	[branch] if (UpdraftOrganization > 0.0 && Organization.z < 1.0 && amount > 0.0)
	{
		const float2 group = CumulusGroups(thermalUV, moisture, phase, amount);
		const float organized = (1.0 - Organization.z) * UpdraftOrganization;
		const float supply = smoothstep(0.0, 0.30, amount);
		// A moist group favours existing thermals. Keep dry gaps between
		// neighbouring updrafts instead of filling their entire common base.
		const float localFeed = lerp(0.44, 1.0, max(group.x * group.x, smoothstep(0.08, 0.54, coverage)));
		coverage += (1.0 - coverage) * group.x * supply * organized * localFeed;
		// A shallow condensation footprint can extend beyond the part of the
		// thermal still rising. Resolve that footprint in the map so isolated
		// clouds do not rely on a single surviving 3D Worley cell for their shape.
		const float supplyWeight = (1.0 - Organization.z) * smoothstep(0.0, 0.35, UpdraftOrganization) *
		                           (1.0 - smoothstep(0.075, 0.16, abs(Weather.y)));
		// Shallow cumuli share a condensation footprint. Only the embedded
		// rising thermals deepen it; a diffuse fringe alone cannot lift a turret.
		const float footprint = smoothstep(0.05, 0.72, inputs.w) * smoothstep(0.13, 0.62, coverage) *
		                        lerp(0.84, 1.0, inputs.z);
		// Couple top growth to the breadth of the moist supply in metres.
		// A sharp maximum in a single high-frequency noise sample has no
		// independent vertical extent.
		const float water = footprint * (1.0 - CoverageReduction);
		const float rising = smoothstep(220.0, 1150.0, feederRadius * smoothstep(0.22, 0.54, water));
		coverage = lerp(coverage, footprint, supplyWeight);
		const float flankType = clamp(Weather.y - Weather.z, 0.0, max(0.0, baseType));
		baseType -= max(0.0, baseType - flankType) * (1.0 - rising * smoothstep(0.20, 0.65, footprint)) * supplyWeight;
		// A deep profile needs a broad source. The thermal and the larger
		// group vary smoothly across the same footprint, while high-frequency
		// moisture still controls the ragged part of the condensation edge.
		const float support = 0.50 * inputs.w + 0.37 * group.x + 0.13 * inputs.x;
		const float sustained = smoothstep(0.12, 1.10, support) * lerp(0.74, 1.0, group.x);
		const float convective = smoothstep(0.20, 0.57, Weather.y) * smoothstep(0.0, 0.65, organized);
		coverage += (1.0 - coverage) * convective * sustained * smoothstep(0.28, 0.68, coverage) * 0.39;
		baseType -= max(0.0, baseType - 0.20) * convective * (1.0 - sustained);
		baseType = lerp(baseType, max(baseType, group.y), TowerGrowth * organized);
	}
	return float2(coverage * (1.0 - CoverageReduction), clamp(baseType, -1.0, 1.0));
}

float4 ClampWeatherField(float4 weather)
{
	return float4(saturate(weather.x), clamp(weather.y, -1.0, 1.0), saturate(weather.z), clamp(weather.w, -1.0, 1.0));
}

// Each intermediate stores the weighted coverage and its resolved type.
float4 MixWeather(float4 a, float4 b, float2 coverageA, float2 coverageB)
{
	const float2 coverage = coverageA + coverageB;
	const float2 t = coverageB / max(coverage, 1e-10);
	return float4(coverage.x, lerp(a.y, b.y, t.x),
		coverage.y, lerp(a.w, b.w, t.y));
}

float4 SamplePaintedWeather(float2 uv)
{
	const float2 sourceUV = (uv - 0.5 - PaintOrigin / SpanMeters) * PaintScale + 0.5;
	uint2 paintSize;
	PaintedMap.GetDimensions(paintSize.x, paintSize.y);
	float4 painted = ClampWeatherField(PaintedMap.SampleLevel(WeatherSampler, sourceUV, 0));
	if (any(sourceUV < 0.0) || any(sourceUV >= 1.0)) {
		painted = FinitePaint != 0u ? 0.0 : float4(painted.xy, 0.0, 0.0);
	} else {
		const float2 halfTexel = 0.5 / float2(paintSize);
		if (any(min(sourceUV, 1.0 - sourceUV) < halfTexel)) {
			const float2 clamped = clamp(sourceUV, halfTexel, 1.0 - halfTexel);
			const float4 edge = ClampWeatherField(PaintedMap.SampleLevel(WeatherSampler, clamped, 0));
			painted = FinitePaint != 0u ? edge : float4(painted.xy, edge.zw);
		}
	}
	return painted;
}

float ColumnBand(float2 p, uint seed, uint epoch)
{
	return saturate(0.5 + 0.5 * WeatherGrad2D(p, seed ^ ((epoch & 4095u) * 0xc2b2ae35u), 0.0).x);
}

float ColumnMoisture(float2 p, uint seed, float phase)
{
	const uint epoch = uint(phase);
	const float blend = smoothstep(0.0, 1.0, frac(phase));
	return lerp(ColumnBand(p, seed, epoch), ColumnBand(p, seed, epoch + 1u), blend);
}

struct LowCloudParcel
{
	float4 column;  // Footprint, weighted mean depth, billow and ascent headroom.
	float feederSite;
	float convectiveSupply;
};

// Compact radial kernels on a triangular lattice. Each vertex has the same
// gradient in all neighbouring triangles, including across the weather clock wrap.
float ColumnSimplex(float2 p, uint seed, float phase)
{
	const float skew = 0.3660254, unskew = 0.2113249;
	const int2 cell = int2(floor(p + (p.x + p.y) * skew));
	const float2 f = p - (float2(cell) - (cell.x + cell.y) * unskew);
	const int2 middle = f.x > f.y ? int2(1, 0) : int2(0, 1);
	float value = 0.0;
	[unroll] for (uint k = 0; k < 3; ++k)
	{
		const int2 corner = k == 0 ? int2(0, 0) : (k == 1 ? middle : int2(1, 1));
		const float2 delta = f - float2(corner) + (corner.x + corner.y) * unskew;
		const float2 hash = WeatherHash2D(cell + corner, seed);
		const float angle = 6.2831853 * (hash.x + (hash.y < 0.5 ? -1.0 : 1.0) * frac(phase / 16.0));
		float weight = max(0.0, 0.5 - dot(delta, delta));
		weight *= weight;
		value += weight * weight * dot(delta, float2(cos(angle), sin(angle)));
	}
	return 0.5 + 38.0 * value;
}

LowCloudParcel GenerateLowColumn(float2 metres, float phase)
{
	float coverage = Weather.x;
	float instabilityBias = 0.0;
	[branch] if (Region.strength > 0.0)
	{
		const float4 air = RegionalEnvironment(metres, Region);
		coverage = RegionalCoverage(coverage, air.x, Region.strength);
		instabilityBias = Region.strength * Weather.z * (air.w - 0.5);
	}
	if (coverage <= 0.0)
		return (LowCloudParcel)0;

	const uint seed = Base.z;
	const float sourceStrength = 1.0 - CoverageReduction;
	const float dilution = 1.0 - smoothstep(0.42, 0.78, sourceStrength);
	const float parcelSpacing = max(500.0, min(ColumnSpacing.x, ColumnSpacing.y));

	// Dyadic phase rates keep the regional and local fields continuous
	// when the 4096-unit weather clock wraps.
	const float region = WeatherFbm2Fast(metres / 11000.0, seed ^ 0x17d3u, phase * 0.125, 0.52);
	const float instability = saturate(0.5 + 0.5 * Weather.y + 1.8 * Weather.z * (region - 0.5) + instabilityBias);

	const float2 macroCurl = WeatherCurl2D(metres / 12000.0, seed ^ 0x38a1u, phase * 0.125);
	const float2 cloudCurl = WeatherCurl2D(metres / 2600.0 + 0.16 * macroCurl, seed ^ 0x91e7u, phase * 0.25);
	const float bankScale = 39000.0 / max(2u, RegionalCells);
	const float wetRegion = WeatherFbm2Fast(metres / bankScale + 0.16 * macroCurl, seed ^ 0x66af0du, phase * 0.125, 0.55);
	const float wetPatch = WeatherFbm2Fast(metres / (0.42 * bankScale) + 0.12 * macroCurl, seed ^ 0x2bd6b1u, phase * 0.125, 0.58);
	const float humidity = smoothstep(0.24, 0.78, 0.72 * wetRegion + 0.28 * wetPatch) - 0.5;

	const float moisture = WeatherFbm2Fast(metres / 4200.0 + 0.14 * macroCurl, seed ^ 0xad9bu, phase * 0.25, 0.55);
	const float previousPhase = (phase < 0.40 ? phase + 4096.0 : phase) - 0.40;
	const float earlier = WeatherFbm2Fast(metres / 4200.0 + 0.14 * macroCurl, seed ^ 0xad9bu, previousPhase * 0.25, 0.55);
	const float persistentMoisture = min(earlier, moisture);

	// The parent footprint, thermal tile and edge eddies have different
	// correlation lengths. Only the parent follows the full large-scale flow.
	const float2 parentPos = metres + 1050.0 * macroCurl + 360.0 * cloudCurl;
	const float2 localPos = metres + 370.0 * macroCurl - 260.0 * cloudCurl;
	const float2 fringePos = float2(0.6 * localPos.x + 0.8 * localPos.y, -0.8 * localPos.x + 0.6 * localPos.y);
	const float banks = ColumnSimplex(parentPos / 5300.0, seed ^ 0x5c3bu, phase * 0.25);
	const float shoulders = ColumnSimplex(fringePos / 2350.0 + 0.47, seed ^ 0x334bu, phase * 0.375);
	const float cloudBody = 0.67 * banks + 0.33 * shoulders;
	const float fringe = ColumnSimplex(fringePos / 1250.0, seed ^ 0x7af3u, phase * 0.5);

	// Fallback stratiform/mixed field for stable low-instability air (mixedLowClouds).
	const float sheetField = 0.52 * wetRegion + 0.30 * wetPatch + 0.12 * moisture + 0.06 * fringe;
	const float sheetThreshold = lerp(0.92, 0.36, coverage);
	float condensation = smoothstep(sheetThreshold - Shape.x, sheetThreshold + Shape.x, sheetField);

	const float thermalBlend = (FieldFlags & ColumnThermalNoise) != 0u ? smoothstep(0.32, 0.50, instability) : 0.0;
	const float deepGrowth = smoothstep(0.54, 0.92, instability);
	float thermalLift = 0.5;
	float thermalWidth = 1.0;
	float parentCore = 0.0;
	float localBreadth = 0.5;
	float lobeBreadth = 0.5;
	[branch] if (thermalBlend > 0.0)
	{
		const float thermalSupport = saturate(coverage + 1.15 * RegionalCoverageStrength * humidity + 0.24 * (persistentMoisture - 0.5));
		const float2 grid = (metres + 680.0 * cloudCurl) / sqrt(ColumnSpacing * float2(1000.0, 875.0));
		const float2 uv = grid / 23.0 + 0.5;
		const float feeder = Clusters.SampleLevel(WeatherSampler, 0.29 * uv + float2(0.31, 0.52), 2);
		const float lobes = Clusters.SampleLevel(WeatherSampler, uv, 0);
		// Mixed columns bind the seeded thermal tile at t3. Read a rotated,
		// finer band of that tile for the ragged part of the same footprint.
		const float fringeNoise = Clusters.SampleLevel(WeatherSampler, fringePos / 4800.0 + float2(0.39, 0.72), 0);
		// Alligator measures the difference between its two largest
		// contributions. Use those troughs to vary the mixing boundary.
		const float edgeVariation = 0.26 * (lobes - 0.32) + 0.24 * (fringe - 0.5) + 0.14 * (fringeNoise - 0.32);
		const float feederWater = 0.54 * (feeder - 0.495) + 0.46 * (cloudBody - 0.515) +
		                          0.57 * (thermalSupport - 0.535) - 0.08 * dilution;
		const float attachment = smoothstep(-0.07, 0.23, feederWater);
		localBreadth = attachment;
		lobeBreadth = smoothstep(0.22, 0.66, max(cloudBody, 0.72 * feeder));

		const float parentBulk = feederWater + 0.26 * (cloudBody - 0.495) - 0.08;
		const float parentWater = parentBulk + edgeVariation * (1.0 - smoothstep(0.04, 0.26, abs(parentBulk - 0.15)));
		// Widen both transitions about their condensation thresholds.
		// The unfiltered water still determines where an updraft can form.
		const float edgeScale = Shape.x / 0.18;
		const float parentWidth = 0.13 * edgeScale;
		const float parentCloud = smoothstep(0.15 - parentWidth, 0.15 + parentWidth, parentWater) * (0.78 + 0.22 * cloudBody) *
		                          lerp(0.15, 1.0, deepGrowth) * (1.0 - 0.85 * dilution);
		parentCore = parentCloud * smoothstep(0.06, 0.36, parentWater);

		const float shallowSupply = lerp(coverage, thermalSupport, 0.54) + 0.46 * (persistentMoisture - 0.5);
		const float shallowBulk = 0.58 * (shallowSupply - 0.41) + 0.40 * (feeder - 0.40) +
		                          0.60 * (cloudBody - 0.50) - 0.13 + 0.075 * dilution;
		const float moistMargin = smoothstep(-0.16, 0.21, feederWater);
		const float deepSupply = 0.52 * thermalSupport + 0.48 * moistMargin;
		const float lobeBulk = 0.65 * (cloudBody - 0.5) - 0.21 + 0.55 * (deepSupply - 0.475) + 0.15 * attachment;
		const float bulk = lerp(shallowBulk, max(lobeBulk, shallowBulk - 0.08), deepGrowth);
		const float pulseThreshold = 0.05 + 0.08 * dilution;
		const float edgeMix = 1.0 - smoothstep(0.035, 0.23, abs(bulk - pulseThreshold));
		const float pulseWater = bulk + edgeMix * edgeVariation;
		const float pulseWidth = (0.06 + 0.08 * dilution) * edgeScale;
		const float pulseCloud = smoothstep(pulseThreshold - pulseWidth, pulseThreshold + pulseWidth, pulseWater) * lerp(1.0, 0.67 + 0.33 * attachment, deepGrowth);

		const float footprintWater = lerp(parentCloud, 1.0, pulseCloud);
		condensation = lerp(condensation, footprintWater, thermalBlend);
		const float crownWater = parentWater + 0.37 * (cloudBody - 0.47) + 0.16 * (fringe - 0.48);
		const float pulse = smoothstep(0.0, 0.34, pulseWater);
		thermalLift = max(pulse * lerp(0.45, 0.90, attachment), smoothstep(0.02, 0.50, crownWater));
		thermalWidth = lerp(1.0, lerp(0.76, 1.24, attachment), deepGrowth);
	}

	// Heavily entrained Cu fractus stays connected, ragged & translucent, while Cu humilis+ keeps crisp solid cores.
	const float fractusAiriness = lerp(1.0, 0.52 + 0.48 * condensation, dilution);
	const float footprint = saturate(lerp(0.74, 1.0, sourceStrength) * condensation * fractusAiriness * smoothstep(0.0, 0.20, coverage));

	// Environmental buoyancy ceiling & broad equilibrium cloud-top depth.
	// Real fair-weather Cu humilis is broader than tall (~220-380 m thick, H/W ~0.42-0.50),
	// while wind-torn Cu fractus stays genuinely shallow & wispy (~120-210 m, H/W ~0.28-0.38).
	const float envStage = smoothstep(0.49, 0.94, instability);
	const float ceiling = 300.0 + 5030.0 * pow(abs(envStage), 1.48) * lerp(0.76, 1.18, region);
	const float clusterPlateau = saturate((thermalLift - 0.04) * 3.33);
	const float broadSupport = saturate((max(localBreadth, 0.85 * lobeBreadth) - 0.05) * 2.86);
	const float regionalTopVar = lerp(0.84, 1.16, region);
	const float fractusHeightMod = lerp(1.0, 0.64 + 0.36 * fringe, dilution);
	const float shallowBase = (220.0 + 195.0 * saturate((instability - 0.32) * 2.5)) *
	                          lerp(0.56, 1.0, sourceStrength) * regionalTopVar * fractusHeightMod;
	const float shallowDepth = shallowBase * lerp(1.0, lerp(0.78, 1.08, clusterPlateau) * lerp(0.84, 1.06, broadSupport), thermalBlend);
	const float sourceScale = min(3200.0, parcelSpacing);
	const float thermalRiseLength = sourceScale * (0.26 + 0.96 * smoothstep(0.58, 0.78, instability) + 1.48 * smoothstep(0.74, 0.96, instability));
	// Broad plateaued convective ascent requires genuine wide feeder & footprint support so narrow
	// peripheral specks cannot extrude into thin vertical chimneys while broad cluster hearts reach full height.
	const float coreBuoyancy = saturate((thermalLift - 0.12) * 3.125) * saturate((localBreadth - 0.16) * 2.5) *
	                           saturate((lobeBreadth - 0.14) * 2.78) * smoothstep(0.28, 0.72, footprint);
	const float ascent = lerp(0.45 * ceiling * condensation,
		thermalRiseLength * sourceStrength * sourceStrength * coreBuoyancy * thermalWidth * regionalTopVar, thermalBlend);
	const float naturalRise = ascent * ceiling * rsqrt(max(1.0, ascent * ascent + ceiling * ceiling));
	const float buoyantDepth = InversionHeightMeters > 0.0 ? min(ascent, max(0.0, InversionHeightMeters - shallowDepth)) : naturalRise;
	const float depth = min(5650.0, InversionHeightMeters > 0.0 ? min(shallowDepth + buoyantDepth, InversionHeightMeters) : shallowDepth + buoyantDepth);

	// Available headroom contributes to the lift that a wet inlet can sustain.
	const float freeDepth = shallowDepth + ceiling * lerp(0.32, 1.12, coreBuoyancy) * lerp(0.70, 1.05, localBreadth) * sourceStrength;
	const float deepGate = saturate((depth - 560.0) * 0.00333);
	const float shallowRelief = 0.45 * shallowDepth * saturate((instability - 0.54) * 4.17);
	const float naturalHeadroom = min(5700.0 - depth, max(shallowRelief, freeDepth - depth) * (1.0 - 0.78 * dilution) * deepGate);
	const float headroom = max(0.0, InversionHeightMeters > 0.0 ? min(naturalHeadroom, InversionHeightMeters - depth) : naturalHeadroom);

	// Buoyant, well-supplied cores contribute more billow to the inlet mixture.
	const float arrested = InversionHeightMeters > 0.0 ? smoothstep(0.0, max(220.0, 0.45 * sourceScale), shallowDepth + ascent - InversionHeightMeters) : 0.0;
	const float growingSide = saturate(0.60 + 2.4 * (moisture - earlier));
	const float coreDensity = smoothstep(0.14, 0.56, footprint);
	const float deepCoreFloor = smoothstep(540.0, 1050.0, depth) * smoothstep(0.22, 0.55, footprint);
	const float cumulusBillow = max(0.68 * deepCoreFloor,
		lerp(0.50, 0.94, smoothstep(260.0, 1200.0, depth)) *
			lerp(0.72, 1.04, growingSide) * lerp(0.74, 1.0, coreDensity) *
			(1.0 - 0.80 * dilution) * (1.0 - 0.44 * arrested));
	const float billow = saturate(lerp(0.42 * instability, cumulusBillow, thermalBlend));

	// Anchor Cumulonimbus storms directly on the strongest active Alligator congestus cores.
	LowCloudParcel parcelState;
	parcelState.convectiveSupply = footprint * smoothstep(380.0, 1550.0, buoyantDepth + 0.50 * headroom) * smoothstep(0.35, 0.70, billow);
	parcelState.feederSite = max(parentCore, parcelState.convectiveSupply) * (0.45 + 0.55 * localBreadth) * lerp(0.55, 1.0, persistentMoisture);

	float4 column = footprint * float4(1.0, depth / 5700.0, billow, headroom / 5700.0);
	[branch] if (LiftedLayerDepthMeters > 0.0)
	{
		const float regionalHumidity = WeatherFbm2Fast(metres / 18000.0 + 0.15 * macroCurl, seed ^ 0x9bc5u, phase * 0.125, 0.54);
		const float humidity = lerp(regionalHumidity, persistentMoisture, 0.35);
		const float supplyFraction = smoothstep(0.12, 1.0, coverage * (0.5 + 0.5 * humidity));
		const float layer = supplyFraction * (LiftedLayerDepthMeters / 5700.0);
		column.x += (1.0 - column.x) * layer;
		column.y += (column.x - column.y) * layer;
		column.w *= 1.0 - layer;
	}
	parcelState.column = column;
	return parcelState;
}

float4 SamplePaintedColumn(float2 mapUV, float2 mapOrigin)
{
	const float2 uv = (mapUV - 0.5 + (mapOrigin - PaintOrigin) / SpanMeters) * PaintScale + 0.5;
	if (any(uv < 0.0) || any(uv >= 1.0))
		return 0.0;
	uint2 size;
	PaintedMap.GetDimensions(size.x, size.y);
	const float2 edge = 0.5 / size;
	float4 column = PaintedMap.SampleLevel(WeatherSampler, clamp(uv, edge, 1.0 - edge), 0);
	column.r = saturate(column.r);
	column.gb = clamp(column.gb, 0.0, column.r);
	column.a = (FieldFlags & PaintedConvectiveDepth) != 0u ? clamp(column.a, 0.0, column.r - column.g) : 0.0;
	// A moving or differently registered source can straddle an output
	// texel. Tend to dry air at its finite edge, preserving texel centres.
	const float2 fade = saturate(min(uv, 1.0 - uv) / edge);
	return column * (fade.x * fade.y);
}

float PaintedColumnStormSupply(float3 column)
{
	// Deep, turreted condensate is a proxy for a moist updraft. A continuous
	// deck can fill the shell without supplying a convective tower.
	const float2 depthAndBillow = column.gb / max(column.r, 1e-8);
	return column.r * smoothstep(450.0, 1800.0, 5700.0 * depthAndBillow.x) * smoothstep(0.44, 0.82, depthAndBillow.y);
}

float ParentSupply(float2 uv, float phase, bool locate)
{
	const float2 metres = (uv - 0.5) * SpanMeters;
	float ordinary;
	if ((FieldFlags & GenerateColumns) != 0u) {
		const LowCloudParcel parcel = GenerateLowColumn(metres, phase);
		ordinary = locate ? parcel.feederSite : parcel.convectiveSupply;
	} else {
		ordinary = GenerateBackgroundWeather(uv, metres, phase, Weather.x, false).x;
	}
	if (Shape.w <= 0.0)
		return ordinary;
	const float painted = (FieldFlags & ColumnPainting) != 0u ?
	                          PaintedColumnStormSupply(SamplePaintedColumn(uv, 0.0).rgb) :
	                          SamplePaintedWeather(uv).x;
	return lerp(ordinary, painted, Shape.w);
}

// Each group tracks one parent in the finite weather map.
groupshared float3 ParentCandidates[64];

float SampledFeederStrength(uint first)
{
	float areaMean = 0.0;
	[unroll] for (uint i = 0u; i < 12u; ++i)
		areaMean += ParentCandidates[first + i].z / 12.0;
	const float core = ParentCandidates[first + 12u].z;
	const float previousCore = ParentCandidates[first + 13u].z;
	const float feed = min(areaMean, 0.5 * (core + previousCore));
	// Keep the breadth of a sustained source after it passes the trigger.
	const float trigger = smoothstep(0.18, 0.45, feed) * smoothstep(0.28, 0.45, core);
	return trigger * lerp(0.65, 1.0, saturate(feed));
}

[numthreads(8, 8, 1)] void chooseRegionalStormParent(uint2 cell : SV_GroupID, uint2 tid : SV_GroupThreadID, uint index : SV_GroupIndex) {
	const float spacing = RegionalStormSpacing();
	const int2 id = RegionalStormFirstCell(spacing) + int2(cell);
	const float offset = StormAgeOffset(asuint(id));
	// An integral number of generations closes the 4096-unit weather clock.
	// At default development these individual cells last 30 to 54 minutes.
	const uint generations = 112u + uint(89.0 * RegionHash(id, Region.seed ^ 0xa4e1u));
	const float age = Phase * (generations / 4096.0) + offset;
	const uint cycle = uint(age) % generations;
	const float birth = frac((float(cycle) - offset) / generations) * 4096.0;
	const uint seed = Region.seed ^ Storm.z ^ (cycle * 0x85ebca6bu);
	const float2 jitter = float2(RegionHash(id, seed), RegionHash(id, seed ^ 0x37d91u));
	const float2 anchor = (float2(id) + lerp(0.18, 0.82, jitter)) * spacing;
	// At birth, locate a persistent feeder across the source footprint.
	// Offsets stay within the parent lattice cell even at maximum storm width.
	const float2 delta = ((float2(tid) + 0.5) * 0.25 - 1.0) * min(0.15 * spacing, 0.48 * StormWidth);
	const float2 probe = anchor + delta;
	const float4 air = RegionalEnvironment(probe, Region);
	const float moisture = RegionalCoverage(Weather.x, air.x, Region.strength);
	float feeder;
	if ((FieldFlags & GenerateColumns) != 0u) {
		const LowCloudParcel parcel = GenerateLowColumn(probe, birth);
		feeder = (1.0 - CoverageReduction) * max(parcel.convectiveSupply, parcel.feederSite * smoothstep(0.0, 0.18, moisture));
	} else {
		feeder = GenerateBackgroundWeather(RegionalDetailUV(probe, SpanMeters, Region), probe, birth, moisture).x;
	}
	const float weight = feeder * feeder * feeder;
	ParentCandidates[index] = float3(delta * weight, weight);
	GroupMemoryBarrierWithGroupSync();
	[unroll] for (uint stride = 32u; stride > 0u; stride >>= 1u)
	{
		if (index < stride)
			ParentCandidates[index] += ParentCandidates[index + stride];
		GroupMemoryBarrierWithGroupSync();
	}
	if (index == 0u) {
		const float3 sum = ParentCandidates[0];
		const float2 centre = anchor + sum.xy / max(sum.z, 1e-8);
		const float4 local = RegionalEnvironment(centre, Region);
		const float instability = saturate(0.5 + 0.5 * Weather.y + 2.0 * Weather.z * (local.w - 0.5));
		const float water = RegionalCoverage(Weather.x, local.x, Region.strength);
		const float feederStrength = smoothstep(0.08, 0.40, pow(max(sum.z, 0.0) / 64.0, 1.0 / 3.0));
		// Frontal ascent or strong local thermals can release buoyancy.
		// Convection controls triggering frequency and vigour within eligible air.
		const float release = max(local.z, feederStrength * instability);
		const float supply = smoothstep(0.0, 0.38, water) * feederStrength *
		                     smoothstep(0.32, 0.65, instability) * smoothstep(0.20, 0.62, release) *
		                     smoothstep(0.0, 0.32, Weather.w) * smoothstep(jitter.x * 0.78, jitter.x * 0.78 + 0.18, Weather.w);
		ParentOutput[cell + uint2(64, 0)] = float4(centre, supply, frac(age));
	}
}

	[numthreads(8, 8, 1)] void chooseStormParent(uint2 cell : SV_GroupID, uint2 tid : SV_GroupThreadID, uint index : SV_GroupIndex)
{
	const uint2 key = cell * 8u + tid;
	const float offsetAge = StormAgeOffset(cell);
	const uint generation = uint(0.125 * Phase + offsetAge) & 511u;
	const float birthPhase = frac((float(generation) - offsetAge) / 512.0) * 4096.0;
	const float2 jitter = float2(WeatherLattice(key, generation, Storm.z), WeatherLattice(key, generation, Storm.z ^ 0xb216fu));
	const float2 cells = StormGrid();
	// Follow the condensate maximum by successively narrowing a weighted
	// neighbourhood. A hard winner between two wet sites can jump kilometres
	// when their coverages cross during a slider edit.
	const float2 local = (float2(tid) + 0.25 + 0.5 * jitter) / 8.0;
	const float isolation = 1.0 - smoothstep(1.0, 2.0, max(cells.x, cells.y));
	// Reserve space around a single parent for the inflow and ice.
	const float probeMargin = lerp(0.08, 0.32, isolation);
	const float2 preferred = lerp(0.34, 0.66, float2(WeatherLattice(cell, generation, Storm.z), WeatherLattice(cell, generation, Storm.z ^ 0x217fu)));
	float2 site = 0.5;
	float radius = 0.41;
	const float cellTexels = 512.0 / min(cells.x, cells.y);
	const float2 cellMetres = SpanMeters / cells;
	const float outflowPhase = frac((birthPhase + 8.0 * 0.62) / 4096.0) * 4096.0;
	[loop] for (uint scale = 0u; scale < 5u && radius * cellTexels >= 1.0; ++scale)
	{
		const float2 probe = clamp(site + (2.0 * local - 1.0) * radius, probeMargin, 1.0 - probeMargin);
		const float2 uv = frac((cell + probe) / cells);
		const float water = ParentSupply(uv, outflowPhase, true);
		ParentCandidates[index].z = water;
		GroupMemoryBarrierWithGroupSync();
		const float flank = 0.25 * (ParentCandidates[index - min(tid.x, 1u)].z + ParentCandidates[index + min(7u - tid.x, 1u)].z +
									   ParentCandidates[index - 8u * min(tid.y, 1u)].z + ParentCandidates[index + 8u * min(7u - tid.y, 1u)].z);
		GroupMemoryBarrierWithGroupSync();
		const float probeSpacing = 0.25 * radius * min(cellMetres.x, cellMetres.y);
		const float localSupport = 1.0 - smoothstep(ParentProbeRadius(), 2.5 * ParentProbeRadius(), probeSpacing);
		float weight = pow(saturate(lerp(water, min(water, flank), 0.65 * localSupport)), 8.0);
		if (scale == 0u) {
			const float early = ParentSupply(uv, birthPhase, true);
			const float2 drift = probe - preferred;
			weight *= early * exp2(-16.0 * dot(drift, drift));
		}
		ParentCandidates[index] = float3((probe - site) * weight, weight);
		GroupMemoryBarrierWithGroupSync();
		[unroll] for (uint halfCount = 32u; halfCount > 0u; halfCount >>= 1u)
		{
			if (index < halfCount)
				ParentCandidates[index] += ParentCandidates[index + halfCount];
			GroupMemoryBarrierWithGroupSync();
		}
		site += ParentCandidates[0].xy / max(ParentCandidates[0].z, 1e-10);
		GroupMemoryBarrierWithGroupSync();
		radius *= 0.46;
	}
	site = (cell + site) / cells;
	// Two equal-area annuli distinguish a broad feeder from a single wet
	// texel. Sampling only the rim also rejects elongated but well-fed bases.
	const float age = frac(0.125 * Phase + offsetAge);
	// During decay a second set of lanes looks back to the outflow phase.
	// Seeking directly to a phase and running through it use the same history.
	const bool history = index >= 16u;
	const uint sampleIndex = index % 16u;
	if (index < 32u && sampleIndex < 14u && (!history || age > 0.76)) {
		float samplePhase = history ? outflowPhase : Phase;
		float2 sampleUV = site;
		if (sampleIndex < 12u) {
			const bool outer = sampleIndex >= 6u;
			const float angle = (float(sampleIndex % 6u) + (outer ? 0.5 : 0.0)) * 1.04719755;
			sampleUV += float2(cos(angle), sin(angle)) * (outer ? 0.8660254 : 0.5) * ParentProbeRadius() / SpanMeters;
		} else if (sampleIndex == 13u) {
			samplePhase = frac((samplePhase - min(8.0 * age, 1.0)) / 4096.0) * 4096.0;
		}
		ParentCandidates[index].z = ParentSupply(frac(sampleUV), samplePhase, false);
	}
	GroupMemoryBarrierWithGroupSync();
	if (index == 0u) {
		const float2 border = min(site, 1.0 - site) * cells;
		const float availability = smoothstep(0.0, 0.12, min(border.x, border.y));
		const float humidity = ConvectiveSystems.SampleLevel(WeatherSampler, site, 3);
		const float current = availability * SampledFeederStrength(0u) * StormSupplyFactor(cell, Phase, humidity, isolation);
		float exportSupply = 0.0;
		if (age > 0.76) {
			const float past = availability * SampledFeederStrength(16u) * StormSupplyFactor(cell, outflowPhase, humidity, isolation);
			exportSupply = past * smoothstep(0.50, 0.62, 0.62 * StormDevelopmentRate(past));
		}
		ParentOutput[cell] = float4(site, current, exportSupply);
	}
}

float4 GenerateStormWeather(float2 uv)
{
	const float2 border = min(uv, 1.0 - uv);
	const float fade = smoothstep(0.005, 0.12, min(border.x, border.y));
	if (fade <= 0.0)
		return 0.0;
	const float breakup = ConvectiveSystems.SampleLevel(WeatherSampler, uv + float2(0.41, 0.23), 0);
	const float4 storm = GenerateConvection(uv, breakup, false);
	return float4(storm.x * fade, storm.x > 0.0 ? storm.y : 0.0, storm.zw * fade);
}

float4 AccumulateWeather(float4 field, Texture2D<float4> previous, uint2 pixel)
{
	if ((FieldFlags & HasPreviousWeather) == 0u) {
		field.xz *= Weight;
		return field;
	}
	const float4 prior = previous.Load(int3(pixel, 0));
	return MixWeather(prior, field, prior.xz, field.xz * Weight);
}

[numthreads(8, 8, 1)] void main(uint2 pixel : SV_DispatchThreadID) {
	uint2 size;
	WeatherMap.GetDimensions(size.x, size.y);
	if (any(pixel >= size))
		return;

	const float2 windowUV = (float2(pixel) + 0.5) / size;
	const float2 metres = ProfileOrigin + (float2(pixel) + 0.5 - 0.5 * size) * (ProfileSpan / size);
	const float2 uv = Region.strength > 0.0 || any(ProfileOrigin != 0.0) || any(ProfileSpan != SpanMeters) ? metres / SpanMeters + 0.5 : windowUV;
	float4 field = 0.0;
	[branch] if (Shape.w < 1.0)
	{
		[branch] if ((FieldFlags & GenerateColumns) == 0u)
		{
			float amount = Weather.x;
			float2 detailUV = frac(uv);
			if (Region.strength > 0.0) {
				amount = RegionalCoverage(amount, RegionalEnvironment(metres, Region).x, Region.strength);
				detailUV = RegionalDetailUV(metres, SpanMeters, Region);
			}
			field.xy = GenerateBackgroundWeather(detailUV, metres, Phase, amount);
		}
		if (GenerateStorm != 0u) {
			float4 storm = 0.0;
			if (Region.strength < 1.0)
				storm = GenerateStormWeather(uv);
			if (Region.strength > 0.0) {
				const float breakup = ConvectiveSystems.SampleLevel(WeatherSampler, uv + float2(0.41, 0.23), 0);
				const float4 cell = GenerateConvection(uv, breakup, true);
				const float2 contributions = float2((1.0 - Region.strength) * storm.x, Region.strength * cell.x);
				const float total = contributions.x + contributions.y;
				storm = float4(total, lerp(storm.y, cell.y, contributions.y / max(total, 1e-10)), lerp(storm.zw, cell.zw, Region.strength));
			}
			field.zw = storm.xy;
			// RG carries the low feeder even when the ordinary background
			// lives entirely in the column atlas. Preserve signed rain decks.
			const float feed = storm.z;
			const float localType = storm.w / max(feed, 1e-6);
			const float joined = max(field.x, feed);
			field.x = joined + 0.44 * (1.0 - joined) * min(field.x, feed);
			if (field.y >= 0.0)
				field.y = lerp(field.y, max(field.y, localType), smoothstep(0.0, 0.64, feed / max(field.x, 1e-6)));
		}
	}
	[branch] if ((FieldFlags & ColumnPainting) != 0u)
		field.xz *= 1.0 - Shape.w;
	else if (Shape.w > 0.0)
	{
		const float4 painted = SamplePaintedWeather(uv);
		field = Shape.w == 1.0 ? painted : MixWeather(field, painted, field.xz * (1.0 - Shape.w), painted.xz * Shape.w);
	}
	WeatherMap[pixel] = AccumulateWeather(field, PreviousMap, pixel);
}

	[numthreads(8, 8, 1)] void accumulateColumnWeather(uint2 pixel : SV_DispatchThreadID)
{
	uint2 size;
	WeatherMap.GetDimensions(size.x, size.y);
	if (any(pixel >= size))
		return;

	const float2 windowUV = (float2(pixel) + 0.5) / size;
	const float2 metres = (float2(pixel) + 0.5 - 0.5 * size) * (SpanMeters / size) + ColumnOrigin;
	float4 column = 0.0;
	if ((FieldFlags & ColumnPainting) != 0u)
		column = Shape.w * SamplePaintedColumn(windowUV, ColumnOrigin);
	[branch] if ((FieldFlags & GenerateColumns) != 0u && Shape.w < 1.0)
		column += (1.0 - Shape.w) * GenerateLowColumn(metres, Phase).column;
	// An unbound previous texture reads as zero on D3D11.
	WeatherMap[pixel] = column * Weight + PreviousMap.Load(int3(pixel, 0));
}
