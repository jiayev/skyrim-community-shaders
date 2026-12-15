// Reuse the exact low-cloud recipes, lattice, world registration and noise
// bindings used to generate the ordinary sky. All positions here are metres
// in the low-wind frame. Phase is the 4096-unit weather clock.
#include "PhysicalSky/CloudWeatherGenerate.cs.hlsl"

cbuffer ConvectionParameters : register(b2)
{
	float2 SourceSpan;
	float StormBaseDelta;
	uint ConvectionFlags;    // regional layout, published cumulus material, no RG background
	float4 WindHistory[18];  // cumulative XY displacement, distance, seconds
};

Texture3D<float4> SourceMaterial : register(t9);
Texture3D<uint> Deposits : register(t7);
Texture2D<uint> StormMask : register(t8);
RWTexture3D<uint> RWDeposits : register(u2);
RWTexture3D<float2> RWStormField : register(u3);
RWTexture2D<uint> RWStormMask : register(u4);

// Keep in sync with CloudWeatherManager::PrepareConvection and the storm shell.
static const uint Levels = 48u;
static const float Shell = 9700.0;
static const float SecondsPerCycle = 4096.0 / 0.01125;

// The most recent bin can be incomplete. The other bins each span two
// minutes. Preserve a bend in the trail when the high wind changes.
float3 DriftAt(float seconds)
{
	const float4 recent = WindHistory[0];
	if (seconds < recent.w)
		return recent.xyz * (seconds / max(0.0001, recent.w));
	const float t = (seconds - recent.w) / 120.0;
	const uint i = min(16u, uint(t));
	return lerp(WindHistory[i].xyz, WindHistory[i + 1u].xyz, t - i);
}

float CondensingWater(float2 metres, float z)
{
	float2 uv = (metres - ColumnOrigin) / SourceSpan + 0.5;
	float level = (clamp(BodySampleIndex(z), 0.0, BodyLevels - 1.0) + 0.5) / BodyLevels;
	float4 air = SourceMaterial.SampleLevel(WeatherSampler, float3(saturate(uv), level), 0);
	float margin = lerp(clamp(air.x, -2.0, 1.5), clamp(air.z / 60.0, -2.0, 1.5), air.w);
	return z >= 0.0 && z <= BodyHeight ? air.y * saturate(margin) : 0.0;
}

groupshared float Supply[64];
groupshared float4 Birth[64];
groupshared float4 Inflow[64];

float SourceWater(float2 pointXY, float birth)
{
	float water;
	[branch] if ((FieldFlags & GenerateColumns) != 0u)
	{
		const LowCloudParcel low = GenerateLowColumn(pointXY, birth);
		water = max(low.convectiveSupply, 0.83 * low.feederSite) * (1.0 - CoverageReduction);
	}
	else
	{
		const float2 uv = Region.strength > 0.0 ? RegionalDetailUV(pointXY, SpanMeters, Region) : frac(pointXY / SpanMeters + 0.5);
		const float amount = Region.strength > 0.0 ? RegionalCoverage(Weather.x, RegionalEnvironment(pointXY, Region).x, Region.strength) : Weather.x;
		const float2 low = GenerateBackgroundWeather(uv, pointXY, birth, amount, false);
		water = low.x * smoothstep(0.025, 0.31, low.y);
	}
	return saturate(water);
}

// Search for the common feeding area at the first emission. All generations
// of the same family use this location, even on opposite sides of a clock
// wrap. Favour wet, nearby patches over distant isolated peaks.
float2 FeederRegion(float2 origin, float extent, float phase, uint2 tid, uint lane)
{
	const float2 q = (float2(tid) + 0.5) / 8.0 - 0.5;
	const float w = SourceWater(origin + extent * q, phase);
	Supply[lane] = w;
	GroupMemoryBarrierWithGroupSync();
	const float support = w + Supply[max(1u, tid.x) - 1u + tid.y * 8u] + Supply[min(7u, tid.x + 1u) + tid.y * 8u] +
	                      Supply[8u * (max(1u, tid.y) - 1u) + tid.x] + Supply[8u * min(7u, tid.y + 1u) + tid.x];
	const float weight = w * support * support * (1.0 - 1.8 * dot(q, q));
	Birth[lane] = float4(q * weight, weight, 0.0);
	GroupMemoryBarrierWithGroupSync();
	[unroll] for (uint stride = 32u; stride > 0u; stride >>= 1u)
	{
		if (lane < stride)
			Birth[lane] += Birth[lane + stride];
		GroupMemoryBarrierWithGroupSync();
	}
	const float2 offset = extent * Birth[0].xy / max(0.001, Birth[0].z);
	GroupMemoryBarrierWithGroupSync();
	return origin + offset;
}

// Each source has its own clock. Only the area at emission determines the
// trajectory aloft. Current condensation can draw the foot towards a feeder,
// but a newly exposed strip of the rolling atlas must not move the summit.
[numthreads(8, 8, 1)] void findStormSources(uint3 group : SV_GroupID, uint2 tid : SV_GroupThreadID, uint lane : SV_GroupIndex) {
	const bool regional = (ConvectionFlags & 1u) != 0u;
	const float spacing = regional ? RegionalStormSpacing() : StormWidth;
	const int2 id = regional ? RegionalStormFirstCell(spacing) + int2(group.xy) : int2(group.xy);
	const uint2 key = asuint(id);
	const uint seed = Storm.z ^ (regional ? Region.seed : 0u);
	const uint slot = group.z;
	const uint2 address = uint2(group.x, group.y + 64u * slot);
	const float count = 118.0 + floor(60.0 * WeatherLattice(key, 0u, seed ^ 0x41a7u));
	const float period = SecondsPerCycle / count;
	const float offset = WeatherLattice(key, 0u, seed ^ 0x6b1du);
	const float opening = !regional && all(id == 0) ? lerp(0.34, 0.55, offset) : offset;
	const float delay = slot * (0.064 + 0.018 * WeatherLattice(key, 0u, seed ^ 0xc137u));
	const float clock = Phase * (count / 4096.0) + opening - delay;
	const float progress = frac(clock);
	const float age = progress * period;
	const uint generation = uint(floor(clock) + count) % uint(count);
	const float birth = frac((float(generation) + delay - opening) / count) * 4096.0;
	const uint family = seed ^ (generation * 0x85ebca6bu);
	const uint salt = family ^ ((slot + 1u) * 0x9e3779b9u);
	const float2 random = WeatherHash2D(id, family ^ 0x62b1u);
	const float2 variations = WeatherHash2D(id, salt);
	const float2 grid = StormGrid();
	const float2 localSpan = SpanMeters / grid;
	const float scale = min(StormWidth, regional ? spacing * 0.4 : min(localSpan.x, localSpan.y));
	const float2 anchor = regional ? (float2(id) + 0.2 + 0.6 * random) * spacing :
	                                 ((float2(id) + 0.35 + 0.30 * random) / grid - 0.5) * SpanMeters;
	const float4 env = regional ? RegionalEnvironment(anchor, Region) : float4(Weather.x, 0.55, 0.5, 0.5);
	const float instability = saturate(0.5 + 0.5 * Weather.y + 2.0 * Weather.z * (env.w - 0.5));
	const float available = regional ? RegionalCoverage(Weather.x, env.x, Region.strength) : Weather.x;
	const float humidity = ConvectiveSystems.SampleLevel(WeatherSampler, anchor / SpanMeters + 0.5, 3);
	const float isolation = regional ? 0.0 : 1.0 - smoothstep(1.0, 2.0, max(grid.x, grid.y));
	const float chance = regional ? smoothstep(0.0, 0.32, Weather.w) * smoothstep(0.0, 0.18, Weather.w - 0.78 * WeatherLattice(key, generation, seed ^ 0x92a1u)) :
	                                StormSupplyFactor(key, birth, humidity, isolation);
	const float blend = Weight * (regional ? Region.strength : 1.0 - Region.strength);
	const float lift = regional ? lerp(0.64, 1.12, env.z) : 1.0;
	const float trigger = chance * lift * smoothstep(0.025, 0.35, available) * smoothstep(0.27, 0.62, instability);
	if (trigger * blend <= 0.0) {
		if (lane == 0u)
			ParentOutput[address] = 0.0;
		return;
	}

	// Follow a sector of the outflow boundary. In a frontal environment
	// favour a broken line parallel to the front, otherwise spread the
	// successors around the inflow side of the parent.
	const float angle = 6.2831853 * WeatherLattice(key, generation, seed ^ 0x3bcfu);
	const float2 axis = float2(cos(angle), sin(angle));
	const float2 steering = DriftAt(600.0).xy / 600.0;
	const float speed = length(steering);
	const float2 inflow = lerp(axis, -steering / max(1.0, speed), smoothstep(1.0, 18.0, speed));
	const float2 along = float2(-inflow.y, inflow.x);
	const float side = (slot & 1u) == 0u ? 1.0 : -1.0;
	const float2 flank = (0.18 * slot) * inflow + side * (0.12 + 0.42 * variations.y) * along;
	const float2 tangent = float2(-Region.normal.y, Region.normal.x);
	const float2 lineOffset = tangent * side * ceil(0.5 * slot) * 0.51 + Region.normal * (variations.x - 0.5) * 0.42;
	const float start = frac((float(generation) - opening) / count) * 4096.0;
	const float extent = min(2.4 * scale, regional ? 0.85 * spacing : min(localSpan.x, localSpan.y));
	const float2 parent = FeederRegion(anchor, extent, start, tid, lane);
	float2 site = parent + scale * (slot == 0u ? 0.0 : lerp(flank, lineOffset, regional ? Region.fronts : 0.0));
	if (!regional)
		site = clamp(site, -0.44 * SpanMeters, 0.44 * SpanMeters);
	const float2 delta = ((float2(tid) + 0.5) / 8.0 - 0.5) * (1.24 * scale);
	const float2 pointXY = site + delta;
	const float w = SourceWater(pointXY, birth);
	Supply[lane] = w;
	GroupMemoryBarrierWithGroupSync();
	// Select a patch with wet neighbours. A single narrow peak has little
	// integrated supply even if its central column is saturated.
	float broad = 0.0;
	[unroll] for (int y = -1; y <= 1; ++y)
		[unroll] for (int x = -1; x <= 1; ++x)
	{
		const int2 p = int2(tid) + int2(x, y);
		if (all(uint2(p) < 8u))
			broad += Supply[p.y * 8 + p.x] / 9.0;
	}
	const float weight = w * broad * broad * (1.0 - dot(delta, delta) / (scale * scale));
	Birth[lane] = float4(delta * weight, weight, w);
	float condensed = 0.0;
	float confidence = 0.0;
	if ((ConvectionFlags & 2u) != 0u && (FieldFlags & GenerateColumns) != 0u) {
		const float2 edge = 0.5 * SourceSpan - abs(pointXY - ColumnOrigin);
		confidence = smoothstep(500.0, 3800.0, min(edge.x, edge.y));
		const float base = max(0.0, StormBaseDelta);
		condensed = (CondensingWater(pointXY, base + 320.0) + CondensingWater(pointXY, base + 750.0) + CondensingWater(pointXY, base + 1250.0)) / 3.0;
	}
	const float current = confidence * condensed * condensed * (0.35 + 1.8 * broad);
	Inflow[lane] = float4(delta * current, current, confidence);
	GroupMemoryBarrierWithGroupSync();
	[unroll] for (uint step = 32u; step > 0u; step >>= 1u)
	{
		if (lane < step) {
			Birth[lane] += Birth[lane + step];
			Inflow[lane] += Inflow[lane + step];
		}
		GroupMemoryBarrierWithGroupSync();
	}
	if (lane == 0u) {
		const float4 source = Birth[0];
		const float4 root = Inflow[0];
		const float2 center = site + source.xy / max(0.001, source.z);
		const float breadth = pow(saturate(source.z / 64.0), 1.0 / 3.0);
		const float release = smoothstep(0.055, 0.245, breadth) * smoothstep(0.012, 0.105, source.w / 64.0);
		const float active = saturate(StormWidth / 1000.0 - slot);
		const float strength = saturate(trigger * release * (0.59 + 0.98 * breadth)) * active;
		const float contact = smoothstep(0.001, 0.075, root.z / 64.0);
		const float2 shift = site + root.xy / max(0.001, root.z) - center;
		const float2 foot = center + shift * contact * min(1.0, 0.29 * scale / max(1.0, length(shift)));
		const float size = (slot == 0u ? 1.14 : 0.64 + 0.42 * variations.x) * lerp(0.72, 1.19, Shape.z);
		const float radius = scale * size * lerp(0.17, 0.405, breadth) * sqrt(strength);
		const float support = lerp(1.0, 0.25 + 0.75 * contact, root.w / 64.0);
		const float duration = period * (0.36 + 0.23 * variations.y + 0.07 * env.y);
		const float level = 5100.0 + 3280.0 * instability + 1100.0 * (random.y - 0.5);
		ParentOutput[address] = float4(center, radius, strength);
		ParentOutput[address + uint2(0, 384)] = float4(foot, support, age);
		ParentOutput[address + uint2(0, 768)] = float4(duration, level, 6.2831853 * variations.x, period);
	}
}

float FeedAt(float launch, float duration, float phase)
{
	const float envelope = smoothstep(0.0, 155.0, launch) * (1.0 - smoothstep(0.62 * duration, duration, launch));
	const float pulse = sin(launch * 0.031 + phase + 0.85 * sin(0.014 * launch + phase));
	return envelope * (0.82 + 0.18 * pulse);
}

// A group draws just the footprint of one cross section. Overlapping active
// cores share air. Detrained material from different times adds independently.
void Deposit(uint lane, uint z, uint width, float2 centre, float radius, float peak, bool ice)
{
	if (peak < 0.001 || radius < 1.0)
		return;
	const float2 cell = ProfileSpan / width;
	const float2 origin = (centre - ProfileOrigin) / cell + 0.5 * width - 0.5;
	const float2 extent = radius / cell;
	const int2 first = max(int2(ceil(origin - extent)), 0);
	const int2 last = min(int2(floor(origin + extent)), int(width) - 1);
	if (any(last < first))
		return;
	const uint2 size = uint2(last - first + 1);
	const float inverseWidth = rcp(float(size.x));
	const float inverseArea = rcp(radius * radius);
	[loop] for (uint i = lane; i < size.x * size.y; i += 32u)
	{
		// The footprint is at most 256 x 256. The half-pixel bias keeps
		// each quotient away from both row boundaries after rounding.
		const uint row = uint((float(i) + 0.5) * inverseWidth);
		const uint2 xy = first + uint2(i - row * size.x, row);
		// Form the snapped world position before subtracting the source.
		// Reassociating this with centre changes rounding on atlas rolls.
		precise float2 world = (float2(xy) + (0.5 - 0.5 * width)) * cell + ProfileOrigin;
		const float2 q = world - centre;
		const float support = saturate(1.0 - dot(q, q) * inverseArea);
		// A spreading sheet has a broad interior and a thin mixing rim.
		// Its radial integral is twice that of the squared parcel kernel.
		const float profile = ice ? support * (2.0 - support) : lerp(support, support * support, Shape.y);
		const uint value = uint(4096.0 * peak * profile + 0.5);
		if (value != 0u) {
			if (ice)
				InterlockedAdd(RWDeposits[uint3(xy, z + Levels)], value);
			else
				InterlockedMax(RWDeposits[uint3(xy, z)], value);
		}
	}
}

// A rising parcel exchanges horizontal momentum with the environment
// over a mixing length. Integrate that response to linear shear. Ice
// detached from the updraft moves with the full upper wind instead.
float2 AscentDrift(float z, float level, float speed, float2 shear)
{
	const float h = min(z, level);
	const float lengthScale = 165.0 * speed;
	const float response = 0.5 * h * h - lengthScale * (h - lengthScale * (1.0 - exp(-h / lengthScale)));
	return shear / speed * (max(0.0, response) / level + z - h);
}

[numthreads(8, 4, 1)] void growStorm(uint3 group : SV_GroupID, uint lane : SV_GroupIndex) {
	const uint2 address = uint2(group.x, group.y + 64u * (group.z / Levels));
	const float4 source = StormParents.Load(int3(address, 0));
	if (source.z < 100.0)
		return;
	const float4 root = StormParents.Load(int3(address + uint2(0, 384), 0));
	const float4 air = StormParents.Load(int3(address + uint2(0, 768), 0));
	const float duration = air.x, level = air.y, phase = air.z, period = air.w;
	const float humidity = (ConvectionFlags & 1u) != 0u ? RegionalEnvironment(source.xy, Region).y : 0.55;
	const float age = root.w, radius = source.z, strength = source.w;
	const float speed = 5.0 + 14.0 * strength * smoothstep(200.0, 2000.0, radius);
	const float dilution = lerp(0.29, 0.145, humidity) / max(370.0, radius);
	const bool capped = (FieldFlags & GenerateColumns) != 0u && InversionHeightMeters > 0.0;
	const float depth = min(log(max(1.0, strength / 0.16)) / dilution, capped ? InversionHeightMeters - StormBaseDelta : Shell);
	const float ceiling = min(depth, level + clamp(80.0 * (speed - 6.0), 0.0, 1100.0));
	// Stagger heavy upper slices across neighboring source groups.
	const uint layer = (group.z + 13u * group.x + 7u * group.y) % Levels;
	const float z = (float(layer) + 0.5) * (Shell / Levels);
	// Leave the last sample dry so clamped interpolation cannot cut an
	// optically thick ice sheet off at the outer intersection of the shell.
	const float lid = 1.0 - smoothstep(Shell - 640.0, Shell - 0.5 * Shell / Levels, z);
	const float fade = Weight * ((ConvectionFlags & 1u) != 0u ? Region.strength : 1.0 - Region.strength) *
	                   (1.0 - smoothstep(0.84 * period, period, age));
	const float blend = fade * lid;
	uint width, rows, slices;
	RWDeposits.GetDimensions(width, rows, slices);
	// Reject layers outside the five possible launches (2 intervals,
	// half a bin and 0.15 jitter) and the longest low-level wake.
	const float spacing = max(980.0, 1.07 * radius);
	[branch] if (z < ceiling && age * speed > z - 2.65 * spacing &&
				 (age - duration - 415.0) * speed < z + 2.65 * spacing)
	{
		const float flight = z / speed;
		const float launch = age - flight;
		const float2 shear = DriftAt(flight).xy / flight;
		const float retain = strength * exp(-dilution * z);
		const float influence = 1.0 - smoothstep(220.0, 3400.0, z);
		const float contact = lerp(1.0, root.z, influence);
		const float top = 1.0 - smoothstep(ceiling - 950.0, ceiling, z);
		const float feed = FeedAt(launch, duration, phase);
		const float intensity = blend * sqrt(retain) * top * contact;
		const float2 center = lerp(source.xy, root.xy, influence);
		const float2 drift = AscentDrift(z, level, speed, shear);
		// A rising core leaves diluted, cloudy air on its flanks. It
		// spreads below the summit and outlasts individual feed pulses.
		const float wake = FeedAt(launch - 140.0, duration, phase);
		const float shell = max(feed, 0.72 * wake);
		const float stem = (radius + 0.112 * z) * sqrt(shell * top) * (0.84 + 0.60 * influence);
		Deposit(lane, layer, width, center + drift, stem, intensity * shell, false);

		// Low cloudy air mixes out more slowly than the rising pulses.
		// Retain a wet flank for several minutes, restricted to sources
		// still supported by the ordinary cloud field near the ground.
		[branch] if (z < 4200.0)
		{
			const float skirt = 1.0 - smoothstep(540.0, 4200.0, z);
			const float prior = FeedAt(launch - lerp(215.0, 415.0, humidity), duration, phase);
			const float base = max(max(feed, wake), 0.86 * prior) * skirt;
			const float2 edge = float2(cos(phase), sin(phase)) * radius * (0.97 - 0.36 * skirt);
			const float support = smoothstep(0.25, 0.63, root.z);
			Deposit(lane, layer, width, center + drift + edge, radius * (1.62 + 1.04 * skirt) * sqrt(base),
				intensity * base * lerp(0.43, 0.88, support), false);
		}

		// Only five successive heads can touch this level. Their radii and
		// launch jitter sum to less than 2.5 spacings along the vertical.
		const float interval = spacing / speed;
		[loop] for (int i = -2; i <= 2; ++i)
		{
			const float n = floor(launch / interval) + i + 0.5;
			const float t = interval * (n + 0.15 * sin(3.7 * n + phase));
			if (t <= 0.0 || t >= min(age, duration))
				continue;
			const float h = (age - t) * speed;
			const float pulse = FeedAt(t, duration, phase);
			const float growth = smoothstep(0.0, radius, h) * (1.0 - smoothstep(ceiling, ceiling + radius, h));
			const float r = (1.05 * radius + 0.122 * h) * sqrt(pulse) * (0.72 + 0.50 * retain);
			const float axial = min(2.3 * spacing, r * (z > h ? 0.85 : 1.72));
			const float dz = (z - h) / max(1.0, axial);
			const float section = saturate(1.0 - dz * dz);
			const float head = growth * smoothstep(-0.88, 0.22, dz);
			const float angle = phase + 2.4 * n + 0.7 * sin(4.3 * n);
			const float2 shift = radius * (0.16 + 0.85 * head) * float2(cos(angle), sin(angle));
			const float2 offset = AscentDrift(lerp(z, h, 0.61 * head), level, speed, shear);
			Deposit(lane, layer, width, center + offset + shift, r * sqrt(section),
				intensity * growth * pulse * section, false);
		}
	}
	// Midpoint integration of independent exhaust cohorts. Their horizontal
	// extent comes from the wind, time since release and spreading, while the
	// user length controls the residence time of the ice.
	const float exportFraction = smoothstep(level, level + 1350.0, depth) * Organization.w;
	[branch] if (exportFraction > 0.0)
	{
		const float life = clamp(1.32 * AnvilLength / max(12.0, DriftAt(900.0).z / 900.0), 90.0, 1640.0);
		const float dt = life / 10.0;
		const float flight = level / speed;
		const float outflow = speed * lerp(0.55, 0.90, humidity);
		// An outflow cohort is at most 2800 m thick (14 slices).
		// Spread the ten integrations over three sets of sixteen groups
		// so the few widest sheets do not serialize the whole dispatch.
		[loop] for (uint k = layer / 16u; k < 10u; k += 3u)
		{
			const float elapsed = (k + 0.5) * dt;
			const float launch = age - flight - elapsed;
			const float feed = FeedAt(launch, duration, phase);
			if (feed <= 0.0)
				continue;
			// Turn below the equilibrium level. The flow slows as its
			// circumference grows. The distal sheet thins and settles,
			// leaving room for penetrating turrets above the outflow.
			const float initial = 1.94 * radius;
			const float spread = sqrt(initial * (initial + 2.0 * outflow * elapsed));
			const float thickness = 530.0 + 870.0 * exp(-elapsed / 610.0);
			const float upper = level + 100.0 + 0.23 * radius * feed - 0.42 * elapsed;
			const int first = int(floor((upper - 2.0 * thickness) * (Levels / Shell) - 0.5));
			const uint slice = uint(first + int(layer % 16u));
			const float altitude = (float(slice) + 0.5) * (Shell / Levels);
			if (slice >= Levels || altitude >= depth)
				continue;
			const float vertical = 1.0 + (altitude - upper) / thickness;
			const float profile = saturate(1.0 - vertical * vertical);
			if (profile <= 0.0)
				continue;
			const float fraction = radius / spread;
			const float ice = 1.65 * speed * dt / thickness * feed * strength * exportFraction * fraction * fraction *
			                  profile * exp(-elapsed / 1250.0) * (1.0 - smoothstep(0.75, 1.0, elapsed / life));
			const float2 trail = DriftAt(elapsed).xy;
			const float2 shear = (DriftAt(elapsed + flight).xy - trail) / flight;
			const float2 top = source.xy + AscentDrift(level, level, speed, shear);
			const float cap = 1.0 - smoothstep(Shell - 640.0, Shell - 0.5 * Shell / Levels, altitude);
			Deposit(lane, slice, width, top + trail, spread, fade * cap * ice, true);
		}
	}
}

	// One bit per pair of layers. Two four-bit peaks in the upper byte are
	// only for the 2D preview, snapshot and coarse profile presence test.
	[numthreads(8, 8, 1)] void resolveStorm(uint2 pixel : SV_DispatchThreadID)
{
	uint mask = 0u;
	float2 peak = 0.0;
	[loop] for (uint i = 0u; i < Levels; ++i)
	{
		const float2 material = float2(Deposits.Load(int4(pixel, i, 0)), Deposits.Load(int4(pixel, i + Levels, 0))) / 4096.0;
		const float2 field = float2(saturate(material.x), 1.0 - exp(-material.y));
		RWStormField[uint3(pixel, i)] = field;
		// RG8 rounds up from 8.5/255 to 9/255, the first visible value
		// above the 0.035 dry threshold in SampleConvectiveVolume.
		if (max(field.x, field.y) >= 8.5 / 255.0)
			mask |= 1u << (i >> 1u);
		peak = max(peak, field);
	}
	const uint2 projected = uint2(15.0 * peak + 0.5);
	RWStormMask[pixel] = mask == 0u ? 0u : mask | (projected.x << 24u) | (projected.y << 28u);
}

float2 ProjectedStorm(int2 p)
{
	const uint value = StormMask.Load(int3(p, 0));
	return float2((value >> 24u) & 15u, value >> 28u) / 15.0;
}

[numthreads(8, 8, 1)] void publishStorm(uint2 pixel : SV_DispatchThreadID) {
	uint2 size, grid;
	WeatherMap.GetDimensions(size.x, size.y);
	StormMask.GetDimensions(grid.x, grid.y);
	// Reconstruct the peaks with the same bilinear footprint as the
	// volume. A mesh of finer profile texels preserves every wet column.
	const float2 uv = (float2(pixel) + 0.5) * grid / size - 0.5;
	const int2 p = int2(floor(uv));
	const float2 f = frac(uv);
	const float2 peak = lerp(lerp(ProjectedStorm(p), ProjectedStorm(p + int2(1, 0)), f.x),
		lerp(ProjectedStorm(p + int2(0, 1)), ProjectedStorm(p + 1), f.x), f.y);
	const float coverage = peak.x + (1.0 - peak.x) * peak.y;
	const float type = coverage > 0.0 ? 0.5 + 0.5 * peak.x / coverage : 0.0;
	const float2 low = (ConvectionFlags & 4u) != 0u ? 0.0 : PreviousMap.Load(int3(pixel, 0)).xy;
	WeatherMap[pixel] = float4(low, coverage, type);
}
