#ifndef PHYSICAL_SKY_CLOUD_AMBIENT_HLSLI
#define PHYSICAL_SKY_CLOUD_AMBIENT_HLSLI

// -----------------------------------------------------------------------------
// Cloud ambient sampling and forward-scatter correction
// -----------------------------------------------------------------------------

namespace CloudAmbientLight
{
	float3 SkySource(float3 pos)
	{
		const float3 sky = SampleCloudAmbientRadiance();
		return lerp(length(sky).xxx, sky, 0.7) * saturate(2.0 * WeatherAmbientSample(pos).a);
	}

	float3 BoundaryRadiance(float3 position, float3 direction, float lobeWidth)
	{
		const float3 uvw = WeatherAmbientBoundaryUVW(position);
		const float4 elevation = WeatherAmbientElevation(abs(direction.z));
		const float3 lower = elevation.z * WeatherAmbientBoundaryBand(uvw, 6u) + elevation.w * WeatherAmbientBoundaryBand(uvw, 7u);
		const float azimuth = 4.0 * frac(atan2(direction.y, direction.x) * (0.5 * RCP_PI));
		const uint sector = uint(azimuth) & 3u;
		const float horizon = exp(-abs(direction.z) / 0.07);
		float3 top = elevation.x * WeatherAmbientBoundaryBand(uvw, 4u) + elevation.y * WeatherAmbientBoundaryBand(uvw, 5u);
		top += horizon * lerp(WeatherAmbientBoundaryBand(uvw, sector),
							 WeatherAmbientBoundaryBand(uvw, (sector + 1u) & 3u), frac(azimuth));
		// The narrow HG lobe has a Cauchy marginal in the small-angle limit.
		const float upperWeight = 0.5 + RCP_PI * atan(direction.z / lobeWidth);
		return lerp(lower, top, upperWeight);
	}

	float3 ForwardWeatherCorrection(float3 diffuse, float3 position, float3 direction, float transmission, float foreground, float angularFootprint, VolumetricCloudData info)
	{
		// Assign the extra transmission of the delta-reduced medium to paths
		// with at least one forward scatter and no wide-angle scatter.
		if (transmission <= 0.0 || transmission >= 1.0)
			return 0.0;
		const float forwardFraction = info.msAlbedo * (1.0 - info.lowCloudPhase.w);
		const float viewDepth = -log(transmission);
		const float forward = max(0.0, exp(-(1.0 - forwardFraction) * viewDepth) - transmission);
		const float g = info.lowCloudPhase.x;
		// At small optical depth the mean number of forward scatters,
		// conditioned on a scatter, is 1 + 0.5 times the forward depth.
		const float lobeWidth = (1.0 - g) * rsqrt(max(0.1, g)) * (1.0 + 0.5 * forwardFraction * viewDepth);
		const float footprint = max(1e-5, max(lobeWidth, 0.5 * angularFootprint));
		const float3 incident = BoundaryRadiance(position, direction, footprint) * (foreground * info.ambientStrength * info.cloudLightingScale);
		return forward * (incident - diffuse / (1.0 - transmission));
	}
}

// -----------------------------------------------------------------------------
// Clear-sky ambient SH and weather sky palette
// -----------------------------------------------------------------------------

RWTexture2D<float4> RWCloudAmbientPartial : register(u1);
Texture2D<float4> TexCloudAmbientPartial : register(t90);

// The last two entries carry lower-boundary transmittance separately from
// atmospheric radiance so they can use the reduced ground reflection.
static const uint CloudAmbientPartialCount = 8 + WeatherAmbientBands + 2;
groupshared float4 gCloudAmbientPartial[CloudAmbientPartialCount][32];

float3 CloudAmbientAtmosphereSource(uint lightIndex, float3 position, float3 direction, float3 lightDirection, float3 color, float3 rayleigh, float3 mie)
{
	if (!any(color > 0.0) || dot(lightDirection, lightDirection) < 0.5)
		return 0.0;
	const float cosine = dot(direction, lightDirection);
	const float3 direct = SampleAtmosphereLightTr(TexTransmittance, TransmittanceSampler, position, lightDirection, SharedData::physSkyData.diskAngularRadius[lightIndex]) *
	                      (rayleigh * DiskRayleigh(cosine, lightIndex) + mie * SampleDiskPhase(cosine, lightIndex).z);
	const float radius = length(position);
	const float3 multiple = TexCloudAtmosphereMs.SampleLevel(TransmittanceSampler, MsLutUv(radius, dot(position / radius, lightDirection)), 0).rgb;
	return color * (direct + (rayleigh + mie) * multiple);
}

float3 CloudAmbientAtmosphere(float radius, float boundaryRadius, float3 direction, uint steps, out float3 transmission, out float boundaryDistance)
{
	const SharedData::PhysSkyData sky = SharedData::physSkyData;
	const float projected = radius * direction.z;
	const float difference = (sky.rAtmosphere - radius) * (sky.rAtmosphere + radius);
	const float atmosphereRoot = sqrt(max(projected * projected + difference, 0.0));
	float distance = projected >= 0.0 ? difference / max(atmosphereRoot + projected, 1e-6) : atmosphereRoot - projected;
	const float groundOffset = (radius - boundaryRadius) * (radius + boundaryRadius);
	const float groundDiscriminant = projected * projected - groundOffset;
	boundaryDistance = projected < 0.0 && groundDiscriminant >= 0.0 ?
	                       groundOffset / max(-projected + sqrt(max(groundDiscriminant, 0.0)), 1e-6) :
	                       -1.0;
	if (boundaryDistance >= 0.0)
		distance = boundaryDistance;
	transmission = 1.0;
	if (distance <= 0.0)
		return 0.0;
	float3 radiance = 0.0;
	float start = 0.0;
	[loop] for (uint i = 0u; i < steps; ++i)
	{
		const float fraction = float(i + 1u) / float(steps);
		const float end = distance * fraction * fraction;
		const float segmentLength = end - start;
		const float3 position = float3(0, 0, radius) + direction * (0.5 * (start + end));
		float r, m, o;
		SampleAtmosphere(max(length(position) - sky.rPlanet, 0.0), r, m, o);
		const float3 rayleigh = r * sky.rayleighScatter;
		const float3 mie = m * sky.aerosolScatter;
		const float3 extinction = rayleigh + mie + m * sky.aerosolAbsorption + o * sky.ozoneAbsorption;
		const float3 stepTransmission = exp(-extinction * segmentLength);
		const float3 opticalDepth = extinction * segmentLength;
		const float3 factor = lerp((1.0 - stepTransmission) / max(extinction, 1e-20),
			segmentLength * (1.0 - 0.5 * opticalDepth), float3(opticalDepth < 1e-3));
		float3 source = CloudAmbientAtmosphereSource(0u, position, direction, sky.sunDir, sky.sunlightColor, rayleigh, mie);
		source += CloudAmbientAtmosphereSource(1u, position, direction, sky.masserDir, sky.masserColor, rayleigh, mie);
		source += CloudAmbientAtmosphereSource(2u, position, direction, sky.secundaDir, sky.secundaColor, rayleigh, mie);
		radiance += transmission * source * factor;
		transmission *= stepTransmission;
		start = end;
	}
	return radiance;
}

float3 CloudAmbientSky(float3 direction, float altitude)
{
	float3 transmission;
	float boundaryDistance;
	return CloudAmbientAtmosphere(SharedData::physSkyData.rPlanet + max(altitude, GAME_UNITS_PER_METER),
		SharedData::physSkyData.rPlanet, direction, 16u, transmission, boundaryDistance);
}

// Keep the same 256 directions, distributed over eight independent groups.
// Ground reflection is linear in the transport integral, so its average can
// be applied after reduction rather than serializing every direction on it.
[numthreads(32, 1, 1)] void buildCloudAmbientSH(uint lane : SV_GroupIndex, uint3 group : SV_GroupID) {
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	const bool weather = group.z != 0u;
	const float altitude = weather ? WeatherAmbientHeight(float(group.z - 1u) / (WeatherAmbientSkyHeights - 1u), info, true) : info.highestCloudAltitude;
	const uint directionIndex = group.x * 32u + lane;
	const uint2 tid = uint2(directionIndex % 16u, directionIndex / 16u);
	uint reflectionWidth, reflectionHeight;
	TexCloudGroundReflection.GetDimensions(reflectionWidth, reflectionHeight);
	const float2 faceSize = max(float2(reflectionWidth, reflectionHeight), 1.0);
	const float2 faceTexel = floor((float2(tid) + 0.5) * faceSize / 16.0);
	const float2 faceUv = 2.0 * (faceTexel + 0.5) / faceSize - 1.0;
	const float3 reflectionDirection = float3(-faceUv.x, -faceUv.y, -1.0);
	const float inverseLength = rsqrt(1.0 + dot(faceUv, faceUv));
	const float solidAngleWeight = inverseLength * inverseLength * inverseLength;
	float3 groundRadiance;
	if (reflectionWidth > 0u && reflectionHeight > 0u)
		groundRadiance = ColorManagement::SceneToLinear(max(TexCloudGroundReflection.SampleLevel(TileableSampler, reflectionDirection, 0).rgb, 0.0));
	else
		groundRadiance = ColorManagement::SceneToLinear(Color::Ambient(max(SharedData::GetAmbient(float3(0, 0, -1)), 0.0)));
	gCloudAmbientPartial[7][lane] = float4(groundRadiance * solidAngleWeight, solidAngleWeight);

	const float2 sampleCoord = (float2(tid) + 0.5) / 16.0;
	const float elevationCoordinate = 1.0 - sampleCoord.y;
	const float3 shSampleDir = SphericalHarmonics::GetUniformSphereSample(sampleCoord.x, 0.5 * (1.0 - elevationCoordinate * elevationCoordinate));
	const float3 rayDir = shSampleDir.xzy;
	const float3 skyColor = CloudAmbientSky(rayDir, altitude);
	const float shFactor = 4.0 * Math::PI * elevationCoordinate / 256.0;
	const sh2 sh = SphericalHarmonics::Evaluate(shSampleDir);
	gCloudAmbientPartial[0][lane] = SphericalHarmonics::Scale(sh, skyColor.r * shFactor);
	gCloudAmbientPartial[1][lane] = SphericalHarmonics::Scale(sh, skyColor.g * shFactor);
	gCloudAmbientPartial[2][lane] = SphericalHarmonics::Scale(sh, skyColor.b * shFactor);
	const float3 groundDirection = rayDir * float3(1.0, 1.0, -1.0);
	const SharedData::PhysSkyData sky = SharedData::physSkyData;
	const float radius = sky.rPlanet + max(weather ? altitude : info.lowestCloudAltitude, GAME_UNITS_PER_METER);
	const float probeRadius = weather ? sky.rPlanet : clamp(sky.zCameraPlanet, sky.rPlanet, radius);
	float3 transmission;
	float boundaryDistance;
	const float3 ground = CloudAmbientAtmosphere(radius, probeRadius, groundDirection, 8u, transmission, boundaryDistance);
	transmission *= boundaryDistance >= 0.0 ? 1.0 : 0.0;
	const float weight = 2.0 * elevationCoordinate / 256.0;
	const float cosine = -2.0 * groundDirection.z;
	gCloudAmbientPartial[3][lane] = float4(ground * weight, 0.0);
	gCloudAmbientPartial[4][lane] = float4(ground * weight * cosine, 0.0);
	gCloudAmbientPartial[5][lane] = float4(transmission * weight, 0.0);
	gCloudAmbientPartial[6][lane] = float4(transmission * weight * cosine, 0.0);

	const float4 horizon = WeatherAmbientHorizon(sampleCoord.x, rayDir.z) * weight;
	const float4 elevation = WeatherAmbientElevation(rayDir.z) * weight;
	[unroll] for (uint i = 0; i < 4; ++i)
		gCloudAmbientPartial[8 + i][lane] = float4(skyColor * horizon[i], 0.0);
	[unroll] for (uint j = 0; j < 2; ++j)
	{
		gCloudAmbientPartial[12 + j][lane] = float4(skyColor * elevation[j], 0.0);
		gCloudAmbientPartial[14 + j][lane] = float4(ground * elevation[2 + j], 0.0);
		gCloudAmbientPartial[16 + j][lane] = float4(transmission * elevation[2 + j], 0.0);
	}
	GroupMemoryBarrierWithGroupSync();
	[unroll] for (uint stride = 16u; stride > 0u; stride >>= 1u)
	{
		if (lane < stride) {
			[unroll] for (uint coefficient = 0u; coefficient < CloudAmbientPartialCount; ++coefficient)
			{
				gCloudAmbientPartial[coefficient][lane] += gCloudAmbientPartial[coefficient][lane + stride];
			}
		}
		GroupMemoryBarrierWithGroupSync();
	}
	if (lane == 0u) {
		[unroll] for (uint coefficient = 0u; coefficient < CloudAmbientPartialCount; ++coefficient)
		{
			RWCloudAmbientPartial[uint2(coefficient, 8u * group.z + group.x)] = gCloudAmbientPartial[coefficient][0];
		}
	}
}

void PublishWeatherAmbientPalette(float3 reflection, uint row)
{
	float3 observed[8], palette[8];
	[unroll] for (uint i = 0; i < WeatherAmbientBands; ++i)
	{
		observed[i] = gCloudAmbientPartial[8 + i][0].rgb;
		palette[i] = 0.0;
	}
	observed[6] += reflection * gCloudAmbientPartial[16][0].rgb;
	observed[7] += reflection * gCloudAmbientPartial[17][0].rgb;

	// Projected Gauss-Seidel on the fixed, small nonnegative fit.
	[loop] for (uint iteration = 0; iteration < 12; ++iteration)
	{
		[unroll] for (uint j = 0; j < WeatherAmbientBands; ++j)
		{
			float3 residual = observed[j];
			[unroll] for (uint k = 0; k < WeatherAmbientBands; ++k)
				residual -= WeatherAmbientGram[j][k] * palette[k];
			palette[j] = max(0.0, palette[j] + residual / WeatherAmbientGram[j][j]);
		}
	}
	float3 referenceUpper = 0.0, referenceLower = observed[6] + observed[7];
	float3 fittedUpper = 0.0, fittedLower = palette[6] * WeatherAmbientBasisMean[6] + palette[7] * WeatherAmbientBasisMean[7];
	[unroll] for (uint band = 0; band < 6; ++band)
	{
		referenceUpper += observed[band];
		fittedUpper += palette[band] * WeatherAmbientBasisMean[band];
	}
	const float3 upperScale = referenceUpper / max(fittedUpper, 1e-20);
	const float3 lowerScale = referenceLower / max(fittedLower, 1e-20);
	[unroll] for (uint slot = 0; slot < WeatherAmbientBands; ++slot)
		RWCloudAmbientSH[uint2(WeatherAmbientPaletteStart + slot, row)] = float4(palette[slot] * (slot < 6 ? upperScale : lowerScale), 0.0);
	RWCloudAmbientSH[uint2(WeatherAmbientFallbackIndex, row)] = float4(0.5 * (referenceUpper + referenceLower), 0.5);
	RWCloudAmbientSH[uint2(3, row)] = float4(referenceUpper, 0.0);
	RWCloudAmbientSH[uint2(4, row)] = float4(referenceLower, 0.0);
}

[numthreads(8, 1, 1)] void reduceCloudAmbientSH(uint lane : SV_GroupIndex, uint3 group : SV_GroupID) {
	[unroll] for (uint coefficient = 0u; coefficient < CloudAmbientPartialCount; ++coefficient)
	{
		gCloudAmbientPartial[coefficient][lane] = TexCloudAmbientPartial[uint2(coefficient, 8u * group.z + lane)];
	}
	GroupMemoryBarrierWithGroupSync();
	[unroll] for (uint stride = 4u; stride > 0u; stride >>= 1u)
	{
		if (lane < stride) {
			[unroll] for (uint coefficient = 0u; coefficient < CloudAmbientPartialCount; ++coefficient)
			{
				gCloudAmbientPartial[coefficient][lane] += gCloudAmbientPartial[coefficient][lane + stride];
			}
		}
		GroupMemoryBarrierWithGroupSync();
	}
	if (lane == 0u) {
		const float3 reflection = gCloudAmbientPartial[7][0].rgb / max(gCloudAmbientPartial[7][0].w, 1e-6);
		if (group.z != 0u) {
			PublishWeatherAmbientPalette(reflection, group.z);
			return;
		}
		RWCloudAmbientSH[int2(0, 0)] = gCloudAmbientPartial[0][0];
		RWCloudAmbientSH[int2(1, 0)] = gCloudAmbientPartial[1][0];
		RWCloudAmbientSH[int2(2, 0)] = gCloudAmbientPartial[2][0];
		RWCloudAmbientSH[int2(3, 0)] = float4(gCloudAmbientPartial[3][0].rgb + reflection * gCloudAmbientPartial[5][0].rgb, 0.0);
		RWCloudAmbientSH[int2(4, 0)] = float4(gCloudAmbientPartial[4][0].rgb + reflection * gCloudAmbientPartial[6][0].rgb, 0.0);
		RWCloudAmbientSH[int2(5, 0)] = float4(reflection, 0.0);
	}
}

// -----------------------------------------------------------------------------
// Layered upper-cloud ambient boundary
// -----------------------------------------------------------------------------

RWTexture3D<float4> RWWeatherAmbientBoundary : register(u1);

struct WeatherAmbientLayer
{
	float distance;
	float rayDepth;
	float verticalDepth;
	float acFraction;
	float acWithoutBeam;
};

WeatherAmbientLayer WeatherAmbientMiddle(float3 position, float3 direction, VolumetricCloudData info)
{
	WeatherAmbientLayer layer = { 1e30, 0.0, 0.0, 0.0, 0.0 };
	if (info.middleLayer.z <= 0.0)
		return layer;
	const float2 ground = IntersectWeatherCloudBelow(position, direction, 0.0, 2.0 * info.planetRadius);
	const float limit = ground.x > 0.0 ? ground.x : 1e30;
	const float4 depth = MiddleRayDepth(position, direction, limit, true);
	if (depth.x > 0.0) {
		const float2 center = IntersectWeatherCloudBelow(position, direction, 0.5 * (info.middleLayer.x + info.middleLayer.y), info.cloudCurvatureRadius);
		layer.distance = clamp(center.x > 0.0 ? center.x : center.y, 0.0, limit);
		layer.rayDepth = depth.x * info.viewExtinction;
		layer.verticalDepth = depth.y;
		layer.acFraction = depth.z;
		layer.acWithoutBeam = depth.w;
	}
	return layer;
}

WeatherAmbientLayer WeatherAmbientCirrus(float3 position, float3 direction, float footprint, VolumetricCloudData info)
{
	WeatherAmbientLayer layer = { 1e30, 0.0, 0.0, 0.0, 0.0 };
	if (info.cirrusEnabled == 0u)
		return layer;
	const float distance = CirrusSheetDistance(position, direction, true);
	if (distance > 0.0) {
		const float3 hit = position + distance * direction;
		const float3 normal = CirrusNormal(hit);
		float profile;
		layer.verticalDepth = 10.0 * CirrusDensity(hit.xy, CirrusRayFootprint(direction, normal, footprint), profile, true);
		const float grazingCosine = sqrt(info.cirrusLightThickness * GAME_UNITS_PER_METER / (0.5 * info.cloudCurvatureRadius + info.cirrusAltitude));
		layer.rayDepth = layer.verticalDepth / max(abs(dot(normal, direction)), max(grazingCosine, 1e-4));
		layer.distance = distance;
	}
	return layer;
}

// Two-stream transmission and reflection of a finite slab. The conservative
// limit avoids cancellation and exactly preserves an isotropic white boundary.
float2 WeatherAmbientSlab(float opticalDepth, float transport, float albedo)
{
	const float absorption = 1.0 - albedo;
	if (absorption < 1e-5) {
		const float t = rcp(1.0 + opticalDepth * transport);
		return float2(t, 1.0 - t);
	}
	const float eta = sqrt(absorption / transport);
	const float reflection = (1.0 - eta) / (1.0 + eta);
	const float t = exp(-2.0 * opticalDepth * sqrt(absorption * transport));
	const float denominator = 1.0 - reflection * reflection * t * t;
	return float2((1.0 - reflection * reflection) * t, reflection * (1.0 - t * t)) / denominator;
}

float3 WeatherAmbientAirTransmission(float3 position, float3 hit, float3 direction, VolumetricCloudData info)
{
	const float2 ground = IntersectWeatherCloudBelow(position, direction, 0.0, 2.0 * info.planetRadius);
	const bool towardsGround = ground.x > 0.0;
	const float3 ray = towardsGround ? -direction : direction;
	const float3 a = TexTransmittance.SampleLevel(TransmittanceSampler, TrLutUvPlanet(CloudAtmospherePosition(position), ray), 0).rgb;
	const float3 b = TexTransmittance.SampleLevel(TransmittanceSampler, TrLutUvPlanet(CloudAtmospherePosition(hit), ray), 0).rgb;
	return saturate(towardsGround ? b / max(a, 1e-8) : a / max(b, 1e-8));
}

float3 WeatherAmbientThroughLayer(float3 incoming, float3 clear, float3 position, float3 direction, WeatherAmbientLayer layer,
	uint band, bool cirrus, float footprint, VolumetricCloudData info)
{
	if (layer.rayDepth <= 0.0)
		return incoming;
	const float3 hit = position + direction * layer.distance;
	const float3 normal = CirrusNormal(hit);
	const float viewCosine = dot(normal, direction);
	const float lightCosine = dot(normal, info.dirlightDir);
	const float transport = cirrus ? 1.0 - 0.75 * info.msAlbedo : info.msTransportExtinction;
	const float narrow = cirrus ? transport : 1.0 - info.msAlbedo * (1.0 - info.lowCloudPhase.w);
	const float2 slab = WeatherAmbientSlab(layer.rayDepth * abs(viewCosine), transport, info.msAlbedo);
	const float viewForward = exp(-layer.rayDepth * narrow);
	const float directional = min(slab.x, viewForward);
	const float altitude = WeatherCloudAltitude(hit, info.cloudCurvatureRadius);
	const float height = WeatherAmbientCoordinate(altitude, info, true);
	const float3 above = WeatherAmbientClear(3u, height);
	const float3 below = WeatherAmbientClear(4u, height);
	const float3 farMean = viewCosine > 0.0 ? above : below;
	const float3 nearMean = viewCosine > 0.0 ? below : above;
	const float3 clearAtLayer = WeatherAmbientClear(WeatherAmbientPaletteStart + band, height);
	float3 change = (directional - 1.0) * clearAtLayer + (slab.x - directional) * farMean + slab.y * nearMean;

	const float mu = abs(lightCosine);
	const float sunDepth = layer.verticalDepth / max(mu, 0.01) * info.sunExtinction;
	const float otherDepth = cirrus ? MiddleRayDepth(hit, info.dirlightDir).x : CirrusSunDepth(hit, footprint);
	const float3 sun = CloudIncidentSunlight(hit) * exp(-otherDepth * info.sunExtinction);
	const float nearFraction = (viewCosine * lightCosine >= 0.0) ? 1.0 : 0.0;
	float beam = info.msAlbedo * (0.25 * RCP_PI) * CloudOpacity(layer.rayDepth) *
	             CloudCirrusTransmission(layer.rayDepth, sunDepth, nearFraction);
	if (!cirrus) {
		// Single scattering vanishes under a thick deck, but the intercepted
		// sunlight still diffuses out of both faces. In the conservative limit
		// T = 1/(1 + tau_tr). The P1 flux approximation uses 3/4 tau_tr,
		// giving T' = T/(1 - R/4), R' = 3R/4/(1 - R/4).
		const float2 flux = slab * float2(1.0, 0.75) / (1.0 - 0.25 * slab.y);
		// MiddleSunChord carries the narrow beam only in shallow liquid Ac.
		// Elsewhere in Ac reserve just the unscattered sunlight.
		const float forward = exp(-lerp(narrow, 1.0, layer.acWithoutBeam) * sunDepth);
		const float diffuse = nearFraction > 0.0 ? max(0.0, flux.x - forward) : flux.y;
		// The forward beam is already removed from the Ac flux. Blend on
		// the geometric mean of the two native depths. For a thin slab
		// this gives an O(tau) weight and an O(tau^2) correction.
		const float broad = (1.0 - forward) * (1.0 - viewForward);
		const float acWeight = CloudOpacity(sqrt(sunDepth * layer.rayDepth));
		const float weight = saturate(info.msStrength) * lerp(broad, acWeight, layer.acFraction);
		beam = lerp(beam, info.msAlbedo * (mu * RCP_PI) * diffuse, weight);
	}
	change += sun * beam;
	// Replace the clear boundary at this layer. The air between the layer
	// and the receiver still contributes to the incident field.
	return max(0.0, clear + directional * (incoming - clear) + WeatherAmbientAirTransmission(position, hit, direction, info) * change);
}

float3 WeatherAmbientBandDirection(uint band)
{
	// Elevations are solid-angle centroids of the corresponding basis bands.
	static const float3 direction[8] = {
		float3(0.99755, 0.0, 0.07000), float3(0.0, 0.99755, 0.07000),
		float3(-0.99755, 0.0, 0.07000), float3(0.0, -0.99755, 0.07000),
		float3(0.95527, 0.0, 0.29572), float3(0.0, 0.80931, 0.58738),
		float3(0.0, 0.85607, -0.51687), float3(0.99939, 0.0, -0.03500)
	};
	return direction[band];
}

float3 WeatherAmbientLayeredRadiance(float3 clear, float3 position, float3 direction, uint band, float footprint, VolumetricCloudData info)
{
	const WeatherAmbientLayer middle = WeatherAmbientMiddle(position, direction, info);
	const WeatherAmbientLayer cirrus = WeatherAmbientCirrus(position, direction, footprint, info);
	float3 light = clear;
	if (middle.distance < cirrus.distance) {
		light = WeatherAmbientThroughLayer(light, clear, position, direction, cirrus, band, true, footprint, info);
		light = WeatherAmbientThroughLayer(light, clear, position, direction, middle, band, false, footprint, info);
	} else {
		light = WeatherAmbientThroughLayer(light, clear, position, direction, middle, band, false, footprint, info);
		light = WeatherAmbientThroughLayer(light, clear, position, direction, cirrus, band, true, footprint, info);
	}
	return light;
}

[numthreads(8, 8, 1)] void buildWeatherAmbientBoundary(uint3 pixel : SV_DispatchThreadID) {
	uint3 dims;
	RWWeatherAmbientBoundary.GetDimensions(dims.x, dims.y, dims.z);
	if (any(pixel >= dims))
		return;
	const uint width = dims.x / WeatherAmbientBands;
	const uint band = pixel.x / width;
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	const float3 uvw = (float3(pixel.x % width, pixel.yz) + 0.5) / float3(width, dims.yz);
	const float2 xy = WeatherAmbientBoundaryCenter() + (uvw.xy - 0.5) * (2.0 * WeatherLightGrid.w);
	const float altitude = WeatherAmbientHeight(uvw.z, info);
	const float3 pos = float3(xy, WeatherCloudWorldHeight(xy, altitude, info.cloudCurvatureRadius));
	const float footprint = 2.0 * WeatherLightGrid.w / width;
	const float3 clear = WeatherAmbientClear(WeatherAmbientPaletteStart + band, WeatherAmbientCoordinate(altitude, info, true));
	float3 light = clear;
	[branch] if (info.middleLayer.z > 0.0 || info.cirrusEnabled != 0u)
	{
		const float3 direction = WeatherAmbientBandDirection(band);
		light = WeatherAmbientLayeredRadiance(clear, pos, direction, band, footprint, info);
		// The azimuth-independent bands also see the opposite bearing.
		[branch] if (band >= 4u)
		{
			light = 0.5 * (light + WeatherAmbientLayeredRadiance(clear, pos, direction * float3(-1, -1, 1), band, footprint, info));
		}
	}
	RWWeatherAmbientBoundary[pixel] = float4(light, 0.0);
}

#endif
