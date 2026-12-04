#ifndef WEATHER_TRANSPORT_COMMON
#define WEATHER_TRANSPORT_COMMON

// The six axes and eight cube diagonals share the same order in the sweep,
// collision operator, quadrature weights, and view interpolation.
// Directions point towards incoming light.
static const uint TransportLevels = 5;
static const uint TransportDirections = 14;
static const uint TransportHeight = 24u;
static const uint TransportSkyHeight = TransportHeight / 2u;
static const uint3 TransportDims = uint3(96u, 96u, TransportHeight);
// Both channels cover the same world-space brick. Each sky cell spans four water subcells per axis.
static const uint3 TransportSkyDims = TransportDims / 2u;
static const float3 TransportLumaWeights = float3(0.2126, 0.7152, 0.0722);
static const int3 TransportAxis[TransportDirections] = {
	int3(-1, -1, -1), int3(-1, -1, 1), int3(-1, 0, 0), int3(-1, 1, -1), int3(-1, 1, 1),
	int3(0, -1, 0), int3(0, 0, -1), int3(0, 0, 1), int3(0, 1, 0),
	int3(1, -1, -1), int3(1, -1, 1), int3(1, 0, 0), int3(1, 1, -1), int3(1, 1, 1)
};
static const float TransportQuadWeights[TransportDirections] = {
	0.075, 0.075, 1.0 / 15.0, 0.075, 0.075,
	1.0 / 15.0, 1.0 / 15.0, 1.0 / 15.0, 1.0 / 15.0,
	0.075, 0.075, 1.0 / 15.0, 0.075, 0.075
};

cbuffer WeatherTransportSolve : register(b9)
{
	float4 TransportScatter[56];   // Four padded rows of four incoming ordinates per outgoing direction.
	float4 TransportMaterial[14];  // Diagonal scatter weight, incident beam phase per sr, reduced albedo, quadrature weight.
	float4 TransportEmitter;       // Direction toward emitter and reduced extinction fraction.
	uint TransportLevel;
	float TransportDetailStrength;  // Frozen across all levels of a solve.
	uint TransportExtrapolate;
	float TransportSunScale;
};

#endif
