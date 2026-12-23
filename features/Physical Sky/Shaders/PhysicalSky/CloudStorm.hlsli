#ifndef PHYSICAL_SKY_CLOUD_STORM_HLSLI
#define PHYSICAL_SKY_CLOUD_STORM_HLSLI

bool IsVolcanic(CloudStormData storm)
{
#ifdef VOLCANIC_STORMS_ONLY
	return true;
#else
	return ((uint)storm.generation.w & 4u) != 0u;
#endif
}

#ifndef NO_CLOUD_STORMS
struct StormMaterial
{
	float extinction;
	float support;
	float height;
	float3 displacement;
#	ifdef CLOUD_STORM_VIEW
	float3 ashFront;  // Ramp coordinate, coverage primitive, fully occupied extinction.
#	endif
};

float3 RotateStormField(float3 p, float4 q)
{
	return p + 2.0 * cross(q.xyz, cross(q.xyz, p) + q.w * p);
}

// Rigid fields keep round billows even where the carrier bends sharply.
// Reproject the same material coordinate through the previous inverse.
float3 StormField(float3 p, CloudStormParcel parcel)
{
	return RotateStormField(p - parcel.sphere.xyz, parcel.rotation) - parcel.noiseOffset.xyz;
}

float3 StormFieldDelta(float3 p, float3 field, CloudStormParcel parcel)
{
	const float4 inverse = float4(-parcel.previousRotation.xyz, parcel.previousRotation.w);
	return p - parcel.previousSphere.xyz - RotateStormField(field + parcel.previousNoiseOffset.xyz, inverse);
}

// The same G/B lobe hierarchy as the weather cumulus wet front. The PW
// envelope moves the whole head, while A cuts finer valleys into its rim.
float StormRelief(float4 noise)
{
	const float2 lobes = CumulusLobeDistances(noise, 0.);
	return clamp((noise.r - .5) * .78 + dot(lobes, float2(.0009, .0015)), -.8, .8);
}

// CloudCurl alpha stores a union of rounded caps. The finer cellular
// field folds their surfaces and cuts the valleys between neighbouring heads.
// Both textures are sampled in the same rotating parcel frame.
float2 AshFront(float3 field, float radius, float mip)
{
	const float period = clamp(radius * 7.5, 650., 2700.);
	const float4 head = TexWeatherCurl.SampleLevel(TileableSampler, field / period, mip);
	const float4 roll = TexCloudShapeNoise.SampleLevel(TileableSampler, field.zxy / (.195 * period) + float3(.35, .72, .4), mip);
	const float detail = .71 * StormRelief(roll) + .55 * (sqrt(roll.g) - .425);
	// Alpha one marks a legacy curl texture without baked caps.
	const float parent = head.a > CumulusRollPeak ? detail : head.a - .425;
	return float2(1.03 * parent + .39 * detail, roll.r + .26 * detail);
}

StormMaterial SamplePlume(float3 p, uint index, float mip, bool skipNoise, bool trackMotion)
{
	StormMaterial result = (StormMaterial)0;
	const CloudStormData storm = CloudStorms[index];
	if (p.z <= storm.altitudeMotion.x || any(p < storm.plumeLower.xyz) || any(p > storm.plumeUpper.xyz))
		return result;

	// Sweep the rising jet into an increasingly oblate umbrella. Project
	// in the flattened metric too, so inclined sections retain their width.
	float surface = 1e30;
	float coordinate = 0.;
	float weightSum = 0.;
	const float width = max(storm.centerRadiusStrength.z * .11, 1.);
#	if defined(SINGLE_CLOUD_STORM) && defined(CLOUD_STORM_VIEW)
	[unroll]
#	else
	[loop]
#	endif
		for (uint i = 0u; i < 7u; ++i)
	{
		const float4 a = CloudStorms[index].parcels[i].sphere;
		const float4 b = CloudStorms[index].parcels[i + 1u].sphere;
		const float flatten = 1. + 1.8 * saturate((float(i) - 3.) / 3.);
		float3 axis = b.xyz - a.xyz;
		float3 offset = p - a.xyz;
		axis.z *= flatten;
		offset.z *= flatten;
		const float along = saturate(dot(offset, axis) / max(dot(axis, axis), 1e-6));
		const float3 delta = offset - axis * along;
		const float d2 = dot(delta, delta);
		const float radius = lerp(a.w, b.w, along);
		surface = min(surface, sqrt(d2) - radius);
		// Blend ownership across the elbow and across overlapping sections
		// in calm air. Keep the youngest material at a folded-back crown.
		float weight = width * width / (width * width + d2);
		weight *= weight;
		weight *= weight;
		weight *= rcp(1. + max(float(i) - 3., 0.));
		weightSum += weight;
		coordinate += weight * (i + along);
	}
	// At most 0.8 * 225 m of displacement plus a 9 m mixing ramp.
	if (surface >= 200.)
		return result;
	coordinate = clamp(coordinate / max(weightSum, 1e-30), 0., 7.);
	const uint j = min((uint)coordinate, 6u);
	const float blend = smoothstep(0., 1., coordinate - j);
	const CloudStormParcel first = CloudStorms[index].parcels[j];
	const CloudStormParcel second = CloudStorms[index].parcels[j + 1u];
	const float4 section = lerp(first.sphere, second.sphere, blend);
	const float age = saturate((coordinate - 4.) / 3.);
	const float amplitude = min(225., section.w * .90);
	const float edge = min(9., section.w * .075);
	if (surface >= .8 * amplitude + edge)
		return result;

	const float3 aField = StormField(p, first);
	const float3 bField = StormField(p, second);
	float relief = 0.;
	float detail = 1.;
	[branch] if (!skipNoise)
	{
		const float2 a = AshFront(aField, first.sphere.w, mip);
		const float2 b = AshFront(bField, second.sphere.w, mip);
		// Preserve variance in the overlap, where a plain crossfade
		// would turn each pair of rolling fronts into a smooth collar.
		const float2 noise = lerp(a, b, blend);
		relief = clamp(noise.x * rsqrt(1. - 2. * blend * (1. - blend)), -.8, .8);
		// As the ash disperses, the smallest rolls break up the wake.
		detail = saturate(.45 + 1.02 * noise.y + age * (3.4 * noise.y - 2.12));
	}
	const float h = saturate((p.z - storm.altitudeMotion.x) / storm.altitudeMotion.y);
	const float vent = smoothstep(0., .012, h);
	float supply = 1.;
	[branch] if (((uint)storm.generation.w & 3u) != 0u)
	{
		// Maps follow the local axis. The swept section supplies the outer
		// surface, so a fixed map edge cannot clip downwind billows.
		const float3 uv = float3((p.xy - section.xy) / (2. * storm.animation.z) + .5, index);
		const float4 model = TexStormModeling.SampleLevel(TransmittanceSampler, uv, 0.);
		supply = .65 + .35 * saturate(model.r * (.7 + .3 * lerp(model.b, model.g, h)));
	}
	const float margin = amplitude * relief - surface;
	// Dilute unsupported tips before they appear as isolated opaque spheres.
	detail *= 1. - .94 * smoothstep(.27, .68, surface / amplitude);
	const float occupied = vent * smoothstep(-edge, edge, margin);
	result.height = h;
	const float concentration = lerp(first.flow.w, second.flow.w, blend);
	// Concentrated ash occupies a smaller fraction of each rolling head.
	// Let the dispersed wake approach the cross-section mean.
	const float dense = lerp(sqrt(concentration), concentration, smoothstep(0., .68, age));
	result.support = occupied * saturate(8. * dense * detail);
	const float fullExtinction = supply * detail * dense * storm.driftDensity.z;
	result.extinction = occupied * fullExtinction;
#	ifdef CLOUD_STORM_VIEW
	// Keep the signed margin on both sides of the front. The primitive of
	// smoothstep(0, 1, x) continues linearly once the ramp is fully occupied.
	const float x = 0.5 + 0.5 * margin / max(edge, 1e-4);
	const float u = saturate(x);
	const float integral = u * u * u * (1.0 - 0.5 * u) + max(x - 1.0, 0.0);
	result.ashFront = float3(x, integral, vent * fullExtinction);
#	endif
	if (trackMotion && !skipNoise && storm.animation.x != storm.animation.y)
		result.displacement = lerp(StormFieldDelta(p, aField, first), StormFieldDelta(p, bField, second), blend);
	return result;
}

#	ifndef VOLCANIC_STORMS_ONLY
StormMaterial SampleSupercell(float3 p, uint index, float mip, bool skipNoise, bool trackMotion)
{
	StormMaterial result = (StormMaterial)0;
	const CloudStormData storm = CloudStorms[index];
	const float h = (p.z - storm.altitudeMotion.x) / storm.altitudeMotion.y;
	if (h <= 0. || h >= 1.)
		return result;
	const float base = min(storm.generation.z, .78);
	const float z = (h - base) / (1. - base);
	// Upper-level shear separates the outflow from the inflow. Keep a
	// continuous feeder under the downwind edge of the anvil.
	const float tilt = .55 * smoothstep(.02, .85, z) + .45 * smoothstep(.57, .86, z);
	const float2 local = p.xy - storm.centerRadiusStrength.xy - tilt * storm.driftDensity.xy;
	if (any(abs(local) >= storm.animation.z))
		return result;
	const float3 uv = float3(local / (2. * storm.animation.z) + .5, index);
	const float4 bounds = TexStormHeight.SampleLevel(TransmittanceSampler, uv, 0.);
	const float r = bounds.z;
	const float wall = 1. - smoothstep(.09, .3, r);
	const float foot = max(.01, base - .085 * wall);
	const float skirt = 1. - smoothstep(.0, .36, z);
	const float radius = .305 + .12 * skirt + .14 * smoothstep(.36, .82, z);
	const float overshoot = 1. - smoothstep(.04, .30, r);
	const float top = .81 + .16 * overshoot;
	const float aspect = storm.altitudeMotion.y / storm.centerRadiusStrength.z;
	float tower = min(radius - r, min(h - foot, (top - z) * (1. - base)) * aspect);
	// Anvil thickness falls off toward the rim. No ice beneath the
	// detrainment level, even when an ordinary cloud lies below the cap.
	// The downwind side can run to the full footprint. Inflow-side ice
	// remains near the feeder. Calm cells spread in every direction.
	const float2 shear = storm.driftDensity.xy / storm.centerRadiusStrength.z;
	const float headwind = max(0., r * length(shear) - dot(local / storm.centerRadiusStrength.z, shear));
	const float iceRadius = r + 1.35 * headwind;
	const float rim = 1. - smoothstep(.26, .99, iceRadius);
	const float depth = min(1., (1. - base) * aspect);
	float ice = min(.91 - iceRadius, (.014 + .078 * rim - abs(z - .765)) * depth);
	if ((uint)storm.generation.w & 2u)
		tower = ice = -1.;
	[branch] if (bounds.w > 0. && h > bounds.x && h < bounds.y)
	{
		const float4 model = TexStormModeling.SampleLevel(TransmittanceSampler, uv, 0.);
		const float fraction = (h - bounds.x) / max(bounds.y - bounds.x, 1e-5);
		const float upper = TexCloudProfileLUT.SampleLevel(TransmittanceSampler, float2(model.g, fraction), 0.).g;
		const float lower = TexCloudProfileLUT.SampleLevel(TransmittanceSampler, float2(model.b, fraction), 0.).r;
		const float support = bounds.w * model.r * upper * lower;
		const float distance = min((support - .25) * .5, min(h - bounds.x, bounds.y - h) * aspect);
		tower = max(tower, distance);
	}
	if (tower <= -.20 && ice <= -.095)
		return result;
	const CloudStormParcel updraft = storm.parcels[0];
	const CloudStormParcel outflow = storm.parcels[1];
	const float3 liquidSite = StormField(p, updraft);
	const float3 iceSite = StormField(p, outflow);
	const float period = clamp(storm.centerRadiusStrength.z * 1.6, 480., 3600.);
	float water = 1.;
	float crystals = 1.;
	[branch] if (!skipNoise && tower > -.20)
	{
		const float4 noise = TexCloudShapeNoise.SampleLevel(TileableSampler, liquidSite / period, mip);
		// Separate the flanking turrets from the main updraft. Finer
		// convection is confined to the mixing layer along their surface.
		float relief = .14 * StormRelief(noise);
		[branch] if (abs(tower) < .20)
		{
			const float4 bud = TexCloudShapeNoise.SampleLevel(TileableSampler, liquidSite.zxy * (2.8 / period), mip);
			relief += .055 * StormRelief(bud);
		}
		tower += (1. - .38 * skirt) * relief;
		water = .62 + .38 * noise.r;
	}
	[branch] if (!skipNoise && ice > -.095)
	{
		const float3 site = iceSite * float3(1., 1., 3.5) / period;
		const float4 front = TexCloudShapeNoise.SampleLevel(TileableSampler, site, mip);
		const float streak = TexWeatherWorley.SampleLevel(TileableSampler, site * 1.7, mip) - .548;
		const float relief = clamp(.34 * (front.r - .5) + .18 * streak, -.074, .074);
		ice += relief * depth;
		crystals = saturate(.36 + 1.8 * streak + 3. * (front.r - .5));
	}
	const float edge = min(.036, .035 * aspect);
	const float boundary = smoothstep(0., edge, min(h, 1. - h) * aspect) *
	                       smoothstep(0., .035, 1. - max(abs(local.x), abs(local.y)) / storm.animation.z);
	const float liquid = smoothstep(-edge, edge, tower) * water * (1. - .52 * smoothstep(.6, 1., z));
	const float cirrus = smoothstep(-.02 * depth, .02 * depth, ice) * crystals * (.013 + .085 * rim);
	const float total = liquid + cirrus;
	result.height = h;
	result.support = boundary * saturate(total * 3.);
	result.extinction = boundary * total * storm.driftDensity.z;
	if (trackMotion && !skipNoise && storm.animation.x != storm.animation.y)
		result.displacement = lerp(StormFieldDelta(p, liquidSite, updraft), StormFieldDelta(p, iceSite, outflow), cirrus / max(total, 1e-8));
	return result;
}
#	endif
#endif

#ifdef SINGLE_CLOUD_STORM
#	define STORM_INSTANCE_LOOP [unroll]
#else
#	define STORM_INSTANCE_LOOP [loop]
#endif

// Earlier names have priority. A local volume replaces weather only where
// it supplies material. Keep motion and scattering weighted by extinction.
float sampleCloudDensity(float3 pos, CloudLayer cloud, float mipBias, float viewDistance, float minimumMip,
	out CloudDensityContext context, bool trackMotion = false, bool includeWeather = true)
{
#ifdef NO_CLOUD_STORMS
	return sampleWeatherCloudDensity(pos, cloud, mipBias, viewDistance, minimumMip, context);
#else
	const float3 p = pos * GAME_UNIT_TO_M;
	const float mip = max(mipBias, minimumMip);
	const bool skipNoise = VolumetricCloudBuffer[0].skipShapeNoise != 0u;
	float remaining = 1.;
	float local = 0.;
	float3 motion = 0.;
	float dominant = 0.;
	CloudMaterialSample material = (CloudMaterialSample)0;
#	ifdef CLOUD_STORM_VIEW
	float4 ashFront = 0.;
#	endif
	STORM_INSTANCE_LOOP for (uint index = 0u; index < CloudStormCount(); ++index)
	{
		const CloudStormData storm = CloudStorms[index];
		StormMaterial sample;
#	ifndef VOLCANIC_STORMS_ONLY
		[branch] if (!IsVolcanic(storm))
			sample = SampleSupercell(p, index, mip, skipNoise, trackMotion);
		else
#	endif
#	ifdef CLOUD_STORM_VIEW
			// Keep the same noise surface at both ends of a solar interval.
			sample = SamplePlume(p, index, minimumMip, skipNoise, trackMotion);
#	else
		sample = SamplePlume(p, index, mip, skipNoise, trackMotion);
#	endif
		const float strength = storm.centerRadiusStrength.w * storm.lifecycle.x;
#	ifdef CLOUD_STORM_VIEW
		// A dry endpoint still locates the boundary. Overlapping instances
		// have no single signed margin, so retain the mixed-density rule.
		if (strength > 0. && (sample.ashFront.z > 0. || sample.extinction > 0.))
			ashFront = ashFront.w == 0. ? float4(sample.ashFront.xy, strength * sample.ashFront.z, index + 1u) : float4(0., 0., 0., -1.);
#	endif
		if (sample.extinction <= 0.)
			continue;
		const float contribution = remaining * strength * sample.extinction;
		remaining *= 1. - strength * sample.support;
		local += contribution;
		motion += contribution * sample.displacement;
#	ifndef VOLCANIC_STORMS_ONLY
		material.stormAlbedo += contribution * storm.driftDensity.w;
		material.stormEmission += contribution * sample.support * storm.emission.rgb * exp(-sample.height / storm.emission.w);
#	endif
		if (contribution > dominant) {
			dominant = contribution;
			material.stormIndex = index;
			material.height_fraction = sample.height;
			material.dimension_profile = sample.support;
			material.coverage = sample.support;
			material.altitude = (storm.altitudeMotion.x + float2(0., storm.altitudeMotion.y)) * GAME_UNITS_PER_METER;
		}
		if (remaining <= 0.)
			break;
	}
	context = (CloudDensityContext)0;
	float weather = 0.;
	[branch] if (includeWeather && remaining > 0.)
		weather = remaining * sampleWeatherCloudDensity(pos, cloud, mipBias, viewDistance, minimumMip, context);
	const float total = local + weather;
	if (local > 0.) {
		material.stormVolume = true;
		material.in_layer = true;
		material.stormBlend = local / total;
		material.referenceExtinction = context.ndf.referenceExtinction;
#	ifndef VOLCANIC_STORMS_ONLY
		material.stormAlbedo /= local;
		material.stormEmission /= local;
#	endif
		context.ndf = material;
		context.storm_displacement = motion * (GAME_UNITS_PER_METER / total);
	}
#	ifdef CLOUD_STORM_VIEW
	context.ashFront = ashFront;
#	endif
	context.light_density = total;
	return total;
#endif
}

float2 PlumeRayInterval(float3 eye, float3 direction, uint index, float start, bool nearestOnly)
{
	const float3 origin = eye * GAME_UNIT_TO_M;
	// Parallel rays use a finite reciprocal; reject slabs they cannot enter.
	const bool3 parallel = abs(direction) < 1e-8;
	const float3 inverseDirection = 1.0 / (parallel ? 1e-8 : direction);
	float2 result = 0.0;
	[loop] for (uint i = 0u; i < 7u; ++i)
	{
		const float4 a = CloudStorms[index].parcels[i].sphere;
		const float4 b = CloudStorms[index].parcels[i + 1u].sphere;
		// Linear centre/radius interpolation stays within these endpoint bounds.
		const float3 lower = min(a.xyz - a.w, b.xyz - b.w) - 200.0;
		const float3 upper = max(a.xyz + a.w, b.xyz + b.w) + 200.0;
		const float3 first = (lower - origin) * inverseDirection;
		const float3 second = (upper - origin) * inverseDirection;
		const float3 nearPlane = parallel ? -1e30 : min(first, second);
		const float3 farPlane = parallel ? 1e30 : max(first, second);
		const float2 segment = float2(max(start * GAME_UNIT_TO_M, max(nearPlane.x, max(nearPlane.y, nearPlane.z))), min(farPlane.x, min(farPlane.y, farPlane.z)));
		if (segment.y > segment.x && !any(parallel && (origin < lower || origin > upper))) {
			if (result.y <= result.x || (nearestOnly && segment.x < result.x))
				result = segment;
			else if (!nearestOnly || segment.x == result.x)
				result = float2(min(result.x, segment.x), max(result.y, segment.y));
		}
	}
	return result * GAME_UNITS_PER_METER;
}

// Both the tower and its sheared outflow have finite vertical support.
// Only occupied material displaces weather, including in the anvil footprint.
void SupercellInfluenceBounds(CloudStormData storm, out float3 lower, out float3 upper)
{
	const float extent = storm.animation.z;
	lower = float3(storm.centerRadiusStrength.xy + min(storm.driftDensity.xy, 0.) - extent, storm.altitudeMotion.x);
	upper = float3(storm.centerRadiusStrength.xy + max(storm.driftDensity.xy, 0.) + extent, storm.altitudeMotion.x + storm.altitudeMotion.y);
}

float2 CloudStormInstanceInterval(float3 eye, float3 direction, uint index)
{
	const CloudStormData storm = CloudStorms[index];
	if (IsVolcanic(storm))
		return PlumeRayInterval(eye, direction, index, 0.0, false);
	float3 lower = 0., upper = 0.;
	SupercellInfluenceBounds(storm, lower, upper);
	float2 interval = float2(0.0, VolumetricCloudBuffer[0].rayMarchRange * GAME_UNIT_TO_M);
	const float3 origin = eye * GAME_UNIT_TO_M;
	[unroll] for (uint axis = 0u; axis < 3u; ++axis)
	{
		if (abs(direction[axis]) < 1e-8) {
			if (origin[axis] < lower[axis] || origin[axis] > upper[axis])
				return 0.0;
		} else {
			const float2 roots = (float2(lower[axis], upper[axis]) - origin[axis]) / direction[axis];
			interval.x = max(interval.x, min(roots.x, roots.y));
			interval.y = min(interval.y, max(roots.x, roots.y));
		}
	}
	return interval.y > interval.x ? interval * GAME_UNITS_PER_METER : 0.0;
}

float2 CloudStormRayInterval(float3 eye, float3 direction)
{
	float2 result = 0.0;
#ifndef NO_CLOUD_STORMS
	STORM_INSTANCE_LOOP for (uint index = 0u; index < CloudStormCount(); ++index)
	{
		const float2 interval = CloudStormInstanceInterval(eye, direction, index);
		if (interval.y > interval.x) {
			result.x = result.y > result.x ? min(result.x, interval.x) : interval.x;
			result.y = max(result.y, interval.y);
		}
	}
#endif
	return result;
}

// Return the next occupied piece, rather than marching the empty space inside
// one box enclosing both the vent and the long downwind plume.
float2 CloudStormNextInterval(float3 eye, float3 direction, float start)
{
	float2 result = 0.0;
#ifndef NO_CLOUD_STORMS
	STORM_INSTANCE_LOOP for (uint index = 0u; index < CloudStormCount(); ++index)
	{
		float2 segment = IsVolcanic(CloudStorms[index]) ? PlumeRayInterval(eye, direction, index, start, true) : CloudStormInstanceInterval(eye, direction, index);
		segment.x = max(segment.x, start);
		if (segment.y > segment.x) {
			if (result.y <= result.x || segment.x < result.x)
				result = segment;
			else if (segment.x == result.x)
				result.y = max(result.y, segment.y);
		}
	}
#endif
	return result;
}

#undef STORM_INSTANCE_LOOP
#endif
