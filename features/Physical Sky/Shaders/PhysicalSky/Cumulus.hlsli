#ifndef PHYSICAL_SKY_CUMULUS_HLSLI
#define PHYSICAL_SKY_CUMULUS_HLSLI
#include "PhysicalSky/CloudBody.hlsli"

Texture3D<unorm float4> TexCloudShapeNoise : register(t4);
Texture2D<unorm float2> TexCloudProfileLUT : register(t11);
Texture2D<unorm float3> TexCloudAdjustmentLUT : register(t12);
Texture3D<unorm float> TexCumulusParent : register(t75);
// Metres below the nominal LCL reserved in the ray and light grids.
static const float CumulusBaseAllowance = 192.;
static const float CumulusInletHeight = 690.;  // Maximum depth of the reconstructed feeder in metres.
// Mean green tracer and B/A billow values of the packed NoiseVoxel tile.
// Multiplying by the travel in metres bounds the outward motion of each band.
static const float2 CumulusRollMean = float2(.135, .380);
static const float2 CumulusFringeMean = float2(.135, .398);
static const float2 CumulusRollTravel = float2(138., 86.);
static const float2 CumulusFringeTravel = float2(43., 26.);
static const float CumulusMixingReach = dot(CumulusRollMean, CumulusRollTravel) + dot(CumulusFringeMean, CumulusFringeTravel);

// Positive inside. Sampling two interleaved lattices gives the nearest lobe
// centre in the air mass. The distance varies in all three directions.
float CumulusLobeDistance(float3 position, float spacing, float3 phase)
{
	const float3 cell = position / spacing + phase;
	const float3 a = frac(cell + .5) - .5;
	const float3 b = frac(cell) - .5;
	return spacing * (.385 - sqrt(min(dot(a, a), dot(b, b))));
}

float CumulusRoundUnion(float a, float b, float width)
{
	const float overlap = max(width - abs(a - b), 0.);
	return max(a, b) + overlap * overlap / (4. * width);
}

float3 CloudEddyPosition(float3 p)
{
	return float3(dot(p, float3(2, -2, 1)), dot(p, float3(1, 2, 2)), dot(p, float3(-2, -1, 2))) / 3.0;
}

float FeederLift(float4 column)
{
	return BodyHeight * (column.y + 0.57 * column.w);
}

struct CumulusMixture
{
	float margin, lcl, height, type, coverage, saturation, fed, compact;
};

// The signed PW excess survives inside the cloud. Inlet strength varies the
// condensation threshold and the distance that a connected front can advance.
CumulusMixture CumulusMoisture(float3 p, float4 column, float water, float local, float regional, float mip, bool skipNoise, bool broad = false)
{
	CumulusMixture m;
	const float supply = max(smoothstep(1900., 3000., local), smoothstep(.12, .85, max(water, column.x)));
	m.fed = supply * smoothstep(560., 1490., local) * smoothstep(395., 760., regional);
	m.compact = smoothstep(720., 3100., local);
	const float shred = 1. - smoothstep(125., 250., regional);
	const float3 uv = CloudEddyPosition(p) / 3400.;
	float coarse = .5, full = .5, mid = .5, inner = .5, shoulder = .5;
	if (!skipNoise) {
		coarse = TexCumulusParent.SampleLevel(TileableSampler, uv, max(0., mip - 2.5));
		shoulder = TexCumulusParent.SampleLevel(TileableSampler, uv * (3400. / 1740.) + float3(.62, .15, .34), max(0., mip - 1.6));
		full = TexCloudShapeNoise.SampleLevel(TileableSampler, uv, max(0., mip - 2.5)).r;
		if (!broad) {
			mid = TexCloudShapeNoise.SampleLevel(TileableSampler, uv.yzx * (3400. / 940.) + float3(.17, .63, .42), max(0., mip - .71)).r;
			inner = TexCloudShapeNoise.SampleLevel(TileableSampler, uv * (3400. / 505.) + float3(.41, .79, .27), max(0., mip)).r;
		}
	}
	m.lcl = p.z + m.fed * ((coarse - .5) * 210. + (shoulder - .5) * 115. - 25. - 55. * (1. - water)) + (1. - m.fed) * shred * ((coarse - .5) * 235. + (shoulder - .5) * 85.);
	const float depth = 510. + 470. * smoothstep(125., 260., regional) + 2.1 * max(local - 575., 0.);
	m.height = saturate(max(0., m.lcl) / depth);
	const float billow = saturate(column.z / max(.001, column.x));
	m.type = .16 + .18 * billow;
	float2 profileUV = float2(m.type, m.height);
	const float top = max(TexCloudProfileLUT.SampleLevel(TransmittanceSampler, profileUV, 0).g,
		TexCloudAdjustmentLUT.SampleLevel(TransmittanceSampler, profileUV, 0).r);
	const float vertical = top * TexCloudProfileLUT.SampleLevel(TransmittanceSampler, float2(.5, m.height), 0).r;
	const float reserve = (1. - smoothstep(230., 345., regional)) * (1. - smoothstep(.39, .46, billow));
	m.coverage = saturate(.22 * column.x + .78 * saturate(column.y * BodyHeight / 690.));
	m.coverage += max(shred, .76 * reserve) * max(0., saturate(1.26 * column.x) - m.coverage);
	const float dry = 1. - saturate(m.height / .30);
	const float available = pow(saturate(m.coverage), 1. - .61 * dry * dry) * lerp(1., saturate(water / max(.005, column.x)), m.fed);
	m.saturation = lerp(available, pow(saturate(water), .78), m.fed) * lerp(vertical, 1., m.fed) * smoothstep(0., .06, water);
	// The moments are footprint-premultiplied. A fractional inlet feeds
	// less liquid, while the air inside a wet filament still condenses at
	// the depth and humidity of its source parcel.
	const float sourceDepth = BodyHeight * column.y / max(.001, column.x);
	const float fractionalSupply = sqrt(saturate(column.x));
	const float parcel = lerp(.90, 1., fractionalSupply);
	const float parcelHeight = max(0., m.lcl) / max(1., sourceDepth * lerp(.55, 1., fractionalSupply));
	const float wetLayer = pow(parcel, 1. - .61 * dry * dry) * vertical * (1. - smoothstep(.55, 1., parcelHeight)) * smoothstep(0., .06, water / max(.001, column.x));
	m.saturation = lerp(max(m.saturation, wetLayer), m.saturation, m.fed);
	const float lower = smoothstep(.38, .86, m.coverage) * (1. - smoothstep(.18, .42, m.height));
	const float developing = sqrt(m.fed) * (1. - m.compact);
	const float trough = (1. - smoothstep(.33, .60, mid)) * (1. - smoothstep(.36, .65, inner));
	const float threshold = .87 + .155 * m.fed - (.80 + .01 * m.fed) * m.saturation + (1. - m.fed) * (.46 * (1. - smoothstep(0., .28, m.saturation)) - .09 * lower) - .075 * shred * smoothstep(.28, .74, column.x) + .22 * developing * trough;
	const float parent = .5 + (1. - .27 * m.fed + .90 * developing) * (coarse - .5) - threshold;
	const float octave = (1. - m.compact) * ((1. + .80 * developing) * (full - coarse) + (.50 + developing) * (mid - .5) - .065 - .06 * developing);
	m.margin = min(parent / .22, (parent + octave) / .24);
	return m;
}

float CumulusShoulderOffset(float move, float rind)
{
	const float recess = max(-move, 0.);
	return max(move, 0.) - rind * recess / (rind + recess);
}

// Broad PW excess, peak liquid, connected front distance in metres and
// crown development. The native child and droplet fields remain unresolved.
float4 CumulusMaterial(float3 p, float4 column, float4 body, float2 feeder, bool hasBody, bool skipNoise)
{
	if (body.y <= .001 && body.x < -350.)
		return float4(-5., 0., -1450., 0.);
	const CumulusMixture m = CumulusMoisture(p, column, body.y, body.z, feeder.x, 0., skipNoise, true);
	const float shoulder = smoothstep(-160., 40., body.x);
	const float compact = hasBody ? m.compact * max(shoulder, smoothstep(.18, .92, max(column.x, body.y))) : 0.;
	const float travel = max(0., body.x - min(m.margin * 187., m.lcl)) * (1. - smoothstep(-42., 145., m.margin * 187.));
	float native = m.margin + travel * .0056 * m.fed;
	if (hasBody)
		native = lerp(native, min(native, 1. + body.x / 96.), m.fed);
	// A developed roll inherits liquid from the feeding updraft even
	// after it moves beyond the painted footprint. Uniform grey inlets
	// carry their own smaller water budget all the way up.
	const float donor = smoothstep(.60, .90, feeder.y);
	const float retained = lerp(.33, 1., body.y) * lerp(smoothstep(.04, .90, body.y), 1., donor);
	// Once the transported plume supplies the parcel, its dilute mixture
	// and its billowing core must cross the same condensation front. Falling
	// back to the inlet's vertical profile here extrudes the footprint on
	// the lower sides, even when the advancing wet front itself is rounded.
	const float transported = hasBody ? smoothstep(640., 1650., body.z) : 0.;
	native = lerp(native, body.x / 175., transported);
	const float liquid = lerp(lerp(min(column.x, m.coverage), retained, compact),
		lerp(body.y, retained, compact), transported);
	return float4(clamp(native, -5., 5.), liquid, body.x, compact);
}

#endif
