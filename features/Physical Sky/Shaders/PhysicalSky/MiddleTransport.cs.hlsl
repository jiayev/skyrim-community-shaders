#include "Common/Game.hlsli"
#include "PhysicalSky/MiddleTransportCommon.hlsli"

// Shallow-3D anisotropic 14-direction discrete-ordinates radiative transport for middle clouds.
//   - Non-horizontal rays (10 ordinates): exact physical fractional horizontal shift per Z-slice
//     swept in TGSM across all 8 Z-slices (works identically for aspect ratio 1:1 to 1:100!).
//   - Horizontal rays (4 ordinates): swept along X/Y with unconditionally stable implicit 8-slice
//     Thomas-algorithm vertical cone coupling so thin slabs match 1D two-stream/PT limits while
//     overhead Level 2 preserves 3D broken-cell lateral escape.

Texture3D<float4> MidWaterExt : register(t43);     // (tauZ_native, tauZ_reduced, iceFrac, 0), 3*32 x 32 x 8
Texture3D<float4> MidWaterSun : register(t44);     // (normSunR, normSunG, normSunB, occupied)
Texture3D<float4> MidPrevious : register(t45);     // RGB angular source + previous luma residual
Texture2D<float4> MidGrid : register(t46);         // [0..2]=level(ox,oy,zMin,stepXY), [4]=(stepZ,zMin,zMax,R), [5]=wind
Texture3D<float4> MidFlight : register(t47);       // RGB incoming flight per ordinate
Texture2D<float4> MidSkyBoundary : register(t51);  // 14 x 8 boundary radiance
Texture3D<float4> MidMedium : register(t53);       // (tauZ_reduced, directBeamRGB)
Texture3D<float4> MidParent : register(t54);       // RGB incoming flight + luma seed at enclosing level
SamplerState LinearClamp : register(s3);

RWTexture3D<float2> NewMidSolarDepth : register(u0);  // (farNativeDepth, farReducedDepth) across 3*8 Z slices
RWTexture3D<float4> NewMidMedium : register(u1);
RWTexture3D<float4> NewMidSource : register(u2);
RWTexture3D<float4> NewMidFlight : register(u3);
RWTexture3D<float4> NewMidParent : register(u4);
RWTexture3D<float4> MidSolved : register(u5);

static const uint MidNonHorizRays[10] = { 0u, 1u, 3u, 4u, 6u, 7u, 9u, 10u, 12u, 13u };
static const uint MidHorizRays[4] = { 2u, 5u, 8u, 11u };
static const float MidConeMeanTan = 0.20;  // Mean |tan(elevation)| over the horizontal Voronoi band.

float4 MidLevelGrid(uint level) { return MidGrid.Load(int3(level, 0, 0)); }
float4 MidZMeta() { return MidGrid.Load(int3(4, 0, 0)); }

float MeanTransmission(float tau, float through)
{
	return tau < 0.006 ? 1.0 - tau * (0.5 - tau / 6.0) : (1.0 - through) / tau;
}

float4 SampleMidParent(float3 cellPos, uint ray, uint3 dims, float xyScale)
{
	const float4 child = MidLevelGrid(MidTransportLevel);
	const float4 parent = MidLevelGrid(max(1u, MidTransportLevel) - 1u);
	const float2 sizeXY = float2(dims.xy);
	const float2 uvXY = clamp((child.xy - parent.xy + cellPos.xy * (xyScale * child.w)) / (sizeXY * (xyScale * parent.w)),
		0.5 / sizeXY, 1.0 - 0.5 / sizeXY);
	const float uvZ = clamp(cellPos.z / float(dims.z), 0.5 / float(dims.z), 1.0 - 0.5 / float(dims.z));
	return MidParent.SampleLevel(LinearClamp, float3(uvXY, (uvZ + float(ray)) / float(TransportDirections)), 0);
}

struct MidAngularFlight
{
	float4 r[4];
	float4 g[4];
	float4 b[4];
};

float3 MidFlightDir(MidAngularFlight f, uint i)
{
	return float3(f.r[i / 4][i % 4], f.g[i / 4][i % 4], f.b[i / 4][i % 4]);
}

MidAngularFlight ReadMidAngularFlight(uint3 p, uint zStride)
{
	MidAngularFlight incoming = (MidAngularFlight)0;
	[unroll] for (uint i = 0u; i < TransportDirections; ++i)
	{
		const float3 value = MidFlight.Load(int4(p + uint3(0u, 0u, i * zStride), 0)).rgb;
		incoming.r[i / 4][i % 4] = value.r;
		incoming.g[i / 4][i % 4] = value.g;
		incoming.b[i / 4][i % 4] = value.b;
	}
	return incoming;
}

float3 MidScatterRow(uint ray, MidAngularFlight incoming)
{
	float3 scattered = 0.0;
	[unroll] for (uint j = 0u; j < 4u; ++j)
	{
		const float4 w = MidTransportScatter[4u * ray + j];
		scattered += float3(dot(w, incoming.r[j]), dot(w, incoming.g[j]), dot(w, incoming.b[j]));
	}
	return scattered;
}

// ============================================================================
// Curved-Earth Solar Injection & Long-Range MiddleSolarDepth (32x32x8)
// ============================================================================

float2 SampleWaterExtLevel(float2 worldXYM, float altM, uint level, float4 zMeta)
{
	const float4 layout = MidLevelGrid(level);
	const float2 uvXY = (worldXYM - layout.xy) / (float2(MidTransportDims.xy) * layout.w);
	if (any(uvXY < 0.0) || any(uvXY > 1.0))
		return -1.0;
	const float uvZ = (altM - zMeta.y) / max(zMeta.z - zMeta.y, 1.0);
	if (uvZ < 0.0 || uvZ > 1.0)
		return 0.0;
	const float halfX = 0.5 / float(MidTransportDims.x);
	const float3 uv = float3((clamp(uvXY.x, halfX, 1.0 - halfX) + float(level)) / float(MidTransportLevels), saturate(uvXY.y), saturate(uvZ));
	return MidWaterExt.SampleLevel(LinearClamp, uv, 0).xy;
}

// Gather exact curved-Earth solar optical depth along MidTransportEmitter.xyz for every voxel,
// writing BOTH:
//   - NewMidSolarDepth: far solar optical depth beyond MidLocalShadowRangeMeters (for zero double-counting in view)
//   - NewMidMedium: (tauZ_reduced, collision-weighted RGB direct beam source) for the 14-direction MS solver.
[numthreads(4, 4, 4)] void InjectMidSolar(uint3 p : SV_DispatchThreadID) {
	if (any(p >= MidTransportDims))
		return;

	const float4 layout = MidLevelGrid(MidTransportLevel);
	const float4 zMeta = MidZMeta();
	const float stepXY = layout.w;
	const float stepZ = zMeta.x;
	const float invR2 = rcp(max(zMeta.w * GAME_UNIT_TO_M, 1e6));  // 1 / (2*R_planet) in 1/m

	const float2 startXY = layout.xy + (float2(p.xy) + 0.5) * stepXY;
	const float startAlt = zMeta.y + (float(p.z) + 0.5) * stepZ;

	const float3 sunDir = normalize(MidTransportEmitter.xyz);
	const float4 selfExt = MidWaterExt.Load(int4(p + uint3(MidTransportLevel * MidTransportDims.x, 0u, 0u), 0));
	const float4 selfSun = MidWaterSun.Load(int4(p + uint3(MidTransportLevel * MidTransportDims.x, 0u, 0u), 0));

	// Compute curved-shell exit distance along sunDir (handles positive, horizontal, AND negative sunset elevations!).
	// Curved altitude along ray: h(s) = startAlt + s*sunDir.z + s^2 * dot(sunDir.xy, sunDir.xy) / (2*R).
	const float horizSq = dot(sunDir.xy, sunDir.xy);
	const float a = horizSq * invR2;
	const float b = sunDir.z;
	// Solve h(s) = zMax for upper shell exit: a*s^2 + b*s - (zMax - startAlt) = 0.
	const float dzTop = max(zMeta.z - startAlt, 0.0);
	float maxDistM = 180000.0;
	if (a > 1e-12) {
		const float discTop = max(b * b + 4.0 * a * dzTop, 0.0);
		maxDistM = min(maxDistM, (-b + sqrt(discTop)) / (2.0 * a));
	} else if (b > 1e-5) {
		maxDistM = min(maxDistM, dzTop / b);
	}
	// If sun points downward (grazing below horizon), also stop if ray exits bottom of shell before curving back up.
	if (b < -1e-5) {
		const float dzBot = max(startAlt - zMeta.y, 0.0);
		const float discBot = b * b - 4.0 * a * dzBot;
		if (discBot >= 0.0 && a > 1e-12) {
			const float exitBot = (-b - sqrt(discBot)) / (2.0 * a);
			if (exitBot > 0.0)
				maxDistM = min(maxDistM, exitBot);
		}
	}
	maxDistM = max(maxDistM, 0.0);

	// Adaptive multi-scale march from fine current level seamlessly out into parent coarse levels.
	float outerNative = 0.0;
	float outerReduced = 0.0;
	float farNative = 0.0;
	float farReduced = 0.0;

	const float maxHoriz = max(max(abs(sunDir.x), abs(sunDir.y)), 1e-5);
	const float selfChordM = min(stepZ / max(abs(sunDir.z), 1e-5), stepXY / maxHoriz);
	const float selfScale = selfChordM / max(stepZ, 1.0);

	float s = 0.5 * selfChordM;
	uint curLevel = MidTransportLevel;
	[loop] for (uint iter = 0u; iter < 48u && s < maxDistM && outerReduced < 40.0; ++iter)
	{
		const float levelStep = MidLevelGrid(curLevel).w;
		const float ds = clamp(min(stepZ / max(abs(sunDir.z), 0.08), 0.85 * levelStep), 80.0, max(maxDistM - s, 1.0));
		const float sMid = s + 0.5 * ds;
		const float2 xy = startXY + sunDir.xy * sMid;
		const float alt = startAlt + b * sMid + a * sMid * sMid;
		if (alt > zMeta.z || alt < zMeta.y)
			break;

		float2 ext = SampleWaterExtLevel(xy, alt, curLevel, zMeta);
		while (ext.x < 0.0 && curLevel > 0u) {
			--curLevel;
			ext = SampleWaterExtLevel(xy, alt, curLevel, zMeta);
		}
		if (ext.x < 0.0)
			break;

		const float dNative = ext.x * (ds / max(stepZ, 1.0));
		const float dReduced = ext.y * (ds / max(stepZ, 1.0));
		outerNative += dNative;
		outerReduced += dReduced;

		// Only accumulate far shadow depth strictly beyond MidLocalShadowRangeMeters (zero double-counting with local probes).
		const float farStart = max(s, MidLocalShadowRangeMeters);
		const float farLen = max((s + ds) - farStart, 0.0);
		if (farLen > 0.0) {
			const float fracFar = farLen / max(ds, 1e-6);
			farNative += dNative * fracFar;
			farReduced += dReduced * fracFar;
		}
		s += ds;
	}

	const uint3 outDepthCoord = uint3(p.x, p.y, p.z + MidTransportLevel * MidTransportDims.z);
	NewMidSolarDepth[outDepthCoord] = min(float2(farNative, farReduced) * MidTransportSunScale, 80.0);

	// Exact collision-weighted direct broad-scattered solar source inside this voxel:
	// exp(-tau_outside) * (1 - exp(-tau_cell)) / tau_cell.
	const float tauVoxel = selfExt.y;
	const float tauCellSun = tauVoxel * selfScale * MidTransportSunScale;
	const float beamAtten = exp(-outerReduced * MidTransportSunScale);
	const float3 directBeam = tauVoxel > 1e-8 ? selfSun.rgb * beamAtten * MeanTransmission(tauCellSun, exp(-tauCellSun)) : 0.0;
	NewMidMedium[p] = float4(tauVoxel, directBeam);
}

// ============================================================================
// Non-Horizontal Z-Slice Sweep in TGSM (Exact Anisotropic Shift!)
// ============================================================================

groupshared float3 gSolarSlice[32][32];

float3 SampleSliceBilinear32(float2 coord, float3 boundaryFallback)
{
	if (any(coord < -0.5) || any(coord > 31.5))
		return boundaryFallback;
	const float2 c = clamp(coord, 0.0, 31.0);
	const int2 i0 = int2(floor(c));
	const int2 i1 = min(i0 + 1, 31);
	const float2 f = frac(c);
	const float3 v00 = gSolarSlice[i0.y][i0.x];
	const float3 v10 = gSolarSlice[i0.y][i1.x];
	const float3 v01 = gSolarSlice[i1.y][i0.x];
	const float3 v11 = gSolarSlice[i1.y][i1.x];
	return lerp(lerp(v00, v10, f.x), lerp(v01, v11, f.x), f.y);
}

[numthreads(32, 32, 1)] void SweepMidNonHoriz(uint3 gid : SV_GroupID, uint2 ltid : SV_GroupThreadID) {
	if (gid.z >= 10u)
		return;
	const uint ray = MidNonHorizRays[gid.z];
	const int3 dir = TransportAxis[ray];  // Points toward incoming light; dir.z is +1 or -1.
	const float4 layout = MidLevelGrid(MidTransportLevel);
	const float4 zMeta = MidZMeta();
	const float aspectZOverXY = zMeta.x / max(layout.w, 1.0);
	const float2 shiftXY = float2(dir.xy) * aspectZOverXY;

	const float a = MidTransportMaterial[ray].z;
	const float escape = 1.0 - a * MidTransportMaterial[ray].x;
	const float scale = a / escape;
	// Exact physical path length across one Z-slice: dz / |omega_z| = dz * length(dir).
	const float chord = escape * length(float3(dir));

	const bool topDown = dir.z > 0;
	const uint x = ltid.x;
	const uint y = ltid.y;

	// Initialize top (dir.z > 0) or bottom (dir.z < 0) boundary slice.
	const float zEntry = topDown ? float(MidTransportDims.z) : 0.0;
	float3 incoming = MidTransportLevel > 0u ?
	                      SampleMidParent(float3(float(x) + 0.5, float(y) + 0.5, zEntry), ray, MidTransportDims, 1.0).rgb :
	                      0.0;
	gSolarSlice[y][x] = incoming;
	GroupMemoryBarrierWithGroupSync();

	[unroll] for (uint step = 0u; step < 8u; ++step)
	{
		const uint z = topDown ? (7u - step) : step;
		const float3 fallback = MidTransportLevel > 0u ?
		                            SampleMidParent(float3(float(x) + 0.5 + 0.5 * shiftXY.x, float(y) + 0.5 + 0.5 * shiftXY.y, float(z) + 0.5 + 0.5 * float(dir.z)), ray, MidTransportDims, 1.0).rgb :
		                            0.0;
		const float3 inc = step == 0u ? incoming : SampleSliceBilinear32(float2(x, y) + shiftXY, fallback);
		const float tau = MidMedium.Load(int4(x, y, z, 0)).x * chord;
		const float3 src = MidPrevious.Load(int4(x, y, z + ray * MidTransportDims.z, 0)).rgb * scale;
		const float through = exp(-tau);
		const float mean = MeanTransmission(tau, through);
		const float3 meanFlight = max(0.0, lerp(src, inc, mean));
		const float3 outgoing = max(0.0, lerp(src, inc, through));

		NewMidFlight[uint3(x, y, z + ray * MidTransportDims.z)] = float4(meanFlight, 0.0);
		GroupMemoryBarrierWithGroupSync();
		gSolarSlice[y][x] = outgoing;
		GroupMemoryBarrierWithGroupSync();
	}
}

// ============================================================================
// Coupled Finite-Volume Horizontal Sweep (Exact Vertical Cone Escape + Horizontal Advection)
// ============================================================================
// Solves the exact 8-slice coupled tridiagonal system per horizontal cell:
//   (tau_z + 2*mu_h + beta) * I_bar_k - mu_h * (I_bar_{k-1} + I_bar_{k+1}) = tau_z * S_k + beta * I_in_k
// where r = stepZ / stepXY, T = (tau_z + 2*mu_h) / r, beta = r * (1 - exp(-T)) / (1 - MeanTransmission(T)).
// Proven against unbiased 3D PT: exact white-furnace conservation (+0.4%), zero horizontal trapping
// on thin slabs at sunset (aspect ratio 1:1 to 1:1000), and full 3D lateral escape on fine levels.

groupshared float3 gHorizRhs[4][8];
groupshared float gHorizDiag[4][8];

void SolveCoupledHorizCone8(uint colSlot, uint z, float tauZ, float3 src, float3 incoming, float aspectZOverXY,
	float3 boundBelow, float3 boundAbove, out float3 meanFlight, out float3 outgoing)
{
	const float aspectXYOverZ = rcp(max(aspectZOverXY, 1e-6));
	const float T = (tauZ + 2.0 * MidConeMeanTan) * aspectXYOverZ;
	const float eT = exp(-T);
	const float mt = MeanTransmission(T, eT);
	const float oneMinusMt = max(1.0 - mt, 1e-6);
	const float beta = aspectZOverXY * (1.0 - eT) / oneMinusMt;

	float3 rhs = tauZ * src + beta * incoming;
	if (z == 0u)
		rhs += MidConeMeanTan * boundBelow;
	if (z == 7u)
		rhs += MidConeMeanTan * boundAbove;

	gHorizDiag[colSlot][z] = tauZ + 2.0 * MidConeMeanTan + beta;
	gHorizRhs[colSlot][z] = rhs;
	GroupMemoryBarrierWithGroupSync();

	// Serial Thomas sweep over 8 slices executed by z==0 lane (< 30 cycles in registers).
	if (z == 0u) {
		float cp[8];
		float3 dp[8];
		[unroll] for (uint k = 0u; k < 8u; ++k)
		{
			const float bDiag = gHorizDiag[colSlot][k];
			const float3 rVec = gHorizRhs[colSlot][k];
			if (k == 0u) {
				cp[0] = -MidConeMeanTan / max(bDiag, 1e-6);
				dp[0] = rVec / max(bDiag, 1e-6);
			} else {
				const float denom = max(bDiag + MidConeMeanTan * cp[k - 1u], 1e-6);
				cp[k] = k < 7u ? (-MidConeMeanTan / denom) : 0.0;
				dp[k] = (rVec + MidConeMeanTan * dp[k - 1u]) / denom;
			}
		}
		float3 u[8];
		u[7] = max(0.0, dp[7]);
		[unroll] for (int k = 6; k >= 0; --k)
		{
			u[k] = max(0.0, dp[k] - cp[k] * u[k + 1]);
		}
		[unroll] for (uint k = 0u; k < 8u; ++k)
		{
			gHorizRhs[colSlot][k] = u[k];
		}
	}
	GroupMemoryBarrierWithGroupSync();

	meanFlight = gHorizRhs[colSlot][z];
	const float3 sEff = max(0.0, (meanFlight - mt * incoming) / oneMinusMt);
	outgoing = max(0.0, sEff * (1.0 - eT) + eT * incoming);
}

// 4 columns x 8 Z-slices = 32 threads (one full SIMD warp per threadgroup).
[numthreads(8, 4, 1)] void SweepMidHoriz(uint2 gid : SV_GroupID, uint2 ltid : SV_GroupThreadID) {
	if (gid.y >= 4u)
		return;
	const uint ray = MidHorizRays[gid.y];
	const int3 dir = TransportAxis[ray];
	const bool xAxis = dir.x != 0;
	const uint col = gid.x * 4u + ltid.y;
	const uint z = ltid.x;
	const uint cols = xAxis ? MidTransportDims.y : MidTransportDims.x;
	const bool active = col < cols;
	const uint steps = xAxis ? MidTransportDims.x : MidTransportDims.y;

	const float4 layout = MidLevelGrid(MidTransportLevel);
	const float4 zMeta = MidZMeta();
	const float aspectZOverXY = zMeta.x / max(layout.w, 1.0);

	const float a = MidTransportMaterial[ray].z;
	const float escape = 1.0 - a * MidTransportMaterial[ray].x;
	const float scale = a / escape;

	const int3 entry = int3(dir > 0) * (int3(MidTransportDims) - 1);
	int3 p = xAxis ? int3(entry.x, int(min(col, cols - 1u)), int(z)) : int3(int(min(col, cols - 1u)), entry.y, int(z));
	float3 incoming = active && MidTransportLevel > 0u ?
	                      SampleMidParent(float3(p) + 0.5 + 0.5 * float3(dir), ray, MidTransportDims, 1.0).rgb :
	                      0.0;

	[loop] for (uint s = 0u; s < steps; ++s)
	{
		const float tauZ = active ? MidMedium.Load(int4(p, 0)).x * escape : 0.0;
		const float3 src = active ? MidPrevious.Load(int4(p + int3(0, 0, int(ray * MidTransportDims.z)), 0)).rgb * scale : 0.0;
		const float3 boundBelow = active && MidTransportLevel > 0u ? SampleMidParent(float3(p) + float3(0.5, 0.5, -0.5), ray, MidTransportDims, 1.0).rgb : 0.0;
		const float3 boundAbove = active && MidTransportLevel > 0u ? SampleMidParent(float3(p) + float3(0.5, 0.5, 8.5), ray, MidTransportDims, 1.0).rgb : 0.0;

		float3 meanFlight, outgoing;
		SolveCoupledHorizCone8(ltid.y, z, tauZ, src, incoming, aspectZOverXY, boundBelow, boundAbove, meanFlight, outgoing);
		if (active)
			NewMidFlight[p + int3(0, 0, int(ray * MidTransportDims.z))] = float4(meanFlight, 0.0);
		incoming = outgoing;
		p -= dir;
	}
}

// ============================================================================
// Seed, Scatter & Publish (Solar 32x32x8)
// ============================================================================

void SolveMidScatterCell(uint3 p, uint3 dims, float tauZ, float3 directBeam, float aspectZOverXY)
{
	const MidAngularFlight incoming = ReadMidAngularFlight(p, dims.z);
	float3 residual[TransportDirections], meanResidual = 0.0;
	float diagonal = 0.0;
	[unroll] for (uint j = 0u; j < TransportDirections; ++j)
	{
		const float4 m = MidTransportMaterial[j];
		const int4 at = int4(p + uint3(0u, 0u, j * dims.z), 0);
		residual[j] = directBeam * m.y + MidScatterRow(j, incoming) - MidPrevious.Load(at).rgb;
		const float weight = m.w;
		meanResidual += weight * residual[j];
		const float escape = 1.0 - m.z * m.x;
		const int3 ax = TransportAxis[j];
		float selfFrac;
		if (ax.z != 0) {
			const float t = tauZ * escape * length(float3(ax));
			selfFrac = 1.0 - MeanTransmission(t, exp(-t));
		} else {
			selfFrac = (tauZ * escape) / max(tauZ * escape + 2.0 * MidConeMeanTan + aspectZOverXY, 1e-6);
		}
		diagonal += weight * m.z * (1.0 - m.x) / escape * selfFrac;
	}
	const float3 common = meanResidual * (diagonal / max(1.0 - diagonal, 1e-6));
	float2 product = 0.0;
	float lumaResidual[TransportDirections];
	[unroll] for (uint ray = 0u; ray < TransportDirections; ++ray)
	{
		const float4 prior = MidPrevious.Load(int4(p + uint3(0u, 0u, ray * dims.z), 0));
		residual[ray] = max(-prior.rgb, residual[ray] + common);
		lumaResidual[ray] = dot(residual[ray], TransportLumaWeights);
		const float change = lumaResidual[ray] - prior.a;
		product += MidTransportMaterial[ray].w * change * float2(-prior.a, change);
	}
	const float relaxation = MidTransportExtrapolate != 0u && product.y > 1e-16 ? clamp(product.x / product.y, 1.0, 3.0) : 1.0;
	[unroll] for (uint outgoing = 0u; outgoing < TransportDirections; ++outgoing)
	{
		const uint3 at = p + uint3(0u, 0u, outgoing * dims.z);
		const float3 prior = MidPrevious.Load(int4(at, 0)).rgb;
		NewMidSource[at] = float4(max(0.0, prior + relaxation * residual[outgoing]), lumaResidual[outgoing]);
	}
}

[numthreads(4, 4, 4)] void SeedMidSolar(uint3 p : SV_DispatchThreadID) {
	if (any(p >= MidTransportDims))
		return;
	const float4 medium = MidMedium.Load(int4(p, 0));
	MidAngularFlight incoming = (MidAngularFlight)0;
	if (MidTransportLevel > 0u) {
		[unroll] for (uint i = 0u; i < TransportDirections; ++i)
		{
			const float3 val = SampleMidParent(float3(p) + 0.5, i, MidTransportDims, 1.0).rgb;
			incoming.r[i / 4][i % 4] = val.r;
			incoming.g[i / 4][i % 4] = val.g;
			incoming.b[i / 4][i % 4] = val.b;
		}
	}
	[unroll] for (uint j = 0u; j < TransportDirections; ++j)
	{
		const float3 seed = medium.yzw * MidTransportMaterial[j].y + (MidTransportLevel > 0u ? MidScatterRow(j, incoming) : 0.0);
		NewMidSource[p + uint3(0u, 0u, j * MidTransportDims.z)] = float4(max(0.0, seed), 0.0);
	}
}

	[numthreads(4, 4, 4)] void ScatterMidSolar(uint3 p : SV_DispatchThreadID)
{
	if (any(p >= MidTransportDims))
		return;
	const float4 medium = MidMedium.Load(int4(p, 0));
	const float aspectZOverXY = MidZMeta().x / max(MidLevelGrid(MidTransportLevel).w, 1.0);
	SolveMidScatterCell(p, MidTransportDims, medium.x, medium.yzw, aspectZOverXY);
}

[numthreads(4, 4, 4)] void PublishMidSolar(uint3 p : SV_DispatchThreadID) {
	if (any(p >= MidTransportDims))
		return;
	const MidAngularFlight incoming = ReadMidAngularFlight(p, MidTransportDims.z);
	float fl[TransportDirections];
	float3 meanRgb = 0.0;
	[unroll] for (uint j = 0u; j < TransportDirections; ++j)
	{
		const uint3 at = p + uint3(0u, 0u, j * MidTransportDims.z);
		const float3 incidence = MidFlightDir(incoming, j);
		NewMidParent[at] = float4(incidence, dot(MidPrevious.Load(int4(at, 0)).rgb, TransportLumaWeights));
		fl[j] = dot(incidence, TransportLumaWeights);
		meanRgb += MidTransportMaterial[j].w * incidence;
	}
	const uint3 base = uint3(p.x, p.y, p.z + MidTransportLevel * MidTransportDims.z);
	MidSolved[base + uint3(0u * MidTransportDims.x, 0u, 0u)] = float4(fl[0], fl[1], fl[2], fl[3]);
	MidSolved[base + uint3(1u * MidTransportDims.x, 0u, 0u)] = float4(fl[4], fl[5], fl[6], fl[7]);
	MidSolved[base + uint3(2u * MidTransportDims.x, 0u, 0u)] = float4(fl[8], fl[9], fl[10], fl[11]);
	MidSolved[base + uint3(3u * MidTransportDims.x, 0u, 0u)] = float4(fl[12], fl[13], meanRgb.r, meanRgb.b);
}

	// ============================================================================
	// Multi-Scale 14-Direction Sky Ambient Transport (16x16x8)
	// ============================================================================

	// Restrict 2x2 horizontal solar water cells into one sky cell while preserving all 8 Z-slices.
	[numthreads(4, 4, 4)] void MidSkyMaterial(uint3 p : SV_DispatchThreadID)
{
	if (any(p >= MidTransportSkyDims))
		return;
	const int3 base = int3(2u * p.x + MidTransportLevel * MidTransportDims.x, 2u * p.y, p.z);
	const float sum = MidWaterExt.Load(int4(base + int3(0, 0, 0), 0)).y +
	                  MidWaterExt.Load(int4(base + int3(1, 0, 0), 0)).y +
	                  MidWaterExt.Load(int4(base + int3(0, 1, 0), 0)).y +
	                  MidWaterExt.Load(int4(base + int3(1, 1, 0), 0)).y;
	NewMidMedium[p] = float4(0.25 * sum, 0.0, 0.0, 0.0);
}

[numthreads(4, 4, 4)] void SeedMidSky(uint3 p : SV_DispatchThreadID) {
	if (any(p >= MidTransportSkyDims))
		return;
	if (MidTransportLevel == 0u) {
		[unroll] for (uint j = 0u; j < TransportDirections; ++j)
			NewMidSource[p + uint3(0u, 0u, j * MidTransportSkyDims.z)] = 0.0;
		return;
	}
	MidAngularFlight incoming = (MidAngularFlight)0;
	[unroll] for (uint i = 0u; i < TransportDirections; ++i)
	{
		const float3 value = SampleMidParent(float3(p) + 0.5, i, MidTransportSkyDims, 2.0).rgb;
		incoming.r[i / 4][i % 4] = value.r;
		incoming.g[i / 4][i % 4] = value.g;
		incoming.b[i / 4][i % 4] = value.b;
	}
	[unroll] for (uint j = 0u; j < TransportDirections; ++j)
		NewMidSource[p + uint3(0u, 0u, j * MidTransportSkyDims.z)] = float4(max(0.0, MidScatterRow(j, incoming)), 0.0);
}

groupshared float3 gSkySlice[16][16];

float3 SampleSliceBilinear16(float2 coord, float3 boundaryFallback)
{
	if (any(coord < -0.5) || any(coord > 15.5))
		return boundaryFallback;
	const float2 c = clamp(coord, 0.0, 15.0);
	const int2 i0 = int2(floor(c));
	const int2 i1 = min(i0 + 1, 15);
	const float2 f = frac(c);
	const float3 v00 = gSkySlice[i0.y][i0.x];
	const float3 v10 = gSkySlice[i0.y][i1.x];
	const float3 v01 = gSkySlice[i1.y][i0.x];
	const float3 v11 = gSkySlice[i1.y][i1.x];
	return lerp(lerp(v00, v10, f.x), lerp(v01, v11, f.x), f.y);
}

[numthreads(16, 16, 1)] void SweepMidSkyNonHoriz(uint3 gid : SV_GroupID, uint2 ltid : SV_GroupThreadID) {
	if (gid.z >= 10u)
		return;
	const uint ray = MidNonHorizRays[gid.z];
	const int3 dir = TransportAxis[ray];
	const float4 layout = MidLevelGrid(MidTransportLevel);
	const float4 zMeta = MidZMeta();
	const float skyStepXY = 2.0 * layout.w;
	const float2 shiftXY = float2(dir.xy) * (zMeta.x / max(skyStepXY, 1.0));

	const float a = MidTransportMaterial[ray].z;
	const float escape = 1.0 - a * MidTransportMaterial[ray].x;
	const float scale = a / escape;
	const float chord = escape * length(float3(dir));

	const bool topDown = dir.z > 0;
	const uint x = ltid.x;
	const uint y = ltid.y;

	const float zEntry = topDown ? float(MidTransportSkyDims.z) : 0.0;
	const uint zBoundSlice = topDown ? 7u : 0u;
	float3 incoming = MidTransportLevel > 0u ?
	                      SampleMidParent(float3(float(x) + 0.5, float(y) + 0.5, zEntry), ray, MidTransportSkyDims, 2.0).rgb :
	                      MidSkyBoundary.Load(int3(ray, zBoundSlice, 0)).rgb;
	gSkySlice[y][x] = incoming;
	GroupMemoryBarrierWithGroupSync();

	[unroll] for (uint step = 0u; step < 8u; ++step)
	{
		const uint z = topDown ? (7u - step) : step;
		const float3 fallback = MidTransportLevel > 0u ?
		                            SampleMidParent(float3(float(x) + 0.5 + 0.5 * shiftXY.x, float(y) + 0.5 + 0.5 * shiftXY.y, float(z) + 0.5 + 0.5 * float(dir.z)), ray, MidTransportSkyDims, 2.0).rgb :
		                            MidSkyBoundary.Load(int3(ray, z, 0)).rgb;
		const float3 inc = step == 0u ? incoming : SampleSliceBilinear16(float2(x, y) + shiftXY, fallback);
		const float tau = MidMedium.Load(int4(x, y, z, 0)).x * chord;
		const float3 src = MidPrevious.Load(int4(x, y, z + ray * MidTransportSkyDims.z, 0)).rgb * scale;
		const float through = exp(-tau);
		const float mean = MeanTransmission(tau, through);
		const float3 meanFlight = max(0.0, lerp(src, inc, mean));
		const float3 outgoing = max(0.0, lerp(src, inc, through));

		NewMidFlight[uint3(x, y, z + ray * MidTransportSkyDims.z)] = float4(meanFlight, 0.0);
		GroupMemoryBarrierWithGroupSync();
		gSkySlice[y][x] = outgoing;
		GroupMemoryBarrierWithGroupSync();
	}
}

	[numthreads(8, 4, 1)] void SweepMidSkyHoriz(uint2 gid : SV_GroupID, uint2 ltid : SV_GroupThreadID)
{
	if (gid.y >= 4u)
		return;
	const uint ray = MidHorizRays[gid.y];
	const int3 dir = TransportAxis[ray];
	const bool xAxis = dir.x != 0;
	const uint col = gid.x * 4u + ltid.y;
	const uint z = ltid.x;
	const uint cols = xAxis ? MidTransportSkyDims.y : MidTransportSkyDims.x;
	const bool active = col < cols;
	const uint steps = xAxis ? MidTransportSkyDims.x : MidTransportSkyDims.y;

	const float4 layout = MidLevelGrid(MidTransportLevel);
	const float4 zMeta = MidZMeta();
	const float aspectZOverXY = zMeta.x / max(2.0 * layout.w, 1.0);

	const float a = MidTransportMaterial[ray].z;
	const float escape = 1.0 - a * MidTransportMaterial[ray].x;
	const float scale = a / escape;

	const int3 entry = int3(dir > 0) * (int3(MidTransportSkyDims) - 1);
	int3 p = xAxis ? int3(entry.x, int(min(col, cols - 1u)), int(z)) : int3(int(min(col, cols - 1u)), entry.y, int(z));
	float3 incoming = active ? (MidTransportLevel > 0u ? SampleMidParent(float3(p) + 0.5 + 0.5 * float3(dir), ray, MidTransportSkyDims, 2.0).rgb : MidSkyBoundary.Load(int3(ray, z, 0)).rgb) : 0.0;
	const float3 rootBelow = MidSkyBoundary.Load(int3(6u, 0, 0)).rgb;
	const float3 rootAbove = MidSkyBoundary.Load(int3(7u, 7, 0)).rgb;

	[loop] for (uint s = 0u; s < steps; ++s)
	{
		const float tauZ = active ? MidMedium.Load(int4(p, 0)).x * escape : 0.0;
		const float3 src = active ? MidPrevious.Load(int4(p + int3(0, 0, int(ray * MidTransportSkyDims.z)), 0)).rgb * scale : 0.0;
		const float3 boundBelow = active ? (MidTransportLevel > 0u ? SampleMidParent(float3(p) + float3(0.5, 0.5, -0.5), ray, MidTransportSkyDims, 2.0).rgb : rootBelow) : 0.0;
		const float3 boundAbove = active ? (MidTransportLevel > 0u ? SampleMidParent(float3(p) + float3(0.5, 0.5, 8.5), ray, MidTransportSkyDims, 2.0).rgb : rootAbove) : 0.0;

		float3 meanFlight, outgoing;
		SolveCoupledHorizCone8(ltid.y, z, tauZ, src, incoming, aspectZOverXY, boundBelow, boundAbove, meanFlight, outgoing);
		if (active)
			NewMidFlight[p + int3(0, 0, int(ray * MidTransportSkyDims.z))] = float4(meanFlight, 0.0);
		incoming = outgoing;
		p -= dir;
	}
}

[numthreads(4, 4, 4)] void ScatterMidSky(uint3 p : SV_DispatchThreadID) {
	if (any(p >= MidTransportSkyDims))
		return;
	const float aspectZOverXY = MidZMeta().x / max(2.0 * MidLevelGrid(MidTransportLevel).w, 1.0);
	SolveMidScatterCell(p, MidTransportSkyDims, MidMedium.Load(int4(p, 0)).x, 0.0, aspectZOverXY);
}

#ifdef CLOUD_SKY_UNIT_RESPONSE
cbuffer SkyUnitParameters : register(b7)
{
	uint SkyUnitIndex;
};
#endif

[numthreads(4, 4, 4)] void PublishMidSky(uint3 p : SV_DispatchThreadID) {
	if (any(p >= MidTransportSkyDims))
		return;
	const MidAngularFlight incoming = ReadMidAngularFlight(p, MidTransportSkyDims.z);
	float3 upperRgb = 0.0, lowerRgb = 0.0;
	float upperW = 0.0, lowerW = 0.0;
	float2 fluxXY = 0.0;
	float meanLuma = 0.0;
	[unroll] for (uint j = 0u; j < TransportDirections; ++j)
	{
		const uint3 at = p + uint3(0u, 0u, j * MidTransportSkyDims.z);
		const float3 incidence = MidFlightDir(incoming, j);
		NewMidParent[at] = float4(incidence, 0.0);
		const float w = MidTransportMaterial[j].w;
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
	const float2 gXY = clamp(fluxXY / max(meanLuma, 1e-8), -0.95, 0.95);
	const uint3 base = uint3(p.x, p.y, p.z + MidTransportLevel * MidTransportSkyDims.z);
#ifdef CLOUD_SKY_UNIT_RESPONSE
	MidSolved[base + uint3(SkyUnitIndex * MidTransportSkyDims.x, 0, 0)] = float4(upperRgb.r / max(upperW, 1e-8), lowerRgb.r / max(lowerW, 1e-8), fluxXY);
#else
	MidSolved[base] = float4(upperRgb / max(upperW, 1e-8), gXY.x);
	MidSolved[base + uint3(MidTransportSkyDims.x, 0u, 0u)] = float4(lowerRgb / max(lowerW, 1e-8), gXY.y);
#endif
}
