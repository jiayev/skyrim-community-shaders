#include "Common/Random.hlsli"
#include "PhysicalSky/RegionalWeather.hlsli"

// Generate the altostratus sheet, altocumulus cells and wave packets in world metres.
//
// Writes co-sited coverage-weighted physical moments so filtering and SceneManager transitions
// preserve height, thickness and morphology:
//   Map A (Geo): R = F, G = F * (zBaseOffset / 4000 + 0.5),
//                                 B = F * (thickness / 4000), A = B * opticalDensity
//   Map B (Mat): R = F * erosion, G = F * cumuliform,
//                                 B = F * virgaStrength, A = F * glaciation
// Map C (Virga): F * terminal fall distance / 2000

static const float MidHeightScaleMeters = 4000.0;
static const float MidShapeTexelMeters = 48000.0 / 1024.0;
static const float TwoPi = 6.28318530718;

cbuffer MidCloudGenerationParams : register(b1)
{
	float4 Window;        // originX, originY, spanX, spanY (metres)
	float4 Weather;       // coverage, cloudForm, thicknessScale, weight
	float4 Synoptic;      // systemWavelength, patchWavelength, regionalContrast, edgeSoftness
	float4 Cells;         // cellSpacing, cellStrength, bandDirectionRad, bandWavelength
	float4 Bands;         // bandBend, bandStrength, bandUndulation, crossWaveStrength
	float4 Lenticular;    // lenticularStrength, lenticularLength, lenticularAspect, laminarStacking
	float4 Turrets;       // turretStrength, turretSpacing, turretHeight, baseThickness
	float4 Microphysics;  // opticalDensity, erosion, virgaStrength, glaciation
	float4 PaintRect;     // paintOriginX, paintOriginY, invPaintSpanX, invPaintSpanY (metres)
	float4 PaintControl;  // paintedWeight, phase, finitePaint, hasPaintedMaterial
	uint Seed;
	uint CellPattern;  // 0 = closed Ac cells (stratiformis), 1 = lacunosus lace, 2 = floccus tufts
	uint HasPrevious;
	uint PixelOffsetX;
	float VirgaDepth;
	uint PaintedMapMode;  // 0 = v1, 1 = v2 with depth texture, 2 = v2 with configured depth
	float StabilityBias;
	uint PixelOffsetY;
	RegionalWeather Region;
	float LayerLiftMeters;
	float CumulusOutflow;
	float2 OutflowPadding;
	float4 OutflowRects[3];
	float4 OutflowStates[3];  // Age, source base offset, availability, texels per metre.
};

Texture2D<float4> TexPaintedGeo : register(t0);
Texture2D<float4> TexPaintedMat : register(t1);
Texture2D<float4> TexPreviousGeo : register(t2);
Texture2D<float4> TexPreviousMat : register(t3);
Texture2D<float> TexPaintedVirga : register(t4);
Texture2D<float> TexPreviousVirga : register(t5);
Texture2D<float2> TexOutflowSupply[3] : register(t6);
RWTexture2D<float4> OutputGeo : register(u0);
RWTexture2D<float4> OutputMat : register(u1);
RWTexture2D<float> OutputVirga : register(u2);
SamplerState WrapSampler : register(s0);
SamplerState ClampSampler : register(s1);

uint HashCell(int2 cell, uint salt)
{
	uint s = uint(cell.x) * 1597334677u ^ uint(cell.y) * 3812015801u ^ (salt * 2246822519u);
	return Random::pcg(s);
}

float HashFloat(int2 cell, uint salt)
{
	return float(HashCell(cell, salt) >> 8u) * (1.0 / 16777216.0);
}

float2 HashFloat2(int2 cell, uint salt)
{
	uint h0 = HashCell(cell, salt);
	uint s1 = h0 ^ 0x9e3779b9u;
	uint h1 = Random::pcg(s1);
	return float2(h0 >> 8u, h1 >> 8u) * (1.0 / 16777216.0);
}

float2 HashUnitGrad(int2 cell, uint salt)
{
	const float a = HashFloat(cell, salt) * TwoPi;
	return float2(cos(a), sin(a));
}

// 2D quintic gradient noise with exact analytical derivatives: (value, dVal/dx, dVal/dy).
float3 GradNoiseDeriv(float2 p, uint salt)
{
	const int2 i = int2(floor(p));
	const float2 f = frac(p);
	const float2 u = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
	const float2 du = 30.0 * f * f * (f * (f - 2.0) + 1.0);

	const float2 g00 = HashUnitGrad(i + int2(0, 0), salt);
	const float2 g10 = HashUnitGrad(i + int2(1, 0), salt);
	const float2 g01 = HashUnitGrad(i + int2(0, 1), salt);
	const float2 g11 = HashUnitGrad(i + int2(1, 1), salt);

	const float v00 = dot(g00, f - float2(0.0, 0.0));
	const float v10 = dot(g10, f - float2(1.0, 0.0));
	const float v01 = dot(g01, f - float2(0.0, 1.0));
	const float v11 = dot(g11, f - float2(1.0, 1.0));

	const float k0 = v00;
	const float k1 = v10 - v00;
	const float k2 = v01 - v00;
	const float k3 = v00 - v10 - v01 + v11;

	const float val = k0 + k1 * u.x + k2 * u.y + k3 * u.x * u.y;
	const float2 gInterp = g00 + (g10 - g00) * u.x + (g01 - g00) * u.y + (g00 - g10 - g01 + g11) * (u.x * u.y);
	const float2 d = gInterp + du * float2(k1 + k3 * u.y, k2 + k3 * u.x);
	return float3(val, d) * 1.41421356;
}

float3 GradNoiseDerivAnim(float2 p, float phase, uint salt)
{
	const float step0 = floor(phase);
	const float t = frac(phase);
	const float w = t * t * (3.0 - 2.0 * t);
	const float norm = rsqrt((1.0 - w) * (1.0 - w) + w * w);
	const uint s0 = salt + uint(int(step0)) * 131u;
	const uint s1 = salt + uint(int(step0) + 1) * 131u;
	return lerp(GradNoiseDeriv(p, s0), GradNoiseDeriv(p, s1), w) * norm;
}

float GradNoiseAnim(float2 p, float phase, uint salt)
{
	return GradNoiseDerivAnim(p, phase, salt).x;
}

// Normalized divergence-free curl displacement (RMS ~ 1.0, bounded Jacobian -> zero marbling).
float2 CurlFlow(float2 p, float phase, uint salt)
{
	const float3 nd = GradNoiseDerivAnim(p, phase, salt);
	return float2(nd.z, -nd.y) * 0.45;
}

// Nyquist filter factor: 1.0 when wavelength is cleanly resolved (>= 3.5 texels), 0.0 below 2 texels.
// Prevents Moire aliasing on the 256 km Far window (500 m/texel) while preserving full detail on Near (47 m/texel).
float NyquistWeight(float wavelengthMeters, float texelMeters)
{
	return 1.0 - smoothstep(0.24, 0.50, texelMeters / max(wavelengthMeters, 1.0));
}

// Anti-aliased multi-octave rotated fBm following atmospheric k^-5/3 spectral slope.
float FbmAA(float2 worldP, float baseWavelengthM, uint octaves, float texelMeters, float phase, uint salt)
{
	float sum = 0.0;
	float amp = 0.5;
	float norm = 0.0;
	float wl = max(baseWavelengthM, 100.0);
	float2 p = worldP / wl;
	const float2x2 rot = float2x2(0.80, -0.60, 0.60, 0.80);
	[unroll] for (uint i = 0u; i < 6u; ++i)
	{
		if (i >= octaves)
			break;
		const float nyq = NyquistWeight(wl, texelMeters);
		if (nyq > 1e-3) {
			sum += amp * nyq * GradNoiseAnim(p, phase * (1.0 + 0.28 * float(i)), salt + i * 977u);
		}
		norm += amp;
		p = mul(rot, p) * 2.07 + float2(19.7, -13.1);
		wl *= (1.0 / 2.07);
		amp *= 0.52;
	}
	return saturate(0.5 + 0.5 * sum / max(norm, 1e-6));
}

// Ridged filament noise returning [0, 1] (high along wandering mesoscale convergence lines).
float RidgedFilament(float2 p, uint octaves, float phase, uint salt)
{
	float sum = 0.0;
	float amp = 0.62;
	float norm = 0.0;
	const float2x2 rot = float2x2(0.80, -0.60, 0.60, 0.80);
	[unroll] for (uint i = 0u; i < 3u; ++i)
	{
		if (i >= octaves)
			break;
		const float r = 1.0 - abs(GradNoiseAnim(p, phase * (1.0 + 0.25 * float(i)), salt + i * 733u));
		sum += amp * (r * r);
		norm += amp;
		p = mul(rot, p) * 2.04 + float2(-11.3, 23.7);
		amp *= 0.40;
	}
	return saturate(sum / max(norm, 1e-6));
}

// World-anchored infinite anisotropic directional band noise (zero-mean, finite-length forking crests).
float AnisoBandRidge(float2 pAligned, float wavelength, float aspect, float phase, uint salt)
{
	const float2 q = float2(pAligned.x / max(wavelength, 120.0), pAligned.y / max(wavelength * aspect, 280.0));
	const float3 nd = GradNoiseDerivAnim(q, phase, salt);
	return clamp(nd.y * 0.42, -1.0, 1.0);
}

// Cloudlets overlap inside a common layer. Returns cover, dome and peak.
float3 OrganicPuffs(float2 p, float phase, float sizeJitter, float elongation, uint salt)
{
	const int2 base = int2(floor(p));
	const float2 f = frac(p);
	float clear = 1.0;
	float bestDome = 0.0;
	float bestPeak = 0.0;

	[unroll] for (int dy = -1; dy <= 1; ++dy)
	{
		[unroll] for (int dx = -1; dx <= 1; ++dx)
		{
			const int2 cell = base + int2(dx, dy);
			const float2 jitter = HashFloat2(cell, salt);
			const float sizeRand = HashFloat(cell, salt ^ 0x6f2b9u);
			const float lifeSeed = HashFloat(cell, salt ^ 0x1d55bu);

			const float driftA = lifeSeed * TwoPi + phase * 1.0;
			const float2 center = float2(dx, dy) + lerp(0.14, 0.86, jitter) + 0.06 * float2(cos(driftA), sin(driftA));
			const float2 d = f - center;
			const float radius = lerp(0.42, 0.92, lerp(0.5, sizeRand, sizeJitter));
			// The widest axis bounds the rotated lobe.
			const float support = radius * (1.0 + 0.28 * elongation);
			if (dot(d, d) > support * support * 1.00001)
				continue;

			const float tilt = (HashFloat(cell, salt ^ 0xf13d7u) - 0.5) * 1.28;
			const float ct = cos(tilt), st = sin(tilt);
			const float2 dr = float2(d.x * ct - d.y * st, d.x * st + d.y * ct);
			const float2 scaled = float2(dr.x * (1.0 + 0.34 * elongation), dr.y / (1.0 + 0.28 * elongation));

			const float life = 0.76 + 0.24 * sin(phase * 1.1 + lifeSeed * TwoPi);
			const float r2 = dot(scaled, scaled) / (radius * radius);
			if (r2 < 1.0) {
				const float lobe = (1.0 - r2);
				const float soft = lobe * lobe;
				// A developing shoulder can occur on either flank. Keep its
				// support inside the parent so the outer edge tapers to zero.
				const float2 shOff = scaled - radius * float2(0.32 * ct, -0.36 * st) * (jitter.y < 0.5 ? -1.0 : 1.0);
				const float shoulder = saturate(1.0 - dot(shOff, shOff) / (0.40 * radius * radius));
				const float sh = shoulder * shoulder * lerp(0.32, 0.95, lifeSeed);

				const float combined = saturate(max(soft, sh) * life);
				clear *= (1.0 - combined);
				bestDome = max(bestDome, combined * lerp(0.52, 1.22, sizeRand));
				const float crown = max(pow(saturate(lobe), 0.75), 0.84 * shoulder);
				bestPeak = max(bestPeak, crown * life * pow(sizeRand, 1.15));
			}
		}
	}
	return float3(1.0 - clear, saturate(bestDome), saturate(bestPeak));
}

// Irregular, ragged wind-blown sinking-air perforations for real gossamer Ac lacunosus nets.
// Multi-scale irregular warping eliminates regular dot/honeycomb grid artifacts.
float LacunosusHoles(float2 p, float coverage, float phase, uint salt)
{
	const float2 irregWarp = CurlFlow(p * 0.42, phase * 0.35, salt + 17u) * 0.44 +
	                         CurlFlow(p * 1.15, phase * 0.55, salt + 41u) * 0.18;
	const float2 pw = p + irregWarp;
	const int2 base = int2(floor(pw));
	const float2 f = frac(pw);
	float holeMask = 1.0;

	[unroll] for (int dy = -1; dy <= 1; ++dy)
	{
		[unroll] for (int dx = -1; dx <= 1; ++dx)
		{
			const int2 cell = base + int2(dx, dy);
			const float presence = HashFloat(cell, salt ^ 0x3b81du);
			if (presence < 0.46)
				continue;
			const float2 jitter = HashFloat2(cell, salt);
			const float sizeR = HashFloat(cell, salt ^ 0x89a31u);

			const float2 center = float2(dx, dy) + lerp(0.08, 0.92, jitter);
			const float2 d = f - center;
			const float r = lerp(0.24, 0.78, sizeR * sizeR) * lerp(1.18, 0.76, saturate(coverage));
			const float stretch = lerp(1.10, 1.75, HashFloat(cell, salt ^ 0xa91c3u));
			const float support = r * 1.18 * stretch;
			if (dot(d, d) > support * support * 1.00001)
				continue;

			const float tilt = (HashFloat(cell, salt ^ 0x51c77u) - 0.5) * 1.65;
			const float ct = cos(tilt), st = sin(tilt);
			const float2 dr = float2(d.x * ct - d.y * st, d.x * st + d.y * ct);
			const float2 ell = float2(dr.x * stretch, dr.y / stretch);

			const float dist = length(ell);
			holeMask *= smoothstep(r * 0.42, r * 1.18, dist);
		}
	}
	return holeMask;
}

// Gravity-wave crests inside finite packets. The packet sets the regional
// distribution and a slower along-crest field lets individual bands break up.
// Crest, lift, packet envelope, and mixing on the evaporating flank.
float4 GravityWavePackets(float2 worldM, float2 dir, float2 perp,
	float wavelength, float elementScale, float bend, float crossStrength, float texelMeters, float phase, uint salt, float4 subpixelWave, out float4 roll)
{
	roll = 0.0;
	const float2 pRaw = float2(dot(worldM, dir), dot(worldM, perp));
	const float nyq = NyquistWeight(wavelength, texelMeters);

	// Moisture sets the extent of a packet, independently of the width of a wet crest.
	const float packetScale = max(wavelength * 14.0, 13000.0);
	const float2 pktWarp = CurlFlow(pRaw / (packetScale * 1.20), phase * 0.05, salt + 7u) * (0.12 * packetScale);
	const float packetNoise = FbmAA(pRaw + pktWarp, packetScale, 3u, texelMeters, phase * 0.08, salt + 19u);
	const float packetEnv = smoothstep(0.36, 0.66, packetNoise);

	if (nyq <= 1e-3) {
		return float4(0.0, 0.0, packetEnv, 0.0);
	}

	// Coordinates in wavelengths. Neighbouring fronts share the broad bend and
	// can converge or spread along a ridge. RegionNoise has slope <= 1.5 per
	// axis, so even at full bend d(cycles)/d(x/wavelength) stays above 0.58.
	const float2 waves = pRaw / wavelength;
	const float broadBend = RegionNoise(waves / float2(14.0, 5.0) + float2(0.0, phase * 0.06), salt + 43u) - 0.5;
	const float crestBend = RegionNoise(waves / float2(1.25, 2.5) + float2(0.0, phase * 0.12), salt + 167u) - 0.5;
	const float offset = bend * (1.45 * broadBend + 0.22 * crestBend);
	const float2 pBent = float2(pRaw.x + offset * wavelength, pRaw.y);

	const float primaryBillow = AnisoBandRidge(pBent, elementScale * 0.94, 4.2, phase * 0.20, salt + 71u);
	const float secondaryBillow = AnisoBandRidge(
		float2(pBent.x * 0.94 + pBent.y * 0.34, -pBent.x * 0.34 + pBent.y * 0.94),
		elementScale * 0.48, 3.0, phase * 0.28, salt + 113u);

	const float wavePhase = (waves.x + offset + phase * 0.15) * TwoPi;
	float waveSin, waveCos;
	sincos(wavePhase, waveSin, waveCos);
	const float2 projectedTexel = abs(dir) * subpixelWave.zw;
	const float unresolved = smoothstep(0.44, 0.50, max(projectedTexel.x, projectedTexel.y) / wavelength);
	const float2 wave = lerp(float2(waveSin, waveCos), subpixelWave.xy, unresolved);
	const float coherentRoll = wave.y;
	// Small condensate variations ride on larger gaps along the crest.
	const float lateralMoisture = FbmAA(float2(pBent.x, pBent.y / 1.15), max(elementScale * 1.15, 420.0), 3u, texelMeters, phase * 0.24, salt + 191u);
	const float alongCrest = FbmAA(float2(pBent.x * 0.55, pBent.y), max(2.0 * wavelength + 3.0 * elementScale, 3200.0), 3u, texelMeters, phase * 0.13, salt + 197u);
	const float packetActivity = smoothstep(0.02, 0.54, packetEnv) * lerp(0.48, 1.0, smoothstep(0.32, 0.62, alongCrest));

	const float evaporating = smoothstep(-0.3, 0.85, wave.x);
	const float strandWidth = max(118.0, 0.085 * elementScale);
	// Advected liquid filaments taper across the downstream flank at cloud level.
	const float streamers = NyquistWeight(strandWidth, texelMeters) *
	                        AnisoBandRidge(pBent.yx, strandWidth, 6.2, phase * 0.24, salt + 207u);
	// A liquid parcel can survive a fraction of a wavelength after a crest.
	// Trace the known wave phase upstream; narrow filaments last longer than
	// the surrounding mixed air. No extra weather/noise samples are needed.
	const float persistence = smoothstep(-0.42, 0.62, streamers + 0.24 * secondaryBillow);
	float lagSin, lagCos;
	sincos(lerp(0.66, 2.15, persistence), lagSin, lagCos);
	const float upstreamLift = dot(wave, float2(lagSin, lagCos));
	const float residualLift = max(0.0, upstreamLift - coherentRoll - lerp(0.55, 0.25, persistence));
	const float fray = evaporating * (0.16 * secondaryBillow + 0.22 * streamers);
	float signal = (0.86 * coherentRoll + 0.28 * primaryBillow) * (0.42 + 0.62 * lateralMoisture) + fray;
	// Sections of a wavefront passing through patchy moisture retain different
	// amounts of coherent liquid. Other sections resolve into shallow cells.
	const float coherence = smoothstep(0.33, 0.66, 0.54 * alongCrest + 0.46 * lateralMoisture);
	roll = float4(coherentRoll + 0.28 * primaryBillow + fray + 1.75 * (alongCrest - 0.50) + 1.74 * (lateralMoisture - 0.50),
		nyq * smoothstep(0.03, 0.48, packetEnv) * lerp(0.76, 1.0, packetActivity) * lerp(0.20, 1.0, coherence), lateralMoisture,
		evaporating * residualLift * packetActivity * nyq);

	if (crossStrength > 1e-4) {
		const float2 pCross = float2(pBent.y * 0.92 + pBent.x * 0.38, -pBent.x * 0.92 + pBent.y * 0.38);
		const float crossBillow = AnisoBandRidge(pCross, wavelength * 0.88, 3.2, phase * 0.24, salt + 211u);
		signal = lerp(signal, 0.58 * signal + 0.52 * crossBillow, crossStrength);
	}

	signal *= nyq * packetActivity * lerp(0.50, 1.0, coherence);
	const float lift = clamp(0.60 * signal + 0.40 * coherentRoll * packetActivity * nyq, -1.0, 1.0);
	return float4(clamp(signal, -1.0, 1.0), lift, packetEnv, evaporating);
}

// Sculptural Alpine Mountain Lee-Wave Formation (Ac lenticularis / duplicatus):
// Grounded directly in real mountain-wave photographs (WMO-No. 407, Alpine / Sierra Nevada / Andes):
//   - Sparse irregular 48 km mountain-ridge domains (~52% occupancy -> 2-4 unique formations across
//     the full 360 deg mountain sky at varied bearings and distances; ZERO tiled UFO armada!).
//   - Organic curved mountain-ridge condensation crest: crisp sleek windward leading arch, smooth
//     pearlescent terraced convex body, and silky wind-combed laminar trails ONLY along the leeward
//     wake and tapered wingtips (NO uniform fuzzy halo ring, NO geometric ovals!).
// Returns (lensFootprint [0,1], lensDome [0,1], lensLift [-1,1], wingErosion [0,1]).
float4 LenticularWaveFormation(float2 worldM, float2 dir, float2 perp,
	float lengthM, float aspect, float wavelength, float bend,
	float coverage, float texelMeters, float phase, uint salt)
{
	// Frame: x = downwind across mountain ridge, y = along mountain ridge crest.
	const float xAcross = dot(worldM, dir);
	const float yAlong = dot(worldM, perp);

	// Sparse irregular 48 km mountain-range domains -> 2-4 unique isolated alpine wave formations across 360 deg!
	const float siteSpan = 48000.0;
	// The first crest of the reference site lies 13.8 km downwind. Search around
	// the middle of the train so the last crest remains in the 3x3 neighbourhood.
	const float2 trainCentre = float2(wavelength, 0.0);
	const float2 shifted = float2(xAcross - 13800.0, yAlong - 1000.0) - trainCentre;
	const float2 siteCoord = shifted / siteSpan + 0.5;
	const int2 baseSite = int2(floor(siteCoord));
	const float2 siteF = frac(siteCoord) - 0.5;

	const float major = clamp(lengthM, 5000.0, 18000.0);
	const float minor = max(major / clamp(aspect, 2.2, 5.5), 1800.0);

	// Fine wind-aligned silky laminar streamline moisture textures (6:1 stretched along wind across ridge).
	const float laminarSilks = FbmAA(float2(xAcross * 0.36, yAlong * 2.2), 2400.0, 4u, texelMeters, phase * 0.05, salt + 79u);
	const float wingFeathers = FbmAA(float2(xAcross * 0.55, yAlong * 3.1), 1050.0, 4u, texelMeters, phase * 0.08, salt + 127u);

	const float covScale = smoothstep(0.05, 0.32, saturate(coverage));
	float bestFoot = 0.0;
	float bestDome = 0.0;
	float bestLift = 0.0;
	float wingMask = 0.0;

	// Check local 3x3 sparse mountain-ridge domains so wide sweeping wave formations never clip at tile boundaries.
	[unroll] for (int sy = -1; sy <= 1; ++sy)
	{
		[unroll] for (int sx = -1; sx <= 1; ++sx)
		{
			const int2 cell = baseSite + int2(sx, sy);
			const bool isHeroSite = (cell.x == 0 && cell.y == 0);
			// Sparse organic occupancy outside hero ridge -> natural Alpine distribution, ZERO horizon UFO fleet!
			const float occ = HashFloat(cell, salt + 5u);
			if (!isHeroSite && occ > lerp(0.32, 0.58, saturate(coverage)))
				continue;

			const float2 jitter = isHeroSite ? float2(0.0, 0.0) : (HashFloat2(cell, salt + 11u) - 0.5) * 0.62;
			const float2 relM = (siteF - float2(sx, sy) - jitter) * siteSpan + trainCentre;

			// Natural ridge crest orientation with organic per-range variation.
			const float siteTilt = isHeroSite ? 0.12 : (HashFloat(cell, salt + 23u) - 0.5) * 0.90;
			const float ct = cos(siteTilt), st = sin(siteTilt);
			const float2 pSite = float2(relM.x * ct - relM.y * st, relM.x * st + relM.y * ct);
			const float siteScale = isHeroSite ? 1.05 : lerp(0.62, 1.28, HashFloat(cell, salt + 31u));
			if (abs(pSite.y) > major * siteScale)
				continue;

			// Gentle curved alpine ridge bow (sinuous mountain-wave arch, NOT a straight bar or ellipse).
			const float archCurve = (0.12 + 0.14 * bend) * major * siteScale * (0.45 * (pSite.y / (major * 0.65)) * (pSite.y / (major * 0.65)) - 0.25);
			const float ridgeWave = bend * 0.26 * major * siteScale * GradNoiseAnim(float2(pSite.y / (major * 1.15), float(cell.x * 3 + cell.y)), phase * 0.02, salt + 47u);
			const float across = pSite.x + archCurve + ridgeWave;

			// Condensation occupies two or three successive crests. The lens
			// width and the vertical lamination do not set the horizontal period.
			const int maxLenses = isHeroSite ? 3 : 2;
			[unroll] for (int c = 0; c < 3; ++c)
			{
				if (c >= maxLenses)
					break;
				const float cf = float(c);
				const float cLen = major * siteScale * (c == 0 ? 1.05 : (c == 1 ? 0.80 : 0.66));
				const float cWid = minor * siteScale * (c == 0 ? 1.00 : (c == 1 ? 0.84 : 0.72));
				const float alongOff = c == 0 ? 0.0 : (c == 1 ? 0.28 : -0.20) * major * siteScale;
				const float acrossOff = cf * wavelength;

				const float yRel = pSite.y - alongOff;
				const float yNorm = yRel / (0.5 * cLen);
				if (abs(yNorm) > 1.40 || abs(across - acrossOff) > 3.0 * cWid)
					continue;

				// Asymmetric sculpted mountain-peak width & gracefully sweeping wingtips (ZERO uniform ovals!).
				const float peakMod = lerp(0.62, 1.34, 0.5 + 0.5 * GradNoiseAnim(float2(yRel / (cLen * 0.38), cf * 4.1 + float(cell.x)), phase * 0.02, salt + 211u));
				const float localBend = 0.24 * cWid * GradNoiseAnim(float2(yRel / (cLen * 0.50), cf * 2.7 + float(cell.y)), phase * 0.02, salt + 257u);
				const float xRel = across - acrossOff + localBend;
				const float xNorm = xRel / (0.5 * cWid * peakMod);

				// Sleek tapered almond wings along ridge.
				const float yAsym = yNorm < 0.0 ? yNorm * 1.16 : yNorm * 0.88;
				const float alongEnv = pow(saturate(1.0 - abs(yAsym)), 0.78) * smoothstep(1.22, 0.08, abs(yAsym));

				// Crisp steep windward leading edge (xNorm < 0), smoother leeward streaming tail (xNorm > 0).
				const float xAsym = xNorm < 0.0 ? xNorm * 1.48 : xNorm * 0.78;
				const float crossEnv = exp(-1.60 * xAsym * xAsym) * smoothstep(1.42, 0.16, abs(xAsym));

				const float uplift = alongEnv * crossEnv;
				// Directional leeward & wingtip wispy trail mask (NO uniform halo on crisp windward front!).
				const float leeWingZone = saturate(smoothstep(-0.05, 0.65, xNorm) * 0.85 + smoothstep(0.55, 1.05, abs(yNorm)) * 0.70);
				const float cond = saturate(uplift + ((laminarSilks - 0.50) * 0.16 + (wingFeathers - 0.50) * 0.18 * leeWingZone) * smoothstep(0.02, 0.28, uplift));

				// Crisp smooth lenticular body (zero fuzzy ring halo!) + delicate wispy leeward/wingtip laminar silk.
				const float core = smoothstep(0.11, 0.64, cond) * covScale;
				const float leeSkirt = smoothstep(0.04, 0.25, cond * lerp(0.52, 1.50, wingFeathers)) * leeWingZone * covScale;
				const float foot = saturate(max(core, leeSkirt * 0.44));
				// Smooth solid saucer dome matching core smoothly without harsh step discontinuity.
				const float dome = pow(saturate(max(core, leeSkirt * 0.24)), 0.76) * lerp(1.0, 0.78, cf * 0.28);

				if (foot > bestFoot || dome > bestDome) {
					bestFoot = max(bestFoot, foot);
					if (dome >= bestDome) {
						bestDome = dome;
						bestLift = (c == 0 ? 0.30 : (c == 1 ? -0.28 : 0.58)) + 0.26 * dome;
						wingMask = saturate((leeSkirt - core) * 1.65);
					}
				}
			}
		}
	}

	return float4(saturate(bestFoot), saturate(bestDome), clamp(bestLift, -1.0, 1.0), wingMask);
}

void EvaluateProceduralMiddle(float2 worldM, float texelMeters, float4 subpixelWave, out float4 geoMoment, out float4 matMoment, out float retention)
{
	geoMoment = 0.0;
	matMoment = 0.0;
	float coverage = saturate(Weather.x);
	// A stable, moist middle layer retains more of a penetrating updraft.
	// Background coverage can be zero while a parent cloud supplies liquid.
	retention = 1.0;
	float sharedMoisture = 0.0;
	float regionalAscent = 0.0;
	float regionalInstability = 0.5;
	if (Region.strength > 0.0) {
		const float4 air = RegionalEnvironment(worldM, Region);
		coverage = RegionalCoverage(coverage, air.y, Region.strength);
		regionalAscent = Region.strength * (air.z - 0.5);
		regionalInstability = air.w;
		sharedMoisture = Region.strength * smoothstep(0.28, 0.82, min(air.x, air.y));
		retention = lerp(1.0, 0.18 + 0.82 * air.y, Region.strength);
	}
	if (coverage <= 0.0) {
		const float cap = saturate(0.62 + 0.65 * (0.5 - regionalInstability) * Region.strength + StabilityBias);
		retention *= lerp(0.18, 0.94, cap);
		return;
	}
	const float cloudForm = saturate(Weather.y);  // 0 = As stratiform, 1 = Ac cumuliform
	const float thicknessScale = max(Weather.z, 0.05);
	const float phase = PaintControl.y;

	const float systemWL = max(Synoptic.x, 6000.0);
	const float patchWL = max(Synoptic.y, 2000.0);
	const float regionalContrast = saturate(Synoptic.z);
	const float edgeSoft = max(Synoptic.w, 0.02);

	const float cellSpacing = max(Cells.x, 150.0);
	const float cellStrength = saturate(Cells.y);
	const float bandDir = Cells.z;
	const float bandWL = max(Cells.w, 300.0);

	const float bandBend = saturate(Bands.x);
	const float bandStrength = saturate(Bands.y);
	const float bandUndulation = clamp(Bands.z, 0.0, 0.5);
	const float crossWave = saturate(Bands.w);

	const float lentStrength = saturate(Lenticular.x);
	const float lentLength = max(Lenticular.y, 1500.0);
	const float lentAspect = clamp(Lenticular.z, 1.4, 6.0);

	const float turretStrength = saturate(Turrets.x);
	const float turretSpacing = max(Turrets.y, 280.0);
	const float turretHeight = max(Turrets.z, 0.0);
	const float baseThickness = max(Turrets.w, 60.0) * thicknessScale * (1.0 + 0.5 * regionalAscent);

	const float optDensity = max(Microphysics.x, 0.02);
	const float baseErosion = saturate(Microphysics.y);
	const float virgaMax = VirgaDepth > 0.0 ? saturate(Microphysics.z) : 0.0;
	const float baseGlaciation = saturate(Microphysics.w);

	const float2 dir = float2(cos(bandDir), sin(bandDir));
	const float2 perp = float2(-dir.y, dir.x);

	// =========================================================================
	// 1. SCALE-SEPARATED GENTLE ATMOSPHERIC WARPING (JACOBIAN <= 0.24 -> ZERO MARBLING!)
	// =========================================================================
	const float2 macroWarp = CurlFlow(worldM / (systemWL * 0.85), phase * 0.04, Seed + 11u) * (0.065 * systemWL);
	const float2 mesoWarp = CurlFlow((worldM + macroWarp) / (patchWL * 0.75), phase * 0.09, Seed + 37u) * (0.075 * patchWL);

	const float2 sheetM = worldM + macroWarp + 0.65 * mesoWarp;
	const float2 pSheet = float2(dot(sheetM, dir), dot(sheetM, perp));

	// Share the long displacement between the coast and the updraft centres.
	// The lace pattern keeps its smaller displacements around clear holes.
	const float cellNyq = NyquistWeight(cellSpacing, texelMeters);
	const bool hasPuffs = cellStrength > 1e-4 && CellPattern != 1u;
	const float packetScale = hasPuffs ? max(4.6 * cellSpacing, 1600.0) : max(2.5 * cellSpacing, 750.0);
	const float2 packetFlow = CurlFlow(worldM / packetScale, phase * 0.18, Seed + 67u);
	const float2 localFlow = CurlFlow(worldM / max(cellSpacing * 1.15, 360.0), phase * 0.28, Seed + 83u);
	const float2 cellLocalWarp = cellNyq * (packetFlow * (0.22 * cellSpacing) + localFlow * (0.08 * cellSpacing));
	const float2 cellM = worldM + 0.14 * macroWarp + cellLocalWarp;
	const float2 pCell = float2(dot(cellM, dir), dot(cellM, perp));

	// =========================================================================
	// 2. SCALE-FREE FRACTAL MOISTURE CASCADE (40 km -> 14 km -> 4 km -> 1 km -> 250 m!)
	//    Reproduces Wood & Field (2011) k^-5/3 cloud coastline & internal structure!
	// =========================================================================
	// Keep Altostratus gentle & near-isotropic (1.6:1, ZERO Photoshop motion blur!).
	const float anisoSyn = lerp(1.35, 1.65, cloudForm);
	const float synopticSheet = FbmAA(float2(pSheet.x, pSheet.y / anisoSyn), systemWL, 4u, texelMeters, phase * 0.05, Seed + 101u);
	const float mesoBank = FbmAA(float2(pSheet.x, pSheet.y / 1.25), patchWL, 5u, texelMeters, phase * 0.11, Seed + 139u);
	// High-frequency crisp fractal breakup all the way down to ~180 m on Near 1024^2!
	const float fractalCoast = FbmAA(pCell, max(patchWL * 0.18, 1800.0), 5u, texelMeters, phase * 0.18, Seed + 179u);

	// Soft diffuse multi-scale Altostratus veil (gentle 1.9:1 flow, NEVER harsh motion-blur stripes!).
	const float2 pVeil = float2(dot(worldM + 0.45 * macroWarp + 0.28 * mesoWarp, dir),
		dot(worldM + 0.45 * macroWarp + 0.28 * mesoWarp, perp));
	const float stratVeilNoise = FbmAA(float2(pVeil.x, pVeil.y / 1.85), max(patchWL * 0.45, 5500.0), 5u, texelMeters, phase * 0.10, Seed + 223u);
	const float subtleWisp = FbmAA(float2(pVeil.x, pVeil.y / 2.6), max(patchWL * 0.16, 1800.0), 4u, texelMeters, phase * 0.16, Seed + 241u);

	const float contrastGain = lerp(0.55, 2.05, regionalContrast);
	const float macroMoisture = 0.50 + (0.55 * synopticSheet + 0.45 * mesoBank - 0.50) * contrastGain;
	const float edgeTexture = lerp(lerp(stratVeilNoise, subtleWisp, 0.35), fractalCoast, saturate(0.20 + 0.80 * cloudForm));
	const float moistureField = saturate(macroMoisture + (edgeTexture - 0.50) * lerp(0.32, 0.56, regionalContrast));

	// =========================================================================
	// 3. FINE-SCALE LOCALIZED GRAVITY-WAVE PACKETS (Ac undulatus)
	// =========================================================================
	float waveSignal = 0.0;
	float waveLift = 0.0;
	float wavePacket = 0.0;
	float waveMixing = 0.0;
	float4 roll = 0.0;
	if (bandStrength > 1e-4 || bandUndulation > 1e-4) {
		// A wider wave can contain several cloudlets across one crest.
		const float elementScale = lerp(bandWL, min(bandWL, 2.5 * cellSpacing), smoothstep(0.15, 0.55, cellStrength));
		const float4 gw = GravityWavePackets(worldM, dir, perp, bandWL, elementScale, bandBend, crossWave, texelMeters, phase, Seed + 271u, subpixelWave, roll);
		waveSignal = gw.x;
		waveLift = gw.y;
		wavePacket = gw.z;
		waveMixing = gw.w;
	}

	// =========================================================================
	// 4. REAL-SCALE ALTOCUMULUS CELLS, MACKEREL SKY, LACUNOSUS LACE & FLOCCUS TUFTS
	// =========================================================================
	// Bulk moist layer. Lift and saturation deficit share a normalized displacement
	// scale. These are weather controls, not a retrieved temperature/humidity profile.
	const float localInstability = RegionNoise(sheetM / patchWL, Seed + 293u);
	const float stability = saturate(0.62 - 0.29 * turretStrength + 0.65 * (0.5 - lerp(localInstability, regionalInstability, Region.strength)) + StabilityBias);
	retention *= lerp(0.18, 0.94, stability);
	const float waveResponse = smoothstep(0.05, 0.55, stability);
	const float rollWeight = roll.y * waveResponse * smoothstep(0.34, 0.78, bandStrength) * smoothstep(0.32, 0.70, cloudForm);
	const float deficit = 0.54 - moistureField - (coverage - 0.52) * 1.24;
	// Broad displacement fills the existing moist layer. Its depth still
	// limits how far the layer can fill, including between wave crests.
	const float bulkLift = LayerLiftMeters / max(baseThickness, 240.0);
	const float backgroundSurplus = 0.19 * (regionalAscent + bulkLift) - deficit;
	const float displacement = lerp(0.42 * waveSignal, 0.48 * roll.x * roll.y, rollWeight);
	const float surplus = backgroundSurplus + bandStrength * waveResponse * (displacement + 0.17 * (wavePacket - 0.48));
	const float mixingWidth = edgeSoft * (1.0 + 0.65 * waveMixing * rollWeight);
	const float sheetCover = smoothstep(-mixingWidth, mixingWidth, surplus);
	float footprint = sheetCover;
	float crestCover = sheetCover;
	// Weakly saturated columns share a thin veil. The available moist depth
	// limits how much water can accrue as more of the layer becomes saturated.
	const float filledDepth = smoothstep(-mixingWidth, 0.40, surplus);

	// Broad rolling depth banks (10-18 km dark/bright swells on Ac opacus & Mixed, NEVER uniform stucco!).
	const float rollingDepthBank = lerp(0.45, 1.58, smoothstep(0.22, 0.82, 0.55 * mesoBank + 0.45 * synopticSheet));
	const float stratDepth = lerp(0.76, 1.18, stratVeilNoise) * lerp(0.84, 1.16, mesoBank);
	float depthMod = lerp(stratDepth, rollingDepthBank * lerp(0.72, 1.32, fractalCoast), cloudForm) * lerp(0.78, 1.0, filledDepth);
	float densityMod = lerp(0.72, 1.26, edgeTexture);
	float erosion = baseErosion;
	float cumuliform = cloudForm;
	float glaciation = baseGlaciation;
	float virgaSource = 0.0;
	float cellRelief = 0.0;

	if (cellStrength > 1e-4) {
		// Coherent packets of ascending air carry several neighbouring
		// elements. Warp their centres in metres, so local spacing changes
		// smoothly across a bank without scaling absolute world coordinates.
		const float2 packetShift = float2(dot(packetFlow, dir), dot(packetFlow, perp));
		const float2 displaced = pCell / cellSpacing + (hasPuffs ? 0.57 * cellNyq : 0.0) * packetShift;
		const float2 cellCoord = displaced * float2(1.0, 1.0 / 1.28);
		const float2 fineCellCoord = mul(float2x2(0.85, -0.53, 0.53, 0.85), displaced) * float2(1.38, 1.13);
		const float fineNyq = NyquistWeight(cellSpacing / 1.38, texelMeters);
		const float packet = smoothstep(0.34, 0.66, 0.64 * fractalCoast + 0.36 * subtleWisp);

		if (CellPattern == 0u) {
			// The sheet controls the cloud bank. Condensate tapers through and between the embedded cells.
			const float sheetMask = footprint;
			if (cellNyq > 1e-3) {
				const float3 p0 = OrganicPuffs(cellCoord * 0.74, phase * 0.35, 1.0, 0.42, Seed + 331u);
				const float3 p1 = OrganicPuffs(fineCellCoord + float2(7.3, -4.1), phase * 0.52, 0.9, 0.30, Seed + 389u);
				// Cross-crest variations in cell condensate and thickness.
				const float ripple = AnisoBandRidge(pCell, cellSpacing * 1.25, 3.6, phase * 0.25, Seed + 433u);
				const float crispTex = FbmAA(pCell, max(cellSpacing * 0.55, 180.0), 3u, texelMeters, phase * 0.30, Seed + 461u);

				// Adjacent cells share a moisture reservoir. In a wet packet the
				// larger domes join, while isolated small cells persist at its edge.
				const float large = 1.0 - fineNyq * lerp(0.70, 0.14, packet);
				const float elements = lerp(p1.x, p0.x, large);
				const float mackerel = saturate(elements * (0.93 + 0.16 * ripple + 0.30 * (crispTex - 0.5)) + 0.16 * (packet - 0.40));
				const float domeH = max(p0.y * (0.64 + 0.36 * packet), p1.y * fineNyq * (0.98 - 0.38 * packet));
				// Cloudlets share an inversion. A deeper liquid core grows down
				// as well as up, leaving translucent saddles between neighbours.
				cellRelief = cellNyq * (0.5 - smoothstep(0.06, 0.78, 0.64 * domeH + 0.36 * mackerel));
				// Embedded updrafts can remain cloudy in the lee trough; adjacent
				// entraining elements can break up the crest in that same packet.
				const float overturning = cellStrength * (0.48 + 0.52 * smoothstep(0.26, 0.64, moistureField));
				const float thermalLift = (mackerel - 0.37) * 1.08 + (fractalCoast - 0.50) * 1.62;
				const float cellSurplus = surplus + overturning * (thermalLift - 0.70 * bandStrength * displacement);
				crestCover = lerp(sheetCover, smoothstep(-mixingWidth, mixingWidth, cellSurplus), overturning);

				const float moistInterior = filledDepth;
				const float opacusMerge = smoothstep(0.74, 0.96, coverage) * moistInterior;
				const float cutLow = lerp(0.26, 0.04, opacusMerge) + 0.16 * (1.0 - sheetMask);
				const float cutHigh = cutLow + lerp(0.24, 0.18, opacusMerge);
				const float condensate = mackerel + 0.12 * moistInterior;
				const float compactFoot = smoothstep(cutLow, cutHigh, condensate);
				const float fringeFoot = saturate((condensate - 0.56 * cutLow) / (cutHigh + 0.28 - 0.56 * cutLow));
				// Deep decks and weakly cellular sheets retain their compact water column.
				const float fringe = (1.0 - smoothstep(220.0, 430.0, baseThickness * optDensity)) *
				                     smoothstep(0.48, 0.76, max(cellStrength, bandStrength));
				// Narrow tongues of entrained dry air can open holes in a shared
				// liquid layer. Shallow thermals refill the rest of its underside.
				const float dryTongue = smoothstep(0.12, 0.54, 0.42 - mackerel + 0.80 * (0.50 - crispTex));
				const float sharedLiquid = smoothstep(-mixingWidth, mixingWidth,
					surplus - (0.07 + 0.23 * stability) * dryTongue);
				const float bridge = sharedLiquid * lerp(0.16, 0.66, packet) * (1.0 - dryTongue);
				const float puffFoot = lerp(compactFoot, max(fringeFoot, bridge), fringe);

				// Smoothly blend to analytic mean cell fraction on the 256 km Far window (zero aliasing!).
				const float farMean = lerp(0.58, 0.88, opacusMerge);
				const float cellFoot = lerp(farMean, puffFoot, cellNyq);
				const float crest = bandStrength * smoothstep(0.05, 0.55, waveSignal) * fringe;
				const float combinedAc = sheetMask * lerp(1.0, cellFoot, cellStrength * (1.0 - 0.72 * crest));

				footprint = lerp(footprint, combinedAc, cellStrength);
				depthMod *= lerp(1.0, lerp(0.42, 1.40, lerp(0.85, domeH, cellNyq)), cellStrength * lerp(0.95, 0.55, opacusMerge));
				densityMod *= lerp(1.0, lerp(0.82, 1.32, lerp(0.65, mackerel, cellNyq)), cellStrength);
				// Thin liquid skirts merge along the crest. The down-wave side evaporates into filaments.
				densityMod *= lerp(1.0, 0.27 + 0.53 * mackerel + 0.27 * sharedLiquid + 0.20 * crest, fringe * cellStrength * cellNyq);
				virgaSource = max(virgaSource, domeH * combinedAc);
			} else {
				const float opacusMerge = smoothstep(0.74, 0.96, coverage) * filledDepth;
				footprint = lerp(footprint, sheetMask * lerp(1.0, lerp(0.58, 0.88, opacusMerge), cellStrength), cellStrength);
			}
		} else if (CellPattern == 1u) {
			// Ac lacunosus: paper-thin, delicate ragged fibrous net with irregular wind-blown clearings!
			const float sheetMask = smoothstep(-mixingWidth, mixingWidth, surplus - 0.07);
			if (cellNyq > 1e-3) {
				const float holesBroad = LacunosusHoles(cellCoord * 0.48, coverage, phase * 0.22, Seed + 499u);
				const float holesMed = LacunosusHoles(cellCoord * 0.92 + float2(3.7, 9.1), coverage, phase * 0.30, Seed + 521u);
				const float holesSmall = LacunosusHoles(cellCoord * 1.68 + float2(-5.3, 4.4), coverage, phase * 0.42, Seed + 569u);
				// Fine frayed fibrous web texture (matches real Wikimedia Ac lacunosus lace photos!).
				const float fray = FbmAA(pCell, max(cellSpacing * 0.40, 150.0), 3u, texelMeters, phase * 0.30, Seed + 599u);
				const float rawWeb = holesBroad * lerp(0.35, 1.0, holesMed) * lerp(0.58, 1.0, holesSmall);
				const float web = saturate(rawWeb * lerp(0.65, 1.42, fray) + 0.18 * subtleWisp * (1.0 - rawWeb));
				const float lacFoot = sheetMask * lerp(1.0, lerp(0.54, smoothstep(0.18, 0.62, web), cellNyq), cellStrength);

				footprint = lerp(footprint, lacFoot, cellStrength);
				depthMod *= lerp(1.0, lerp(0.38, 1.15, lerp(0.75, web, cellNyq)), cellStrength);
				const float rimZone = smoothstep(0.12, 0.55, web) * (1.0 - smoothstep(0.58, 0.92, web));
				virgaSource = max(virgaSource, (0.45 * web + 0.85 * rimZone) * lacFoot);
			} else {
				footprint = lerp(footprint, sheetMask * lerp(1.0, 0.54, cellStrength), cellStrength);
			}
		} else {
			// Ac floccus: separate turrets with weaker tufts near an active parent.
			const float clusterMask = smoothstep(-mixingWidth, mixingWidth, surplus - 0.055);
			if (cellNyq > 1e-3) {
				const float3 t0 = OrganicPuffs(cellCoord * 0.68, phase * 0.40, 1.0, 0.45, Seed + 659u);
				const float3 t1 = OrganicPuffs(fineCellCoord * 0.92 + float2(5.1, -2.7), phase * 0.56, 1.0, 0.38, Seed + 701u);
				const float ragged = FbmAA(pCell, max(cellSpacing * 0.45, 160.0), 3u, texelMeters, phase * 0.30, Seed + 743u);
				const float satellites = t1.x * fineNyq * lerp(0.32, 0.86, saturate(0.70 * packet + t0.x));
				const float tuftField = saturate(max(t0.x, satellites) * (0.74 + 0.40 * ragged + 0.24 * packet));
				cellRelief = cellNyq * (0.5 - smoothstep(0.10, 0.88, tuftField));
				const float flocFoot = clusterMask * lerp(0.32, smoothstep(0.26, 0.54, tuftField), cellNyq);

				footprint = lerp(footprint, flocFoot, cellStrength);
				depthMod *= lerp(1.0, lerp(0.52, 1.50, lerp(0.80, max(t0.y, 0.75 * fineNyq * t1.y), cellNyq)), cellStrength);
				densityMod *= lerp(1.0, lerp(0.92, 1.38, lerp(0.70, tuftField, cellNyq)), cellStrength);
				erosion = saturate(erosion + 0.14 * cellStrength);
				virgaSource = max(virgaSource, saturate(t0.y * 1.65) * flocFoot);
			} else {
				footprint = lerp(footprint, clusterMask * 0.32, cellStrength);
			}
		}
	}

	// An organized crest can keep liquid between cells. Its width and the
	// height of its flanks follow the same saturation crossing as the cells.
	const float rollBody = filledDepth;
	footprint = lerp(footprint, crestCover, rollWeight);
	// Broad crests in a shallow layer give droplets a longer horizontal
	// path on the evaporating flank. Short deep rolls retain cellular rims.
	const float broadCrest = smoothstep(2.3, 6.0, bandWL / baseThickness);
	const float leeDrying = broadCrest * (1.0 - smoothstep(-0.02, 0.22, backgroundSurplus));
	erosion = lerp(erosion, lerp(baseErosion * 0.42, lerp(0.53, 0.98, leeDrying), waveMixing), rollWeight);
	depthMod = lerp(depthMod, 0.24 + 0.91 * rollBody, rollWeight);
	const float retainedWater = smoothstep(0.28, 0.70, 0.68 * roll.z + 0.32 * fractalCoast);
	densityMod = lerp(densityMod, (0.20 + 0.73 * rollBody) * lerp(0.24, 1.0, retainedWater) * lerp(0.60, 1.0, crestCover), rollWeight);
	float thicknessM = baseThickness * depthMod * lerp(1.0, lerp(0.58, 1.38, 0.5 + 0.5 * waveSignal), bandStrength * 0.75);
	float zBaseOffsetM = bandUndulation * baseThickness * waveLift * waveResponse + (synopticSheet - 0.5) * (0.22 * baseThickness) * (1.0 - cloudForm);
	zBaseOffsetM = lerp(zBaseOffsetM, -bandUndulation * baseThickness * (rollBody - 0.4), rollWeight);
	zBaseOffsetM += min(0.26 * baseThickness, 190.0) * cellRelief * cellStrength * cloudForm * (1.0 - rollWeight) * (1.0 - turretStrength);
	float density = optDensity * densityMod * lerp(0.76, 1.20, footprint);

	// Altostratus varies continuously in underside height and column condensate.
	if (cloudForm < 0.35 && cellStrength < 0.15) {
		const float veilBreaks = smoothstep(0.16, 0.86, 0.52 * synopticSheet + 0.48 * stratVeilNoise + (coverage - 0.76) * 0.90);
		footprint *= lerp(lerp(0.46, 1.0, veilBreaks), 1.0, smoothstep(0.90, 0.99, coverage));
		// Displace the condensation level as well as the top. Looking up at an opaque
		// layer primarily reveals the underside. Long folds carry shorter undulations.
		const float stratFold = 0.55 * stratVeilNoise + 0.30 * subtleWisp + 0.15 * mesoBank;
		// A broad humidity variation can lower the base without making
		// every fine ice filament follow the same contour. Sample the
		// gradient noise itself: its directional derivative produced
		// alternating light and dark edges on both sides of each fold.
		const float foldScale = max(0.42 * bandWL, 950.0);
		const float rippleScale = max(0.105 * bandWL, 360.0);
		const float2 foldsUV = pSheet * float2(1.0, 0.58) / foldScale;
		const float folds = GradNoiseAnim(foldsUV, phase * 0.11, Seed + 251u);
		const float2 eddies = pVeil + min(0.65 * rippleScale, 0.14 * packetScale) * packetFlow;
		const float2 rippleUV = mul(float2x2(0.80, 0.60, -0.60, 0.80), eddies) * float2(1.0, 0.72) / rippleScale;
		const float ripples = GradNoiseAnim(rippleUV, phase * 0.16, Seed + 257u);
		const float2 fibres = pVeil + 0.24 * min(rippleScale, cellSpacing) * localFlow;
		const float shortFold = 2.0 * FbmAA(fibres * float2(1.0, 0.44), max(0.055 * bandWL, 320.0),
										  2u, texelMeters, phase * 0.19, Seed + 263u) -
		                        1.0;
		const float relief = clamp(0.78 * folds + 0.42 * ripples + 0.12 * shortFold + 0.70 * waveLift * waveResponse, -1.0, 1.0);
		const float foldAmount = saturate(0.28 + bandStrength + bandUndulation);
		zBaseOffsetM = baseThickness * ((0.10 + bandUndulation) * relief + 0.07 * (mesoBank - 0.5));
		const float wet = smoothstep(0.16, 0.84, stratFold - foldAmount * relief + 0.26 * (fractalCoast - 0.5));
		const float foldThickness = lerp(0.40, 1.38, wet);
		// In a deep moist frontal column precipitation moistens the
		// sub-cloud air. Lower the base preferentially in the wet folds,
		// preserving the top and the clear slot on the dry side.
		const float lowering = min(0.35 * baseThickness, 640.0) * sharedMoisture * filledDepth *
		                       virgaMax * wet * smoothstep(-0.36, 0.35, regionalAscent);
		zBaseOffsetM -= lowering;
		thicknessM = thicknessM * foldThickness + lowering;
		density *= lerp(0.27, 1.52, wet);
		// In a translucent veil the depth of the saturated interval varies
		// along short tilted sheets even where the horizontal cover is complete.
		const float thinVeil = 1.0 - smoothstep(110.0, 280.0, optDensity * baseThickness);
		const float filamentWater = smoothstep(-0.42, 0.42, shortFold + 0.36 * ripples);
		// Removing the old correlation with layer thickness increases
		// mean column water. Keep the translucent preset's optical mass.
		density *= lerp(1.0, lerp(0.44, 1.26, filamentWater), thinVeil);
	}

	// =========================================================================
	// 5. ISOLATED MOUNTAIN LEE-WAVE LENTICULARIS (sculptural terraced wave plates,
	//    ZERO UFO grid, ZERO geometric eggs!)
	// =========================================================================
	if (lentStrength > 1e-4) {
		const float4 lent = LenticularWaveFormation(worldM, dir, perp, lentLength, lentAspect, bandWL, bandBend, coverage, texelMeters, phase, Seed + 811u);
		const float lentH = baseThickness * lerp(0.28, 1.24, lent.y);
		const float lentBase = bandUndulation * baseThickness * lent.z;
		const float lentDens = optDensity * lerp(0.60, 1.16, lent.y);
		// Glassy smooth core + gently frayed wispy leeward/wingtip laminar silk!
		const float lentErode = lerp(min(baseErosion, 0.04), 0.30, lent.w);

		footprint = lerp(footprint, lent.x, lentStrength);
		thicknessM = lerp(thicknessM, lentH, lentStrength);
		zBaseOffsetM = lerp(zBaseOffsetM, lentBase, lentStrength);
		density = lerp(density, lentDens, lentStrength);
		erosion = lerp(erosion, lentErode, lentStrength);
		glaciation = lerp(glaciation, baseGlaciation * 0.18, lentStrength);
	}

	// =========================================================================
	// 6. DELICATE LINEAR RIBBONS & COMPACT CAULIFLOWER TURRETS (Ac castellanus)
	//    Matches WMO-No. 407 & real photos: thin ragged base lines sprouting
	//    compact 400-1000 m cauliflower battlements cleanly against open blue sky!
	// =========================================================================
	if (turretStrength > 1e-4) {
		const float filScale = max(patchWL * 0.72, 9500.0);
		const float ridge = RidgedFilament(float2(pSheet.x / filScale, pSheet.y / (filScale * 2.6)), 2u, phase * 0.08, Seed + 863u);
		const float lineEnv = pow(saturate((ridge - 0.42) / 0.58), 1.75);
		const float moistBase = smoothstep(-edgeSoft, 0.19, backgroundSurplus + 0.16 * lineEnv);

		const float turNyq = NyquistWeight(turretSpacing, texelMeters);
		float towerMask = 0.65;
		float towerCore = 0.25;
		if (turNyq > 1e-3) {
			// The convective pulses follow the same displacements as the
			// underlying layer. Offset the short updrafts across its flanks.
			const float2 drift = 0.37 * packetFlow + 0.17 * localFlow;
			const float2 bent = pCell + turNyq * min(cellSpacing, turretSpacing) * float2(dot(drift, dir), dot(drift, perp));
			const float2 turCoord0 = bent / turretSpacing;
			const float2 turCoord1 = mul(float2x2(0.92, 0.39, -0.39, 0.92), bent) / max(turretSpacing * 0.52, 180.0);
			const float3 tur0 = OrganicPuffs(turCoord0, phase * 0.42, 1.0, 0.16, Seed + 907u);
			const float3 tur1 = OrganicPuffs(turCoord1 + float2(-6.4, 3.9), phase * 0.58, 1.0, 0.14, Seed + 953u);
			towerMask = lerp(0.65, saturate(0.72 * tur0.x + 0.48 * tur1.x), turNyq);
			const float broadDome = saturate(0.68 * tur0.y + 0.42 * tur1.y);
			const float peakCrown = max(tur0.z * 1.19, tur1.z * 0.85);
			// The strongest pulse carries a turret. Small neighbouring pulses
			// build shoulders without raising every saddle to crown height.
			const float plume = saturate(max(0.82 * broadDome, peakCrown) * (0.63 + 0.58 * fractalCoast + 0.34 * tur1.x));
			towerCore = lerp(0.24, plume * smoothstep(0.21, 0.70, plume), turNyq);
		}

		// Condensate along the convergence line forms a continuous shared base.
		// Local cells vary the tower height above it without cutting the deck.
		const float ribbon = lineEnv * moistBase * lerp(0.84, 1.16, fractalCoast);
		const float ribbonDeck = smoothstep(0.17, 0.41, ribbon);
		const float castFoot = saturate(ribbonDeck * lerp(0.76, 1.08, towerMask));
		const float activeTower = towerCore * smoothstep(0.32, 0.72, ribbonDeck) * turretStrength * (1.0 - smoothstep(0.12, 0.80, stability));

		// Hard gate off background dust when turretStrength is dominant (zero sky confetti!).
		const float bgFoot = footprint * smoothstep(0.92, 0.15, turretStrength);
		footprint = max(bgFoot, castFoot * turretStrength);
		zBaseOffsetM *= lerp(1.0, 0.10, turretStrength * smoothstep(0.10, 0.42, ribbonDeck));
		thicknessM = lerp(thicknessM, baseThickness * lerp(0.70, 1.15, fractalCoast), turretStrength * 0.86) +
		             activeTower * (turretHeight * thicknessScale);
		density *= lerp(1.0, 1.42, activeTower);
		erosion = saturate(lerp(erosion, 0.94, smoothstep(0.06, 0.34, activeTower)));
		cumuliform = saturate(lerp(cumuliform, 0.98, turretStrength * smoothstep(0.10, 0.42, ribbonDeck)));
		glaciation = lerp(glaciation, min(glaciation, 0.10), activeTower);
		virgaSource = max(virgaSource, activeTower * 1.25);
	}

	// =========================================================================
	// 7. CRISP DEW-POINT DRY-AIR CUTOFF FOR CUMULIFORM CLOUDS
	// =========================================================================
	const float crispAc = saturate(cloudForm * (1.0 - 0.85 * lentStrength));
	if (crispAc > 0.05) {
		footprint = lerp(footprint, smoothstep(0.06, 0.22, footprint) * footprint, crispAc * 0.85);
	}

	// Liquid advected out of a saturated crest partly evaporates before the
	// trough. Add its thin column in moment space, conserving the denser core's
	// optical mass rather than giving the broad skirt the core's extinction.
	const float trailSupply = smoothstep(-mixingWidth, mixingWidth, backgroundSurplus + 0.38 * bandStrength * roll.y);
	const float skirt = (1.0 - footprint) * saturate(roll.w) * trailSupply * bandStrength * waveResponse * lerp(0.24, 1.0, broadCrest) *
	                    cloudForm * (1.0 - lentStrength) * (1.0 - turretStrength) * (1.0 - baseGlaciation);
	if (skirt > 0.0) {
		const float totalCover = footprint + skirt;
		const float coreDepth = footprint * thicknessM;
		const float skirtDepth = skirt * max(60.0, min(baseThickness * 0.45, 180.0));
		density = (coreDepth * density + skirtDepth * optDensity * 0.53) / (coreDepth + skirtDepth);
		thicknessM = (coreDepth + skirtDepth) / totalCover;
		erosion = lerp(erosion, lerp(0.55, 0.96, leeDrying), skirt / totalCover);
		footprint = totalCover;
	}

	// =========================================================================
	// 8. PHYSICALLY ADVECTED DOWNWIND ICE VIRGA & MIXED-PHASE GLACIATION
	// =========================================================================
	float virgaAmount = 0.0;
	if (virgaMax > 1e-4 && lentStrength < 0.98) {
		const float2 vPos = pVeil - float2(0.0, 850.0);
		const float vStreak = FbmAA(float2(vPos.x, vPos.y / 3.4), max(cellSpacing * 1.6, 800.0), 3u, texelMeters, phase * 0.16, Seed + 1013u);
		const float vPatch = FbmAA(sheetM - perp * 1100.0, max(patchWL * 0.60, 3500.0), 3u, texelMeters, phase * 0.12, Seed + 1061u);
		const float parentWater = footprint * thicknessM * density;
		// Ice falls preferentially from generating cells. Keep broad
		// curtains under stratiform decks and separate streaks under tufts.
		const float sourceFraction = lerp(footprint, virgaSource, CellPattern == 2u ? cellStrength : turretStrength);
		const float parentCore = sourceFraction * smoothstep(12.0, 170.0, parentWater);
		const float vMod = lerp(0.50, 1.32, smoothstep(0.28, 0.72, 0.55 * vPatch + 0.45 * vStreak));
		virgaAmount = saturate(virgaMax * parentCore * vMod * smoothstep(0.0, 0.24, glaciation) * (1.0 - 0.95 * lentStrength));
	}

	glaciation = saturate(glaciation + 0.12 * (1.0 - cumuliform) * (stratVeilNoise - 0.5));

	if (Region.strength > 0.0)
		footprint *= lerp(1.0, smoothstep(0.0, 0.16, coverage), Region.strength);
	footprint = footprint < 1e-4 ? 0.0 : saturate(footprint);
	if (footprint <= 0.0) {
		geoMoment = 0.0;
		matMoment = 0.0;
		return;
	}

	const float zBaseNorm = saturate(zBaseOffsetM / MidHeightScaleMeters + 0.5);
	const float hNorm = clamp(thicknessM / MidHeightScaleMeters, 0.015, 1.0);
	const float dVal = clamp(density, 0.01, 4.0);

	geoMoment = float4(footprint, footprint * zBaseNorm, footprint * hNorm, footprint * hNorm * dVal);
	matMoment = float4(footprint * erosion, footprint * cumuliform, footprint * virgaAmount, footprint * glaciation);
}

float2 SampleCumulusOutflow(Texture2D<float2> source, float2 worldM, float4 rect, float4 state)
{
	const float2 uv = worldM * rect.zw + rect.xy;
	float2 result = 0.0;
	[branch] if (state.z > 0.0 && all(uv > 0.0) && all(uv < 1.0))
	{
		const float age = state.x;
		const float survival = (1.0 - smoothstep(0.14, 0.30, age)) * (1.0 - smoothstep(100.0, 350.0, abs(state.y)));
		// Each snapshot is registered at release in middle-wind coordinates.
		// Filter liquid supply before condensation. Two widths approximate a
		// dense shoulder and a spreading fringe without four axial copies.
		const float width = lerp(360.0, 2200.0, saturate(age / 0.30));
		const float mip = max(0.0, log2(width * state.w));
		const float2 supply = lerp(source.SampleLevel(ClampSampler, uv, mip),
			source.SampleLevel(ClampSampler, uv, mip + 1.2), 0.42);
		const float edge = min(min(uv.x, uv.y), min(1.0 - uv.x, 1.0 - uv.y));
		const float fade = smoothstep(0.0, width * max(rect.z, rect.w), edge);
		result = survival * fade * supply * lerp(0.36, 1.0, smoothstep(0.0, 0.09, age));
	}
	return result;
}

void EvaluateCumulusOutflow(float2 worldM, float texelMeters, float retention, inout float4 geo, inout float4 mat)
{
	const float2 supply = SampleCumulusOutflow(TexOutflowSupply[0], worldM, OutflowRects[0], OutflowStates[0]) +
	                      SampleCumulusOutflow(TexOutflowSupply[1], worldM, OutflowRects[1], OutflowStates[1]) +
	                      SampleCumulusOutflow(TexOutflowSupply[2], worldM, OutflowRects[2], OutflowStates[2]);
	[branch] if (max(supply.x, supply.y) <= 0.001 || geo.x >= 1.0) return;
	// A stopped parcel pools at the cap. A penetrating tower only
	// leaves liquid where its lateral plume survives dry-air mixing.
	const float lift = RegionNoise(worldM / 2400.0, Seed + 1171u) - 0.5;
	const float deficit = lerp(0.18, 0.025, smoothstep(-0.32, 0.23, lift));
	const float plume = supply.y * retention;
	const float outflow = max(supply.x, plume * smoothstep(deficit, deficit + 0.24, plume));
	[branch] if (outflow <= 0.001) return;
	const float spacing = 1.15 * max(Cells.x, 150.0);
	const float cellWeight = NyquistWeight(spacing, texelMeters);
	float2 cell = float2(0.43, 0.34);
	if (cellWeight > 1e-3) {
		// Bend the surviving lobes with the inversion and the smoothed
		// parent supply. The outer contour still belongs to the mother cloud.
		const float2 p = worldM / spacing + lift * float2(1.32, -0.87) + 0.42 * saturate(supply);
		cell = lerp(cell, OrganicPuffs(p, PaintControl.y * 0.35, 1.0, 0.24, Seed + 1103u).xy, cellWeight);
	}

	// Fill the clear fraction only. Do not stack a second opaque condensate
	// layer inside a saturated deck. Thin edges share a liquid veil.
	const float deck = 1.0 - exp2(-2.6 * outflow);
	const float pattern = lerp(lerp(0.32, 1.0, smoothstep(0.08, 0.72, cell.x)), 1.0, 0.38 * deck);
	// Keep the live updraft open through the spreading shoulder. Old
	// snapshots still supply cloud as they shear clear of the rising core.
	const float2 uv = worldM * OutflowRects[0].zw + OutflowRects[0].xy;
	const float2 fresh = TexOutflowSupply[0].SampleLevel(ClampSampler, uv, 0);
	const float live = all(uv > 0.0) && all(uv < 1.0) ? smoothstep(0.06, 0.66, fresh.y) * (1.0 - fresh.x) : 0.0;
	const float core = live * (1.0 - smoothstep(0.05, 0.14, OutflowStates[0].x));
	const float coverage = (1.0 - geo.x) * CumulusOutflow * deck * pattern * (1.0 - core);
	const float depth = lerp(100.0, 350.0, saturate(0.46 * deck + 0.54 * cell.y));
	const float thickness = depth / MidHeightScaleMeters;
	// A sloping inversion and shallower distal condensate break up long
	// horizontal sightlines through the cloud skirt.
	const float base = 0.5 + (176.0 * lift - 0.26 * depth * deck) / MidHeightScaleMeters;
	geo += coverage * float4(1.0, base, thickness, thickness * lerp(0.30, 0.62, deck));
	mat += coverage * float4(0.52, 0.76, 0.0, 0.0);
}

void EvaluateMiddleMoments(float2 worldM, float4 subpixelWave, out float4 geoMoment, out float4 matMoment, out float virgaMoment)
{
	geoMoment = 0.0;
	matMoment = 0.0;
	virgaMoment = 0.0;
	const float paintedWeight = saturate(PaintControl.x);
	const bool hasPaintedMat = PaintControl.w > 0.5;

	if (paintedWeight < 1.0) {
		float retention;
		EvaluateProceduralMiddle(worldM, MidShapeTexelMeters, subpixelWave, geoMoment, matMoment, retention);
		if (matMoment.z > 0.0) {
			const float source = matMoment.z / max(geoMoment.x * Microphysics.z, 1e-6);
			virgaMoment = geoMoment.x * VirgaDepth * smoothstep(0.0, 0.65, source);
		}
		if (CumulusOutflow > 0.0)
			EvaluateCumulusOutflow(worldM, max(MidShapeTexelMeters, subpixelWave.w), retention, geoMoment, matMoment);
	}

	if (paintedWeight > 0.0) {
		const float2 paintUV = (worldM - PaintRect.xy) * PaintRect.zw + 0.5;
		float inside = 1.0;
		if (PaintControl.z > 0.5) {
			uint pw, ph;
			TexPaintedGeo.GetDimensions(pw, ph);
			const float2 halfTexel = 0.5 / max(float2(pw, ph), 1.0);
			const float2 fade = smoothstep(-halfTexel, halfTexel, paintUV) * (1.0 - smoothstep(1.0 - halfTexel, 1.0 + halfTexel, paintUV));
			inside = fade.x * fade.y;
		}
		float4 pGeo = 0.0;
		float4 pMat = 0.0;
		float pVirga = 0.0;
		if (inside > 0.0) {
			if (PaintControl.z > 0.5)
				pGeo = TexPaintedGeo.SampleLevel(ClampSampler, paintUV, 0) * inside;
			else
				pGeo = TexPaintedGeo.SampleLevel(WrapSampler, paintUV, 0);
			if (hasPaintedMat) {
				if (PaintControl.z > 0.5)
					pMat = TexPaintedMat.SampleLevel(ClampSampler, paintUV, 0) * inside;
				else
					pMat = TexPaintedMat.SampleLevel(WrapSampler, paintUV, 0);
			} else if (pGeo.x > 0.0) {
				const float f = saturate(pGeo.x);
				pMat = float4(f * saturate(Microphysics.y), f * saturate(Weather.y), f * saturate(Microphysics.z), f * saturate(Microphysics.w));
			}
			if (PaintedMapMode == 1u) {
				pVirga = PaintControl.z > 0.5 ?
				             TexPaintedVirga.SampleLevel(ClampSampler, paintUV, 0) * inside :
				             TexPaintedVirga.SampleLevel(WrapSampler, paintUV, 0);
			} else {
				// Version 1 used the material's virga moment for both strength and depth.
				pVirga = PaintedMapMode == 0u && hasPaintedMat ? pMat.z : pGeo.x * VirgaDepth;
			}
		}
		const float f = saturate(pGeo.x);
		pGeo = clamp(pGeo, float4(0.0, 0.0, f * (40.0 / MidHeightScaleMeters), 0.0), f * float4(1.0, 1.0, 1.0, 4.0));
		// V1 stored optical density independently of column thickness.
		if (PaintedMapMode == 0u)
			pGeo.w *= pGeo.z / max(f, 1e-8);
		pGeo.w = min(pGeo.w, 4.0 * pGeo.z);
		pMat = clamp(pMat, 0.0, f);
		geoMoment = lerp(geoMoment, pGeo, paintedWeight);
		matMoment = lerp(matMoment, pMat, paintedWeight);
		virgaMoment = lerp(virgaMoment, clamp(pVirga, 0.0, f), paintedWeight);
	}
}

void StoreMiddleMoments(uint2 pixel, float4 geo, float4 mat, float virga, float weight)
{
	const float4 previousGeo = HasPrevious != 0u ? TexPreviousGeo.Load(int3(pixel, 0)) : 0.0;
	const float4 previousMat = HasPrevious != 0u ? TexPreviousMat.Load(int3(pixel, 0)) : 0.0;
	const float previousVirga = HasPrevious != 0u ? TexPreviousVirga.Load(int3(pixel, 0)) : 0.0;
	OutputGeo[pixel] = previousGeo + weight * geo;
	OutputMat[pixel] = previousMat + weight * mat;
	OutputVirga[pixel] = previousVirga + weight * virga;
}

[numthreads(8, 8, 1)] void main(uint2 pixel : SV_DispatchThreadID) {
	pixel += uint2(PixelOffsetX, PixelOffsetY);
	uint2 dims;
	OutputGeo.GetDimensions(dims.x, dims.y);
	if (any(pixel >= dims))
		return;

	const float2 texelMeters = Window.zw / float2(dims);
	const float2 worldM = Window.xy + (float2(pixel) + 0.5 - float2(dims) * 0.5) * texelMeters;
	float4 geo, mat;
	float virga;
	EvaluateMiddleMoments(worldM, 0.0, geo, mat, virga);
	StoreMiddleMoments(pixel, geo, mat, virga, Weather.w);
}

groupshared float4 FarGeo[64];
groupshared float4 FarMat[64];
groupshared float FarVirga[64];

// Each 8 x 8 group evaluates four samples for each of 4 x 4 output texels.
// Average the completed moments after coverage and cloud structure are applied.
[numthreads(8, 8, 1)] void generateFar(uint2 samplePixel : SV_DispatchThreadID, uint lane : SV_GroupIndex) {
	const uint2 pixel = samplePixel / 2u + uint2(PixelOffsetX, PixelOffsetY);
	const uint2 part = samplePixel % 2u;
	uint2 dims;
	OutputGeo.GetDimensions(dims.x, dims.y);

	float4 geo = 0.0;
	float4 mat = 0.0;
	float virga = 0.0;
	const bool valid = all(pixel < dims);
	if (valid) {
		const float2 texelMeters = Window.zw / float2(dims);
		const float2 worldM = Window.xy + (float2(pixel) + 0.5 - float2(dims) * 0.5) * texelMeters;
		const float2 offset = (float2(part) * 0.5 - 0.25) * texelMeters;
		// Below two texels per wavelength, spatial samples can alias the
		// carrier into a longer train. Integrate the nonlinear wet/dry
		// response at four phases while sampling the local moisture spatially.
		const float samplePhase = (part.x + 2u * part.y + 0.25) * (0.25 * TwoPi);
		float phaseSin, phaseCos;
		sincos(samplePhase, phaseSin, phaseCos);
		EvaluateMiddleMoments(worldM + offset, float4(phaseSin, phaseCos, texelMeters), geo, mat, virga);
	}
	FarGeo[lane] = geo;
	FarMat[lane] = mat;
	FarVirga[lane] = virga;
	GroupMemoryBarrierWithGroupSync();

	if (valid && all(part == 0u)) {
		const float4 geoSum = FarGeo[lane] + FarGeo[lane + 1u] + FarGeo[lane + 8u] + FarGeo[lane + 9u];
		const float4 matSum = FarMat[lane] + FarMat[lane + 1u] + FarMat[lane + 8u] + FarMat[lane + 9u];
		const float virgaSum = FarVirga[lane] + FarVirga[lane + 1u] + FarVirga[lane + 8u] + FarVirga[lane + 9u];
		StoreMiddleMoments(pixel, geoSum, matSum, virgaSum, Weather.w * 0.25);
	}
}
