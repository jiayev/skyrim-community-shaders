#include "PhysicalSky/CloudBody.hlsli"

// Snapshot only the condensate reaching the elevated stable layer. Both
// volumes are in low-wind metres, but their moving windows and bases differ.
cbuffer SourceParameters : register(b1)
{
	float4 ColumnRect;  // UV bias and frequency in low-wind metres
	float4 StormRect;
	float2 ContactHeight;  // middle reference base above Cu / Cb base, metres
	uint HasBody;
	uint HasStorm;
};

Texture2D<float4> Columns : register(t0);
Texture3D<float4> Cumulus : register(t1);
Texture3D<float2> Storm : register(t2);
SamplerState ClampSampler : register(s0);
RWTexture2D<float2> Source : register(u0);

[numthreads(8, 8, 1)] void main(uint2 pixel : SV_DispatchThreadID) {
	uint2 size;
	Source.GetDimensions(size.x, size.y);
	const float2 uv = (float2(pixel) + 0.5) / size;
	const float4 window = HasStorm ? StormRect : ColumnRect;
	const float2 metres = (uv - window.xy) / window.zw;
	const float2 cuUV = metres * ColumnRect.zw + ColumnRect.xy;
	float capped = 0.0;
	float through = 0.0;
	const float z = ContactHeight.x;
	if (z > 540.0 && z < BodyHeight + 280.0 && all(cuUV > 0.0) && all(cuUV < 1.0)) {
		const float4 c = Columns.SampleLevel(ClampSampler, cuUV, 0);
		const float2 depth = BodyHeight * c.yw / max(c.x, 1e-6);
		// A stopped parcel spreads even when the last liquid voxel is thin.
		// A rising parcel must actually be wet at the interface.
		const float billow = c.z / max(c.x, 1e-6);
		capped = smoothstep(0.20, 0.48, billow) * smoothstep(0.35, 0.80, c.x) * smoothstep(540.0, 950.0, depth.x) *
		         (1.0 - smoothstep(90.0, 280.0, abs(depth.x - z))) *
		         (1.0 - smoothstep(60.0, 300.0, depth.y));
		if (HasBody && z <= BodyHeight) {
			const float level = (BodySampleIndex(z) + 0.5) / BodyLevels;
			const float4 air = Cumulus.SampleLevel(ClampSampler, float3(cuUV, level), 0);
			// Same two surface representations as CondensingWater in CloudConvection.
			const float margin = lerp(clamp(air.x, -2.0, 1.5), clamp(air.z / 60.0, -2.0, 1.5), air.w);
			through = smoothstep(0.035, 0.36, air.y * saturate(margin));
		}
	}
	// The ice anvil already has its own transport. Only rising liquid
	// supplies a second, lower level of lateral detrainment.
	if (HasStorm && ContactHeight.y > 540.0 && ContactHeight.y < 9700.0) {
		const float liquid = Storm.SampleLevel(ClampSampler, float3(uv, ContactHeight.y / 9700.0), 0).x;
		through = max(through, smoothstep(0.12, 0.58, liquid));
	}
	Source[pixel] = float2(capped, through);
}
