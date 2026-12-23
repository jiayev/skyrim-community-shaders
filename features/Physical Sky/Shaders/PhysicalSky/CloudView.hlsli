#ifndef PHYSICAL_SKY_CLOUD_VIEW_HLSLI
#define PHYSICAL_SKY_CLOUD_VIEW_HLSLI

uint2 CloudPhaseOffset(uint frameIndex)
{
	static const uint order[16] = { 0u, 10u, 2u, 8u, 5u, 15u, 7u, 13u, 1u, 11u, 3u, 9u, 4u, 14u, 6u, 12u };
	const uint phase = order[frameIndex & 15u];
	return uint2(phase & 3u, phase >> 2u);
}

uint2 CloudPhaseOffset()
{
	return CloudPhaseOffset(VolumetricCloudBuffer[0].cloudFrameIndex);
}

// The main view uses one ray per 4x4 cell. Derive spacing from the
// dispatch so shader reloads also work with older variable-stride DLLs.
uint CloudTraceStride()
{
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	const float extent = max(info.activeFrameDim.x, info.activeFrameDim.y);
	const float traces = max(info.lowFrameDim.x, info.lowFrameDim.y);
	return clamp(uint(extent / max(1.0, traces) + 0.5), 4u, 8u);
}

uint2 CloudTraceOffset(uint stride)
{
	return ((2u * CloudPhaseOffset() + 1u) * stride) / 8u;
}

uint2 CloudTracePixel(uint2 tid)
{
	const uint stride = CloudTraceStride();
	return min(tid * stride + CloudTraceOffset(stride), uint2(VolumetricCloudBuffer[0].activeFrameDim) - 1u);
}

float2 CloudScreenUv(uint2 pixel)
{
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	return FrameBuffer::GetDynamicResolutionUnadjustedScreenPosition((pixel + 0.5) * info.rcpFrameDim);
}

float3 CloudScreenRay(uint2 pixel)
{
	const float2 uv = CloudScreenUv(pixel);
	const float4 position = mul(FrameBuffer::CameraViewProjInverse, float4(uv * float2(2, -2) + float2(-1, 1), 1, 1));
	return normalize(position.xyz / position.w);
}

#ifndef CLOUD_MAIN_DISPATCH
float3 CloudCubeDirection(float2 pixel, uint face, uint size)
{
	const float2 uv = (pixel + 0.5) / size * float2(2, -2) + float2(-1, 1);
	float3 direction;
	switch (face) {
	case 0:
		direction = float3(1, uv.y, -uv.x);
		break;
	case 1:
		direction = float3(-1, uv.y, uv.x);
		break;
	case 2:
		direction = float3(uv.x, 1, -uv.y);
		break;
	case 3:
		direction = float3(uv.x, -1, uv.y);
		break;
	case 4:
		direction = float3(uv.x, uv.y, 1);
		break;
	default:
		direction = float3(-uv.x, uv.y, -1);
		break;
	}
	return normalize(direction);
}
#endif

#ifndef CLOUD_REPROJECT
#	include "PhysicalSky/CloudDispatch.hlsli"

#	ifdef CLOUD_STORM_VIEW
cbuffer CloudDispatch : register(b3) { uint4 StormScreenRect; };

void StoreStormPixel(uint2 tid, VolumetricCloudResult storm)
{
	float transmission = TexVolLowTr[tid];
	float4 color = TexVolLowLum[tid];
	float4 metadata = TexVolLowAux[tid];
	float2 lightning = TexLightningTrace[tid];
	const float visible = saturate(storm.stormMotion.w);
	if (visible > 0.0) {
		// Total opacity is shared by visible storm and visible weather.
		// Clamp the residual to available weather when the two sampling
		// lattices disagree, especially against nearly clear backgrounds.
		const float weather = 1.0 - transmission;
		// Preserve the direct beam independently of the rounded opacity sum.
		transmission *= storm.transmittance.x;
		const float remaining = clamp(1.0 - transmission - visible, 0.0, weather);
		const float visibility = weather > 0.0 ? remaining / weather : 0.0;
		// Transmitted weather keeps its full colour. For the rest, use
		// the foreground source per unit opacity. The two marches have
		// different sample spacing, so blend back to the whole column
		// only when the measured foreground exceeds the split by a lot.
		float3 weatherLight = visibility * color.rgb;
		const float4 front = TexVolLowStormMotion[tid];
		[branch] if (front.w > 0.0 && front.w < weather)
		{
			const float blocked = 1.0 - storm.transmittance.x;
			const float weight = max(0.0, remaining - storm.transmittance.x * weather);
			const float excess = max(0.0, weight - blocked * front.w);
			const float mismatch = smoothstep(0.0, 0.35 * blocked + 1e-6, excess);
			const float3 nearLight = min((weight / front.w) * front.rgb, blocked * color.rgb);
			weatherLight = lerp(storm.transmittance.x * color.rgb + nearLight, weatherLight, mismatch);
		}
		color = float4(min(storm.lum + weatherLight, 65504.0), 1.0 - transmission);
		metadata.x = (visible * EncodeCloudDepth(storm.cloud_depth) + remaining * metadata.x) / (visible + remaining);
		metadata.zw *= visibility;
		lightning = min(storm.lightning + visibility * lightning, 65504.0);
	}
	RWTexTr[tid] = transmission;
	RWTexLum[tid] = color;
	RWTexAux[tid] = metadata;
	RWStormMotion[tid] = storm.stormMotion;
	RWLightningMask[tid] = lightning;
}
#	endif

#	ifdef WEATHER_VIEW
// The CPU runs the same shader again only for visible local storms.
// Keep split distances bit-exact across dispatches, including the dry sentinel.
cbuffer WeatherDispatch : register(b3) { uint WeatherPass; };
RWTexture2D<uint> RWWeatherSplit : register(u4);

float WeatherForegroundLimit(float3 ray, float3 eye, float2 weatherSpan, uint2 tid)
{
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	[branch] if (info.stormCount == 0u || weatherSpan.y <= 0.0 || TexStormTiles[tid / 8u] == 0u) return 0.0;

	// NO_CLOUD_STORMS excludes local density from this dispatch. Use
	// bounds only to place the split. The local pass measures visibility.
	float2 nearest = float2(info.rayMarchRange, 0.0);
	[loop] for (uint index = 0u; index < info.stormCount; ++index)
	{
		const float2 segment = CloudStormInstanceInterval(eye, ray, index);
		if (segment.y > segment.x && segment.x < nearest.x)
			nearest = segment;
	}
	if (nearest.y <= nearest.x)
		return 0.0;

	const float limit = lerp(nearest.x, nearest.y, 0.3);
	if (weatherSpan.x < limit && weatherSpan.y > limit)
		return limit;
	return weatherSpan.x > nearest.x ? -1.0 : 0.0;
}
#	endif

#	if defined(CLOUD_MAIN_DISPATCH) && defined(VOLCANIC_STORMS_ONLY)
#		define CLOUD_MAIN_THREADS 16, 4, 1
#	else
#		define CLOUD_MAIN_THREADS 8, 8, 1
#	endif
#	if defined(WEATHER_CUMULUS_QUALITY)
[numthreads(8, 4, 1)]
#	elif defined(WEATHER_VIEW_GUIDED)
[numthreads(16, 8, 1)]
#	else
[numthreads(CLOUD_MAIN_THREADS)]
#	endif
	void main(uint2 tid : SV_DispatchThreadID) {
		const VolumetricCloudData info = VolumetricCloudBuffer[0];
		if (any(tid >= uint2(info.lowFrameDim)))
			return;
#	ifdef CLOUD_STORM_VIEW
		[branch] if (any(tid < StormScreenRect.xy) || any(tid >= StormScreenRect.zw) || TexStormTiles[tid / 8u] == 0u)
		{
			StoreStormPixel(tid, (VolumetricCloudResult)0);
			return;
		}
#	endif
#	ifdef WEATHER_VIEW
		// FXC inlines every call to the integrator. Select the ray limit
		// before its single call and reject non-straddling rays here.
		const bool foreground = WeatherPass == 2u;
		float split = 0.0;
		[branch] if (foreground)
		{
			split = asfloat(RWWeatherSplit[tid]);
			if (split <= 0.0)
				return;
		}
#	endif
		const uint2 pixel = CloudTracePixel(tid);
		const float3 ray = CloudScreenRay(pixel);
		// This ray belongs to the checkerboard phase pixel, not the farthest
		// surface in its trace tile. A sky neighbour must not expose clouds behind terrain.
		const float deviceDepth = TexDepth[pixel];
		const float linearDepth = SharedData::GetScreenDepth(deviceDepth);
		const float sceneDistance = deviceDepth >= 1.0 - 1e-6 ? 0.0 :
		                                                        linearDepth / max(abs(mul(FrameBuffer::CameraView, float4(ray, 0)).z), 1e-6);
		const float3 eye = FrameBuffer::CameraPosAdjust.xyz - float3(0, 0, info.bottomZ);
#	ifdef WEATHER_VIEW
		const float distance = foreground ? split : sceneDistance;
#	else
		const float distance = sceneDistance;
#	endif
		const VolumetricCloudResult result = RenderVolumetricCloudRay(ray, eye, distance, 0.0, 0.0, float2(0.0, 1.0), tid);
#	ifdef CLOUD_STORM_VIEW
		StoreStormPixel(tid, result);
#	else
#		ifdef WEATHER_VIEW
		[branch] if (foreground)
		{
			RWStormMotion[tid] = float4(min(result.lum, 65504.0), saturate(1.0 - result.transmittance.x));
			return;
		}
#		endif
		RWTexTr[tid] = result.transmittance.x;
		// The upper composition pass restores opacity after consuming the cirrus prefix.
		const float opacity = 1.0 - result.transmittance.x;
		RWTexLum[tid] = float4(min(result.lum, 65504.0), result.layerPrefix < 0.0 ? result.layerPrefix : opacity);
		RWTexAux[tid] = float4(EncodeCloudDepth(result.cloud_depth), EncodeCloudDepth(linearDepth), result.motionMetadata * (1.0 - result.transmittance.x));
		RWLightningMask[tid] = min(result.lightning, 65504.0);
#		ifdef WEATHER_VIEW
		float limit = 0.0;
		[branch] if (WeatherPass != 0u)
		{
			limit = WeatherForegroundLimit(ray, eye, result.weatherSpan, tid);
			RWWeatherSplit[tid] = asuint(limit);
		}
		// StoreStormPixel reads this slot as foreground radiance and
		// opacity. Negative alpha tells it to skip the dry approach.
		RWStormMotion[tid] = float4(0.0, 0.0, 0.0, min(limit, 0.0));
#		else
		RWStormMotion[tid] = result.stormMotion;
#		endif
#	endif
	}

#	ifndef CLOUD_MAIN_DISPATCH
void StoreUpperCloudPixel(VolumetricCloudResult upper, uint2 tid)
{
	float transmission = TexVolLowTr[tid];
	float4 color = TexVolLowLum[tid], metadata = TexVolLowAux[tid], motion = TexVolLowStormMotion[tid];
	float2 lightning = TexLightningTrace[tid];
	CompositeUpperCloud(upper, transmission, color, metadata, motion, lightning);
	// With no storms or local volumes the only independent motion is
	// middle-cloud wind. Carry its visible opacity in the spare height
	// channel so the clear reproject pass can keep t58 unbound.
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	if (info.middleLayer.z > 0.0 && info.stormCount == 0u && info.voxelCount == 0u)
		metadata.w = motion.w;
	RWTexTr[tid] = transmission;
	RWTexLum[tid] = color;
	RWTexAux[tid] = metadata;
	RWStormMotion[tid] = motion;
	RWLightningMask[tid] = lightning;
}

void RenderUpperViewPixel(uint2 tid)
{
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	if (any(tid >= uint2(info.lowFrameDim)))
		return;
	const uint2 pixel = CloudTracePixel(tid);
	const float3 direction = CloudScreenRay(pixel);
	const float deviceDepth = TexDepth[pixel];
	const float sceneDistance = deviceDepth >= 1.0 - 1e-6 ? 0.0 : SharedData::GetScreenDepth(deviceDepth) / max(abs(mul(FrameBuffer::CameraView, float4(direction, 0)).z), 1e-6);
	const float3 eye = FrameBuffer::CameraPosAdjust.xyz - float3(0, 0, info.bottomZ);
	// The checkerboard already moves the view ray. Keep the integration
	// deterministic and derive the pixel footprint at display resolution.
	const float2 pixelFootprint = 2.0 / max(abs(float2(FrameBuffer::CameraProj[0][0], FrameBuffer::CameraProj[1][1])) * info.activeFrameDim, 1.0);
	const VolumetricCloudResult upper = RenderUpperCloudRay(direction, eye, sceneDistance, DecodeCloudDepth(TexVolLowAux[tid].x), max(pixelFootprint.x, pixelFootprint.y));
	StoreUpperCloudPixel(upper, tid);
}

[numthreads(8, 8, 1)] void renderUpperView(uint2 tid : SV_DispatchThreadID) {
	RenderUpperViewPixel(tid);
}

Texture2D<uint> TexUpperTiles : register(t87);
RWTexture2D<uint> RWUpperTiles : register(u4);
groupshared uint UpperTileActive;

[numthreads(8, 8, 1)] void classifyUpperTiles(uint2 tid : SV_DispatchThreadID, uint2 group : SV_GroupID, uint lane : SV_GroupIndex) {
	const VolumetricCloudData info = VolumetricCloudBuffer[0];
	if (lane == 0u)
		UpperTileActive = 0u;
	GroupMemoryBarrierWithGroupSync();
	const bool valid = all(tid < uint2(info.lowFrameDim));
	if (valid) {
		const uint2 pixel = CloudTracePixel(tid);
		const float3 direction = CloudScreenRay(pixel);
		const float deviceDepth = TexDepth[pixel];
		const float sceneDistance = deviceDepth >= 1.0 - 1e-6 ? 0.0 : SharedData::GetScreenDepth(deviceDepth) / max(abs(mul(FrameBuffer::CameraView, float4(direction, 0)).z), 1e-6);
		const float3 eye = FrameBuffer::CameraPosAdjust.xyz - float3(0, 0, info.bottomZ);
		const float first = UpperCloudFirstDistance(eye, direction, sceneDistance);
		if (first < 1e30 && (TexVolLowTr[tid] > 0.0 || !UpperCloudOccluded(first, TexVolLowAux[tid].x)))
			InterlockedOr(UpperTileActive, 1u);
	}
	GroupMemoryBarrierWithGroupSync();
	if (lane == 0u)
		RWUpperTiles[group] = UpperTileActive;
	if (valid && UpperTileActive == 0u) {
		VolumetricCloudResult empty = (VolumetricCloudResult)0;
		empty.transmittance = 1.0;
		empty.cloud_depth = info.rayMarchRange;
		StoreUpperCloudPixel(empty, tid);
	}
}

	[numthreads(8, 8, 1)] void renderUpperTiles(uint2 tid : SV_DispatchThreadID, uint2 group : SV_GroupID)
{
	// Uniform group branch keeps visibility bookkeeping out of the long march.
	if (TexUpperTiles[group] != 0u)
		RenderUpperViewPixel(tid);
}

#		include "PhysicalSky/CloudReflection.hlsli"
#	endif  // !CLOUD_MAIN_DISPATCH
#endif      // !CLOUD_REPROJECT

#endif
