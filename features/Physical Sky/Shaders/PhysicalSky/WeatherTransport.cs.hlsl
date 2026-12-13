#include "Common/Game.hlsli"
#include "PhysicalSky/WeatherCloudBounds.hlsli"
#include "PhysicalSky/WeatherTransportCommon.hlsli"

// Persistent 3-level 360-degree camera-centered anisotropic 14-direction radiative transport.
//   - Water (t43) and Previous/NewSource (t44/u2) are stored in toroidal world-anchored rings
//     so camera rotation requires zero updates and camera translation only resamples newly
//     entering boundary strips while preserving 95%+ converged radiance in-place.
//   - Medium (t53/u1), Flight (t45/u3), Parent (t54/u4), and live Solved Atlas (u5) use
//     linear local coordinates for artifact-free hardware trilinear lookup in the main view.

Texture2D<uint> CloudBounds : register(t5);
Texture3D<float4> Water : register(t43);        // (tauZ_reduced, normSunRGB), 3*64 x 64 x 32, toroidal per level
Texture3D<float4> Previous : register(t44);     // RGB angular source + prev luma residual, 64x64x(14*32) toroidal
Texture3D<float4> Flight : register(t45);       // RGB incoming flight per ordinate, linear local coords
Texture2D<float4> Grid : register(t46);         // [0..2]=(ox,oy,zMin,stepXY), [3]=(stepZ,zMin,zMax,R), [5]=wind
Texture3D<float2> WaterStats : register(t49);   // (tauZ_reduced, sub-voxel heterogeneity nu = Var/Mean^2)
Texture2D<float4> SkyBoundary : register(t51);  // 14 x 16 boundary radiance
Texture3D<float4> Medium : register(t53);       // (tauZ_reduced, directBeamRGB), linear local coords
Texture3D<float4> Parent : register(t54);       // Parent level incoming flight, linear local coords
SamplerState LinearClamp : register(s3);

RWTexture3D<float4> NewMedium : register(u1);
RWTexture3D<float4> NewSource : register(u2);
RWTexture3D<float4> NewFlight : register(u3);
RWTexture3D<float4> NewParent : register(u4);
RWTexture3D<float4> Solved : register(u5);

static const uint TransportNonHorizRays[10] = { 0u, 1u, 3u, 4u, 6u, 7u, 9u, 10u, 12u, 13u };
static const uint TransportHorizRays[4] = { 2u, 5u, 8u, 11u };
static const float TransportConeMeanTan = 0.20;

// ============================================================================
// Shared Primitives
// ============================================================================

float4 LevelGrid(uint i) { return Grid.Load(int3(i, 0, 0)); }
float4 ZMeta() { return Grid.Load(int3(3, 0, 0)); }

float MeanTransmission(float tau, float through)
{
	return tau < 0.006 ? 1.0 - tau * (0.5 - tau / 6.0) : (1.0 - through) / tau;
}

// Compact shared-exponent RGB9E5 packing for nonnegative radiance in 16 KB TGSM (64x64x4B).
uint PackRGB9E5(float3 c)
{
	c = clamp(c, 0.0, 65408.0);
	const float m = max(c.r, max(c.g, c.b));
	if (m < 1e-7)
		return 0u;
	const int expShared = clamp(int(floor(log2(m))) + 16, 0, 31);
	const float invDenom = exp2(float(24 - expShared));
	const uint3 q = min(uint3(round(c * invDenom)), 511u);
	return q.r | (q.g << 9u) | (q.b << 18u) | (uint(expShared) << 27u);
}

float3 UnpackRGB9E5(uint packed)
{
	if (packed == 0u)
		return 0.0;
	const int expShared = int(packed >> 27u);
	const float scale = exp2(float(expShared - 24));
	return float3(packed & 511u, (packed >> 9u) & 511u, (packed >> 18u) & 511u) * scale;
}

float4 LoadWaterToroidal(uint3 local, uint level)
{
	const uint2 w = WrapTransportXY(int2(local.xy), level);
	return Water.Load(int4(w.x + level * TransportWidth, w.y, local.z, 0));
}

// Sample parent flight at child local cell coordinate (fx, fy, fz). xyScale is 1 for solar, 2 for sky.
float3 SampleParentFlight(float3 cellPos, uint ray, uint3 dims, float xyScale)
{
	if (TransportLevel == 0u)
		return 0.0;
	const float4 child = LevelGrid(TransportLevel);
	const float4 parent = LevelGrid(TransportLevel - 1u);
	const float2 sizeXY = float2(dims.xy);
	const float2 uvXY = clamp((child.xy - parent.xy + cellPos.xy * (xyScale * child.w)) / (sizeXY * (xyScale * parent.w)),
		0.5 / sizeXY, 1.0 - 0.5 / sizeXY);
	const float uvZ = clamp(cellPos.z / float(dims.z), 0.5 / float(dims.z), 1.0 - 0.5 / float(dims.z));
	return Parent.SampleLevel(LinearClamp, float3(uvXY, (uvZ + float(ray)) / float(TransportDirections)), 0).rgb;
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

AngularFlight ReadAngularFlight(uint3 p, uint zStride)
{
	AngularFlight incoming = (AngularFlight)0;
	[unroll] for (uint i = 0u; i < TransportDirections; ++i)
	{
		const float3 value = Flight.Load(int4(p + uint3(0u, 0u, i * zStride), 0)).rgb;
		incoming.r[i / 4][i % 4] = value.r;
		incoming.g[i / 4][i % 4] = value.g;
		incoming.b[i / 4][i % 4] = value.b;
	}
	return incoming;
}

float3 ScatterRow(uint ray, AngularFlight incoming)
{
	float3 scattered = 0.0;
	[unroll] for (uint j = 0u; j < 4u; ++j)
	{
		const float4 weights = TransportScatter[4u * ray + j];
		scattered += float3(dot(weights, incoming.r[j]), dot(weights, incoming.g[j]), dot(weights, incoming.b[j]));
	}
	return scattered;
}

// Sub-cell solar beam exponential attenuation profile convolution (matches PT on lit faces).
void IntegrateSolarBeam(float3 beam, float tau, float through, float mean, float gradientScale, inout float3 outgoing, inout float3 meanFlight)
{
	if (tau <= 0.0 || !any(beam > 0.0))
		return;
	const float gradient = tau * gradientScale;
	const float depth = abs(gradient);
	float escaped = mean;
	if (depth > 0.001 && tau > 0.001) {
		const float beamThrough = exp(-depth);
		const float gap = abs(tau - depth);
		const float kernel = gradient < 0.0 ? MeanTransmission(tau + depth, through * beamThrough) :
		                                      max(through, beamThrough) * MeanTransmission(gap, exp(-gap));
		escaped = saturate(kernel / MeanTransmission(depth, beamThrough));
	}
	outgoing += (tau * escaped) * beam;
	meanFlight += (1.0 - escaped) * beam;
}

// ============================================================================
// Single-Pass Curved-Earth Multi-Scale Solar Injection + Material Build
// ============================================================================

// Gamma-distributed optical depth: E[exp(-tau)] = (1 + k * tau)^(-1/k).
// A kilometre-wide cell mixes clear and blocked chords. Small cells already
// resolve much of that variation. Fit the residual variance to cell width,
// independent of the camera and the presence of a finer ring.
float GammaClumpTau(float tau, float nu, float width)
{
	const float k = clamp(width / 3072.0, 0.10, 0.35) * nu;
	return k > 1e-3 ? log(1.0 + k * tau) / k : tau;
}

// Integrate the receiver chord and continue through its own ring, then
// outward through parents. Consulting a child here switches the entire
// outer column when a moving child boundary crosses the exit point.
float TraceWaterSolarBeam(float2 startXY, float startAlt, uint3 selfCell, float selfTauZ, float selfNu, float3 sunDir, uint selfLevel, float4 zMeta,
	out float slabBeam)
{
	const float invR2 = rcp(max(zMeta.w * GAME_UNIT_TO_M, 1e6));
	const float horizSq = dot(sunDir.xy, sunDir.xy);
	const float curvA = horizSq * invR2;
	const float curvB = sunDir.z;

	// Exact ray entry (backward along -sunDir) and exit (forward along +sunDir) through selfCell.
	const float4 selfLayout = LevelGrid(selfLevel);
	const float3 boxMin = float3(selfLayout.xy + float2(selfCell.xy) * selfLayout.w, zMeta.y + float(selfCell.z) * zMeta.x);
	const float3 boxMax = boxMin + float3(selfLayout.w, selfLayout.w, zMeta.x);

	const float txF = abs(sunDir.x) > 1e-7 ? ((sunDir.x > 0.0 ? boxMax.x : boxMin.x) - startXY.x) / sunDir.x : 1e30;
	const float tyF = abs(sunDir.y) > 1e-7 ? ((sunDir.y > 0.0 ? boxMax.y : boxMin.y) - startXY.y) / sunDir.y : 1e30;
	const float tzF = abs(sunDir.z) > 1e-7 ? ((sunDir.z > 0.0 ? boxMax.z : boxMin.z) - startAlt) / sunDir.z : 1e30;
	const float tForward = max(0.0, min(txF, min(tyF, tzF)));

	const float txB = abs(sunDir.x) > 1e-7 ? (startXY.x - (sunDir.x > 0.0 ? boxMin.x : boxMax.x)) / sunDir.x : 1e30;
	const float tyB = abs(sunDir.y) > 1e-7 ? (startXY.y - (sunDir.y > 0.0 ? boxMin.y : boxMax.y)) / sunDir.y : 1e30;
	const float tzB = abs(sunDir.z) > 1e-7 ? (startAlt - (sunDir.z > 0.0 ? boxMin.z : boxMax.z)) / sunDir.z : 1e30;
	const float tBackward = max(0.0, min(txB, min(tyB, tzB)));

	const float selfChordM = tForward + tBackward;
	const float selfTauRaw = selfTauZ * (selfChordM / max(zMeta.x, 1.0)) * TransportSunScale;
	const float selfTau = GammaClumpTau(selfTauRaw, selfNu, selfLayout.w);
	const float mtSelf = MeanTransmission(selfTau, exp(-selfTau));
	// The same quadrature applied to a laterally uniform layer. Continue
	// from the side exit to the illuminated horizontal face at this density.
	const float remaining = max(0.0, tzF - tForward);
	slabBeam = mtSelf * exp(-selfTauZ * TransportSunScale * remaining / zMeta.x);

	float outerTau = 0.0;
	float sTotal = tForward + 0.05;
	float2 curXY = startXY + sunDir.xy * sTotal;
	float curAlt = startAlt + curvB * sTotal + curvA * sTotal * sTotal;
	if (curAlt < zMeta.y || curAlt >= zMeta.z)
		return mtSelf;

	uint curLevel = selfLevel;
	[loop] for (uint hop = 0u; hop < TransportLevels && outerTau < 22.0; ++hop)
	{
		const float4 layout = LevelGrid(curLevel);
		const float stepXY = layout.w;
		const float stepZ = zMeta.x;
		const float3 invStep = float3(rcp(stepXY), rcp(stepXY), rcp(max(stepZ, 1.0)));

		const float localDz = curvB + 2.0 * curvA * sTotal;
		const float3 rayDir = float3(sunDir.xy, localDz);
		const float3 rayCellDir = rayDir * invStep;

		const float3 originCell = float3((curXY - layout.xy) * invStep.xy, (curAlt - zMeta.y) * invStep.z);
		int3 cell = int3(floor(originCell));
		if (any(cell < 0) || any(cell >= int3(TransportDims))) {
			if (curLevel == 0u)
				break;
			--curLevel;
			continue;
		}

		const int3 adv = int3(rayCellDir.x > 0.0 ? 1 : (rayCellDir.x < 0.0 ? -1 : 0),
			rayCellDir.y > 0.0 ? 1 : (rayCellDir.y < 0.0 ? -1 : 0),
			rayCellDir.z > 0.0 ? 1 : (rayCellDir.z < 0.0 ? -1 : 0));
		const float3 stride = float3(
			abs(rayCellDir.x) > 1e-9 ? rcp(abs(rayCellDir.x)) : 1e30,
			abs(rayCellDir.y) > 1e-9 ? rcp(abs(rayCellDir.y)) : 1e30,
			abs(rayCellDir.z) > 1e-9 ? rcp(abs(rayCellDir.z)) : 1e30);
		float3 nextT = float3(
			adv.x != 0 ? ((float(cell.x + (adv.x > 0 ? 1 : 0)) - originCell.x) / rayCellDir.x) : 1e30,
			adv.y != 0 ? ((float(cell.y + (adv.y > 0 ? 1 : 0)) - originCell.y) / rayCellDir.y) : 1e30,
			adv.z != 0 ? ((float(cell.z + (adv.z > 0 ? 1 : 0)) - originCell.z) / rayCellDir.z) : 1e30);
		nextT = max(nextT, 0.0);

		float t = 0.0;
		const uint xOff = curLevel * TransportWidth;
		const float invStepZ = invStep.z;

		[loop] for (uint step = 0u; step < 96u && outerTau < 22.0; ++step)
		{
			const float tExit = min(nextT.x, min(nextT.y, nextT.z));
			const float ds = max(tExit - t, 0.0);
			const uint2 w = WrapTransportXY(cell.xy, curLevel);
			const float2 stats = WaterStats.Load(int4(w.x + xOff, w.y, uint(cell.z), 0));
			if (stats.x > 0.0) {
				const float dtau = (stats.x * invStepZ) * ds * TransportSunScale;
				outerTau += GammaClumpTau(dtau, stats.y, stepXY);
			}

			const bool3 hit = nextT <= (tExit + 1e-5);
			nextT += float3(hit) * stride;
			cell += int3(hit) * adv;
			t = tExit;

			if (cell.z < 0 || cell.z >= int(TransportHeight)) {
				sTotal += t;
				return exp(-outerTau) * mtSelf;
			}
			if (cell.x < 0 || cell.x >= int(TransportWidth) || cell.y < 0 || cell.y >= int(TransportWidth))
				break;
		}

		const float eps = 0.01;
		sTotal += t + eps;
		curXY = startXY + sunDir.xy * sTotal;
		curAlt = startAlt + curvB * sTotal + curvA * sTotal * sTotal;
		if (curAlt < zMeta.y || curAlt >= zMeta.z || curLevel == 0u)
			break;
		--curLevel;
	}
	return exp(-outerTau) * mtSelf;
}

[numthreads(4, 4, 4)] void InjectMaterial(uint3 p : SV_DispatchThreadID) {
	if (any(p >= TransportDims))
		return;
	const uint2 selfWrap = WrapTransportXY(int2(p.xy), TransportLevel);
	const uint3 selfAt = uint3(selfWrap.x + TransportLevel * TransportWidth, selfWrap.y, p.z);
	const float4 selfWater = Water.Load(int4(selfAt, 0));
	if (selfWater.x <= 0.0) {
		NewMedium[p] = 0.0;
		return;
	}
	const float selfNu = WaterStats.Load(int4(selfAt, 0)).y;

	const float4 layout = LevelGrid(TransportLevel);
	const float4 zMeta = ZMeta();
	const float stepXY = layout.w;
	const float stepZ = zMeta.x;
	const float2 startXY = layout.xy + (float2(p.xy) + 0.5) * stepXY;
	const float startAlt = zMeta.y + (float(p.z) + 0.5) * stepZ;
	const float3 sunDir = normalize(TransportEmitter.xyz);

	// Two-point transverse quadrature across the sunlit cross-section: each ray computes
	// its exact self-chord and exact exit-face DDA with Gamma-Beer-Lambert clumping.
	const float3 upRef = abs(sunDir.z) < 0.9 ? float3(0.0, 0.0, 1.0) : float3(1.0, 0.0, 0.0);
	const float3 t1 = normalize(cross(sunDir, upRef));
	const float3 t2 = cross(sunDir, t1);
	const float3 off = (0.25 * t1 + 0.25 * t2) * float3(stepXY, stepXY, stepZ);

	float slabA, slabB;
	const float bA = TraceWaterSolarBeam(startXY + off.xy, startAlt + off.z, p, selfWater.x, selfNu, sunDir, TransportLevel, zMeta, slabA);
	const float bB = TraceWaterSolarBeam(startXY - off.xy, startAlt - off.z, p, selfWater.x, selfNu, sunDir, TransportLevel, zMeta, slabB);
	float meanBeam = 0.5 * (bA + bB);
	[branch] if (WeatherDeckOnly(CloudBounds) && abs(sunDir.z) > 1e-5)
	{
		// At grazing incidence both chords can miss the lit skin of a
		// continuous deck. Replace the slab part of their estimate by its
		// exact vertical integral, retaining the variation from lateral gaps.
		// Trace the incident beam at the face so higher banks still shadow it.
		const float tau = selfWater.x * TransportSunScale / abs(sunDir.z);
		const float slab = MeanTransmission(tau, exp(-tau));
		const float face = startAlt + sign(sunDir.z) * (0.5 * stepZ);
		float unused;
		const float incident = TraceWaterSolarBeam(startXY, face, p, 0.0, 0.0, sunDir, TransportLevel, zMeta, unused);
		meanBeam = saturate(meanBeam + incident * (slab - 0.5 * (slabA + slabB)));
	}
	NewMedium[p] = float4(selfWater.x, selfWater.yzw * meanBeam);
}

	// ============================================================================
	// Region Seeding (Full Cold-Start or Incremental Toroidal Boundary Strip)
	// ============================================================================

	[numthreads(4, 4, 4)] void SeedRegion(uint3 tid : SV_DispatchThreadID)
{
	if (tid.x >= TransportRegionRect.z || tid.y >= TransportRegionRect.w || tid.z >= TransportDims.z)
		return;
	const uint3 local = uint3(TransportRegionRect.x + tid.x, TransportRegionRect.y + tid.y, tid.z);
	if (any(local >= TransportDims))
		return;
	const uint2 wrapXY = WrapTransportXY(int2(local.xy), TransportLevel);
	const float4 medium = Medium.Load(int4(local, 0));
	if (medium.x <= 0.0) {
		[unroll] for (uint i = 0u; i < TransportDirections; ++i)
			NewSource[uint3(wrapXY, local.z + i * TransportDims.z)] = 0.0;
		return;
	}

	AngularFlight parentInc = (AngularFlight)0;
	if (TransportLevel > 0u) {
		[unroll] for (uint i = 0u; i < TransportDirections; ++i)
		{
			const float3 val = SampleParentFlight(float3(local) + 0.5, i, TransportDims, 1.0);
			parentInc.r[i / 4][i % 4] = val.r;
			parentInc.g[i / 4][i % 4] = val.g;
			parentInc.b[i / 4][i % 4] = val.b;
		}
	}
	const float3 beam = medium.yzw;
	[unroll] for (uint j = 0u; j < TransportDirections; ++j)
	{
		float3 val = beam * TransportMaterial[j].y;
		if (TransportLevel > 0u)
			val += ScatterRow(j, parentInc);
		NewSource[uint3(wrapXY, local.z + j * TransportDims.z)] = float4(max(0.0, val), 0.0);
	}
}

// ============================================================================
// Non-Horizontal Z-Slice Sweep in 16 KB RGB9E5 TGSM (Exact Anisotropic Shift!)
// ============================================================================

groupshared uint gSolarSlice[64][64];

float3 SampleSliceBilinear64(float2 coord, float3 boundaryFallback)
{
	if (any(coord < -0.5) || any(coord > 63.5))
		return boundaryFallback;
	const float2 c = clamp(coord, 0.0, 63.0);
	const int2 i0 = int2(floor(c));
	const int2 i1 = min(i0 + 1, 63);
	const float2 f = frac(c);
	const float3 v00 = UnpackRGB9E5(gSolarSlice[i0.y][i0.x]);
	const float3 v10 = UnpackRGB9E5(gSolarSlice[i0.y][i1.x]);
	const float3 v01 = UnpackRGB9E5(gSolarSlice[i1.y][i0.x]);
	const float3 v11 = UnpackRGB9E5(gSolarSlice[i1.y][i1.x]);
	return lerp(lerp(v00, v10, f.x), lerp(v01, v11, f.x), f.y);
}

// 32x32 = 1024 threads per group, each covering 2x2 cells of the 64x64 slice (10 groups total).
// Halves per-thread register footprint (eliminates register spill) and doubles active warps.
[numthreads(32, 32, 1)] void Sweep(uint3 gid : SV_GroupID, uint2 ltid : SV_GroupThreadID) {
	if (gid.z >= 10u)
		return;
	const uint ray = TransportNonHorizRays[gid.z];
	const int3 dir = TransportAxis[ray];
	const float4 layout = LevelGrid(TransportLevel);
	const float4 zMeta = ZMeta();
	const float aspectZOverXY = zMeta.x / max(layout.w, 1.0);
	const float2 shiftXY = float2(dir.xy) * aspectZOverXY;

	const float a = TransportMaterial[ray].z;
	const float escape = 1.0 - a * TransportMaterial[ray].x;
	const float scale = a / escape;
	const float chord = escape * length(float3(dir));
	const float gradientScale = TransportSunScale * dot(float3(dir), TransportEmitter.xyz) / chord;
	const bool topDown = dir.z > 0;
	const float zEntry = topDown ? float(TransportDims.z) : 0.0;

	// Seed top/bottom entry boundary into TGSM slice.
	[unroll] for (uint iy = 0u; iy < 2u; ++iy)
	{
		const uint y = ltid.y + iy * 32u;
		[unroll] for (uint ix = 0u; ix < 2u; ++ix)
		{
			const uint x = ltid.x + ix * 32u;
			const float3 initInc = TransportLevel > 0u ?
			                           SampleParentFlight(float3(float(x) + 0.5, float(y) + 0.5, zEntry), ray, TransportDims, 1.0) :
			                           0.0;
			gSolarSlice[y][x] = PackRGB9E5(initInc);
		}
	}
	GroupMemoryBarrierWithGroupSync();

	// When vertical cell height exceeds horizontal cell width (aspect > 1, e.g. fine L2 or tall storm shells),
	// sub-step through each Z-slice so horizontal shift per step never exceeds 1 cell (zero skipped columns!).
	const bool diagonal = (dir.x != 0 || dir.y != 0);
	const uint subSteps = diagonal ? clamp(uint(ceil(aspectZOverXY)), 1u, 4u) : 1u;
	const float invSub = rcp(float(subSteps));
	const float2 subShift = shiftXY * invSub;
	const float subChord = chord * invSub;

	[loop] for (uint step = 0u; step < TransportHeight; ++step)
	{
		const uint z = topDown ? (TransportHeight - 1u - step) : step;
		float3 af0 = 0.0, af1 = 0.0, af2 = 0.0, af3 = 0.0;

		[loop] for (uint sub = 0u; sub < subSteps; ++sub)
		{
			const bool firstStep = (step == 0u && sub == 0u);
			const float zFrac = float(z) + (topDown ? (1.0 - (float(sub) + 0.5) * invSub) : ((float(sub) + 0.5) * invSub));
			uint p0 = 0u, p1 = 0u, p2 = 0u, p3 = 0u;
			[unroll] for (uint idx = 0u; idx < 4u; ++idx)
			{
				const uint x = ltid.x + (idx & 1u) * 32u;
				const uint y = ltid.y + (idx >> 1u) * 32u;
				float3 inc;
				if (firstStep || !diagonal) {
					inc = UnpackRGB9E5(gSolarSlice[y][x]);
				} else {
					const float3 fallback = TransportLevel > 0u ?
					                            SampleParentFlight(float3(float(x) + 0.5 + 0.5 * subShift.x, float(y) + 0.5 + 0.5 * subShift.y, zFrac), ray, TransportDims, 1.0) :
					                            0.0;
					inc = SampleSliceBilinear64(float2(x, y) + subShift, fallback);
				}

				const float4 med = Medium.Load(int4(x, y, z, 0));
				float3 meanFlight = inc;
				float3 outgoing = inc;
				if (med.x > 0.0) {
					const uint2 wrapXY = WrapTransportXY(int2(x, y), TransportLevel);
					const float3 srcTot = Previous.Load(int4(wrapXY.x, wrapXY.y, z + ray * TransportDims.z, 0)).rgb * scale;
					const float3 beam = min(srcTot, med.yzw * (scale * TransportMaterial[ray].y));
					const float3 srcDiff = srcTot - beam;
					const float tau = med.x * subChord;
					const float through = exp(-tau);
					const float mean = MeanTransmission(tau, through);
					meanFlight = max(0.0, lerp(srcDiff, inc, mean));
					outgoing = max(0.0, lerp(srcDiff, inc, through));
					IntegrateSolarBeam(beam, tau, through, mean, gradientScale, outgoing, meanFlight);
				}
				const float3 contrib = meanFlight * invSub;
				const uint pk = PackRGB9E5(outgoing);
				if (idx == 0u) {
					af0 += contrib;
					p0 = pk;
				} else if (idx == 1u) {
					af1 += contrib;
					p1 = pk;
				} else if (idx == 2u) {
					af2 += contrib;
					p2 = pk;
				} else {
					af3 += contrib;
					p3 = pk;
				}
			}
			GroupMemoryBarrierWithGroupSync();
			gSolarSlice[ltid.y][ltid.x] = p0;
			gSolarSlice[ltid.y][ltid.x + 32u] = p1;
			gSolarSlice[ltid.y + 32u][ltid.x] = p2;
			gSolarSlice[ltid.y + 32u][ltid.x + 32u] = p3;
			GroupMemoryBarrierWithGroupSync();
		}

		const uint zOut = z + ray * TransportDims.z;
		NewFlight[uint3(ltid.x, ltid.y, zOut)] = float4(af0, 0.0);
		NewFlight[uint3(ltid.x + 32u, ltid.y, zOut)] = float4(af1, 0.0);
		NewFlight[uint3(ltid.x, ltid.y + 32u, zOut)] = float4(af2, 0.0);
		NewFlight[uint3(ltid.x + 32u, ltid.y + 32u, zOut)] = float4(af3, 0.0);
	}
}

// ============================================================================
// Coupled Finite-Volume Horizontal Sweep (Thomas Tridiagonal Cone)
// ============================================================================

groupshared float3 gHorizRhs[2][TransportHeight];
groupshared float gHorizDiag[2][TransportHeight];

void SolveCoupledHorizCone(uint colSlot, uint z, float tauZ, float3 src, float3 incoming, float aspectZOverXY,
	float3 boundBelow, float3 boundAbove, out float3 meanFlight, out float3 outgoing)
{
	const float aspectXYOverZ = rcp(max(aspectZOverXY, 1e-6));
	const float T = (tauZ + 2.0 * TransportConeMeanTan) * aspectXYOverZ;
	const float eT = exp(-T);
	const float mt = MeanTransmission(T, eT);
	const float oneMinusMt = max(1.0 - mt, 1e-6);
	const float beta = aspectZOverXY * (1.0 - eT) / oneMinusMt;

	float3 rhs = tauZ * src + beta * incoming;
	if (z == 0u)
		rhs += TransportConeMeanTan * boundBelow;
	if (z == TransportHeight - 1u)
		rhs += TransportConeMeanTan * boundAbove;

	gHorizDiag[colSlot][z] = tauZ + 2.0 * TransportConeMeanTan + beta;
	gHorizRhs[colSlot][z] = rhs;
	GroupMemoryBarrierWithGroupSync();

	if (z == 0u) {
		float cp[TransportHeight];
		float3 dp[TransportHeight];
		[unroll] for (uint k = 0u; k < TransportHeight; ++k)
		{
			const float bDiag = gHorizDiag[colSlot][k];
			const float3 rVec = gHorizRhs[colSlot][k];
			if (k == 0u) {
				cp[0] = -TransportConeMeanTan / max(bDiag, 1e-6);
				dp[0] = rVec / max(bDiag, 1e-6);
			} else {
				const float denom = max(bDiag + TransportConeMeanTan * cp[k - 1u], 1e-6);
				cp[k] = k < (TransportHeight - 1u) ? (-TransportConeMeanTan / denom) : 0.0;
				dp[k] = (rVec + TransportConeMeanTan * dp[k - 1u]) / denom;
			}
		}
		float3 u = max(0.0, dp[TransportHeight - 1u]);
		gHorizRhs[colSlot][TransportHeight - 1u] = u;
		[unroll] for (int bk = int(TransportHeight) - 2; bk >= 0; --bk)
		{
			u = max(0.0, dp[bk] - cp[bk] * u);
			gHorizRhs[colSlot][bk] = u;
		}
	}
	GroupMemoryBarrierWithGroupSync();

	meanFlight = gHorizRhs[colSlot][z];
	const float3 sEff = max(0.0, (meanFlight - mt * incoming) / oneMinusMt);
	outgoing = max(0.0, sEff * (1.0 - eT) + eT * incoming);
}

// 2 columns x 32 Z-slices = 64 threads per group. Dispatch (32, 4, 1) = 128 groups.
[numthreads(TransportHeight, 2, 1)] void SweepHorizontal(uint2 gid : SV_GroupID, uint2 ltid : SV_GroupThreadID) {
	if (gid.y >= 4u)
		return;
	const uint ray = TransportHorizRays[gid.y];
	const int3 dir = TransportAxis[ray];
	const bool xAxis = dir.x != 0;
	const uint col = gid.x * 2u + ltid.y;
	const uint z = ltid.x;
	const uint cols = xAxis ? TransportDims.y : TransportDims.x;
	const bool active = col < cols;
	const uint steps = xAxis ? TransportDims.x : TransportDims.y;

	const float4 layout = LevelGrid(TransportLevel);
	const float4 zMeta = ZMeta();
	const float aspectZOverXY = zMeta.x / max(layout.w, 1.0);

	const float a = TransportMaterial[ray].z;
	const float escape = 1.0 - a * TransportMaterial[ray].x;
	const float scale = a / escape;

	const int3 entry = int3(dir > 0) * (int3(TransportDims) - 1);
	int3 p = xAxis ? int3(entry.x, int(min(col, cols - 1u)), int(z)) : int3(int(min(col, cols - 1u)), entry.y, int(z));
	float3 incoming = active && TransportLevel > 0u ?
	                      SampleParentFlight(float3(p) + 0.5 + 0.5 * float3(dir), ray, TransportDims, 1.0) :
	                      0.0;

	[loop] for (uint s = 0u; s < steps; ++s)
	{
		float tauZ = 0.0;
		float3 src = 0.0;
		if (active) {
			tauZ = Medium.Load(int4(p, 0)).x * escape;
			if (tauZ > 0.0) {
				const uint2 wrapXY = WrapTransportXY(p.xy, TransportLevel);
				src = Previous.Load(int4(wrapXY.x, wrapXY.y, p.z + int(ray * TransportDims.z), 0)).rgb * scale;
			}
		}
		const float3 boundBelow = active && TransportLevel > 0u ? SampleParentFlight(float3(p) + float3(0.5, 0.5, -0.5), ray, TransportDims, 1.0) : 0.0;
		const float3 boundAbove = active && TransportLevel > 0u ? SampleParentFlight(float3(p) + float3(0.5, 0.5, float(TransportHeight) + 0.5), ray, TransportDims, 1.0) : 0.0;

		float3 meanFlight, outgoing;
		SolveCoupledHorizCone(ltid.y, z, tauZ, src, incoming, aspectZOverXY, boundBelow, boundAbove, meanFlight, outgoing);
		if (active)
			NewFlight[p + int3(0, 0, int(ray * TransportDims.z))] = float4(meanFlight, 0.0);
		incoming = outgoing;
		p -= dir;
	}
}

// ============================================================================
// Scatter Update (Writes Toroidal Source Scratch) & Live Atlas Publication
// ============================================================================

void SolveScatterCellToroidal(uint3 p, uint3 dims, float tauZ, float3 directBeam, float aspectZOverXY, uint2 wrapXY)
{
	if (tauZ <= 0.0) {
		[unroll] for (uint j = 0u; j < TransportDirections; ++j)
			NewSource[uint3(wrapXY, p.z + j * dims.z)] = 0.0;
		return;
	}
	const AngularFlight incoming = ReadAngularFlight(p, dims.z);
	float3 residual[TransportDirections], meanResidual = 0.0;
	float diagonal = 0.0;
	[unroll] for (uint j = 0u; j < TransportDirections; ++j)
	{
		const float4 m = TransportMaterial[j];
		const int4 at = int4(wrapXY.x, wrapXY.y, p.z + j * dims.z, 0);
		residual[j] = directBeam * m.y + ScatterRow(j, incoming) - Previous.Load(at).rgb;
		const float weight = m.w;
		meanResidual += weight * residual[j];
		const float escape = 1.0 - m.z * m.x;
		const int3 ax = TransportAxis[j];
		float selfFrac;
		if (ax.z != 0) {
			// Sweep and SweepSky translate the ray between substeps. Only
			// the current substep is guaranteed to stay in this cell. Using
			// a whole diagonal overestimates self-scattering in tall cells.
			const float segments = ax.x != 0 ? clamp(ceil(aspectZOverXY), 1.0, 4.0) : 1.0;
			const float t = tauZ * escape * length(float3(ax)) / segments;
			selfFrac = 1.0 - MeanTransmission(t, exp(-t));
		} else {
			// Local coefficient of the horizontal cone solve before vertical coupling.
			const float total = tauZ * escape + 2.0 * TransportConeMeanTan;
			const float t = total / max(aspectZOverXY, 1e-6);
			selfFrac = tauZ * escape * (1.0 - MeanTransmission(t, exp(-t))) / total;
		}
		diagonal += weight * m.z * (1.0 - m.x) / escape * selfFrac;
	}
	const float3 common = meanResidual * (diagonal / max(1.0 - diagonal, 1e-6));
	float2 product = 0.0;
	float lumaResidual[TransportDirections];
	[unroll] for (uint ray = 0u; ray < TransportDirections; ++ray)
	{
		const float4 prior = Previous.Load(int4(wrapXY.x, wrapXY.y, p.z + ray * dims.z, 0));
		residual[ray] = max(-prior.rgb, residual[ray] + common);
		lumaResidual[ray] = dot(residual[ray], TransportLumaWeights);
		const float change = lumaResidual[ray] - prior.a;
		product += TransportMaterial[ray].w * change * float2(-prior.a, change);
	}
	const float relaxation = TransportExtrapolate != 0u && product.y > 1e-16 ? clamp(product.x / product.y, 1.0, 1.5) : 1.0;
	[unroll] for (uint outgoing = 0u; outgoing < TransportDirections; ++outgoing)
	{
		const uint3 at = uint3(wrapXY, p.z + outgoing * dims.z);
		const float3 prior = Previous.Load(int4(at, 0)).rgb;
		NewSource[at] = float4(max(0.0, prior + relaxation * residual[outgoing]), lumaResidual[outgoing]);
	}
}

[numthreads(4, 4, 4)] void Scatter(uint3 p : SV_DispatchThreadID) {
	if (any(p >= TransportDims))
		return;
	const float4 layout = LevelGrid(TransportLevel);
	const float4 zMeta = ZMeta();
	const float aspectZOverXY = zMeta.x / max(layout.w, 1.0);
	const float4 medium = Medium.Load(int4(p, 0));
	const uint2 wrapXY = WrapTransportXY(int2(p.xy), TransportLevel);
	SolveScatterCellToroidal(p, TransportDims, medium.x, medium.yzw, aspectZOverXY, wrapXY);
}

	[numthreads(4, 4, 4)] void Publish(uint3 p : SV_DispatchThreadID)
{
	if (any(p >= TransportDims))
		return;
	const AngularFlight incoming = ReadAngularFlight(p, TransportDims.z);
	if (TransportLevel + 1u < TransportLevels) {
		[unroll] for (uint j = 0u; j < TransportDirections; ++j)
			NewParent[p + uint3(0u, 0u, j * TransportDims.z)] = float4(FlightDirection(incoming, j), 0.0);
	}
	float4 strips[4];
	float2 meanRB = 0.0;
	[unroll] for (uint j = 0u; j < 4u; ++j)
	{
		strips[j] = incoming.r[j] * TransportLumaWeights.r +
		            incoming.g[j] * TransportLumaWeights.g + incoming.b[j] * TransportLumaWeights.b;
		const float4 w = float4(TransportMaterial[4u * j].w, TransportMaterial[4u * j + 1u].w,
			j < 3u ? TransportMaterial[min(4u * j + 2u, 13u)].w : 0.0,
			j < 3u ? TransportMaterial[min(4u * j + 3u, 13u)].w : 0.0);
		meanRB += float2(dot(w, incoming.r[j]), dot(w, incoming.b[j]));
	}
	strips[3].zw = meanRB;
	const uint3 base = uint3(p.x, p.y, p.z + TransportLevel * TransportDims.z);
	[unroll] for (uint s = 0u; s < 4u; ++s)
		Solved[base + uint3(s * TransportDims.x, 0u, 0u)] = strips[s];
}

// ============================================================================
// Multi-Scale 14-Direction Sky Ambient Transport Passes (32x32x16)
// ============================================================================

// Restrict 2x2x2 solar water cells into one sky cell's vertical optical depth:
// tauZ_sky = mean(ext) * (2 * stepZ_solar) = (2 / 8) * sum(tauZ_solar) = 0.25 * sum.
[numthreads(4, 4, 4)] void SkyMaterial(uint3 p : SV_DispatchThreadID) {
	if (any(p >= TransportSkyDims))
		return;
	float sum = 0.0;
	const uint3 base = 2u * p;
	[unroll] for (uint i = 0u; i < 8u; ++i)
		sum += LoadWaterToroidal(base + uint3(i & 1u, (i >> 1u) & 1u, i >> 2u), TransportLevel).x;
	NewMedium[p] = float4(0.25 * sum, 0.0, 0.0, 0.0);
}

	[numthreads(4, 4, 4)] void SeedSkyRegion(uint3 tid : SV_DispatchThreadID)
{
	if (tid.x >= TransportRegionRect.z || tid.y >= TransportRegionRect.w || tid.z >= TransportSkyDims.z)
		return;
	const uint3 local = uint3(TransportRegionRect.x + tid.x, TransportRegionRect.y + tid.y, tid.z);
	if (any(local >= TransportSkyDims))
		return;
	const uint2 wrapXY = WrapTransportSkyXY(int2(local.xy), TransportLevel);
	if (TransportLevel == 0u) {
		[unroll] for (uint j = 0u; j < TransportDirections; ++j)
			NewSource[uint3(wrapXY, local.z + j * TransportSkyDims.z)] = 0.0;
		return;
	}
	AngularFlight incoming = (AngularFlight)0;
	[unroll] for (uint i = 0u; i < TransportDirections; ++i)
	{
		const float3 value = SampleParentFlight(float3(local) + 0.5, i, TransportSkyDims, 2.0);
		incoming.r[i / 4][i % 4] = value.r;
		incoming.g[i / 4][i % 4] = value.g;
		incoming.b[i / 4][i % 4] = value.b;
	}
	[unroll] for (uint j = 0u; j < TransportDirections; ++j)
		NewSource[uint3(wrapXY, local.z + j * TransportSkyDims.z)] = float4(max(0.0, ScatterRow(j, incoming)), 0.0);
}

groupshared float3 gSkySlice[32][32];

float3 SampleSkySliceBilinear32(float2 coord, float3 boundaryFallback)
{
	if (any(coord < -0.5) || any(coord > 31.5))
		return boundaryFallback;
	const float2 c = clamp(coord, 0.0, 31.0);
	const int2 i0 = int2(floor(c));
	const int2 i1 = min(i0 + 1, 31);
	const float2 f = frac(c);
	return lerp(
		lerp(gSkySlice[i0.y][i0.x], gSkySlice[i0.y][i1.x], f.x),
		lerp(gSkySlice[i1.y][i0.x], gSkySlice[i1.y][i1.x], f.x), f.y);
}

[numthreads(32, 16, 1)] void SweepSky(uint3 gid : SV_GroupID, uint2 ltid : SV_GroupThreadID) {
	if (gid.z >= 10u)
		return;
	const uint ray = TransportNonHorizRays[gid.z];
	const int3 dir = TransportAxis[ray];
	const float4 layout = LevelGrid(TransportLevel);
	const float4 zMeta = ZMeta();
	const float aspectZOverXY = zMeta.x / max(layout.w, 1.0);  // (2*stepZ)/(2*stepXY) == stepZ/stepXY
	const float2 shiftXY = float2(dir.xy) * aspectZOverXY;

	const float a = TransportMaterial[ray].z;
	const float escape = 1.0 - a * TransportMaterial[ray].x;
	const float scale = a / escape;
	const float chord = escape * length(float3(dir));
	const bool topDown = dir.z > 0;
	const float zEntry = topDown ? float(TransportSkyDims.z) : 0.0;
	const uint zBoundSlice = topDown ? (TransportSkyDims.z - 1u) : 0u;
	const float3 rootEntry = SkyBoundary.Load(int3(ray, zBoundSlice, 0)).rgb;

	[unroll] for (uint iy = 0u; iy < 2u; ++iy)
	{
		const uint y = ltid.y + iy * 16u;
		const uint x = ltid.x;
		gSkySlice[y][x] = TransportLevel > 0u ?
		                      SampleParentFlight(float3(float(x) + 0.5, float(y) + 0.5, zEntry), ray, TransportSkyDims, 2.0) :
		                      rootEntry;
	}
	GroupMemoryBarrierWithGroupSync();

	const bool diagonal = (dir.x != 0 || dir.y != 0);
	const uint subSteps = diagonal ? clamp(uint(ceil(aspectZOverXY)), 1u, 4u) : 1u;
	const float invSub = rcp(float(subSteps));
	const float2 subShift = shiftXY * invSub;
	const float subChord = chord * invSub;

	[loop] for (uint step = 0u; step < TransportSkyHeight; ++step)
	{
		const uint z = topDown ? (TransportSkyHeight - 1u - step) : step;
		const float3 rootSide = SkyBoundary.Load(int3(ray, z, 0)).rgb;
		float3 accumFlight[2] = { float3(0.0, 0.0, 0.0), float3(0.0, 0.0, 0.0) };
		[loop] for (uint sub = 0u; sub < subSteps; ++sub)
		{
			const bool firstStep = (step == 0u && sub == 0u);
			const float zFrac = float(z) + (topDown ? (1.0 - (float(sub) + 0.5) * invSub) : ((float(sub) + 0.5) * invSub));
			float3 outVal[2];
			[unroll] for (uint iy = 0u; iy < 2u; ++iy)
			{
				const uint y = ltid.y + iy * 16u;
				const uint x = ltid.x;
				float3 inc;
				if (firstStep || !diagonal) {
					inc = gSkySlice[y][x];
				} else {
					const float3 fallback = TransportLevel > 0u ?
					                            SampleParentFlight(float3(float(x) + 0.5 + 0.5 * subShift.x, float(y) + 0.5 + 0.5 * subShift.y, zFrac), ray, TransportSkyDims, 2.0) :
					                            rootSide;
					inc = SampleSkySliceBilinear32(float2(x, y) + subShift, fallback);
				}
				const float tauZ = Medium.Load(int4(x, y, z, 0)).x;
				float3 meanFlight = inc;
				float3 outgoing = inc;
				if (tauZ > 0.0) {
					const uint2 wrapXY = WrapTransportSkyXY(int2(x, y), TransportLevel);
					const float3 src = Previous.Load(int4(wrapXY.x, wrapXY.y, z + ray * TransportSkyDims.z, 0)).rgb * scale;
					const float tau = tauZ * subChord;
					const float through = exp(-tau);
					const float mean = MeanTransmission(tau, through);
					meanFlight = max(0.0, lerp(src, inc, mean));
					outgoing = max(0.0, lerp(src, inc, through));
				}
				accumFlight[iy] += meanFlight * invSub;
				outVal[iy] = outgoing;
			}
			GroupMemoryBarrierWithGroupSync();
			[unroll] for (uint iy2 = 0u; iy2 < 2u; ++iy2)
				gSkySlice[ltid.y + iy2 * 16u][ltid.x] = outVal[iy2];
			GroupMemoryBarrierWithGroupSync();
		}
		[unroll] for (uint iy3 = 0u; iy3 < 2u; ++iy3)
			NewFlight[uint3(ltid.x, ltid.y + iy3 * 16u, z + ray * TransportSkyDims.z)] = float4(accumFlight[iy3], 0.0);
	}
}

groupshared float3 gSkyHorizRhs[4][TransportSkyHeight];
groupshared float gSkyHorizDiag[4][TransportSkyHeight];

void SolveCoupledSkyHorizCone(uint colSlot, uint z, float tauZ, float3 src, float3 incoming, float aspectZOverXY,
	float3 boundBelow, float3 boundAbove, out float3 meanFlight, out float3 outgoing)
{
	const float aspectXYOverZ = rcp(max(aspectZOverXY, 1e-6));
	const float T = (tauZ + 2.0 * TransportConeMeanTan) * aspectXYOverZ;
	const float eT = exp(-T);
	const float mt = MeanTransmission(T, eT);
	const float oneMinusMt = max(1.0 - mt, 1e-6);
	const float beta = aspectZOverXY * (1.0 - eT) / oneMinusMt;

	float3 rhs = tauZ * src + beta * incoming;
	if (z == 0u)
		rhs += TransportConeMeanTan * boundBelow;
	if (z == TransportSkyHeight - 1u)
		rhs += TransportConeMeanTan * boundAbove;

	gSkyHorizDiag[colSlot][z] = tauZ + 2.0 * TransportConeMeanTan + beta;
	gSkyHorizRhs[colSlot][z] = rhs;
	GroupMemoryBarrierWithGroupSync();

	if (z == 0u) {
		float cp[TransportSkyHeight];
		float3 dp[TransportSkyHeight];
		[unroll] for (uint k = 0u; k < TransportSkyHeight; ++k)
		{
			const float bDiag = gSkyHorizDiag[colSlot][k];
			const float3 rVec = gSkyHorizRhs[colSlot][k];
			if (k == 0u) {
				cp[0] = -TransportConeMeanTan / max(bDiag, 1e-6);
				dp[0] = rVec / max(bDiag, 1e-6);
			} else {
				const float denom = max(bDiag + TransportConeMeanTan * cp[k - 1u], 1e-6);
				cp[k] = k < (TransportSkyHeight - 1u) ? (-TransportConeMeanTan / denom) : 0.0;
				dp[k] = (rVec + TransportConeMeanTan * dp[k - 1u]) / denom;
			}
		}
		float3 u = max(0.0, dp[TransportSkyHeight - 1u]);
		gSkyHorizRhs[colSlot][TransportSkyHeight - 1u] = u;
		[unroll] for (int bk = int(TransportSkyHeight) - 2; bk >= 0; --bk)
		{
			u = max(0.0, dp[bk] - cp[bk] * u);
			gSkyHorizRhs[colSlot][bk] = u;
		}
	}
	GroupMemoryBarrierWithGroupSync();

	meanFlight = gSkyHorizRhs[colSlot][z];
	const float3 sEff = max(0.0, (meanFlight - mt * incoming) / oneMinusMt);
	outgoing = max(0.0, sEff * (1.0 - eT) + eT * incoming);
}

// 4 columns x 16 Z-slices = 64 threads per group. Dispatch (8, 4, 1) = 32 groups.
[numthreads(TransportSkyHeight, 4, 1)] void SweepSkyHorizontal(uint2 gid : SV_GroupID, uint2 ltid : SV_GroupThreadID) {
	if (gid.y >= 4u)
		return;
	const uint ray = TransportHorizRays[gid.y];
	const int3 dir = TransportAxis[ray];
	const bool xAxis = dir.x != 0;
	const uint col = gid.x * 4u + ltid.y;
	const uint z = ltid.x;
	const uint cols = xAxis ? TransportSkyDims.y : TransportSkyDims.x;
	const bool active = col < cols;
	const uint steps = xAxis ? TransportSkyDims.x : TransportSkyDims.y;

	const float4 layout = LevelGrid(TransportLevel);
	const float4 zMeta = ZMeta();
	const float aspectZOverXY = zMeta.x / max(layout.w, 1.0);

	const float a = TransportMaterial[ray].z;
	const float escape = 1.0 - a * TransportMaterial[ray].x;
	const float scale = a / escape;

	const int3 entry = int3(dir > 0) * (int3(TransportSkyDims) - 1);
	int3 p = xAxis ? int3(entry.x, int(min(col, cols - 1u)), int(z)) : int3(int(min(col, cols - 1u)), entry.y, int(z));
	float3 incoming = active ? (TransportLevel > 0u ? SampleParentFlight(float3(p) + 0.5 + 0.5 * float3(dir), ray, TransportSkyDims, 2.0) :
													  SkyBoundary.Load(int3(ray, p.z, 0)).rgb) :
	                           0.0;
	const float3 rootBelow = SkyBoundary.Load(int3(6u, 0, 0)).rgb;
	const float3 rootAbove = SkyBoundary.Load(int3(7u, int(TransportSkyDims.z) - 1, 0)).rgb;

	[loop] for (uint s = 0u; s < steps; ++s)
	{
		float tauZ = 0.0;
		float3 src = 0.0;
		if (active) {
			tauZ = Medium.Load(int4(p, 0)).x * escape;
			if (tauZ > 0.0) {
				const uint2 wrapXY = WrapTransportSkyXY(p.xy, TransportLevel);
				src = Previous.Load(int4(wrapXY.x, wrapXY.y, p.z + int(ray * TransportSkyDims.z), 0)).rgb * scale;
			}
		}
		const float3 boundBelow = active ? (TransportLevel > 0u ? SampleParentFlight(float3(p) + float3(0.5, 0.5, -0.5), ray, TransportSkyDims, 2.0) : rootBelow) : 0.0;
		const float3 boundAbove = active ? (TransportLevel > 0u ? SampleParentFlight(float3(p) + float3(0.5, 0.5, float(TransportSkyHeight) + 0.5), ray, TransportSkyDims, 2.0) : rootAbove) : 0.0;

		float3 meanFlight, outgoing;
		SolveCoupledSkyHorizCone(ltid.y, z, tauZ, src, incoming, aspectZOverXY, boundBelow, boundAbove, meanFlight, outgoing);
		if (active)
			NewFlight[p + int3(0, 0, int(ray * TransportSkyDims.z))] = float4(meanFlight, 0.0);
		incoming = outgoing;
		p -= dir;
	}
}

	[numthreads(4, 4, 4)] void ScatterSky(uint3 p : SV_DispatchThreadID)
{
	if (any(p >= TransportSkyDims))
		return;
	const float4 layout = LevelGrid(TransportLevel);
	const float4 zMeta = ZMeta();
	const float aspectZOverXY = zMeta.x / max(layout.w, 1.0);
	const float tauZ = Medium.Load(int4(p, 0)).x;
	const uint2 wrapXY = WrapTransportSkyXY(int2(p.xy), TransportLevel);
	SolveScatterCellToroidal(p, TransportSkyDims, tauZ, 0.0, aspectZOverXY, wrapXY);
}

[numthreads(4, 4, 4)] void PublishSky(uint3 p : SV_DispatchThreadID) {
	if (any(p >= TransportSkyDims))
		return;
	const AngularFlight incoming = ReadAngularFlight(p, TransportSkyDims.z);
	if (TransportLevel + 1u < TransportLevels) {
		[unroll] for (uint j = 0u; j < TransportDirections; ++j)
			NewParent[p + uint3(0u, 0u, j * TransportSkyDims.z)] = float4(FlightDirection(incoming, j), 0.0);
	}
	float3 upperRgb = 0.0, lowerRgb = 0.0;
	float upperW = 0.0, lowerW = 0.0;
	float2 fluxXY = 0.0;
	float meanLuma = 0.0;
	[unroll] for (uint j = 0u; j < TransportDirections; ++j)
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
	const uint3 base = uint3(p.x, p.y, p.z + TransportLevel * TransportSkyDims.z);
	Solved[base] = float4(upperRgb / max(upperW, 1e-8), flux.x);
	Solved[base + uint3(TransportSkyDims.x, 0u, 0u)] = float4(lowerRgb / max(lowerW, 1e-8), flux.y);
}
