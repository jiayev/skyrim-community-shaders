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
	float2 ColumnSpacing;              // World metres per cell for the mixed low-cloud layout.
	float2 ColumnOrigin, PaintOrigin;  // Centres in wind-relative metres.
	float2 PaddingBeforeLift;
	float LiftedLayerDepthMeters;
	float3 RegionAlignment;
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

// X is the signed distance to the nearest cell edge. Y is the difference
// between the two nearest signed distances; it vanishes on their shared seam.
float2 StratocumulusFootprints(float2 uv, uint2 grid, uint seed, float phase)
{
	const float2 p = frac(uv) * grid;
	const int2 origin = int2(p);
	// Outside this signed distance a site has no influence. Even the
	// largest site beyond the 3x3 neighbourhood is farther away.
	float nearest = 0.54;
	float secondNearest = 0.54;
	const uint epoch = uint(phase);
	const float t = smoothstep(0.0, 1.0, frac(phase));
	[unroll] for (int y = -1; y <= 1; ++y)
	{
		[unroll] for (int x = -1; x <= 1; ++x)
		{
			const int2 offset = int2(x, y);
			const uint2 id = uint2(origin + offset + int2(grid)) % grid;
			const float2 centre = 0.18 + 0.64 * float2(WeatherLattice(id, 0u, seed), WeatherLattice(id, 0u, seed ^ 0x39f73u));
			const float size = WeatherLattice(id, 0u, seed ^ 0x6f2b9u);
			const float growth = lerp(WeatherLattice(id, epoch, seed ^ 0x1d55bu), WeatherLattice(id, epoch + 1u, seed ^ 0x1d55bu), t);
			const float2 delta = frac(p) - offset - centre;
			const float distance = length(delta) - (0.22 + 0.31 * size + 0.10 * growth);
			if (distance < nearest) {
				secondNearest = nearest;
				nearest = distance;
			} else {
				secondNearest = min(secondNearest, distance);
			}
		}
	}
	return float2(nearest, secondNearest - nearest);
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

float2 GenerateStratocumulus(float2 uv, float2 rough, float wet, float phase, float amount)
{
	const float grain = Fragments.SampleLevel(WeatherSampler, uv, 1) - 0.50;
	const float edge = Shape.x - 0.18;
	// Bend a whole bank over several cells. A separate, shorter displacement
	// deforms the edges without scattering the cloud groups.
	const uint3 patternSeeds = uint3(0x31de7u, 0x64b2bu, 0xf8593u);
	const uint seed = Base.z ^ patternSeeds[Base.w];
	const float2 bend = float2(WeatherSlice(uv, uint2(3, 3), 0u, seed ^ 0x218dbu),
							WeatherSlice(frac(uv + 0.37), uint2(2, 3), 0u, seed ^ 0x7372du)) -
	                    0.5;
	const float2 flow = uv + 0.16 * bend;
	const float supply = 0.5 + 0.70 * (WeatherField(frac(flow), uint2(3, 2), seed ^ 0x198d3u, phase) -
										  WeatherField(frac(flow + float2(0.37, 0.5)), uint2(3, 2), seed ^ 0x198d3u, phase));
	float cover;
	float structure;
	[branch] if (Base.w == 2u)
	{
		// Broad bands organise packets of shorter crests. Their directions and spacing differ.
		const float angle = 6.2831853 * WeatherLattice(0u, 0u, seed);
		const float crossing = lerp(1.09, 1.70, WeatherLattice(0u, 1u, seed));
		const float2 fineUV = uv + 0.17 * bend + (0.38 * rough + 0.33 * grain) / Base.xy;
		const float carrier = StratocumulusBand(fineUV, Base.xy * 1.58, angle, 0.29, seed);
		const float swell = StratocumulusBand(flow, Base.xy * 0.32, angle + crossing, 0.29, seed ^ 0xcc45bu);
		const float pack = smoothstep(-0.67, 0.81, swell + 0.74 * (supply - 0.5));
		const float bank = smoothstep(0.12, 0.63, supply + 0.36 * wet);
		const float tips = StratocumulusBand(fineUV + 0.26 * rough / Base.xy, Base.xy * 2.6, angle + 0.19, 0.39, seed ^ 0xdd7a3u);
		// In part of the deck a longer, coherent wave train modulates the cellular background.
		const float packet = smoothstep(0.50, 0.84, supply + 0.38 * wet);
		// Integer wave counts close across the weather tile. Bend the fronts by
		// a fraction of a wavelength, independent of the size of the map.
		const int2 waveVector = int2(round(float2(cos(angle), sin(angle)) * Base.xy));
		const float wavePhase = dot(uv, waveVector) + 0.72 * bend.x + 0.28 * rough.y;
		const float wave = cos(6.2831853 * wavePhase);
		const float ripples = (carrier + 0.37 * tips) * (0.062 + 0.21 * pack) * lerp(0.65, 1.15, bank);
		cover = (0.79 + 0.085 * swell + (0.22 + 0.28 * packet) * wave + ripples + 0.23 * wet + 0.24 * grain) * lerp(0.77, 1.0, bank) +
		        1.30 * (amount - 0.75) + 0.16 * edge;
		structure = -0.40 + bank * (0.22 + 0.21 * swell + 0.30 * packet * wave + (0.26 + 0.52 * pack) * carrier + 0.19 * rough.y) + 0.26 * wet;
	}
	else if (Base.w == 1u)
	{
		const float2 drift = float2(WeatherSlice(frac(flow), Base.xy, 0u, seed ^ 0x31a9u),
								 WeatherSlice(frac(flow), Base.xy, 0u, seed ^ 0x8234u)) -
		                     0.5;
		const float2 pocketUV = flow + (0.40 * drift + 0.39 * rough + 0.19 * grain) / Base.xy;
		const float2 pocket = StratocumulusFootprints(pocketUV, Base.xy, seed, phase);
		const float rim = 1.0 - smoothstep(0.02, 0.54, pocket.y);
		const float wall = rim * smoothstep(-0.40, -0.04, pocket.x + 0.16 * (supply - 0.5));
		const uint2 smallCells = min(Base.xy * 2u, 96u);
		const float2 small = StratocumulusFootprints(flow + 0.46 * rough / smallCells, smallCells, seed ^ 0x794d7u, phase);
		const float smallWall = (1.0 - smoothstep(0.0, 0.55, small.y)) * smoothstep(-0.28, 0.16, small.x);
		const float heads = ThermalCoverage(uv + (0.32 * drift + 0.16 * rough) / smallCells, min(4u * Base.xy, 96u), seed ^ 0x4a517u);
		const float feeding = smoothstep(0.24, 0.84, supply + 0.42 * wet + 0.22 * rough.y);
		const float wallFeed = WeatherField(frac(pocketUV), min(Base.xy * 2u, 64u), seed ^ 0xd9341u, phase);
		// Smaller, broken arcs extend into a pocket where moisture reaches it.
		const float young = smallWall * (0.05 + 0.44 * feeding);
		const float walls = max(wall * (0.78 + 0.22 * smallWall), young);
		// Compact cloud heads interrupt the bright crest while the thinner shared wall persists.
		const float tufts = WeatherSlice(frac(pocketUV), min(8u * Base.xy, 128u), 0u, seed ^ 0x7e15bu);
		const float crest = heads * smoothstep(0.16, 0.82, tufts + 0.31 * grain);
		cover = 0.04 + walls * (0.20 + 0.18 * heads + 0.20 * crest + (0.22 + 0.34 * heads + 0.38 * crest) * smoothstep(0.28, 0.80, wallFeed) + 0.46 * grain) +
		        0.14 * wet + 0.09 * (feeding - 0.45) + 0.15 * heads * smallWall * (1.0 - wall) + 1.30 * (amount - 0.61) + 0.20 * edge;
		// Cloud detrained from the active rim spreads into a shallower shelf.
		// Its reach varies with the supply at the rim, leaving dry centres open.
		const float skirt = (1.0 - smoothstep(0.10, 0.82, pocket.y)) * smoothstep(-0.48, -0.14, pocket.x + 0.22 * (feeding - 0.5));
		const float shelf = skirt * lerp(0.26, 0.68, smoothstep(0.22, 0.80, wallFeed + 0.32 * wet));
		cover += (1.0 - saturate(cover)) * shelf;
		// Active rims grow slightly deeper than the thin detrained shelves flanking them.
		structure = 0.72 * (walls - 0.42) + 0.55 * (heads - 0.45) - 0.48 * shelf * (1.0 - walls);
	}
	else
	{
		// Filled cell centres share a cloud deck. Moist seams remain cloudy; dry seams open first.
		const uint2 plates = max(2u, (Base.xy + 1u) / 2u);
		const float2 plate = StratocumulusFootprints(flow + (0.54 * rough / plates), plates, seed, phase);
		const float interior = smoothstep(0.010, 0.30, plate.y);
		const float dry = smoothstep(0.16, 0.82, 0.95 - supply - 0.62 * wet);
		const float joining = smoothstep(-0.04, 0.30, plate.x);
		const float trough = (1.0 - interior) * (0.30 + 0.64 * dry) * (0.50 + 0.50 * joining);
		const uint2 fineCells = min(8u * Base.xy, 96u);
		const float angle = 6.2831853 * WeatherLattice(0u, 0u, seed);
		const float2 fineUV = uv + 0.09 * bend + (0.81 * rough + 0.49 * grain) / fineCells;
		const float lobes = StratocumulusBand(fineUV, 1.20 * fineCells, angle, 0.36, seed);
		const float tips = StratocumulusBand(fineUV + 0.36 * rough / fineCells, 2.45 * fineCells, angle - 0.21, 0.48, seed ^ 0xdd7a3u);
		const float ripples = lobes + 0.59 * tips;
		// Broad filled cells keep rounded interiors in the moist part of a bank.
		const float rippleStrength = 0.031 + 0.092 * dry + 0.077 * (1.0 - interior);
		const float heads = ThermalCoverage(flow + 0.26 * rough / Base.xy, min(2u * Base.xy, 96u), seed ^ 0x794d7u);
		cover = 0.93 + 0.064 * interior + (0.16 + 0.14 * interior) * (heads - 0.59) + 0.30 * wet + 0.41 * grain - trough + 0.12 * rough.y + rippleStrength * ripples +
		        1.45 * (amount - 0.91) + 0.19 * edge;
		const float bank = smoothstep(0.48, 0.86, supply + 0.39 * wet + 0.17 * (interior - 0.5));
		structure = -0.15 + bank * (0.15 + 0.68 * heads + 0.32 * lobes) + 0.12 * wet - 0.35 * trough;
	}
	return float2(saturate(cover) * smoothstep(0.0, 0.20, amount), ApplyWeatherTypeSpread(structure));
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

float3 GenerateConvection(float2 uv, float breakup, bool regional)
{
	const float2 cells = StormGrid();
	const int2 activeCells = int2(ceil(cells));
	const float isolation = 1.0 - smoothstep(1.0, 2.0, max(cells.x, cells.y));
	const float2 metres = (uv - 0.5) * SpanMeters;
	const float spacing = regional ? RegionalStormSpacing() : 1.0;
	const float2 grid = regional ? metres / spacing : uv * cells;
	const int2 firstCell = regional ? RegionalStormFirstCell(spacing) : 0;
	const int2 cell = int2(floor(grid));
	const float2 flow = Organization.xy * (regional ? smoothstep(0.5, 10.0, ShearSpeed) : 1.0);
	const float outflowMoisture = ConvectiveSystems.SampleLevel(WeatherSampler, uv, 0);
	float matureCover = 0.0, matureTower = 0.0;
	float youngCover = 0.0, youngType = 0.0;
	float precursor = 0.0;
	// Each anvil belongs to an active parent updraft. Sample moisture at the
	// parent centre so a displaced canopy cannot become a second tower.
	const int2 neighbors = regional ? int2(1, 1) : min(activeCells - 1, int2(ceil((2.4 * StormWidth + AnvilLength * Organization.w) * cells / SpanMeters)));
	[loop] for (int y = -neighbors.y; y <= neighbors.y; ++y)
	{
		[loop] for (int x = -neighbors.x; x <= neighbors.x; ++x)
		{
			const int2 candidate = cell + int2(x, y);
			if (!regional && (any(candidate < 0) || any(candidate >= activeCells)))
				continue;
			const uint2 id = uint2(candidate);
			const uint shapeSeed = regional ? Storm.z ^ Region.seed : Storm.z;
			const float2 jitter = float2(WeatherLattice(id, 0, shapeSeed), WeatherLattice(id, 0, shapeSeed ^ 0x37d91u));
			const int2 cache = regional ? candidate - firstCell + int2(64, 0) : candidate;
			const float4 parent = StormParents.Load(int3(cache, 0));
			if ((regional ? parent.z : max(parent.z, parent.w)) <= 0.0)
				continue;
			const float2 separation = metres - parent.xy;
			const float support = regional ? 1.0 - smoothstep(0.82, 1.0, length(separation) / spacing) : 1.0;
			if (support <= 0.0)
				continue;
			const float age = regional ? parent.w : frac(Phase * 0.125 + StormAgeOffset(id));
			const float supply = regional ? parent.z : max(parent.z, parent.w * smoothstep(0.76, 0.84, age));
			if (supply <= 0.0)
				continue;
			const float activeFraction = parent.z / supply;
			const float2 anchor = regional ? parent.xy / SpanMeters + 0.5 : parent.xy;
			const float2 delta = regional ? (metres - parent.xy) / StormWidth : (uv - anchor) * SpanMeters / StormWidth;
			// A weakly supplied thermal can spend its whole life below the
			// ice level. Give it time to deepen before it can export any ice.
			// A sustained moist parent can reach the inversion over a range of
			// supply strengths. Further supply broadens the core and feeds outflow.
			const float development = age * StormDevelopmentRate(supply);
			const float rise = smoothstep(0.31, 0.50, development);
			const float fall = activeFraction * (1.0 - smoothstep(0.76, 0.90, age));
			const float life = rise * fall;
			const float vigor = supply * life;
			// Moist ascent first deepens an existing ordinary cumulus on its
			// own footprint. The glaciated extension follows later in BA.
			const float ascent = activeFraction * smoothstep(0.02, 0.31, development) * (1.0 - smoothstep(0.90, 1.0, age));
			const float2 tilt = Organization.xy * min(0.42, 0.5 * ShearSpeed * 4300.0 / (8.0 * StormWidth));
			const float2 upperFeeder = delta - tilt * 0.45 * ascent;
			const float plume = exp2(-dot(upperFeeder, upperFeeder) / lerp(0.022, 0.11, ascent));
			precursor = max(precursor, support * smoothstep(0.0, 0.42, supply) * ascent * plume *
										   (1.0 - smoothstep(0.38, 0.64, length(delta))));
			// Outflow begins after the rooted ice tower reaches its mature
			// profile (A = -1 and +1 meet at the same physical height).
			const float maturity = smoothstep(0.50, 0.62, development);
			// Ice already exported aloft disperses later than the active updraft.
			const float retainedIce = maturity * (1.0 - smoothstep(regional ? 0.90 : 0.84, 1.0, age));
			if (vigor <= 0.0 && retainedIce <= 0.0)
				continue;
			// The cross-sectional area of a rounded thermal grows gradually as its
			// turret rises, broadening rapidly only as it approaches the tropopause.
			// A glaciated cell loses condensate as its supply fades. Its ice
			// outflow does not retract into a growing liquid turret again.
			const float area = supply * rise * lerp(0.45, 1.0, smoothstep(0.35, 1.0, rise));
			const float matureRadius = lerp(0.32, 0.60, Shape.z) * lerp(0.90, 1.53, jitter.y);
			// Glaciation starts across the existing turret. Its sampled flanks
			// set the source width before deep ice and outflow spread beyond it.
			const float liquidRadius = min(0.35 * matureRadius, ParentProbeRadius() / StormWidth * lerp(0.55, 1.40, saturate(parent.z)));
			const float radius = sqrt(lerp(liquidRadius * liquidRadius, matureRadius * matureRadius, area));
			const float roughEdge = 0.08 * (breakup - 0.5);
			// Younger thermals grow alongside the mature column at unequal
			// heights. They feed the same canopy without duplicating its peak.
			const float angle = 6.2831853 * WeatherLattice(id, 0, shapeSeed ^ 0x90673u);
			const float2 axis = float2(cos(angle), sin(angle));
			const float2 centre = delta + 0.15 * radius * axis;
			const float coreDistance2 = dot(centre, centre) / (radius * radius);

			// Preserve a broad, upright liquid core under the spreading ice.
			const float2 side = float2(-axis.y, axis.x);
			const float primary = sqrt(saturate(1.0 - coreDistance2));
			// New thermals form along the inflow side of the cluster. Their
			// unequal radii and spacing survive projection from the ground.
			const float2 inflow = regional ? -flow : 0.0;
			const float2 flank = delta - radius * ((regional ? 1.1 + 0.8 * jitter.x : 0.91) * axis + 0.35 * side + inflow);
			const float2 growing = delta + radius * (0.61 * axis + (regional ? 1.10 + 0.60 * jitter.y : 0.93) * side - inflow);
			const float reach = max(0.5, AnvilLength / StormWidth * Organization.w * max(maturity, vigor));
			const float2 wind = length(flow) > 0.001 ? normalize(flow) : axis;
			const float along = dot(delta, wind);
			const float2 lateral = delta - along * wind;
			const float width = 1.23 * radius + lerp(0.18, regional ? 0.83 : 0.60, maturity);
			const float drift = 0.47 * reach * maturity * saturate(length(flow));
			const float2 advected = lateral / width + (along - drift) * wind / (along > drift ? max(reach - drift + 0.40 * width, width) : 0.53 * width + drift);
			const float2 capPosition = lerp(delta / width, advected, saturate(length(flow)));
			const float rim = length(capPosition);
			const float mixing = smoothstep(0.22, 0.95, rim);
			const float2 direction = capPosition / max(rim, 0.5);
			const float azimuth = dot(direction, axis);
			const float across = dot(direction, float2(-axis.y, axis.x));
			const float alongSquared = azimuth * azimuth;
			// Broad lobes on the spreading shoulder, oriented per parent updraft.
			const float lobes = 0.10 * azimuth * (4.0 * alongSquared - 3.0) +
			                    0.05 * across * (16.0 * alongSquared * alongSquared - 12.0 * alongSquared + 1.0);
			const float outflowEdge = 0.36 * (0.5 - outflowMoisture) + isolation * 0.24 * (0.5 - breakup);
			// Advected condensate forms streaks along the outflow. Measure the
			// fluctuations in the parent's frame so each anvil keeps its scale.
			const float2 crosswind = float2(-wind.y, wind.x);
			const float2 offsetMetres = float2(along, dot(delta, crosswind)) * StormWidth;
			const float2 filaments = offsetMetres / float2(5600.0, 1200.0) + jitter;
			const float streaks = ConvectiveSystems.SampleLevel(WeatherSampler, filaments, 0);
			const float pockets = ConvectiveSystems.SampleLevel(WeatherSampler, 0.47 * filaments + anchor, 0);
			const float fray = mixing * (0.58 * (streaks - 0.5) + 0.36 * (pockets - 0.5));
			const float coverAtRim = 1.0 - smoothstep(0.16, 1.23 + 0.18 * Shape.y, rim + fray + mixing * (roughEdge / reach + outflowEdge - lobes));
			const float dilute = lerp(1.0, lerp(0.42, 0.90, streaks), smoothstep(0.08, 0.68, rim));
			const float cap = retainedIce * smoothstep(0.02, 0.36, supply) * lerp(regional ? 0.81 : 0.64, 1.0, vigor) * coverAtRim * dilute;
			const float parentEdge = 1.0 - smoothstep(1.75, 2.4, length(delta));
			// Keep the rising Cb calvus dome-shaped around the main updraft with
			// lower flanking turrets rather than a wide flat-topped cylinder.
			const float flankScale = lerp(0.62, 0.84, maturity);
			const float growScale = lerp(0.52, 0.75, maturity);
			const float coreFalloff = lerp(1.10, 0.66, maturity);
			const float footprint = parentEdge * max(exp2(-coreFalloff * coreDistance2), max(
																							 flankScale * exp2(-1.15 * dot(flank, flank) / (radius * radius)), growScale * exp2(-1.60 * dot(growing, growing) / (radius * radius))));
			// Feed the rounded edge profile with fresh outflow. The outer,
			// depleted part of the same canopy blends into the low trail type.
			const float2 upper = centre - min(0.8 * radius, 0.5 * ShearSpeed * 8000.0 / (14.0 * StormWidth)) * flow;
			const float deepFeed = exp2(-dot(upper, upper) / (lerp(0.68, 0.90, maturity) * radius * radius));
			const float column = max(exp2(-coreDistance2) * (0.94 + 0.06 * primary), 0.88 * deepFeed);
			const float sideFeed = exp2(-dot(flank, flank) / (1.40 * radius * radius));
			const float secondaryFeed = exp2(-dot(growing, growing) / max(0.62 * radius * radius, 1e-6));
			const float shoulder = regional ? (1.0 - column) * max((0.68 + 0.15 * jitter.x) * sideFeed,
																   (0.55 + 0.19 * jitter.y) * secondaryFeed) :
			                                  0.41 * (1.0 - column) * sideFeed;
			const float feederType = parentEdge * (column + shoulder);
			// Ramp core coverage smoothly while the rooted tower is still submerged
			// inside the congestus precursor, then deepen the profile height via A in [-1, 0).
			const float bodyFade = smoothstep(0.0, 0.14, rise);
			const float body = bodyFade * fall * lerp(0.84, 1.0, smoothstep(0.0, 0.66, vigor)) *
			                   max(footprint, 0.81 * deepFeed) * smoothstep(0.18, 0.56, feederType);
			const float localCover = support * max(body, cap);
			if (maturity > 0.0) {
				// The rooted flank below the ice shoulder retains a column of
				// condensate; detached outflow locations follow the trail profile.
				const float rootedType = lerp(feederType, 1.0, 0.58 * sideFeed * smoothstep(0.10, 0.64, body));
				// The first ice beyond the tower is already an elevated sheet.
				// Within the tower start at A=1 to meet the rising core continuously.
				const float towerFraction = saturate(body / max(cap, 1e-6));
				const float growingType = lerp(rootedType, 1.0, (1.0 - maturity) * towerFraction);
				// Once ascent dies, even the former core only carries the elevated ice profile.
				const float sourceType = growingType - (1.0 - fall) * max(0.0, growingType - 0.5);
				matureCover = max(matureCover, localCover);
				matureTower = max(matureTower, sourceType * localCover);
			} else if (localCover > 0.0) {
				// Keep the rising Cb calvus dome-shaped around the central updraft,
				// flattening naturally into A = -1 as the tower reaches the tropopause lid.
				const float dome = lerp(smoothstep(0.18, 0.95, feederType), 1.0, smoothstep(0.76, 1.0, rise));
				const float heightStage = rise * lerp(0.55, 1.0, dome);
				const float coreA = -lerp(0.18, 1.0, heightStage);
				if (localCover > youngCover) {
					youngCover = localCover;
					youngType = coreA;
				}
			}
		}
	}
	const float cover = max(matureCover, youngCover);
	const float type = matureCover >= youngCover ? matureTower / max(matureCover, 1e-8) : youngType;
	return float3(cover, type, precursor);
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

float2 GenerateBackgroundWeather(float2 uv, float phase, float amount)
{
	float4 inputs;
	float moisture, secondaryCoverage, feederRadius, evolution;
	float2 thermalUV;
	const float2 ordinary = OrdinaryCumulus(uv, inputs, moisture, secondaryCoverage, thermalUV, feederRadius, evolution, phase, amount);
	float coverage = ordinary.x, baseType = ordinary.y;
	coverage = lerp(coverage, 0.83 + 0.17 * saturate(moisture + evolution), smoothstep(0.90, 1.0, amount));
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
	[branch] if (Organization.z > 0.0)
	{
		const float2 deck = GenerateStratocumulus(uv, inputs.xy - 0.5, moisture - 0.5 + evolution, phase, amount);
		const float secondaryDeck = secondaryCoverage * (0.97 * smoothstep(0.0, 0.20, amount));
		coverage = lerp(coverage, max(deck.x, secondaryDeck), Organization.z);
		baseType = lerp(baseType, deck.y, Organization.z);
	}
	[branch] if (RegionalCoverageStrength > 0.0)
	{
		const float regionalMoisture = WeatherField(uv, RegionalCells.xx, Base.z ^ 0x976e21b7u, phase);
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

float ColumnBand(float2 p, uint seed, uint epoch = 0u)
{
	const uint2 cell = asuint(int2(floor(p)));
	const float2 t = smoothstep(0.0, 1.0, frac(p));
	const float a = lerp(WeatherLattice(cell, epoch, seed), WeatherLattice(cell + uint2(1, 0), epoch, seed), t.x);
	const float b = lerp(WeatherLattice(cell + uint2(0, 1), epoch, seed), WeatherLattice(cell + 1u, epoch, seed), t.x);
	return lerp(a, b, t.y);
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

// Sample moisture on fixed world lattices. All cloud boundaries are
// crossings of the local condensation threshold on this continuous field.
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
	const float region = ColumnBand(metres / 7300.0, seed);
	const float instability = saturate(0.5 + 0.5 * Weather.y + 2.0 * Weather.z * (region - 0.5) + instabilityBias);
	const float2 p = metres / ColumnSpacing;
	const float eddySpacing = 620.0;
	const float2 bend = float2(ColumnBand(p * 0.78, seed ^ 0x38a1u), ColumnBand(p * 0.78, seed ^ 0x157bu)) - 0.5;
	const float2 parcel = p + 1.35 * bend;
	const float2 across = float2(0.8 * parcel.x + 0.6 * parcel.y, -0.6 * parcel.x + 0.8 * parcel.y);
	const float broad = ColumnBand(parcel, seed ^ 0x17d3u);
	const float cluster = ColumnBand(2.36 * across, seed ^ 0x94d7u);
	const float curl = ColumnBand(metres / eddySpacing + bend, seed ^ 0x4673u);
	const float2 fringeAxis = float2(0.6 * metres.x + 0.8 * metres.y, -0.8 * metres.x + 0.6 * metres.y);
	const float fringe = ColumnBand(fringeAxis / 270.0 + bend, seed ^ 0x7af3u);
	const float moistureSpacing = 3200.0;
	const float2 supply = metres / moistureSpacing + 47.36;
	const float moisture = ColumnMoisture(supply, seed ^ 0xad9bu, phase);
	const float previousPhase = (phase < 0.35 ? phase + 4096.0 : phase) - 0.35;
	const float earlier = ColumnMoisture(supply, seed ^ 0xad9bu, previousPhase);

	// A moist layer stays connected. Shallow mixing gathers water along
	// sinuous convergence bands. Deeper mixing favours broad moist updrafts.
	const float plume = 0.51 * broad + 0.30 * cluster + 0.19 * curl;
	const float convergence = 1.0 - smoothstep(0.02, 0.33, abs(broad - cluster + 0.35 * (curl - 0.5)));
	const float sheet = 0.68 + 0.48 * (plume - 0.5);
	const float bank = lerp(sheet, 0.21 + 0.53 * convergence + 0.24 * plume, smoothstep(0.08, 0.45, instability));
	const float support = lerp(bank, 0.43 + 1.65 * (plume - 0.5), smoothstep(0.34, 0.70, instability));
	const float threshold = lerp(1.06, 0.22, coverage);
	const float cap = smoothstep(0.45, 0.94, instability);
	const float persistentMoisture = min(earlier, moisture);
	// A broad feeder supplies the lower cloud, while smaller thermals rise
	// out of it. Only a surplus sustained across the feeder can survive the
	// lateral mixing accumulated during a deep ascent.
	const float reserve = 0.54 + 0.92 * (broad - 0.5) + 0.30 * (cluster - 0.5) + 0.42 * (persistentMoisture - 0.5);
	const float edgeWater = support + 0.43 * (moisture - 0.5) + 0.14 * (fringe - 0.5);
	const float lowerCloud = reserve + 0.025 + 0.10 * (curl - 0.5) + 0.07 * (fringe - 0.5);
	const float parcelSpacing = min(ColumnSpacing.x, ColumnSpacing.y);
	const float sourceScale = min(moistureSpacing, parcelSpacing);
	const float mixingLength = sourceScale * (2.2 + 3.2 * cluster * persistentMoisture);
	const float sustainedRise = mixingLength * max(0.0, reserve - threshold);
	const float ceiling = cap * cap * 4900.0;
	// Within a fair-weather bank, rising eddies share a humidity reservoir.
	// The intervening descending air can stay clear even over a moist region.
	const float clusterWater = 0.46 + 0.30 * (broad - 0.5) + 0.75 * (cluster - 0.5) + 0.33 * (moisture - 0.5);
	const float pulseWater = clusterWater + 0.80 * (curl - 0.5) + 0.14 * (fringe - 0.5);
	const float localWater = lerp(edgeWater, pulseWater, smoothstep(0.23, 0.54, instability));
	const float sourceStrength = 1.0 - CoverageReduction;
	// With room for ascent over several local eddies, deep convection can
	// draw on their common reservoir. Its coverage still needs moist air.
	const float sharedBase = smoothstep(0.80 * sourceScale, 1.45 * sourceScale, ceiling * sourceStrength);
	const float water = lerp(localWater, edgeWater + cap * max(0.0, lowerCloud - edgeWater), sharedBase);
	const float footprint = sourceStrength * smoothstep(threshold - Shape.x, threshold + Shape.x, water) * smoothstep(0.0, 0.24, coverage);
	const float feederWidth = max(broad - 0.32, 0.0) * parcelSpacing;
	const float widthSupport = smoothstep(160.0, 1000.0, feederWidth);
	// Anchor a storm generation to persistent broad feeders in preferentially
	// unstable regions. Changes to bulk weather grow or weaken the same cell.
	LowCloudParcel parcelState;
	parcelState.feederSite = widthSupport * plume * lerp(0.25, 1.0, region) * lerp(0.5, 1.0, persistentMoisture);
	// The inversion and the feeder set the rise available to a thermal.
	// A dry opening between thermals removes condensate locally without
	// forcing the inversion itself to dip to the ground.
	const float parcelLayer = smoothstep(0.30, 0.59, instability) * (1.0 - sharedBase);
	const float riseSupply = lerp(footprint, sourceStrength, parcelLayer);
	const float shallowDepth = smoothstep(0.0, 0.74, riseSupply) * (100.0 + 320.0 * instability * support + 140.0 * moisture);
	// When only a small eddy reaches saturation, its source width limits
	// its rise. Moisture supported on the cluster scale admits larger heads.
	const float broadWet = smoothstep(threshold - Shape.x, threshold + Shape.x, max(clusterWater, reserve));
	const float pulseRise = lerp(0.5 * eddySpacing, 0.48 * sourceScale, broadWet) * riseSupply * riseSupply;
	const float recharge = lerp(broadWet * riseSupply, sourceStrength, sharedBase);
	const float ascent = max((1.0 - sharedBase) * pulseRise, recharge * sustainedRise);
	// The inversion limits even an undiluted parcel. An unsustained source
	// can run out of buoyancy first. Both distances are in metres.
	const float buoyantDepth = ascent * ceiling * rsqrt(max(1.0, ascent * ascent + ceiling * ceiling));
	const float depth = shallowDepth + buoyantDepth;
	parcelState.convectiveSupply = footprint * smoothstep(450.0, 1800.0, buoyantDepth);
	const float billow = saturate(1.3 * instability * (0.62 + 0.56 * plume));
	// The regional stability limits undiluted ascent. Local moisture and
	// entrainment determine the mean rise, independently of that ceiling.
	const float freeDepth = shallowDepth + cap * cap * lerp(3500.0, 5100.0, region);
	const float shallowRelief = 0.4 * shallowDepth * smoothstep(0.32, 0.70, instability);
	const float headroom = min(5700.0 - depth, max(shallowRelief, freeDepth - depth));
	float4 column = footprint * float4(1.0, depth / 5700.0, billow, headroom / 5700.0);
	[branch] if (LiftedLayerDepthMeters > 0.0)
	{
		// Widespread ascent can saturate a deep layer even in stable air.
		// Only the broad moisture supply controls this contribution; fine
		// footprint noise would extrude individual fragments into spires.
		const float regionalHumidity = ColumnBand(fringeAxis / 18000.0 + 0.12 * bend, seed ^ 0x9bc5u);
		const float humidity = lerp(regionalHumidity, min(earlier, moisture), 0.38);
		const float supplyFraction = smoothstep(0.12, 1.0, coverage * (0.5 + 0.5 * humidity));
		const float layer = supplyFraction * (LiftedLayerDepthMeters / 5700.0);
		column.x += (1.0 - column.x) * layer;
		// Fill the remaining depth up to the lifted fraction of the shell.
		// Newly covered area is stratiform and adds no billow moment.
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
		ordinary = GenerateBackgroundWeather(uv, phase, Weather.x).x;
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
	return smoothstep(0.18, 0.45, feed) * smoothstep(0.28, 0.45, core);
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
		feeder = GenerateBackgroundWeather(RegionalDetailUV(probe, SpanMeters, Region), birth, moisture).x;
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
	const float2 preferred = lerp(0.25, 0.75, float2(WeatherLattice(cell, generation, Storm.z), WeatherLattice(cell, generation, Storm.z ^ 0x217fu)));
	float2 site = 0.5;
	float radius = 0.41;
	const float cellTexels = 512.0 / min(cells.x, cells.y);
	const float2 cellMetres = SpanMeters / cells;
	const float outflowPhase = frac((birthPhase + 8.0 * 0.62) / 4096.0) * 4096.0;
	[loop] for (uint scale = 0u; scale < 5u && radius * cellTexels >= 1.0; ++scale)
	{
		const float2 probe = clamp(site + (2.0 * local - 1.0) * radius, 0.08, 0.92);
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
			weight *= early * exp2(-8.0 * dot(drift, drift));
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
		const float isolation = 1.0 - smoothstep(1.0, 2.0, max(cells.x, cells.y));
		const float current = availability * SampledFeederStrength(0u) * StormSupplyFactor(cell, Phase, humidity, isolation);
		float exportSupply = 0.0;
		if (age > 0.76) {
			const float past = availability * SampledFeederStrength(16u) * StormSupplyFactor(cell, outflowPhase, humidity, isolation);
			exportSupply = past * smoothstep(0.50, 0.62, 0.62 * StormDevelopmentRate(past));
		}
		ParentOutput[cell] = float4(site, current, exportSupply);
	}
}

float3 GenerateStormWeather(float2 uv)
{
	const float2 border = min(uv, 1.0 - uv);
	const float fade = smoothstep(0.005, 0.12, min(border.x, border.y));
	if (fade <= 0.0)
		return 0.0;
	const float breakup = ConvectiveSystems.SampleLevel(WeatherSampler, uv + float2(0.41, 0.23), 0);
	const float3 storm = GenerateConvection(uv, breakup, false);
	return float3(storm.x * fade, storm.x > 0.0 ? storm.y : 0.0, storm.z * fade);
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
			field.xy = GenerateBackgroundWeather(detailUV, Phase, amount);
		}
		if (GenerateStorm != 0u) {
			float3 storm = 0.0;
			if (Region.strength < 1.0)
				storm = GenerateStormWeather(uv);
			if (Region.strength > 0.0) {
				const float breakup = ConvectiveSystems.SampleLevel(WeatherSampler, uv + float2(0.41, 0.23), 0);
				const float3 cell = GenerateConvection(uv, breakup, true);
				const float2 contributions = float2((1.0 - Region.strength) * storm.x, Region.strength * cell.x);
				const float total = contributions.x + contributions.y;
				storm = float3(total, lerp(storm.y, cell.y, contributions.y / max(total, 1e-10)), lerp(storm.z, cell.z, Region.strength));
			}
			field.zw = storm.xy;
			const float growth = storm.z * smoothstep(0.28, 0.54, field.x);
			if (field.y >= 0.0)
				field.y = lerp(field.y, 1.0, growth);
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
