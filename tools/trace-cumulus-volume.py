"""Compare isolated 384^3 cloud volumes with a fixed orthographic path tracer.

Requires CuPy with NVRTC and NumPy. Input is a float density array in Z,Y,X
order with Y up, scaled to [0,1]. Output is a NumPy array of independent
1024-spp batches in Z,X,channel order. Channels contain unit directional
irradiance response (all orders, first order), opacity and mean path length
in collisions. For conservative scattering, constant sky radiance contributes
exactly sky * opacity to the scattered image.
"""

import argparse
from pathlib import Path

import cupy as cp
from cupy.cuda import texture as tx, runtime as rt
import numpy as np

KERNEL = r"""


struct V {
    float x, y, z;
};
__device__ V operator+(V a, V b) { return {a.x + b.x, a.y + b.y, a.z + b.z}; }

__device__ V operator*(V a, float b) { return {a.x * b, a.y * b, a.z * b}; }
__device__ float dot(V a, V b) { return a.x * b.x + a.y * b.y + a.z * b.z; }
__device__ V cross(V a, V b) {
    return {a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x};
}
__device__ V normal(V a) { return a * rsqrtf(dot(a, a)); }
__device__ float clampf(float x, float lo, float hi) { return fmaxf(lo, fminf(hi, x)); }
__device__ unsigned mix(unsigned x) {
    x = (x ^ (x >> 16)) * 0x7feb352du;
    x = (x ^ (x >> 15)) * 0x846ca68bu;
    return x ^ (x >> 16);
}

__device__ float rnd(uint2 &s) {
    unsigned x = s.x, y = s.y, a = x * 0x9e3779bbu;
    unsigned res = ((a << 5) | (a >> 27)) * 5;
    y ^= x;
    s.x = ((x << 26) | (x >> 6)) ^ y ^ (y << 9);
    s.y = (y << 13) | (y >> 19);
    return ((res >> 9) + .5f) * (1.f / 8388608.f);
}
__device__ bool outside(V p) {
    return fminf(fminf(p.x, p.y), p.z) < 0 || fmaxf(fmaxf(p.x, p.y), p.z) >= 384;
}
__device__ V scatter(V d, uint2 &state, float g) {
    // Invert the Henyey-Greenstein CDF around the current direction.
    float t = (1 - g * g) / (1 - g + 2 * g * rnd(state));
    float mu = clampf((1 + g * g - t * t) / (2 * g), -1, 1);
    V a = normal(cross(d, fabsf(d.x) > .85f ? V{0, 1, 0} : V{1, 0, 0}));
    float x, y;
    sincosf(6.2831853f * rnd(state), &x, &y);
    return normal(d * mu + (a * x + cross(a, d) * y) * sqrtf(1 - mu * mu));
}
extern "C" __global__ void trace(cudaTextureObject_t field, float4 *out, unsigned seed, float tau, float g,
                                 float sx, float sy, float sz) {
    V sun = {sx, sy, sz};
    int pix = blockIdx.x * 4 + threadIdx.x / 32;
    unsigned id = blockIdx.x * blockDim.x + threadIdx.x;
    uint2 state = make_uint2(mix(id + seed), mix(id ^ mix(seed)));
    V p = {float(pix % 384) + rnd(state), 384.f, float(pix / 384) + rnd(state)};
    V d = {0, -1, 0};
    float direct = 0, total = 0;
    int b = 0;
    for (;;) {
        // Woodcock tracking with unit majorant in density space.
        p = p + d * (-logf(rnd(state)) / tau);
        if (outside(p))
            break;
        if (rnd(state) >= tex3D<float>(field, p.x, p.y, p.z))
            continue;
        ++b;
        float v = 1 + g * g - 2 * g * dot(d, sun);
        float phase = .0795774715f * (1 - g * g) * rsqrtf(v) / v;
        // Next-event estimation with ratio tracking and roulette below 0.2.
        V q = p;
        float tr = 1;
        while (true) {
            q = q + sun * (-logf(rnd(state)) / tau);
            if (outside(q))
                break;
            tr *= 1 - tex3D<float>(field, q.x, q.y, q.z);
            if (tr < .2f) {
                if (rnd(state) > tr * 5.f) {
                    tr = 0;
                    break;
                }
                tr = .2f;
            }
        }
        total += phase * tr;
        if (b == 1)
            direct = total;
        d = scatter(d, state, g);
    }
    float a = (b > 0), count = b;
    // A warp covers 32 independent paths through one pixel.
    for (int i = 16; i; i >>= 1) {
        direct += __shfl_down_sync(~0u, direct, i);
        total += __shfl_down_sync(~0u, total, i);
        a += __shfl_down_sync(~0u, a, i);
        count += __shfl_down_sync(~0u, count, i);
    }
    if (!(threadIdx.x & 31)) {
        float4 v = out[pix];
        out[pix] = make_float4(v.x + total, v.y + direct, v.z + a, v.w + count);
    }
}
"""


DEFAULT_SUN = (-0.5826, 0.766, 0.2717)


def trace(density, batches, tau, *, below=False, sun=DEFAULT_SUN):
    if density.shape != (384, 384, 384) or not (
        0 <= density.min() and density.max() <= 1
    ):
        raise ValueError("Expected 384 cubed samples with density in [0, 1]")
    if not np.isfinite(tau) or tau <= 0 or batches < 1:
        raise ValueError("Expected positive optical thickness and batch count")
    direction = np.array(sun, dtype=np.float32, copy=True)
    length = np.linalg.norm(direction)
    if direction.shape != (3,) or not np.isfinite(length) or length == 0:
        raise ValueError("Expected a finite nonzero sun direction")
    direction /= length
    if below:
        # Reflect both the medium and the light to retain the world-space
        # sun direction and the same Z,X pixel coordinates for either view.
        density = density[:, ::-1, :]
        direction[1] *= -1
    arr = tx.CUDAarray(
        tx.ChannelFormatDescriptor(32, 0, 0, 0, rt.cudaChannelFormatKindFloat),
        384,
        384,
        384,
    )
    arr.copy_from(np.ascontiguousarray(density, dtype=np.float32))
    tex = tx.TextureObject(
        tx.ResourceDescriptor(rt.cudaResourceTypeArray, cuArr=arr),
        tx.TextureDescriptor(
            (rt.cudaAddressModeClamp,) * 3,
            rt.cudaFilterModeLinear,
            rt.cudaReadModeElementType,
        ),
    )
    kernel = cp.RawKernel(KERNEL, "trace", options=("--use_fast_math",))
    out = cp.zeros((384, 384, 4), cp.float32)
    for i in range(batches):
        out.fill(0)
        for j in range(32):
            seed = np.random.SeedSequence([432, i, j]).generate_state(1)[0]
            kernel(
                (384 * 384 // 4,),
                (128,),
                (tex, out, seed, np.float32(tau), np.float32(0.877), *direction),
            )
        yield out.get() / 1024


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("volume", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--batches", type=int, default=32)
    parser.add_argument("--below", action="store_true", help="Look up from Y=0")
    parser.add_argument(
        "--sun", type=float, nargs=3, default=DEFAULT_SUN, metavar=("X", "Y", "Z")
    )
    parser.add_argument(
        "--tau",
        type=float,
        default=0.194,
        help="Optical thickness per voxel at unit density",
    )
    args = parser.parse_args()
    image = np.stack(
        list(
            trace(
                np.load(args.volume, mmap_mode="r"),
                args.batches,
                args.tau,
                below=args.below,
                sun=args.sun,
            )
        )
    )
    np.save(args.output, image)
