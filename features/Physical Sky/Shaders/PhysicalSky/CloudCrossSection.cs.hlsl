SamplerState TileableSampler : register(s2);
SamplerState TransmittanceSampler : register(s3);
RWTexture2D<float4> OutColor : register(u0);

#include "PhysicalSky/WeatherCloudShape.hlsli"

cbuffer CrossSectionCB : register(b0)
{
	float4 Field;
	float4 CameraSpan;
	float4 Shape;
	float4 Extinction;
	float4 Wind;
	uint SkipShapeNoise;
	uint FiniteCloudWeather;
	float2 ColumnOriginUV;
	float2 ColumnFrequency;
	float2 ProfileOriginUV;
};

[numthreads(8, 8, 1)] void main(uint2 pixel : SV_DispatchThreadID) {
	uint2 size;
	OutColor.GetDimensions(size.x, size.y);
	if (any(pixel >= size))
		return;

	const float2 uv = (float2(pixel) + 0.5) / size;
	const float altitude = lerp(Field.w, Field.z, uv.y);
	const float worldX = CameraSpan.x + (uv.x - 0.5) * CameraSpan.z;
	float depth = 0.0;
	[loop] for (uint slice = 0u; slice < 8u; ++slice)
	{
		const float worldY = CameraSpan.y + (((float(slice) + 0.5) / 8.0) - 0.5) * CameraSpan.w;
		const float2 field = float2(worldX, worldY) - Wind.xy;
		const float4 weather = SampleCloudWeatherMap(field * Field.xy - ProfileOriginUV, FiniteCloudWeather);
		const float3 radial = WeatherNoiseDirection(field);
		const float3 detailPosition = float3(field, altitude - Field.z);
		const float4 shaping = float4(Wind.z, Wind.w, Shape.w, Extinction.w);
		const ConvectiveEnvironment transport = { Field.xy, ProfileOriginUV, Shape.z, FiniteCloudWeather };
		const float3 body = SampleWeatherLayer(weather.xy, 0u, Shape.x - Field.z, radial, detailPosition, shaping, 0.0, 0.0, SkipShapeNoise != 0u, transport);
		const float3 storm = SampleWeatherLayer(weather.zw, 1u, Shape.y - Field.z, radial, detailPosition, shaping, 0.0, 0.0, SkipShapeNoise != 0u, transport);
		const float2 peak = WeatherPeakExtinction(float2(body.z, storm.z), weather.y, Extinction.xyz);
		const ConvectiveEnvironment columns = { ColumnFrequency, ColumnOriginUV, Shape.z, FiniteCloudWeather };
		const float4 column = SampleCloudColumnMap(field * ColumnFrequency - ColumnOriginUV, FiniteCloudWeather);
		const float density = SampleWeatherColumnLayer(column, WeatherColumnDepth(column.rgb), float3(field, altitude - Shape.x), shaping, 0, 0, SkipShapeNoise != 0u, columns).x;
		depth += (dot(float2(body.x, storm.x), peak) + density * Extinction.y) * 80.0;
	}
	OutColor[pixel] = float4(1.0, 1.0, 1.0, 1.0 - exp(-depth));
}
