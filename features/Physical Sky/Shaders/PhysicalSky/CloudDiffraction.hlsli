#ifndef PHYSICAL_SKY_CLOUD_DIFFRACTION_HLSLI
#define PHYSICAL_SKY_CLOUD_DIFFRACTION_HLSLI

static const uint CloudCoronaLutSize = 1024u;
static const float CloudCoronaExtent = 0.3141592654;                       // 18 degrees outside the source limb
static const float3 CloudCoronaWavelengths = float3(0.650, 0.550, 0.450);  // micrometres

// The angular Airy kernel integrates to one in the small scattering-angle
// limit. The Fraunhofer diameter is the equivalent circular projected size.
float2 CoronaBessel01(float x)
{
	float2 bessel = 0.0;
	[branch] if (x <= 8.0)
	{
		// Power series for J0 and 2*J1/x in x²/64, in descending order.
		const float z = x * x / 64.0;
		const float2 coefficients[16] = {
			float2(-6.742182711e-7, -4.213864194e-8), float2(9.481194437e-6, 6.320796292e-7),
			float2(-.0001161446319, -8.296045133e-6), float2(.001226777674, 9.436751339e-5),
			float2(-.01104099907, -.0009200832555), float2(.08349755544, .007590686858),
			float2(-.5218597215, -.05218597215), float2(2.64191484, .2935460933),
			float2(-10.56765936, -1.32095742), float2(32.36345679, 4.62335097),
			float2(-72.81777778, -12.1362963), float2(113.7777778, 22.75555556),
			float2(-113.7777778, -28.44444444), float2(64.0, 21.33333333),
			float2(-16.0, -8.0), float2(1.0, 1.0)
		};
		float2 series = coefficients[0];
		[unroll] for (uint i = 1u; i < 16u; ++i)
			series = mad(series, z, coefficients[i]);
		bessel = series * float2(1.0, 0.5 * x);
	}
	else
	{
		const float inverse = rcp(x);
		const float inverse2 = inverse * inverse;
		const float phase = x - Math::PI * 0.25;
		const float sn = sin(phase), cs = cos(phase);
		const float2 p = 1.0 + inverse2 * (float2(-.0703125, .1171875) + inverse2 * float2(.11215210, -.14419556));
		const float2 q = inverse * (float2(-.125, .375) + inverse2 * (float2(.0732421875, -.1025390625) + inverse2 * float2(-.22710800, .27757645)));
		bessel = sqrt((2.0 / Math::PI) * inverse) * (p * float2(cs, sn) - q * float2(sn, -cs));
	}
	return bessel;
}

#endif
