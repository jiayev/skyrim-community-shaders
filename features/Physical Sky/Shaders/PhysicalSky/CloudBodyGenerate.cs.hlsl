#include "PhysicalSky/CloudBody.hlsli"

SamplerState TileableSampler : register(s0);
SamplerState TransmittanceSampler : register(s1);
#include "PhysicalSky/Cumulus.hlsli"

cbuffer BodyParameters : register(b1)
{
	float2 SpanMeters;
	float2 OriginMeters;
	float TransportPhase;  // Negative encodes -1 - phase when the velocity LUT is absent.
	uint Level;
	uint OutputWidth;
	float DetailStrength;
};
Texture2D<float4> Sources : register(t0);
Texture2D<float4> Previous : register(t1);
Texture3D<float4> Transport : register(t2);
Texture3D<float4> Billowy : register(t3);
RWTexture2D<float4> Front : register(u0);
RWTexture2D<float4> NextAir : register(u1);

// All presets run identical transport in the central 256 x 256 cells.
// The larger map is a symmetric extension on the same world lattice.
static const uint Width = 256u;

float ThermalPhase()
{
	return TransportPhase < 0. ? -1. - TransportPhase : TransportPhase;
}

uint2 OutputCell(uint2 xy)
{
	return xy + (OutputWidth - Width) / 2u;
}

float2 SourceUV(uint2 xy)
{
	return (OutputCell(xy) + .5) / OutputWidth;
}

float3 Position(uint2 xy, uint level)
{
	const float2 metres = (float2(xy) + .5 - .5 * Width) * (SpanMeters / OutputWidth);
	return float3(OriginMeters + metres, BodySampleHeight(level + .5));
}

// Bright, narrow inlets carry more moisture into their surroundings than
// an area-average of a sparse coverage map would suggest.
Texture2D<float4> Feeders : register(t6);

RWTexture3D<float4> Material : register(u2);

// One source per four-by-four block. Store offsets relative to its block
// centre so that scrolling a large world-space origin preserves precision.
static const uint ThermalWidth = Width / 4u;
static const uint ThermalGenerations = 3u;  // Each occupies ThermalWidth rows in the feeder strip.
static const uint2 ThermalSupportOrigin = uint2(Width, ThermalGenerations* ThermalWidth);
static const float ThermalOnset = 2020.;
static const float ThermalFull = 3450.;

float4 ThermalRandom(int2 block)
{
	uint4 bits = asuint(block.xyxy) * uint4(1664525u, 22695477u, 747796405u, 2891336453u);
	bits ^= bits.yzwx + 1013904223u;
	bits = (bits ^ (bits >> 16u)) * 2246822519u;
	bits = (bits ^ (bits >> 13u)) * 3266489917u;
	return float4(bits >> 8u) * (1. / 16777216.);
}

void SeedThermals(uint2 block)
{
	const float2 cell = SpanMeters / OutputWidth;
	const float2 centre = (block + .5 - .5 * ThermalWidth) * 4.;
	const float2 uv = centre / OutputWidth + .5;
	const float4 seed = ThermalRandom(int2(round(OriginMeters / (4. * cell))) + int2(block));
	// At mip one, each texel integrates four 162 m source samples.
	// Centroid and vigour follow the wet part of the block continuously.
	float mass = 0., weightedLift = 0.;
	float2 offset = 0.;
	[unroll] for (int y = 0; y < 4; ++y)
		[unroll] for (int x = 0; x < 4; ++x)
	{
		const float2 delta = float2(x, y) - 1.5;
		const float lift = FeederLift(Sources.SampleLevel(TransmittanceSampler, uv + delta / OutputWidth, 1.));
		const float weight = smoothstep(1250., 3350., lift);
		mass += weight;
		weightedLift += weight * lift;
		offset += weight * delta;
	}
	const float reserve = weightedLift / max(1., mass);
	const float2 root = offset * cell / max(1., mass);
	const float strength = smoothstep(.45, 8., mass) * smoothstep(1350., 2910., reserve);
	const float3 source = float3(OriginMeters + centre * cell + root, 0.);
	const float pulse = TexCumulusParent.SampleLevel(TileableSampler, CloudEddyPosition(source) / 6230. + float3(.41, .15, .32), 1.);
	const float vigour = smoothstep(.26, .77, .35 * seed.z + .65 * pulse);
	// An isolated inlet entrains more dry air than a core embedded in
	// a group. Four bilinear samples at block corners give a separable
	// 1:2:1 footprint over the three neighbouring blocks along each axis.
	const float2 halfBlock = 2. / OutputWidth;
	const float surround = .25 * (FeederLift(Sources.SampleLevel(TransmittanceSampler, uv - halfBlock, 3.)) +
									 FeederLift(Sources.SampleLevel(TransmittanceSampler, uv + halfBlock, 3.)) +
									 FeederLift(Sources.SampleLevel(TransmittanceSampler, uv + halfBlock * float2(-1., 1.), 3.)) +
									 FeederLift(Sources.SampleLevel(TransmittanceSampler, uv + halfBlock * float2(1., -1.), 3.)));
	const float exposed = (1. - smoothstep(580., 1470., surround)) * smoothstep(ThermalOnset, ThermalFull, reserve);
	const float power = (1. - .46 * exposed) * reserve * strength * (.36 + .53 * vigour);
	// The last quarter of the strip holds effective lift and its weight.
	// All three generations share this support, including between pulses.
	// Store a horizontal growth direction with the support. It belongs to
	// the world-space feeder and survives a scroll of the weather window.
	const float angle = 6.2831853 * seed.x;
	NextAir[ThermalSupportOrigin + block] = float4(reserve * strength * strength, strength, cos(angle), sin(angle));
	// A train of pulses shares the wet root and a lateral drift. Stagger
	// the launches slightly so neighbouring shoulders can catch up.
	const float clock = .25 * ThermalPhase() + seed.w;
	const float2 axis = seed.xy - .5;
	// Isolated inlets lose lateral support before the next pulse arrives.
	const float support = smoothstep(2550., 3890., reserve) * strength * smoothstep(900., 2100., surround);
	[unroll] for (uint i = 0; i < ThermalGenerations; ++i)
	{
		float2 direction = axis;
		float delay = 0.;
		if (i == 1u) {
			direction = float2(-axis.y, axis.x);
			delay = .12 * axis.x;
		} else if (i == 2u) {
			direction = -axis;
			delay = .12 * axis.y;
		}
		const float age = frac(clock + float(i) / ThermalGenerations + delay);
		const float growth = smoothstep(0., .70, age);
		const float decay = smoothstep(.70, 1., age);
		const float lift = power * .90 * (1. + .35 * direction.y) * (.11 + .93 * growth);
		// A rising pulse in a deep feeder can spread beside the leading
		// head. Advance its apex with its radius so the extra volume
		// doesn't just hang below the old cap. Use each pulse's own lift,
		// not the sample height, to keep the cap round and stagger the peaks.
		const float shoulder = smoothstep(850., 1910., lift) * (1. - smoothstep(2010., 3740., lift)) *
		                       support * (.84 + .32 * direction.y);
		const float top = min(4640., 320. + lift + 345. * shoulder) * (1. - .22 * decay);
		// The cap broadens during ascent, then recedes and evaporates
		// completely before its centre wraps back to the inlet.
		const float mature = 373. + 196. * strength + .087 * lift;
		const float radius = (1. + .065 * exposed + .24 * shoulder) * mature * smoothstep(0., .18, age) * (1. - decay) * sqrt(strength);
		const float2 drift = 610. * growth * (seed.zw - .5);
		const float2 bend = 1420. * growth * (1. - growth) * float2(-direction.y, direction.x);
		const float2 shift = root + drift + bend + (240. + 1080. * growth + 750. * exposed + 120. * shoulder) * direction;
		NextAir[uint2(Width, i * ThermalWidth) + block] = float4(clamp(shift, -580., 580.), top, radius);
	}
}

[numthreads(8, 8, 1)] void measureCumulusFeeders(uint2 xy : SV_DispatchThreadID) {
	if (xy.x >= Width) {
		if (xy.y < ThermalWidth)
			SeedThermals(xy - uint2(Width, 0));
		return;
	}
	const float2 uv = SourceUV(xy);
	uint sw, sh;
	Sources.GetDimensions(sw, sh);
	const float mip = max(0., log2(260. * max(sw / SpanMeters.x, sh / SpanMeters.y)));
	float regionalCube = 0.;
	float2 square = 0.;
	float2 wetFootprint = 0.;
	float regionalLift = 0., totalWeight = 0.;
	[loop] for (int y = -2; y <= 2; ++y)
		[loop] for (int x = -2; x <= 2; ++x)
	{
		float2 offset = float2(x, y) / SpanMeters;
		const float4 inlet = Sources.SampleLevel(TransmittanceSampler, uv + offset * 300., mip);
		const float4 neighbour = Sources.SampleLevel(TransmittanceSampler, uv + offset * 810., mip + 1.);
		float2 v = float2(FeederLift(inlet), FeederLift(neighbour));
		float weight = exp(-.5 * (x * x + y * y));
		regionalLift += weight * v.y;
		totalWeight += weight;
		wetFootprint += weight * v * v * float2(inlet.x, neighbour.x);
		square += weight * v * v;
		regionalCube += weight * v.y * v.y * v.y;
	}
	const float regional = regionalCube / max(1., square.y);
	// Compare the inlet's PW pulse with the same field filtered over its neighbours.
	// This deficit follows the feeder as the weather window scrolls.
	const float2 ground = Position(xy, 0).xy;
	const float3 stem = CloudEddyPosition(float3(ground, 0.)) / 3350. + float3(.43, .81, .17);
	const float pulse = TexCumulusParent.SampleLevel(TileableSampler, stem, 1.);
	const float neighbours = TexCumulusParent.SampleLevel(TileableSampler, stem, 4.5);
	const float deficit = smoothstep(-.025, .13, neighbours - pulse);
	const float2 moisture = wetFootprint / max(1., square);
	NextAir[xy] = float4(deficit, regional, lerp(moisture.x, max(moisture.x, moisture.y), smoothstep(850., 2200., regional)), regionalLift / totalWeight);
}

// Resolve the independent texture lookups for all heights in parallel.
// The crown scratch atlas is available until the column solve finishes.
Texture2D<float4> Flow : register(t5);
[numthreads(8, 8, 1)] void sampleCumulusFlow(uint3 id : SV_DispatchThreadID) {
	const float3 p = Position(id.xy, id.z);
	const float dz = id.z ? p.z - BodySampleHeight(id.z - .5) : p.z;
	const float3 parcel = CloudEddyPosition(p);
	const float3 eddy = parcel / 3400.;
	const float2 curl = float2(
		TexCumulusParent.SampleLevel(TileableSampler, eddy + float3(.19, .63, .34), 2),
		TexCumulusParent.SampleLevel(TileableSampler, eddy + float3(.58, .12, .87), 2));
	float2 velocity = 2.8 * (curl - .5);
	if (TransportPhase >= 0.) {
		const float level = (5.5 + min(18.5, p.z / 195.)) / 32.;
		velocity += 1.4 * (ReadConvectiveAir(Transport, TileableSampler, p.xy / 6900., level, TransportPhase).rg - .5);
	}
	const float2 drift = round(velocity * dz * (OutputWidth * 256. / SpanMeters)) / 256.;
	const float roll = TexCumulusParent.SampleLevel(TileableSampler, parcel / 8700. + float3(.28, .67, .11), 2);
	const float branch = TexCumulusParent.SampleLevel(TileableSampler, parcel / 4060. + float3(.43, .81, .17), 2);
	Front[BodyTile(id.z, Width) + id.xy] = float4(drift, roll, branch);
}

	// Integrate from the immutable lower layer in the frame of the rising air.
	[numthreads(8, 8, 1)] void buildCloudBody(uint2 xy : SV_DispatchThreadID)
{
	const float3 p = Position(xy, Level);
	const float dz = Level ? p.z - BodySampleHeight(Level - .5) : p.z;
	const float3 parcel = CloudEddyPosition(p);
	const float3 eddy = parcel / 3400.;
	const float4 flow = Flow.Load(int3(BodyTile(Level, Width) + xy, 0));
	const float4 feeder = Feeders.Load(int3(xy, 0));
	float4 air;
	if (Level == 0u) {
		const float4 source = Sources.SampleLevel(TransmittanceSampler, SourceUV(xy), 0);
		// A broad group of inlets feeds a common lower cloud. The excess
		// buoyancy of a narrow inlet is diluted by the surrounding air.
		const float deep = smoothstep(600., 1450., feeder.y);
		const float inletLift = FeederLift(source);
		const float retained = saturate(feeder.w / max(1., inletLift));
		const float neighbourhood = saturate(feeder.w / max(1., feeder.y));
		const float mantle = smoothstep(.018, .43, neighbourhood);
		const float pulse = TexCumulusParent.SampleLevel(TileableSampler, eddy * 1.48 + float3(.69, .23, .31), 2);
		const float sidePulse = smoothstep(.25, .75, pulse);
		const float shoulder = feeder.y * (.17 + .46 * neighbourhood + .34 * sidePulse) * mantle;
		const float mixedCover = feeder.b * mantle * lerp(.77, 1., sidePulse);
		const float supply = max(source.x, mixedCover * deep);
		const float thermal = TexCumulusParent.SampleLevel(TileableSampler, eddy * .46 + float3(.17, .35, .67), 2);
		const float vigour = smoothstep(.31, .72, .60 * thermal + .40 * pulse);
		const float core = inletLift * lerp(.45, 1.18, smoothstep(.06, .64, retained)) * lerp(.34, 1.18, vigour);
		const float head = lerp(inletLift, max(shoulder, core), deep);
		air = supply * float4(1., head, 0., head);
	} else {
		const float2 origin = (xy + .5 - flow.xy) / Width;
		air = Previous.SampleLevel(TransmittanceSampler, origin, 0);
		// Above 1.2 km a thermal can draw from either side of its stem.
		// Alternate axes by height, never by frame. The remaining lift
		// biases the mixture without replacing the weaker side entirely.
		if (Level >= 6u) {
			const float2 radius = min(1.64, 532. * OutputWidth / SpanMeters);
			const float2 offset = (Level & 1u ? float2(radius.x, 0.) : float2(0., radius.y)) / Width;
			const float4 left = Previous.SampleLevel(TransmittanceSampler, origin - offset, 0);
			const float4 right = Previous.SampleLevel(TransmittanceSampler, origin + offset, 0);
			const float weight = .5 + .255 * (right.g - left.g) / max(20., right.g + left.g);
			// Keep distinct inlets under the towers. Independently registered
			// maps have no thermal strip and use the full transport solve.
			uint feederWidth, feederHeight;
			Feeders.GetDimensions(feederWidth, feederHeight);
			const float mix = feederWidth > Width ? lerp(.46, .31, smoothstep(1720., 3200., feeder.y)) : .46;
			air = lerp(air, lerp(left, right, weight), mix);
		}
	}
	if (air.r < .0003) {
		NextAir[xy] = 0.;
		Front[BodyTile(Level, Width) + xy] = float4(-525., 0., 0., 0.);
		return;
	}

	// R is the fraction of source air. Its moments are remaining lift,
	// retained liquid (g/kg of source air), and the original lift.
	const float invMass = rcp(air.r);
	const float local = air.a * invMass;
	const float developed = smoothstep(640., 1650., local);
	const float roll = flow.z;
	const float branch = flow.w;
	const float exposure = 1. - smoothstep(.22, .75, .68 * roll + .32 * branch);
	// Gradually lose the imprint of the ground inlet as the plume rises.
	const float exposureAtBase = lerp(feeder.r, .41, smoothstep(980., 2900., p.z));
	const float mixing = saturate(exposureAtBase + 1.24 * (.50 - branch) + .44 * (.50 - roll));
	const float ascent = smoothstep(70., min(760., .38 * max(700., local)), p.z);

	// Saturated ascent from 10 C, 850 hPa. Fits over 0-5.7 km include
	// latent heat in both the condensation rate (g/kg/km) and the
	// evaporative demand of ambient air at 72% RH (g/kg).
	const float midKm = (p.z - .5 * dz) * .001;
	const float rate = 1.92 - midKm * (.125 + .017 * midKm);
	// Rising parcels just above cloud base mix with moist boundary
	// layer air before entraining the drier free troposphere.
	const float deficit = (1.02 - .133 * (p.z * .001)) * lerp(.16, 1., smoothstep(60., 850., p.z));
	const float liquid = min(1.42, air.b * invMass + dz * .001 * rate);
	const float edge = 1. - saturate(air.r);
	const float cooling = min(liquid * air.r, deficit * edge) * 2.49;
	const float ingress = ascent * mixing * mixing;
	const float loss = .50 + .55 * edge + .33 * exposure + .255 * cooling + 2.25 * ingress;
	const float head = max(0., air.g * invMass - dz * lerp(1., loss, developed));
	const float spent = 1. - saturate(head / 540.);
	const float dilution = edge * exposure / 1700. + ingress * (.27 + .73 * spent) * .0031;
	const float wet = air.r * exp(-dz * (developed * dilution + spent * spent / 195.));
	NextAir[xy] = wet * float4(1., head, liquid, local);

	// The signed condensate excess defines the parent. Unresolved
	// filaments survive near saturation. Only an actual updraft can
	// supply new water above the lifting condensation level.
	const float flankMix = developed * ascent * mixing;
	const float available = wet * liquid - (1. - wet) * deficit;
	const float margin = available / (liquid + deficit);
	const float filaments = (roll - .50) + .43 * (branch - .46);
	const float mixed = margin + (.85 * filaments - .36 * flankMix) * (1. - .58 * wet);
	const float base = p.z - 95.;
	const float shallow = (wet - .4) * 400.;
	// The mixed outer sheath evaporates first. Retain a moist stem
	// when an ascending parcel still has a long way to its neutral level.
	const float stem = wet - .33 - .34 * spent - .12 * flankMix;
	const float surface = min(max(stem * 1100., mixed * 1250. - 285. * spent), (wet - .085) * 2400.);
	const float field = min(base, lerp(shallow, surface, developed));
	Front[BodyTile(Level, Width) + xy] = float4(lerp(-525., field, smoothstep(.0003, .008, wet)), flankMix, wet, local);
}

float4 ReadFront(int3 p)
{
	const uint2 tile = BodyTile(clamp(p.z, 0, int(BodyLevels) - 1), Width);
	return Previous.Load(int3(tile + clamp(p.xy, 0, int(Width) - 1), 0));
}

// Use the same quadratic coefficient for every cap so the chord
// correction in SampleCumulusMaterial also applies to the smaller heads.
float ThermalCap(float2 plane, float below, float radius)
{
	return radius * radius - dot(plane, plane) - below * below;
}

float ThermalPlume(float2 delta, float height, float4 head, float2 axis)
{
	const float r = head.w;
	const float below = head.z - height - r;
	const float2 plane = delta - head.xy;
	const float cap = ThermalCap(plane, below, r);
	const float split = smoothstep(380., 700., r) * smoothstep(970., 2090., head.z);

	// A single wake carries the three heads. Flare the upper stem as
	// the heads spread apart and taper it back towards the feeder.
	const float2 trailing = delta - .34 * head.xy;
	const float depth = below - lerp(.86, .68, split) * r;
	const float stretch = depth * (depth > 0. ? .193 : .90);
	const float width = r * (lerp(.74, .81, split) - .12 * saturate((820. - r) * .003));
	const float wake = ThermalCap(trailing, stretch, width);
	const float single = max(cap, wake);
	if (split <= 0.)
		return single;

	// Keep the leading apex at head.z. The second head trails by .26 r
	// and the third grows out of the shoulder on a perpendicular axis.
	const float2 across = float2(-axis.y, axis.x);
	const float span = min(770., r);
	const float lead = ThermalCap(plane - span * .60 * axis, below - .33 * r, .67 * r);
	const float second = ThermalCap(plane + span * (.60 * axis + .25 * across), below - .05 * r, .69 * r);
	const float side = ThermalCap(plane + span * (.72 * across - .18 * axis), below + .36 * r, .75 * r);
	const float crown = max(lead, max(second, side));

	// The opposite shoulder joins the stem below the saddle. Its short
	// upper half leaves the gap between the ascending tips open.
	const float2 stem = trailing + axis * (.23 * clamp(below, 0., r));
	const float2 shoulder = trailing + span * (.36 * axis - .66 * across);
	const float drop = below - 1.39 * r;
	const float flank = ThermalCap(shoulder, drop * (drop > 0. ? .62 : .79), .96 * r);
	const float root = max(flank, ThermalCap(stem, stretch, width));
	return lerp(single, max(crown, root), split);
}

float ThermalSurface(float3 p, uint2 xy)
{
	const float2 cell = SpanMeters / OutputWidth;
	const int2 block = int2(xy / 4u);
	const float2 local = ((xy % 4u) - 1.5) * cell;
	float field = -1200.;
	// Only unroll the three pulses sharing a feeder.
	[loop] for (int y = -1; y <= 1; ++y)
		[loop] for (int x = -1; x <= 1; ++x)
	{
		const int2 site = block + int2(x, y);
		const float2 delta = local - float2(x, y) * 4. * cell;
		const int2 source = clamp(site, 0, int(ThermalWidth - 1u));
		float2 axis = Feeders.Load(int3(int2(ThermalSupportOrigin) + source, 0)).zw;
		[unroll] for (uint i = 0; i < ThermalGenerations; ++i)
		{
			const float4 head = Feeders.Load(int3(int2(Width, i * ThermalWidth) + source, 0));
			const float plume = ThermalPlume(delta, p.z, head, axis) * (.5 / CumulusReferenceRadius);
			const float weight = all(uint2(site) < ThermalWidth) ? smoothstep(0., 495., head.w) : 0.;
			field = max(field, lerp(-1050., plume, weight));
			axis = float2(-axis.y, axis.x);
		}
	}
	return field;
}

float4 TowerFront(uint3 id, float3 p, float liftGroup, float humidity)
{
	const float3 eddy = CloudEddyPosition(p);
	const float cycle = ThermalPhase() * .125;
	// In the rotated eddy frame, +Y and +Z together point mostly
	// upward. Integer tile shifts keep both PW octaves periodic.
	const float3 rise = float3(0., cycle, cycle);
	const float shape = TexCumulusParent.SampleLevel(TileableSampler, eddy / 5120. - rise + float3(.48, .25, .73), 1.);
	const float child = TexCumulusParent.SampleLevel(TileableSampler, eddy / 2540. - 2. * rise + float3(.62, .15, .34), 2.);
	const float surface = ThermalSurface(p, id.xy) + 189. * (shape - .51) + 78. * (child - .5);
	const float wet = (.50 + .24 * humidity) * smoothstep(-540., -60., surface);
	return float4(surface, wet, liftGroup, surface);
}

[numthreads(8, 8, 1)] void expandCumulusFront(uint3 id : SV_DispatchThreadID) {
	const float3 p = Position(id.xy, id.z);
	// Level is the last solved layer. Independent maps retain all 16
	// layers and do not have the extra strip of thermal descriptors.
	const float2 feed = Level < BodyLevels - 1u ? Feeders.Load(int3(id.xy, 0)).gb : 0.;
	// The sparse regional estimate can miss a narrow inlet on alternate
	// columns and split a single cap all the way down its wake. Restore
	// the shared lift inside the plume and taper it at low support.
	float liftGroup = feed.x;
	[branch] if (Level < BodyLevels - 1u && liftGroup < ThermalFull)
	{
		const float2 block = clamp((id.xy + .5) * .25, .5, ThermalWidth - .5);
		const float2 uv = (ThermalSupportOrigin + block) / float2(Width + ThermalWidth, Width);
		const float2 support = Feeders.SampleLevel(TransmittanceSampler, uv, 0.).xy;
		liftGroup = max(liftGroup, min(ThermalFull, support.x / max(.5, support.y)));
	}
	const float humidity = smoothstep(.80, .96, feed.y);
	const float development = smoothstep(ThermalOnset, ThermalFull, liftGroup);
	const float4 clear = float4(-525., 0., 0., -525.);
	[branch] if (id.z > Level)
	{
		float4 thermal = clear;
		[branch] if (liftGroup > ThermalOnset)
			thermal = lerp(clear, TowerFront(id, p, liftGroup, humidity), development);
		// Carry the last transported parcel through the handoff. A dry
		// sentinel directly above a saturated layer cuts all such tips
		// at the same half-cell height. Decay with mixing and distance,
		// cap by the inlet lift, and relinquish the tip to mature heads.
		[branch] if (id.z <= Level + 2u && development < 1.)
		{
			const float4 last = ReadFront(int3(id.xy, Level));
			const float dz = p.z - BodySampleHeight(Level + .5);
			const float residual = last.x - dz * (.24 + .00028 * dz + last.y);
			const float margin = min(residual, last.w - p.z + 25.);
			const float tip = lerp(margin, clear.x, development * (.70 + .30 * development));
			const float wet = last.z * smoothstep(-475., -45., tip) * (1. - development);
			thermal.xw = lerp(thermal.xw, max(thermal.xw, tip), smoothstep(0., .10, wet));
			thermal.y = max(thermal.y, wet);
			thermal.z = max(thermal.z, last.w * smoothstep(.01, .12, wet));
		}
		Front[BodyTile(id.z, Width) + id.xy] = thermal;
		return;
	}
	const float4 f = ReadFront(id);
	[branch] if (f.z < .0001 && liftGroup <= ThermalOnset)
	{
		Front[BodyTile(id.z, Width) + id.xy] = clear;
		return;
	}
	float down = p.z - BodySampleHeight(max(.5, float(id.z) - .5));
	float3 cell = float3(SpanMeters / OutputWidth, .5 * (BodySampleHeight(id.z + 1.5) - p.z + down));
	float4 left = ReadFront(int3(id) - int3(1, 0, 0));
	float4 right = ReadFront(int3(id) + int3(1, 0, 0));
	float4 back = ReadFront(int3(id) - int3(0, 1, 0));
	float4 ahead = ReadFront(int3(id) + int3(0, 1, 0));
	float4 below = ReadFront(int3(id) - int3(0, 0, 1));
	float4 above = (id.z < Level || Level == BodyLevels - 1u) ? ReadFront(int3(id) + int3(0, 0, 1)) : clear;
	// Linearize the signed margin in metres at the six neighbours.
	// A single attached wet neighbour can feed a roll. Limit its reach
	// by the axis crossing so a dry column cannot seed a detached crown.
	float3 grad = float3(right.x - left.x, ahead.x - back.x, above.x - below.x) * .5 / cell;
	// Mix lateral donors continuously. The sides of a column may roll
	// outwards, but a dry cell over the turret cannot borrow water from
	// a disconnected parcel above it.
	float4 weights = saturate(float4(left.x, right.x, back.x, ahead.x) / 190.);
	float2 side = (weights.x * left.zw + weights.y * right.zw + weights.z * back.zw + weights.w * ahead.zw) /
	              max(1., dot(weights, 1.));
	float d = clamp(f.x * rsqrt(max(.85, dot(grad, grad))), -1250., 1000.);
	float2 spread = max(0., float2(max(left.x, right.x), max(back.x, ahead.x)));
	float2 coast = -cell.xy * ((abs(f.x) + 1.) / (spread + abs(f.x) + 1.));
	float attached = smoothstep(.0003, .022, f.z) * smoothstep(350., 900., f.w);
	float2 border = lerp(-1350., coast, attached * smoothstep(0., 90., spread));
	d = max(d, max(border.x, border.y));
	// At the crown include the partial depth of the last wet parcel.
	// Do not leave a planar cut where neighbouring heads ran out of lift
	// in the same vertical interval.
	float rising = smoothstep(-80., 200., below.x) * smoothstep(.08, .52, below.z);
	float cap = -down * saturate(-f.x / max(1., below.x - f.x));
	d = max(d, lerp(-1250., cap, rising * attached));
	float carrier = attached * smoothstep(-770., -25., d) * (1. - smoothstep(0., 200., d));
	float local = max(f.w, side.y * carrier);
	float water = max(f.z, max(side.x, below.z * rising * .87) * carrier * smoothstep(560., 1490., local));

	[branch] if (local < 560. && liftGroup <= ThermalOnset)
	{
		Front[BodyTile(id.z, Width) + id.xy] = float4(d, water, local, d);
		return;
	}
	float gain = smoothstep(560., 1490., local) * smoothstep(-10., 195., p.z) * smoothstep(.06, .71, water);
	float3 coords = CloudEddyPosition(p);
	float parent = TexCumulusParent.SampleLevel(TileableSampler, coords / 5200. + float3(.67, .13, .36), 2);
	float branch = TexCumulusParent.SampleLevel(TileableSampler, coords / 2800. + float3(.62, .15, .34), 2);
	float head = smoothstep(.29, .79, .68 * parent + .32 * branch);
	float reach = gain * min(950., .29 * local) * head * (1. - .92 * f.y);
	float base = d + reach + smoothstep(760., 2400., local) * smoothstep(300., 1100., p.z) * smoothstep(.026, .21, water) * 155.;
	float pulse = TexCumulusParent.SampleLevel(TileableSampler, coords / 5800. + float3(.77, .28, .59), 1);
	float3 warp = Billowy.SampleLevel(TileableSampler, coords / 7400. + float3(.19, .61, .27), 3).bga;
	float3 site = coords + 470. * (warp - float3(.38, .135, .398)) * DetailStrength;
	// Moving by half a cell on all three axes exchanges the two
	// interleaved lattices exactly. In world space this advances the
	// thermal upward by 5/6 of a spacing with slight lateral shear.
	float cycle = frac(max(TransportPhase, 0.));
	float lobe = CumulusLobeDistance(site, 1930., float3(.53, .14, .68) - .5 * cycle);
	// Alternate ascending domes with recesses between successive pulses.
	// Clip the extension to the mixing layer of the supplying plume.
	float value = base + 580. * (pulse - .50);
	float bud = .56 * value + 1.14 * lobe - 75.;
	float joined = CumulusRoundUnion(value - 132., bud, 148.);
	float vigor = smoothstep(660., 1690., local) * smoothstep(15., 420., p.z);
	float launch = lerp(base, clamp(joined, base - 170., base + 315.), vigor * smoothstep(.04, .42, water));

	[branch] if (liftGroup > ThermalOnset && p.z > 110.)
	{
		// Retain the advected lower cloud. Give protruding heads room
		// to separate above its shoulders instead of filling the valleys.
		const float4 tower = TowerFront(id, p, liftGroup, humidity);
		// A humid, developing plume retains its lower cloud until
		// individual towers have enough lift to carry the upper part.
		// Shared lift supports the cap without lowering the local shelf.
		const float retained = humidity * (1. - smoothstep(3020., 4300., feed.x));
		const float shelf = 1110. + 1370. * retained + 1440. * (parent - .50) + 990. * (pulse - .50);
		const float deck = min(launch, shelf - p.z);
		const float front = CumulusRoundUnion(deck, tower.x, 270.);
		const float blend = development * smoothstep(110., 570., p.z);
		launch = lerp(launch, front, blend);
		base = lerp(base, front, blend);
		water = lerp(water, max(water, tower.y), blend);
		local = max(local, liftGroup * blend * smoothstep(-520., -140., tower.x));
	}
	Front[BodyTile(id.z, Width) + id.xy] = float4(launch, water, local, base);
}

// Outside the transport window only the distant silhouette is resolvable.
// Use the same column moments and base height, with a rounded liquid cap.
// One thread owns a complete column including its empty tail and bound.
float4 DistantMaterial(float4 inlet, float z)
{
	const float lift = min(BodyHeight, FeederLift(inlet));
	// Dilute distant edges rise less than the interior. A shared
	// footprint at the LCL fans out, then narrows toward its cap.
	const float depth = min(BodyHeight - 370., lift / max(.48, sqrt(saturate(inlet.x))));
	const float margin = min(z - 65., depth - z);
	const float edge = (inlet.x - .32) * 760.;
	const float h = saturate(z / max(1., depth));
	const float surface = min(margin, edge + (140. - 305. * h) * h);
	const float water = inlet.x * smoothstep(-230., 120., margin);
	return float4(clamp(surface / 175., -5., 5.), water, clamp(surface, -525., 525.), smoothstep(720., 3100., lift));
}

groupshared uint OccupiedTop[16];
[numthreads(8, 2, 16)] void growCumulus(uint3 id : SV_DispatchThreadID, uint3 lane : SV_GroupThreadID) {
	uint i = lane.y * 8 + lane.x;
	if (!lane.z)
		OccupiedTop[i] = 0;
	GroupMemoryBarrierWithGroupSync();
	{
		const float3 p = Position(id.xy, id.z);
		float4 f = ReadFront(id);
		float surface = f.x;
		float convexity = 0.;
		[branch] if (f.z > 720. && f.y > .001)
		{
			// Smooth over one parcel and restore the signed metric near the
			// 80 m closing surface. This keeps erosion in physical units.
			float3 h = float3(SpanMeters / OutputWidth, .5 * (BodySampleHeight(id.z + 1.5) - BodySampleHeight(max(.5, float(id.z) - .5))));
			float3 plus = float3(ReadFront(int3(id) + int3(1, 0, 0)).x, ReadFront(int3(id) + int3(0, 1, 0)).x, ReadFront(int3(id) + int3(0, 0, 1)).x);
			float3 minus = float3(ReadFront(int3(id) - int3(1, 0, 0)).x, ReadFront(int3(id) - int3(0, 1, 0)).x, ReadFront(int3(id) - int3(0, 0, 1)).x);
			float3 slope = (plus - minus) * .5 / h;
			float correction = dot(clamp(plus - f.x, -h, h) + clamp(minus - f.x, -h, h), float3(.137, .137, .145));
			float v = f.x + correction;
			// Partly fill one-cell notches inside the plume. Require support
			// on both sides so a lone advancing tip cannot extend itself.
			const float3 bridge = max(0., min(plus, minus) - f.x);
			v += .35 * max(bridge.x, max(bridge.y, bridge.z));
			float dist = 80. + (v - 80.) * clamp(rsqrt(max(.05, dot(slope, slope))), .48, 1.32);
			// An analytic cap already has a rounded metric. Excess
			// smoothing here bridges neighbouring turrets.
			uint feederWidth, feederHeight;
			Feeders.GetDimensions(feederWidth, feederHeight);
			const float cap = feederWidth > Width ? smoothstep(1750., 3100., f.z) : 0.;
			// The elongated wake has little vertical curvature. Use the
			// existing neighbours to attenuate the correction there and
			// in the valleys where several thermal surfaces meet.
			const float bend = (2. * f.x - plus.z - minus.z) * (1.6 * CumulusReferenceRadius) / (h.z * h.z);
			convexity = cap * smoothstep(350., 1050., p.z) * lerp(.36, 1., saturate(bend));
			surface = lerp(surface, dist, smoothstep(720., 2300., f.z) * smoothstep(60., 550., p.z) * (1. - .90 * cap));
		}
		// Close the last half-cell before the ray reaches the height
		// limit. The moving head may dent the ceiling but cannot cut it.
		surface = min(surface, BodyHeight - p.z - 485.);
		float4 mat = float4(-5., 0., -525., 0.);
		[branch] if (f.y > .001 || surface >= -350.)
		{
			float2 uv = SourceUV(id.xy);
			float4 source = ReadCloudSource(Sources, TransmittanceSampler, uv);
			float2 feeder = Feeders.Load(int3(id.xy, 0)).gb;
			mat = CumulusMaterial(p, source, float4(surface, f.y, f.z, 0.), feeder, true, Level != 0);
			// Extend the development ramp above one for convex, mature
			// cores. Authored maps leave this extra range unused.
			mat.w += convexity * smoothstep(.42, 1., mat.w);
			// Restore the shallow PW margin lost to vertical filtering.
			mat.x += .18 * (1. - smoothstep(230., 680., feeder.x));
			if (!Level) {
				const float shoulder = f.x - f.w;
				mat.z += CumulusShoulderOffset(shoulder, 425.) - shoulder;
				float interior = min(mat.z, surface);
				float supply = smoothstep(.045, .24, mat.y) * smoothstep(650., 1450., feeder.x);
				mat.x = lerp(mat.x, max(mat.x, min(1.5, (interior - 90.) / 120.)), supply * smoothstep(65., 225., interior));
			}
		}
		// Match the far solution across a 16-cell overlap beyond the 32 km view.
		const uint2 rim = min(id.xy, Width - 1u - id.xy);
		[branch] if (OutputWidth > Width && min(rim.x, rim.y) < 16u)
		{
			const float4 inlet = Sources.SampleLevel(TransmittanceSampler, SourceUV(id.xy), 1.);
			mat = lerp(DistantMaterial(inlet, p.z), mat, smoothstep(0., 16., min(rim.x, rim.y)));
		}
		if (mat.y > 0.)
			InterlockedMax(OccupiedTop[i], id.z + 1);
		// Keep trilinear reconstruction local to the interface. An empty
		// cell must not pull an adjacent rounded surface into a sharp point.
		mat.z = clamp(mat.z, -525., 525.);
		Material[uint3(OutputCell(id.xy), id.z)] = mat;
	}
	GroupMemoryBarrierWithGroupSync();
	if (!lane.z)
		NextAir[OutputCell(id.xy)] = float4(OccupiedTop[i] ? min(BodyHeight, BodySampleHeight(OccupiedTop[i] + 1.5) + 4.) : 0., 0., 0., 0.);
}

	[numthreads(8, 8, 1)] void extendCumulus(uint2 xy : SV_DispatchThreadID)
{
	const uint border = (OutputWidth - Width) / 2u;
	if (all(xy >= border) && all(xy < OutputWidth - border))
		return;
	const float4 inlet = Sources.SampleLevel(TransmittanceSampler, (xy + .5) / OutputWidth, 1.);
	uint top = 0;
	[unroll] for (uint z = 0; z < BodyLevels; ++z)
	{
		const float4 mat = DistantMaterial(inlet, BodySampleHeight(z + .5));
		Material[uint3(xy, z)] = mat;
		if (mat.y > 0.)
			top = z + 1u;
	}
	NextAir[xy] = float4(top ? min(BodyHeight, BodySampleHeight(top + 1.5) + 4.) : 0., 0., 0., 0.);
}
