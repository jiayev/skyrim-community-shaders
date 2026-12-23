"""Bake the weather cloud DDS files from a seed and analytic profiles.

Requires NumPy and SciPy. No external textures or presets are used.
"""

import argparse
from pathlib import Path
import struct

import numpy as np
from scipy import fft, ndimage
from scipy.interpolate import PchipInterpolator
from scipy.spatial import cKDTree


SIZE = 128


def dds(path, mips, dxgi_format, volume):
    first = mips[0]
    height, width = first.shape[-3:-1] if first.ndim == (4 if volume else 3) else first.shape[-2:]
    depth = first.shape[0] if volume else 1
    pixel_size = first.dtype.itemsize * (1 if first.ndim == (3 if volume else 2) else first.shape[-1])
    flags = 0x100F | (0x800000 if volume else 0) | (0x20000 if len(mips) > 1 else 0)
    caps = 0x1000 | (0x400008 if len(mips) > 1 else 0)
    header = (124, flags, height, width, width * pixel_size, depth if volume else 0, len(mips), *([0] * 11),
              32, 4, int.from_bytes(b"DX10", "little"), 0, 0, 0, 0, 0,
              caps, 0x200000 if volume else 0, 0, 0, 0, dxgi_format, 4 if volume else 3, 0, 1, 0)
    path.write_bytes(b"DDS " + struct.pack("<36I", *header) + b"".join(level.tobytes() for level in mips))


def mip_chain(noise):
    noise = np.clip(noise * 255, 0, 255)
    levels = []
    while True:
        levels.append(np.rint(noise).astype("u1"))
        size = noise.shape[0] // 2
        if size == 0:
            return levels
        noise = noise.reshape(size, 2, size, 2, size, 2, *noise.shape[3:]).mean(axis=(1, 3, 5))


def worley(rng):
    # The largest cells form the cloud lobes. Finer octaves erode their
    # contours, down to the sampling limit of the volume.
    axis = (np.arange(SIZE) + 0.5) / SIZE
    points = np.stack(np.meshgrid(axis, axis, axis, indexing="ij"), -1).reshape(-1, 3)
    noise = np.zeros(len(points), dtype="f4")
    for octave in range(7):
        cells = 1 << octave
        lattice = np.indices((cells,) * 3).reshape(3, -1).T
        seeds = (lattice + rng.random(lattice.shape)) / cells
        distance, _ = cKDTree(seeds, boxsize=1.0).query(points, workers=-1)
        noise -= 0.57 ** octave * np.square(distance * cells)
    noise = (noise - noise.mean()) * (0.161 / noise.std()) + 0.548
    return noise.reshape((SIZE,) * 3)


def cumulus_lobes(seed):
    """Pack a periodic union of rounded caps into the curl texture's alpha."""
    # Sample radius before rejection so wide lobes exclude more neighbours.
    # Allow some overlap at the roots and leave room for small lobes in gaps.
    period = 7.0
    rng = np.random.default_rng(seed)
    candidates = rng.uniform(0, period, (1550, 3))
    radii = rng.uniform(0.238, 0.575, len(candidates))
    centres = np.empty_like(candidates)
    sizes = np.empty_like(radii)
    count = 0
    for p, r in zip(candidates, radii):
        delta = centres[:count] - p
        delta -= period * np.rint(delta / period)
        separation = 0.79 * (sizes[:count] + r)
        if np.any(np.sum(delta * delta, axis=1) < separation * separation):
            continue
        centres[count], sizes[count] = p, r
        count += 1

    # The quadratic (r² - d²) / r has the same slope at every sphere's
    # surface. Rasterize only its support above the dry floor, wrapping
    # indices after computing distances so seam-crossing caps stay round.
    floor = -0.65
    step = period / SIZE
    field = np.full((SIZE,) * 3, floor, dtype="f4")
    for p, r in zip(centres[:count], sizes[:count]):
        span = int(np.ceil(np.sqrt(r * (r - floor)) / step))
        cells = np.floor(p[:, None] / step).astype(int) + np.arange(-span, span + 1)
        dz, dy, dx = ((cells + 0.5) * step - p[:, None]) ** 2
        distance_sq = dz[:, None, None] + dy[None, :, None] + dx[None, None, :]
        region = np.ix_(*(cells % SIZE))
        field[region] = np.maximum(field[region], r - distance_sq / r)
    # CumulusTowerTravel decodes this range. Alpha one is reserved for
    # previously baked curl textures without a lobe field.
    return 0.5 + 0.72 * field


def curl(rng, seed=77237):
    # Differentiate a periodic random vector potential in Fourier space.
    # The curl is divergence-free before quantization.
    k = np.fft.fftfreq(SIZE) * SIZE
    kz, ky, kx = np.meshgrid(k, k, k, indexing="ij", sparse=True)
    radius_sq = kx * kx + ky * ky + kz * kz
    spectrum = (1.0 + radius_sq) ** -1.36 * np.exp(-(radius_sq / 45**2) ** 2)
    axes = (0, 1, 2)
    potential = np.fft.fftn(rng.standard_normal((SIZE, SIZE, SIZE, 3)), axes=axes)
    ax, ay, az = np.moveaxis(potential, -1, 0)
    components = (ky * az - kz * ay, kz * ax - kx * az, kx * ay - ky * ax)
    velocity = np.stack([np.fft.ifftn(1j * spectrum * c, axes=axes).real for c in components], axis=-1)
    result = np.empty((SIZE, SIZE, SIZE, 4), dtype="f4")
    result[..., :3] = 0.5 + velocity * (0.041 / velocity.std())
    result[..., 3] = cumulus_lobes(seed)
    return result


def smooth(a, b, x):
    t = np.clip((x - a) / (b - a), 0.0, 1.0)
    return t * t * (3.0 - 2.0 * t)


def convective_transport():
    """Bake a dimensionless, horizontally periodic moist boundary layer.

    RGB holds the memory-weighted upstream displacement. A holds the mixed
    fraction of boundary-layer air. No cloud surface is stored in this volume.
    """
    size, levels, frames = 64, 32, 24
    dt, stride, warmup, overlap = 0.62, 4, 112, 8
    grid = np.indices((size,) * 3, dtype="f4")
    z = grid[0]
    velocity = np.zeros_like(grid)
    departure = np.zeros_like(grid)
    heat = np.zeros_like(z)
    moisture = np.zeros_like(z)
    base = np.exp(-0.5 * ((z - 5) / 2.8) ** 2)
    lid = smooth(42, 57, z)
    sponge = 1.0 - 0.32 * np.maximum(lid, 1 - smooth(0, 4, z))
    rng = np.random.default_rng(9127)

    # Spatially continuous heat and moisture fluxes. Adjacent updrafts share
    # the same air, return circulation, pressure solve and saturation physics.
    def surface_flux():
        noise = rng.standard_normal((size, size)).astype("f4")
        large = ndimage.gaussian_filter(noise, 4.6, mode="wrap")
        small = ndimage.gaussian_filter(noise, 1.7, mode="wrap")
        return large / large.std() + 0.37 * small / small.std()

    steady, cosine, sine = (surface_flux() for _ in range(3))
    saturation = 0.48 - 0.17 * smooth(3, 42, z)
    stability = 0.0016 + 0.051 * lid
    k = (fft.fftfreq(size) * (2 * np.pi)).astype("f4")
    k[size // 2] = 0.0
    waves = np.meshgrid(k, k, k[:size // 2 + 1], indexing="ij", sparse=True)
    k2 = sum(component ** 2 for component in waves)
    inv_k2 = np.divide(1, k2, out=np.zeros_like(k2), where=k2 > 0)
    heights = slice(1, size, size // levels)
    samples = []
    for step in range(warmup + (frames + overlap) * stride):
        phase = 2 * np.pi * step / (frames * stride)
        flux = np.tanh(0.6 * steady + 0.85 * (np.cos(phase) * cosine + np.sin(phase) * sine)).astype("f4")
        moisture += 0.23 * base * (0.70 + 0.24 * flux) * (1.0 - moisture)
        heat += 0.18 * base * (flux - heat)
        buoyancy = 0.17 * heat + 0.10 * np.maximum(moisture - saturation, 0)
        velocity[0] += dt * (buoyancy - buoyancy.mean(axis=(1, 2), keepdims=True))
        backstep = -dt * velocity
        back = grid + backstep

        def advect(field):
            return ndimage.map_coordinates(field, back, order=1, mode="grid-wrap")

        # Keep sharp moisture gradients with a bounded semi-Lagrangian
        # predictor/corrector. Vertical displacement cools a rising parcel
        # relative to the background, more rapidly in the stable upper layer.
        moved = advect(moisture)
        reverse = ndimage.map_coordinates(moved, grid - backstep, order=1, mode="grid-wrap")
        moisture = np.clip(advect(moisture + 0.5 * (moisture - reverse)), 0, 1) * (1.0 - 0.13 * lid)
        heat = (advect(heat) - dt * stability * velocity[0]) * 0.995
        departure = (np.stack([advect(d) for d in departure]) + backstep) * np.exp(-dt / 17.0).astype("f4")
        # Helmholtz projection on the shared volume. Vertical absorbing
        # margins isolate the working layer from the periodic FFT boundary.
        spectrum = fft.rfftn(np.stack([advect(u) for u in velocity]) * sponge, axes=(1, 2, 3), workers=3)
        pressure = sum(component * u for component, u in zip(waves, spectrum)) * inv_k2
        for axis, component in enumerate(waves):
            spectrum[axis] -= component * pressure
        velocity = fft.irfftn(spectrum, axes=(1, 2, 3), workers=3)
        if step >= warmup and (step - warmup) % stride == 0:
            # Source offsets are measured in fundamental horizontal periods
            # and fractions of the 54-cell vertical working layer.
            dz, dy, dx = departure[:, heights]
            field = np.stack((dx / size, dy / size, -dz / 54, moisture[heights]), axis=-1)
            samples.append(field)

    # Blend transported quantities over an overlap before quantization. The
    # two ends of the loop are consecutive states of the same integration.
    result = np.stack(samples[:frames])
    for i in range(overlap):
        w = smooth(0, overlap - 1, i)
        result[i] = (1 - w) * samples[frames + i] + w * samples[i]
    # The runtime maps the nominal shell onto simulation levels 3 through 57.
    result[..., :3] = 0.5 + result[..., :3] * np.array([1.5, 1.5, 0.85], dtype="f4")
    return np.rint(255 * np.clip(result, 0, 1)).astype("u1").reshape(-1, size, size, 4)


def cloud_profiles():
    # Nominal depth, condensate extinction, erosion width, world noise period,
    # and whether the coverage curve follows the interpolated type height.
    low = [
        (800, .0015, .14, 2300, True),
        (2600, .012, .03, 2300, True),
        (3700, .012, .03, 2300, True),
        (4700, .012, .03, 2300, True),
        (5700, .006, .03, 2300, False),
        (5700, .006, .03, 2300, False),
    ]
    storm = [
        (9700, .001, .24, 14000, True),
        (9700, .001, .04, 3600, True),
        (9700, .002, .03, 3000, False),
    ]
    # Each pair is (fraction of nominal depth, vertical coverage contribution).
    # Shallow sheets and cumulus taper monotonically above their peak so lower
    # weather coverage shrinks cloud height into rounded domes instead of walls.
    # Deep convective towers (low[4..5] and storm_core) retain an entrained
    # mid-column waist beneath a swelling bulbous cauliflower crown while
    # staying below 0.92 so 3D Worley and Alligator billows carve deeply.
    stratus = ((.02, 0), (.09, .24), (.19, .72), (.29, .95), (.40, .93),
               (.55, .72), (.70, .42), (.85, .16), (.98, 0))
    cumulus = ((.018, 0), (.040, .16), (.075, .74), (.115, .97), (.18, .96),
               (.30, .86), (.48, .66), (.68, .38), (.84, .16), (.975, 0))
    storm_core = ((.14, .90), (.30, .82), (.48, .86), (.64, .91), (.76, .88),
                  (.84, .74), (.90, .48), (.95, .20), (.99, 0))
    profiles = (
        [
            stratus,
            cumulus,
            cumulus,
            ((.14, .92), (.32, .81), (.50, .72), (.68, .66), (.80, .50), (.90, .26), (.975, 0)),
            ((.14, .90), (.30, .79), (.48, .77), (.66, .85), (.76, .82), (.85, .58), (.93, .25), (.985, 0)),
            ((.14, .90), (.30, .80), (.46, .83), (.62, .91), (.74, .86), (.84, .62), (.925, .27), (.985, 0)),
        ],
        [
            ((.55, 0), (.62, .42), (.68, .80), (.72, .84), (.77, .46), (.81, 0)),
            ((.48, 0), (.57, .48), (.66, .86), (.73, .85), (.78, .44), (.825, 0)),
            storm_core,
        ],
    )
    base_rises = ((None, None, None, .098, .10, .10), (None, None, .10))
    atlas = np.zeros((2, SIZE + 1, 2 * SIZE, 4), dtype="<f2")
    for layer, entries in enumerate((low, storm)):
        layer_depth = max(entry[0] for entry in entries)
        height = np.linspace(0, layer_depth, SIZE)
        curves = [PchipInterpolator(*np.array(knots).T) for knots in profiles[layer]]
        for column, angle in enumerate(np.linspace(0, len(entries) - 1, SIZE), start=SIZE):
            i = int(angle)
            j = min(i + 1, len(entries) - 1)
            blend = angle - i
            depth, extinction, width, wavelength = (1 - blend) * np.array(entries[i][:4]) + blend * np.array(entries[j][:4])
            coverage = np.zeros(SIZE)
            density = np.zeros(SIZE)
            for key, weight in ((i, 1 - blend), (j, blend)):
                h = height / (depth if entries[key][4] else entries[key][0])
                curve = curves[key]
                contour = curve(np.clip(h, curve.x[0], curve.x[-1]))
                rise = base_rises[layer][key]
                if rise is not None:
                    base = .92 * smooth(.012 if layer == 0 else .016, rise, h)
                    top_blend = smooth(rise, max(.22, rise + .04), h)
                    contour = base + top_blend * (contour - base)
                coverage += weight * contour
                if layer == 1 and key == 2:
                    scale = np.ones(SIZE)
                elif layer == 0 and key == 0:
                    scale = smooth(0.0, 0.45, h) * (1.0 - 0.25 * smooth(0.80, 1.0, h))
                else:
                    scale = np.minimum(height / depth, 1.0)
                density += weight * scale
            coverage = np.rint(255 * np.clip(coverage, 0, 1)) / 255
            atlas[layer, :SIZE, column, 0] = coverage
            atlas[layer, :SIZE, column, 1] = density
            last = np.flatnonzero(coverage)[-1]
            atlas[layer, SIZE, column] = (extinction, min((last + 2) / (SIZE - 1), 1), width, wavelength / 100)
        atlas[layer, 0, SIZE:SIZE + len(entries), 2] = [entry[3] / 100 for entry in entries]

    # The signed portion of low cloud type smoothly deepens stratus into a thick
    # diffuse rain deck (nimbostratus), spanning 0.8 to 5.6 km nominal depth
    # with ragged pannus blending continuously into the main underside.
    low_height = np.linspace(0, low[-1][0], SIZE)
    stratus_curve = PchipInterpolator(*np.array(stratus).T)
    stratus_meta = atlas[0, SIZE, SIZE].astype(float)
    for column in range(SIZE):
        weight = min(1.0, (SIZE - column) / (SIZE - 1))
        depth = low[0][0] + weight * (low[-1][0] - low[0][0])
        h = low_height / depth
        st_cov = stratus_curve(np.clip(h, stratus_curve.x[0], stratus_curve.x[-1]))
        st_den = smooth(0.0, 0.45, h) * (1.0 - 0.25 * smooth(0.80, 1.0, h))
        deck = smooth(.06, .24, h) * (1.0 - smooth(.70, .985, h))
        pannus = smooth(.015, .065, h) * (1.0 - smooth(.09, .20, h))
        rain_cov = np.maximum(.98 * deck, .56 * pannus)
        rain_den = np.clip(smooth(.05, .38, h) * (1.0 - .50 * smooth(.65, .985, h)) + .18 * pannus, 0.0, 1.0)
        coverage = (1.0 - weight) * st_cov + weight * rain_cov
        coverage = np.rint(255 * np.clip(coverage, 0.0, 1.0)) / 255
        atlas[0, :SIZE, column, 0] = coverage
        atlas[0, :SIZE, column, 1] = (1.0 - weight) * st_den + weight * rain_den
        support = min((np.flatnonzero(coverage)[-1] + 2) / (SIZE - 1), 1.0)
        atlas[0, SIZE, column] = ((1.0 - weight) * stratus_meta[0] + weight * .005, support,
                                  (1.0 - weight) * stratus_meta[2] + weight * .15, 23)

    # The signed portion of storm type (A in [-1, 0)) stores rooted developing
    # cumulonimbus cores whose nominal top grows smoothly from 3.6 km (col 127,
    # inside a congestus parent) to 9.7 km (col 0, bit-identical to A = +1).
    storm_height = np.linspace(0, storm[-1][0], SIZE)
    core_curve = PchipInterpolator(*np.array(storm_core).T)
    for column in range(SIZE):
        t = (SIZE - 1 - column) / (SIZE - 1)
        depth = 3600.0 + t * (storm[-1][0] - 3600.0)
        h = storm_height / depth
        contour = core_curve(np.clip(h, core_curve.x[0], core_curve.x[-1]))
        base = .92 * smooth(.016, .10, h)
        top_blend = smooth(.10, .22, h)
        contour = base + top_blend * (contour - base)
        coverage = np.rint(255 * np.clip(contour, 0.0, 1.0)) / 255
        atlas[1, :SIZE, column, 0] = coverage
        atlas[1, :SIZE, column, 1] = 1.0
        last = np.flatnonzero(coverage)[-1]
        atlas[1, SIZE, column] = (storm[2][1], min((last + 2) / (SIZE - 1), 1.0), storm[2][2], storm[2][3] / 100)
    return atlas.reshape(2 * (SIZE + 1), 2 * SIZE, 4)


def update_low_coverage(path, profiles):
    data = path.read_bytes()
    if (len(data) != 148 + 2 * (SIZE + 1) * 2 * SIZE * 4 * 2
            or data[:4] != b"DDS "
            or struct.unpack_from("<2I", data, 12) != (2 * (SIZE + 1), 2 * SIZE)
            or struct.unpack_from("<5I", data, 128) != (10, 3, 0, 1, 0)):
        raise ValueError("Expected a weather cloud profile atlas in R16G16B16A16_FLOAT format")
    original = np.frombuffer(data, "<f2", offset=148).reshape(profiles.shape)
    atlas = original.copy()
    coverage = atlas[:SIZE, SIZE:, 0]
    old_stratus = coverage[:, 0].astype(float)
    types = np.linspace(0.0, 1.0, SIZE)
    weight = 1 - smooth(.29, .40, types)
    ceiling = np.minimum(coverage, profiles[:SIZE, SIZE:, 0])
    reduction = weight * (coverage - ceiling)
    reduced = np.rint(255 * (coverage - reduction)) / 255
    coverage[:] = np.where(reduction > 0, np.minimum(coverage, reduced), coverage)

    # Keep the signed rain transition continuous with the revised stratus.
    stratus_change = coverage[:, 0].astype(float) - old_stratus
    stratus_weight = np.clip((np.arange(SIZE) - 1) / (SIZE - 1), 0, 1)
    rain = atlas[:SIZE, :SIZE, 0]
    delta = stratus_change[:, None] * stratus_weight
    adjusted = np.rint(255 * np.clip(rain + delta, 0, 1)) / 255
    rain[:] = np.where(delta < 0, np.minimum(rain, adjusted), rain)

    for column in range(2 * SIZE):
        prior = np.flatnonzero(original[:SIZE, column, 0])
        support = np.flatnonzero(atlas[:SIZE, column, 0])
        if not np.array_equal(support[-1:], prior[-1:]):
            last = support[-1] if support.size else -2
            atlas[SIZE, column, 1] = min((last + 2) / (SIZE - 1), 1)
    return atlas


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--seed", type=int, default=77237, help="Random seed for the two noise volumes")
    parser.add_argument("--update-low-coverage", type=Path, metavar="ATLAS",
                        help="Tighten low-cloud coverage in an existing profile atlas without regenerating noise")
    parser.add_argument("--profiles-only", action="store_true",
                        help="Write only CloudTypeProfiles.dds without regenerating the 3D noise volumes")
    parser.add_argument("--transport-only", action="store_true", help="Bake only the continuous convective transport field")
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    if args.transport_only:
        dds(args.output / "CloudTransport.dds", [convective_transport()], 28, True)
        return
    profiles = cloud_profiles()
    if args.update_low_coverage:
        profiles = update_low_coverage(args.update_low_coverage, profiles)
    dds(args.output / "CloudTypeProfiles.dds", [profiles], 10, False)
    if args.update_low_coverage or args.profiles_only:
        return
    rng = np.random.default_rng(args.seed)
    dds(args.output / "CloudWorley.dds", mip_chain(worley(rng)), 61, True)
    dds(args.output / "CloudCurl.dds", mip_chain(curl(rng, args.seed)), 28, True)
    dds(args.output / "CloudTransport.dds", [convective_transport()], 28, True)


if __name__ == "__main__":
    main()
