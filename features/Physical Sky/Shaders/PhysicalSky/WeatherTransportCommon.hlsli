#ifndef WEATHER_TRANSPORT_COMMON
#define WEATHER_TRANSPORT_COMMON

// The six axes and eight cube diagonals share the same order in the sweep,
// collision operator, quadrature weights, and view interpolation.
// Directions point towards incoming light.
static const uint TransportLevels = 3u;
static const uint TransportDirections = 14u;
// Match WeatherTransport::Width and Height. All 3 clipmap levels are 360-degree
// camera-centered shells tightly fitted to [lowCloudBaseAltitude, lowCloudTopAltitude].
static const uint TransportWidth = 64u;
static const uint TransportHeight = 32u;
static const uint TransportSkyWidth = TransportWidth / 2u;
static const uint TransportSkyHeight = TransportHeight / 2u;
static const uint3 TransportDims = uint3(TransportWidth, TransportWidth, TransportHeight);
// Both channels cover the same world-space shell. Each sky cell spans 2x2x2 solar cells.
static const uint3 TransportSkyDims = uint3(TransportSkyWidth, TransportSkyWidth, TransportSkyHeight);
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
	uint TransportExtrapolate;
	float TransportSunScale;
	uint TransportSolveFlags;
	int4 TransportOriginCells[3];  // .xy = world-anchored integer cell origin (even-aligned) for levels 0..2.
	uint4 TransportRegionRect;     // (xStart, yStart, width, height) in local cell coords for incremental sampling/seeding.
};

uint2 WrapTransportXY(int2 localXY, uint level)
{
	return uint2((localXY + TransportOriginCells[level].xy) & int(TransportWidth - 1u));
}

uint2 WrapTransportSkyXY(int2 localXY, uint level)
{
	return uint2((localXY + (TransportOriginCells[level].xy >> 1)) & int(TransportSkyWidth - 1u));
}

#endif
