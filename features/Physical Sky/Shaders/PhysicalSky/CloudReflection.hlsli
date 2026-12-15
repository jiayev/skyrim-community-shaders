#ifndef PHYSICAL_SKY_CLOUD_REFLECTION_HLSLI
#define PHYSICAL_SKY_CLOUD_REFLECTION_HLSLI

#ifdef CLOUD_REFLECTION
static const uint CloudReflectionSegments = 64u;
groupshared float4 ReflectionDirect[CloudReflectionSegments];
groupshared float4 ReflectionWeather[CloudReflectionSegments];
groupshared float4 ReflectionAmbient[CloudReflectionSegments];
groupshared float4 ReflectionWeights[CloudReflectionSegments];
groupshared float4 ReflectionMotion[CloudReflectionSegments];
groupshared float2 ReflectionLightning[CloudReflectionSegments];
groupshared uint ReflectionUpperVisible;
groupshared float ReflectionLowerDistance;

// Both layers use the same ordered reduction and shared-memory storage.
// Direct and forward transport retain their own transmission coefficients.
void ReduceCloudReflection(VolumetricCloudResult value, uint lane, bool upperLayer = false)
{
	ReflectionDirect[lane] = float4(value.lum, value.rawTransmission.x);
	ReflectionWeather[lane] = upperLayer ? float4(0, 0, 0, 1) : value.weatherTransport;
	ReflectionAmbient[lane] = float4(value.transportLum, value.rawTransmission.y);
	ReflectionWeights[lane] = value.integralWeights;
	ReflectionMotion[lane] = value.stormMotion;
	// Upper segments have no lightning. Reuse its front-to-back
	// reduction for opacity up to the lower hit.
	ReflectionLightning[lane] = upperLayer ? float2(value.layerPrefix, 0.0) : value.lightning;
	GroupMemoryBarrierWithGroupSync();

	[unroll] for (uint stride = 1u; stride < CloudReflectionSegments; stride *= 2u)
	{
		if ((lane & (stride * 2u - 1u)) == 0u) {
			const float4 front = ReflectionDirect[lane], back = ReflectionDirect[lane + stride];
			const float4 frontWeather = ReflectionWeather[lane], backWeather = ReflectionWeather[lane + stride];
			ReflectionWeather[lane] = float4(frontWeather.rgb + frontWeather.a * backWeather.rgb, frontWeather.a * backWeather.a);
			const float4 frontAmbient = ReflectionAmbient[lane], backAmbient = ReflectionAmbient[lane + stride];
			ReflectionDirect[lane] = float4(front.rgb + front.a * back.rgb, front.a * back.a);
			ReflectionAmbient[lane] = float4(frontAmbient.rgb + frontAmbient.a * backAmbient.rgb, frontAmbient.a * backAmbient.a);
			float4 backWeights = ReflectionWeights[lane + stride] * front.a;
			// Upper w is the sheet's raw extinction. Optical depths add.
			if (upperLayer)
				backWeights.w = ReflectionWeights[lane + stride].w;
			ReflectionWeights[lane] += backWeights;
			ReflectionMotion[lane] += front.a * ReflectionMotion[lane + stride];
			ReflectionLightning[lane] += front.a * ReflectionLightning[lane + stride];
		}
		GroupMemoryBarrierWithGroupSync();
	}
}

VolumetricCloudResult ResolveCloudReflection()
{
	VolumetricCloudResult result = (VolumetricCloudResult)0;
	const float4 weights = ReflectionWeights[0];
	const float transmission = ReflectionDirect[0].a;
	const float opacity = 1.0 - transmission;
	result.transmittance = transmission;
	result.lum = ReflectionDirect[0].rgb + ReflectionAmbient[0].rgb + ReflectionWeather[0].rgb;
	result.lightning = ReflectionLightning[0];
	result.cloud_depth = weights.y > 0.0 ? weights.x / weights.y : VolumetricCloudBuffer[0].rayMarchRange;
	result.motionMetadata = weights.y > 0.0 ? saturate(weights.zw / weights.y) : 0.0;
	result.stormMotion = weights.y > 0.0 ? ReflectionMotion[0] * (opacity / weights.y) : 0.0;
	return result;
}

// Preserve the upper march's early exit across parallel strata. In particular,
// a cirrus sheet behind an opaque middle deck must not resume scattering.
void TrimUpperCloudReflection(inout VolumetricCloudResult value, uint lane)
{
	float2 prefix = value.rawTransmission;
	ReflectionDirect[lane] = float4(prefix, 0.0, 0.0);
	GroupMemoryBarrierWithGroupSync();
	[unroll] for (uint stride = 1u; stride < CloudReflectionSegments; stride *= 2u)
	{
		const float2 preceding = lane >= stride ? ReflectionDirect[lane - stride].xy : 1.0;
		GroupMemoryBarrierWithGroupSync();
		prefix *= preceding;
		ReflectionDirect[lane] = float4(prefix, 0.0, 0.0);
		GroupMemoryBarrierWithGroupSync();
	}
	const float2 incident = lane > 0u ? ReflectionDirect[lane - 1u].xy : 1.0;
	if (!CloudViewHasSignal(incident.x, incident.y)) {
		value = (VolumetricCloudResult)0;
		value.rawTransmission = 1.0;
	}
	GroupMemoryBarrierWithGroupSync();
}

// One group integrates one reflection ray, including the middle layer.
[numthreads(64, 1, 1)] void renderCubemap(uint3 pixel : SV_GroupID, uint lane : SV_GroupIndex) {
	uint3 dimensions;
	RWTexCubeTr.GetDimensions(dimensions.x, dimensions.y, dimensions.z);
	if (any(pixel >= dimensions))
		return;
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	const uint2 fullPixel = pixel.xy * 4u + CloudPhaseOffset();
	const float3 direction = CloudCubeDirection(fullPixel, pixel.z, dimensions.x * 4u);
	const float3 eye = FrameBuffer::CameraPosAdjust.xyz - float3(0, 0, info.bottomZ);
	const float cosine = max(max(abs(direction.x), abs(direction.y)), abs(direction.z));
	const float footprint = 2.0 * cosine / (dimensions.x * 4u);
	const float2 stratum = float2(lane, lane + 1u) / float(CloudReflectionSegments);
	const VolumetricCloudResult value = RenderVolumetricCloudRay(direction, eye, 0.0, 0.0, footprint, stratum);
	ReduceCloudReflection(value, lane);
	bool hasUpper = info.middleLayer.z > 0.0 || info.cirrusEnabled != 0u;
	VolumetricCloudResult lower = (VolumetricCloudResult)0;
	if (lane == 0u) {
		lower = ResolveCloudReflection();
		ReflectionLowerDistance = lower.cloud_depth;
		if (hasUpper) {
			const float first = UpperCloudFirstDistance(eye, direction, 0.0);
			ReflectionUpperVisible = first < 1e30 && (lower.transmittance.x > 0.0 || !UpperCloudOccluded(first, EncodeCloudDepth(lower.cloud_depth)));
		}
	}
	VolumetricCloudResult upper = (VolumetricCloudResult)0;
	if (hasUpper) {
		// Lane zero must finish reading the low layer before reusing its storage.
		GroupMemoryBarrierWithGroupSync();
		hasUpper = ReflectionUpperVisible != 0u;
		if (hasUpper) {
			VolumetricCloudResult segment = RenderUpperCloudRay(direction, eye, 0.0, ReflectionLowerDistance, footprint, stratum);
			TrimUpperCloudReflection(segment, lane);
			ReduceCloudReflection(segment, lane, true);
			if (lane == 0u) {
				upper = ResolveCloudReflection();
				upper.layerPrefix = ReflectionLightning[0].x;
				const float4 weights = ReflectionWeights[0];
				upper.motionMetadata.y = 0.0;
				if (weights.y > 0.0) {
					const float totalDepth = -log(max(ReflectionDirect[0].a, 1e-6));
					upper.lum += UpperCloudCoronaSource(eye + direction * upper.cloud_depth, direction, ReflectionDirect[0].a, max(totalDepth - weights.w, 0.0), weights.w);
				}
			}
		}
	}
	if (lane != 0u)
		return;

	// Keep the cloud source independent of foreground air. Reflection composition
	// applies either the shared reflection medium or the legacy AP at this depth.
	float combinedTransmission = lower.transmittance.x;
	const float opacity = 1.0 - combinedTransmission;
	float4 color = float4(lower.lum, opacity);
	float4 metadata = float4(EncodeCloudDepth(lower.cloud_depth), 0.0, lower.motionMetadata * opacity);
	float4 motion = lower.stormMotion;
	float2 lightning = lower.lightning;
	if (hasUpper)
		CompositeUpperCloud(upper, combinedTransmission, color, metadata, motion, lightning);
	RWTexCubeTr[pixel] = combinedTransmission;
	RWTexCubeLum[pixel] = color;
	RWLightningCubeMask[pixel] = min(lightning, 65504.0);
	RWCubeStormMotion[pixel] = motion;
	RWTexCubeAux[pixel] = metadata;
}
#endif
#endif
