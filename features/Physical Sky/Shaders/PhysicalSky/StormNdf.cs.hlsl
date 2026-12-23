// Community Shaders. Supercell NDF generation from a back template and mesocyclone core.
#include "PhysicalSky/StormData.hlsli"

cbuffer StormGeneration : register(b1) { CloudStormData Storm; };
Texture2D<float> Pattern : register(t0);
Texture2D<float2> BackHeight : register(t1);
Texture2D<float4> BackModeling : register(t2);
Texture2D<float2> CoreHeight : register(t3);
Texture2D<float4> CoreModeling : register(t4);
SamplerState WrapSampler : register(s0);
RWTexture2DArray<float4> Height : register(u0);
RWTexture2DArray<float4> Modeling : register(u1);

float2 Rotate(float2 p, float angle)
{
	float sine, cosine;
	sincos(angle, sine, cosine);
	return float2(cosine * p.x - sine * p.y, cosine * p.y + sine * p.x);
}

[numthreads(8, 8, 1)] void main(uint2 pixel : SV_DispatchThreadID) {
	uint width, height, layers;
	Height.GetDimensions(width, height, layers);
	if (any(pixel >= uint2(width, height)))
		return;
	const float2 p = ((pixel + 0.5) / float2(width, height) - 0.5) * (2.0 * Storm.animation.z);
	const float level = Storm.generation.z;
	// Store only weather-independent footprint data. Shear, thermals and
	// material transport are evaluated in world space as the instance moves.
	const uint flags = (uint)Storm.generation.w;
	const float radius = Storm.centerRadiusStrength.z;
	float2 bounds = float2(0.0, 1.0);
	float4 model = 0.0;
	float influence = 0.0;
	if (flags & 1u) {
		float2 local = Rotate(p, -Storm.generation.x) / Storm.animation.w;
		if (all(abs(local) < 1.0)) {
			local.x *= Storm.generation.y > 0.0 ? -1.0 : 1.0;
			const float2 uv = local * .5 + .5;
			bounds = saturate(BackHeight.SampleLevel(WrapSampler, uv, 0) - .5 + level);
			model = saturate(BackModeling.SampleLevel(WrapSampler, uv, 0));
			influence = model.a;
		}
	}
	if ((flags & 2u) && all(abs(p) < radius)) {
		const float2 uv = p / (2.0 * radius) + .5;
		const float2 heights = saturate(CoreHeight.SampleLevel(WrapSampler, uv, 0));
		if (heights.y > heights.x) {
			bounds = heights;
			model = saturate(CoreModeling.SampleLevel(WrapSampler, uv, 0));
			influence = 1.0;
		}
	}
	// A slightly irregular radius for the tower and its flanking cells.
	// Fade perturbations before the map edge to keep the finite support.
	const float r = length(p) / radius;
	float radial = r;
	if ((flags & 6u) == 0u && r < 1.0) {
		const float2 twisted = Rotate(p / radius, (r - 1.0) * 2.5);
		const float pattern = Pattern.SampleLevel(WrapSampler, twisted * .078 + .5, 0);
		radial += clamp(pattern - .5, -.5, .5) * .07 * smoothstep(0., .24, r) * (1. - smoothstep(.7, 1., r));
	}
	Height[uint3(pixel, 0)] = float4(bounds, radial, influence);
	Modeling[uint3(pixel, 0)] = model;
}
