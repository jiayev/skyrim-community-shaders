#include "PhysicalSky/CloudBody.hlsli"

SamplerState TileableSampler : register(s0);
SamplerState TransmittanceSampler : register(s1);
#include "PhysicalSky/Cumulus.hlsli"

cbuffer BodyParameters : register(b1)
{
	float2 SpanMeters;
	float2 OriginMeters;
	float TransportPhase;
	uint Level;
	uint Width;
	float DetailStrength;
};
Texture2D<float4> Sources : register(t0);
Texture2D<float4> Previous : register(t1);
Texture3D<float4> Transport : register(t2);
Texture3D<float4> Billowy : register(t3);
RWTexture2D<float4> Front : register(u0);
RWTexture2D<float4> NextAir : register(u1);

float3 Position(uint2 xy, uint level)
{
	return float3(OriginMeters + ((xy + .5) / Width - .5) * SpanMeters, BodySampleHeight(level + .5));
}

// Bright, narrow inlets carry more moisture into their surroundings than
// an area-average of a sparse coverage map would suggest.
Texture2D<float4> Feeders : register(t6);
Texture2D<float4> ColumnInlets : register(t7);
RWTexture3D<float4> Material : register(u2);
[numthreads(8, 8, 1)] void measureCumulusFeeders(uint2 xy : SV_DispatchThreadID) {
	uint w, h;
	NextAir.GetDimensions(w, h);
	if (any(xy >= uint2(w, h)))
		return;
	const float2 uv = (xy + .5) / float2(w, h);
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
	const float2 ground = OriginMeters + (uv - .5) * SpanMeters;
	const float3 stem = CloudEddyPosition(float3(ground, 0.)) / 3350. + float3(.43, .81, .17);
	const float pulse = TexCumulusParent.SampleLevel(TileableSampler, stem, 1.);
	const float neighbours = TexCumulusParent.SampleLevel(TileableSampler, stem, 4.5);
	const float deficit = smoothstep(-.025, .13, neighbours - pulse);
	const float2 moisture = wetFootprint / max(1., square);
	NextAir[xy] = float4(deficit, regional, lerp(moisture.x, max(moisture.x, moisture.y), smoothstep(850., 2200., regional)), regionalLift / totalWeight);
}

	// Ascend one layer from an immutable, fully populated lower layer. Both the
	// remaining lift and the humidity travel with the air, including across tiles.
	[numthreads(8, 8, 1)] void buildCloudBody(uint2 xy : SV_DispatchThreadID)
{
	uint airSize, airHeight;
	NextAir.GetDimensions(airSize, airHeight);
	if (any(xy >= airSize))
		return;
	const uint ratio = airSize / Width;
	// The even fine-grid sites coincide with coarse-grid centres.
	const float2 uv = (xy + .5 * ratio) / airSize;
	const float3 p = float3(OriginMeters + (uv - .5) * SpanMeters, BodySampleHeight(Level + .5));
	const float dz = Level ? p.z - BodySampleHeight(Level - .5) : p.z;
	const float3 eddy = CloudEddyPosition(p) / 3400.;
	const float2 drift = float2(TexCumulusParent.SampleLevel(TileableSampler, eddy + float3(.19, .63, .34), 0),
							 TexCumulusParent.SampleLevel(TileableSampler, eddy + float3(.58, .12, .87), 0)) -
	                     .5;
	float2 velocity = 2.8 * drift;
	if (TransportPhase >= 0.) {
		const float level = (5.5 + min(18.5, p.z / 195.)) / 32.;
		velocity += 1.4 * (ReadConvectiveAir(Transport, TileableSampler, p.xy / 6900., level, TransportPhase).rg - .5);
	}
	const float4 feeder = Feeders.SampleLevel(TransmittanceSampler, uv, 0);

	// On the underside of a PW maximum the parcel converges towards the
	// updraft. On its upper side the same gradient sends moist air outwards.
	const float3 parcel = CloudEddyPosition(p);
	const float3 parcelSite = parcel / 8700. + float3(.28, .67, .11);
	const float roll = TexCumulusParent.SampleLevel(TileableSampler, parcelSite, 0);
	const float3 dx = CloudEddyPosition(float3(270., 0., 0.)) / 8700.;
	const float3 dy = CloudEddyPosition(float3(0., 270., 0.)) / 8700.;
	const float3 dzSite = CloudEddyPosition(float3(0., 0., 270.)) / 8700.;
	const float2 gradient = float2(
		TexCumulusParent.SampleLevel(TileableSampler, parcelSite + dx, 0) - TexCumulusParent.SampleLevel(TileableSampler, parcelSite - dx, 0),
		TexCumulusParent.SampleLevel(TileableSampler, parcelSite + dy, 0) - TexCumulusParent.SampleLevel(TileableSampler, parcelSite - dy, 0));
	const float verticalGradient = TexCumulusParent.SampleLevel(TileableSampler, parcelSite + dzSite, 0) -
	                               TexCumulusParent.SampleLevel(TileableSampler, parcelSite - dzSite, 0);
	velocity += clamp(14. * gradient * verticalGradient, -1.45, 1.45) * smoothstep(450., 1500., feeder.y);
	const float4 source = Sources.SampleLevel(TransmittanceSampler, uv, 0);
	float4 air;
	if (Level == 0u) {
		// A broad group of inlets feeds a common lower cloud. The excess
		// buoyancy of a narrow inlet is diluted by the surrounding air.
		const float deep = smoothstep(600., 1450., feeder.y);
		const float inletLift = FeederLift(source);
		const float retained = saturate(feeder.w / max(1., inletLift));
		const float neighbourhood = saturate(feeder.w / max(1., feeder.y));
		const float mantle = smoothstep(.018, .43, neighbourhood);
		const float pulse = TexCumulusParent.SampleLevel(TileableSampler, eddy * 1.48 + float3(.69, .23, .31), 0);
		const float sidePulse = smoothstep(.25, .75, pulse);
		const float shoulder = feeder.y * (.15 + .41 * neighbourhood + .32 * sidePulse) * mantle;
		const float mixedCover = feeder.b * mantle * lerp(.70, 1., sidePulse);
		const float supply = max(source.x, mixedCover * deep);
		const float thermal = TexCumulusParent.SampleLevel(TileableSampler, eddy * .46 + float3(.17, .35, .67), 0);
		const float vigour = smoothstep(.31, .72, .60 * thermal + .40 * pulse);
		const float core = inletLift * lerp(.45, 1.16, smoothstep(.06, .64, retained)) * lerp(.26, 1.20, vigour);
		const float head = lerp(inletLift, max(shoulder, core), deep);
		air = supply * float4(1., head, saturate(supply * 1.20), head);
	} else {
		// The prototype mixes with sigma = 0.66 cells per 64 m of ascent.
		// Variance adds along the trajectory, including on unequal height steps.
		const float2 cell = SpanMeters / airSize;
		const float2 variance = (.66 * .66 * 64. * dz) / (cell * cell);
		const float2 offset = min(variance, sqrt(variance));
		const float2 diagonal = float2(offset.x, -offset.y);
		const float2 driftTexels = -velocity * dz * (airSize / SpanMeters);
		// Round the offset before adding the window-local address. A scroll
		// then preserves the hardware's subtexel weights at every ascent level.
		const float2 center = xy + .5;
		air = .25 * (Previous.SampleLevel(TransmittanceSampler, (center + round((driftTexels + offset) * 256.) / 256.) / airSize, 0) +
						Previous.SampleLevel(TransmittanceSampler, (center + round((driftTexels - offset) * 256.) / 256.) / airSize, 0) +
						Previous.SampleLevel(TransmittanceSampler, (center + round((driftTexels + diagonal) * 256.) / 256.) / airSize, 0) +
						Previous.SampleLevel(TransmittanceSampler, (center + round((driftTexels - diagonal) * 256.) / 256.) / airSize, 0));
	}
	const bool onFrontGrid = all(xy % ratio == 0u);
	if (air.r < .0003) {
		NextAir[xy] = 0.;
		if (onFrontGrid)
			Front[BodyTile(Level, Width) + xy / ratio] = float4(-2400., 0., 0., 0.);
		return;
	}

	// G, B and A travel as humidity-weighted moments of remaining lift,
	// condensed fraction and source lift. Dry air contributes zero to each.
	const float priorLiquid = saturate(air.b / air.r);
	const float local = air.a / air.r;
	float head = air.g / air.r;
	const float developed = smoothstep(640., 1650., local);
	const float edge = 1. - saturate(air.r);
	const float branch = TexCumulusParent.SampleLevel(TileableSampler, parcel / 4060. + float3(.43, .81, .17), 0);
	const float native = TexCumulusParent.SampleLevel(TileableSampler, parcel / 1830. + float3(.17, .48, .73), 0);
	const float plume = .68 * roll + .32 * branch;
	// Dry entrainment consumes both moisture and lift. The protected centre
	// of a rising pulse retains more of its source air than its flanks.
	const float exposure = 1. - smoothstep(.22, .75, plume);
	const float mixing = saturate(feeder.r + .9 * (.50 - branch));
	const float ascent = smoothstep(70., min(760., .38 * max(700., local)), p.z);
	const float liftLoss = .61 + .72 * edge + .43 * exposure + ascent * (3.2 * mixing * mixing - .17);
	head = min(max(0., head - dz * lerp(1., max(.25, liftLoss), developed)), max(0., BodyHeight - p.z));
	const float spent = 1. - saturate(head / 540.);
	const float dilution = edge * exposure / 1700. + ascent * mixing * mixing * (.32 + .68 * spent) * .0034;
	air.r *= exp(-dz * (developed * dilution + spent * spent / 175.));
	air.g = head * air.r;

	air.a = local * air.r;
	const float regional = lerp(feeder.y, local, developed);
	const CumulusMixture shallow = CumulusMoisture(p, source, air.r, local, regional, 0., false);
	// The large PW lobes share a wet interior. Smaller eddies modulate the
	// condensation margin most where ambient air is mixed into that interior.
	const float wet = saturate(air.r);
	const float flankMix = developed * ascent * mixing;
	const float entrainment = flankMix * (1. - .8 * wet * priorLiquid);
	const float parentMargin = -.64 * entrainment + 1.12 * (wet - .64) + 1.28 * (roll - .5) + .43 * (priorLiquid - .50) - .24 * spent;
	const float shoulder = saturate(1. - abs(parentMargin) / .52);
	const float broad = parentMargin + shoulder * (.72 + .16 * (1. - wet)) * (branch - .46);
	const float margin = broad + saturate(1. - abs(broad) / .26) * .44 * (native - .46);
	const float targetLiquid = saturate(.5 + margin);
	const float mixingLength = targetLiquid < priorLiquid ? lerp(190., 970., wet * (1. - spent) * (1. - entrainment)) : 140.;
	const float liquid = lerp(targetLiquid, priorLiquid, exp(-dz / mixingLength));
	air.b = wet * liquid;
	const float connected = smoothstep(.04, .27, max(priorLiquid, (1. - smoothstep(200., 860., p.z)) * wet));
	// Remaining lift protects the stem of a supplied thermal. A dry
	// plume cannot restart above its last liquid parcel on noise alone.
	const float stem = wet - .36 - .34 * spent - .09 * entrainment;
	const float supplied = lerp(-.40, 1.2, connected);
	const float wetMargin = max(stem, min(max(margin, (liquid - .53) * 1.4), supplied));
	const float core = min(shallow.lcl, min(wetMargin * 1120., (wet - .095) * 2600.));
	const float field = lerp(min(shallow.margin * 187., shallow.lcl), core, developed);
	NextAir[xy] = air;
	if (onFrontGrid)
		Front[BodyTile(Level, Width) + xy / ratio] = float4(field, flankMix, air.r, local);
}

float4 Neighbour(int2 xy, int level)
{
	return Previous.Load(int3(BodyTile(clamp(level, 0, int(BodyLevels) - 1), Width) + clamp(xy, 0, int(Width) - 1), 0));
}

float3 FrontGradient(int2 xy, int level)
{
	float2 dp = SpanMeters / Width;
	return float3((Neighbour(xy + int2(1, 0), level).r - Neighbour(xy - int2(1, 0), level).r) / (2. * dp.x),
		(Neighbour(xy + int2(0, 1), level).r - Neighbour(xy - int2(0, 1), level).r) / (2. * dp.y),
		(Neighbour(xy, level + 1).r - Neighbour(xy, level - 1).r) /
			(BodySampleHeight(min(level + 1, int(BodyLevels) - 1) + .5) - BodySampleHeight(max(level - 1, 0) + .5)));
}

// Locate sub-voxel crossings before extending distances. Dividing the field
// by its gradient away from a crossing produces shelves in flat, dry air.
[numthreads(4, 4, 4)] void locateCumulusFront(uint3 id : SV_DispatchThreadID) {
	if (any(id.xy >= Width) || id.z >= BodyLevels)
		return;
	const uint2 address = BodyTile(id.z, Width) + id.xy;
	const float3 p = Position(id.xy, id.z);
	float4 nearest = 0.;
	if (Level == 0u) {
		const float field = Previous.Load(int3(address, 0)).r;
		const float3 gradient = FrontGradient(id.xy, id.z);
		const float3 dp = float3(SpanMeters / Width, BodySampleHeight(id.z + 1.5) - p.z);
		float lo = field, hi = field;
		[unroll] for (int axis = 0; axis < 3; ++axis)
		{
			int3 delta = 0;
			delta[axis] = 1;
			const float a = Neighbour(int2(id.xy) + delta.xy, int(id.z) + delta.z).r;
			const float b = Neighbour(int2(id.xy) - delta.xy, int(id.z) - delta.z).r;
			lo = min(lo, min(a, b));
			hi = max(hi, max(a, b));
		}
		if (lo <= 0. && hi > 0.)
			nearest = float4(clamp(-field * gradient / max(dot(gradient, gradient), .001), -dp, dp), 1.);
	} else {
		float best = 1450. * 1450.;
		// Differences in local grid coordinates avoid subtracting two large
		// world positions. All nine candidates on a slice share its height.
		const float2 stepXY = Level * SpanMeters / Width;
		[loop] for (int z = -1; z <= 1; ++z)
		{
			const int layer = int(id.z) + int(Level) * z;
			if (layer < 0 || layer >= int(BodyLevels))
				continue;
			const uint2 tile = BodyTile(layer, Width);
			const float dz = BodySampleHeight(layer + .5) - p.z;
			[unroll] for (int y = -1; y <= 1; ++y)
				[unroll] for (int x = -1; x <= 1; ++x)
			{
				const int2 n = int2(id.xy) + int(Level) * int2(x, y);
				if (any(uint2(n) >= Width))
					continue;
				const float4 candidate = Previous.Load(int3(tile + n, 0));
				const float3 delta = float3(float2(x, y) * stepXY, dz) + candidate.xyz;
				const float ds = dot(delta, delta);
				if (candidate.w > 0. && ds < best) {
					best = ds;
					nearest = float4(delta, 1.);
				}
			}
		}
	}
	Front[address] = nearest;
}

float4 ReadFront(Texture2D<float4> atlas, float3 world)
{
	const float2 texelsPerMetre = Width / SpanMeters;
	const float2 worldTexel = round(world.xy * (256. * Width / SpanMeters)) / 256.;
	const float2 uv = clamp(worldTexel - OriginMeters * texelsPerMetre + .5 * Width, .5, Width - .5);
	const float k = clamp(BodySampleIndex(world.z), 0., float(BodyLevels - 1u));
	const uint lo = uint(k);
	const float h0 = BodySampleHeight(lo + .5);
	const float w = saturate((world.z - h0) / (BodySampleHeight(lo + 1.5) - h0));
	return lerp(atlas.SampleLevel(TransmittanceSampler, (BodyTile(lo, Width) + uv) / (8. * Width), 0),
		atlas.SampleLevel(TransmittanceSampler, (BodyTile(min(lo + 1u, BodyLevels - 1u), Width) + uv) / (8. * Width), 0), w);
}

// Relax overlapping fronts, then connect the smaller crown rolls to their parent.
[numthreads(4, 4, 4)] void advanceCumulusFront(uint3 id : SV_DispatchThreadID) {
	if (any(id.xy >= Width) || id.z >= BodyLevels)
		return;
	const uint2 addr = BodyTile(id.z, Width) + id.xy;
	float4 f = Previous.Load(int3(addr, 0));
	if (Level == 0u || Level == 0xffffffffu) {
		if (f.b < 0.) {
			bool attached = false;
			[unroll] for (int axis = 0; axis < 3; ++axis)
			{
				int3 d = 0;
				d[axis] = 1;
				const float4 a = Neighbour(int2(id.xy) + d.xy, int(id.z) + d.z);
				const float4 b = Neighbour(int2(id.xy) - d.xy, int(id.z) - d.z);
				attached = attached || (a.r > 0. && a.b >= 0.) || (b.r > 0. && b.b >= 0.);
			}
			if (attached || Level == 0xffffffffu) {
				f.b = -1. - f.b;
				if (!attached)
					f.r = min(f.g, -64.);
			}
		}
	} else if (f.r > -1450. || f.g > -1450.) {
		// Extend the remaining travel of attached rolls isotropically in metres.
		// A locally steeper slope would pinch a roll against its parent's side.
		const float2 cell = SpanMeters / Width;
		const float z = BodySampleHeight(id.z + .5);
		const float dz = BodySampleHeight(id.z + 1.5) - z;
		const float down = z - BodySampleHeight(int(id.z) - .5);
		const float3 plus = float3(Neighbour(int2(id.xy) + int2(1, 0), id.z).g,
								Neighbour(int2(id.xy) + int2(0, 1), id.z).g, Neighbour(id.xy, id.z + 1).g) -
		                    f.g;
		const float3 minus = float3(Neighbour(int2(id.xy) - int2(1, 0), id.z).g,
								 Neighbour(int2(id.xy) - int2(0, 1), id.z).g, Neighbour(id.xy, int(id.z) - 1).g) -
		                     f.g;
		const float3 slope = max(0., max(plus / float3(cell, dz), minus / float3(cell, down)));
		const float dt = rsqrt(dot(rcp(cell), rcp(cell)) + rcp(down * down));
		f.g += dt * max(0., length(slope) - 1.);
		f.r = max(f.r, f.g);
	}
	Front[addr] = f;
}

groupshared uint OccupiedTop[8];

[numthreads(4, 2, 64)] void growCumulus(uint3 id : SV_DispatchThreadID, uint3 lane : SV_GroupThreadID) {
	const uint column = lane.x + 4u * lane.y;
	if (lane.z == 0u)
		OccupiedTop[column] = 0u;
	GroupMemoryBarrierWithGroupSync();
	if (all(id.xy < Width) && id.z < BodyLevels) {
		const uint2 texel = BodyTile(id.z, Width) + id.xy;
		const float3 p = Position(id.xy, id.z);
		const float4 f = Previous.Load(int3(texel, 0));
		float4 output;
		if (Level == 0u) {
			// Sources holds the immutable root field; f points to its nearest
			// crossing. Inherit water from just inside the feeding shoulder.
			const float4 raw = Sources.Load(int3(texel, 0));
			const float sign = raw.r > 0. ? 1. : -1.;
			const float root = sign * (f.w > 0. ? length(f.xyz) : 1450.);
			float3 normal = -sign * f.xyz / max(1., length(f.xyz));
			const float3 inside = p + f.xyz + normal * 90.;
			const float4 support = ReadFront(Sources, inside);
			const float carrier = smoothstep(-1430., -25., root);
			const float local = max(raw.a, support.a * carrier);
			const float water = max(raw.b, support.b * carrier * smoothstep(560., 1490., local));
			const float3 site = p + f.xyz;
			const float fed = smoothstep(560., 1490., local);
			const float gate = fed * smoothstep(-10., 195., site.z) * smoothstep(.10, .77, support.b);
			const float3 parcel = CloudEddyPosition(p);
			const float parent = TexCumulusParent.SampleLevel(TileableSampler, parcel / 5200. + float3(.67, .13, .36), 0);
			const float branch = TexCumulusParent.SampleLevel(TileableSampler, parcel / 2800. + float3(.62, .15, .34), 0);
			const float head = smoothstep(.29, .79, .68 * parent + .32 * branch);
			// A spent feeder limits how far its shoulder can refill the gap to the next core.
			const float reach = gate * min(920., .25 * local) * head * (1. - .92 * support.g);
			const float roll = root + reach;
			output = float4(root, roll, water, local);
		} else if (Level == 1u) {
			const float local = f.a;
			const float developed = smoothstep(800., 2650., local);
			// The upper and lower grid spacings differ. Filter the transported
			// parent over a physical mixing length before resolving the smaller PW heads.
			const float dz = min(270., .84 * min(SpanMeters.x, SpanMeters.y) / Width);
			const float above = ReadFront(Previous, p + float3(0., 0., dz)).r;
			const float below = ReadFront(Previous, p - float3(0., 0., dz)).r;
			const float original = f.r + .45 * developed * (clamp(above - f.r, -dz, dz) + clamp(below - f.r, -dz, dz));
			const float vigor = developed * smoothstep(15., 420., p.z);
			const float3 coords = CloudEddyPosition(p);
			// A broad roll carries the shoulder. Embed a second, round thermal in
			// that face, so it can push out sideways without cutting its own root.
			// Both distances are in metres before the 80 m closing pass.
			const float pulse = TexCumulusParent.SampleLevel(TileableSampler, coords / 5800. + float3(.77, .28, .59), 1);
			const float3 warp = Billowy.SampleLevel(TileableSampler, coords / 7400. + float3(.19, .61, .27), 3).bga;
			const float3 site = coords + 470. * (warp - float3(.38, .135, .398)) * DetailStrength;
			const float head = CumulusLobeDistance(site, 1820., float3(.53, .14, .68));
			const float parent = original + 550. * (pulse - .46);
			const float bud = .67 * parent + .88 * head - 114.;
			const float joined = CumulusRoundUnion(parent - 50., bud, 125.);
			const float tethered = max(joined, original - 95.);
			const float launch = lerp(original, tethered, vigor * smoothstep(.05, .40, f.b)) - 80.;
			const float water = launch > 0. && original <= 0. ? -1. - f.b : f.b;
			output = float4(launch, original, water, local);
		} else {
			// Publish the feeding shoulder. The density query resolves smaller
			// lobes between samples of this weather volume.
			const float4 launch = Sources.Load(int3(texel, 0));
			const float sign = launch.r > 0. ? 1. : -1.;
			const float dist = f.w > 0. ? length(f.xyz) : 1450.;
			const float3 normal = -sign * f.xyz / max(1., length(f.xyz));
			const float strength = smoothstep(960., 2950., launch.a) * smoothstep(150., 680., p.z);
			const float surface = lerp(launch.g, sign * dist + 80., strength);
			const float shoulder = surface - launch.g;
			const float2 uv = (id.xy + .5) / Width;
			const float4 inlet = ReadCloudSource(ColumnInlets, TransmittanceSampler, uv);
			const float4 body = float4(surface, launch.b, launch.a, shoulder);
			const float2 feeder = Feeders.Load(int3(id.xy, 0)).gb;
			float4 material = CumulusMaterial(p, inlet, body, feeder, true, Level == 3u);
			// Store the zero-displacement child front. Its native roll is
			// bounded by its travel budget on either side of this surface.
			const float rind = 195. + 85. * smoothstep(-.4, .7, -normal.z);
			if (Level == 2u) {
				if (material.w > 0.)
					material.z += CumulusShoulderOffset(shoulder, rind) - shoulder;
				// Entrained air can evaporate near an exposed face. Deeper
				// inside a wet shoulder the transported liquid also supplies
				// the native PW component of the mixture.
				const float interior = min(material.z, surface);
				const float coreMargin = min(1.5, (interior - 90.) / 120.);
				const float supply = smoothstep(.045, .24, material.y) * smoothstep(650., 1450., feeder.x);
				material.x = lerp(material.x, max(material.x, coreMargin), supply * smoothstep(65., 225., interior));
			}
			Material[id] = material;
			output = float4(normal, shoulder);
			if (launch.b > .001 || surface >= -(350. + CumulusMixingReach))
				InterlockedMax(OccupiedTop[column], id.z + 1u);
		}
		Front[texel] = output;
	}
	GroupMemoryBarrierWithGroupSync();
	if (Level >= 2u && lane.z == 0u && all(id.xy < Width)) {
		const uint top = OccupiedTop[column];
		Front[BodyTile(BodyLevels, Width) + id.xy] = float4(top ? min(BodyHeight, BodySampleHeight(top + 1.5) + 4.) : 0., Feeders.SampleLevel(TransmittanceSampler, (id.xy + .5) / Width, 0).g, 0., 0.);
	}
}
