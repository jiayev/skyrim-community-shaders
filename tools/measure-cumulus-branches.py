"""Measure changes in cloud surface orientation across scales (see cumulus-branches.md).

Input arrays are 192^3 density samples spaced two original voxels apart.
For --necks, 384^3 native samples are also accepted (see cumulus-necks.md).
Use --extinction for CS extinction fields. WDAS densities need no rescaling.
"""

import argparse
import csv
from pathlib import Path
import sys

import numpy as np
from scipy import ndimage


COLUMNS = (
    "sigma area matched mean_angle over45 over75 over90 mean_positive_height "
    "protruding recessed tip_angle neutral_angle hollow_angle"
).split()


def interior_components(mask):
    """Label wet components and exclude all sizes that touch a crop face."""
    labels, _ = ndimage.label(mask, np.ones((3, 3, 3)))
    sizes = np.bincount(labels.ravel())
    sizes[0] = 0
    for axis in range(3):
        sizes[np.take(labels, [0, -1], axis=axis)] = 0
    return labels, sizes


def connected_mask(volume, extinction=False, *, native=False):
    size = 384 if native else 192
    if volume.shape != (size,) * 3 or not np.isfinite(volume).all():
        raise ValueError(f"Expected a finite {size} cubed density array")
    # Compare both resolutions against the same extinction reference.
    samples = volume[::2, ::2, ::2] if native else volume
    scale = (
        np.percentile(samples[samples > 0], 99.9)
        if extinction and samples.max() > 0
        else 1
    )
    wet = volume > 0.1 * scale
    labels, islands = interior_components(wet)
    return (wet & (islands[labels] == 0)).astype(np.float32)


def neck_columns(native):
    counts = [f"over{n}" for n in neck_limits(native)]
    return ["radius", *counts, "detached", "remaining", "detached_pct"]


def neck_limits(native):
    return (64, 512, 4096) if native else (8, 64, 512)


def necks(mask, *, native=False):
    """Erode the connected body and count lobes losing every path to a crop face.

    Only dry cells inside the crop are distance sources. Counts at different
    radii describe separate snapshots: a detached lobe can later disappear.
    """
    depth = (
        ndimage.distance_transform_edt(mask)
        if not mask.all()
        else np.full(mask.shape, np.inf)
    )
    for radius in (2, 4, 8, 12, 16, 24):
        core = depth > (radius if native else radius / 2)
        _, sizes = interior_components(core)
        remaining = core.sum()
        detached = sizes.sum()
        yield [
            radius,
            *((sizes > n).sum() for n in neck_limits(native)),
            detached,
            remaining,
            100 * detached / remaining if remaining else np.nan,
        ]


def sample(field, points):
    return ndimage.map_coordinates(field, points, order=1, mode="nearest")


def normal(field, points):
    # The gradient of wet occupancy points inward.
    axes = np.eye(3, dtype=np.float32)[:, :, None]
    delta = 0.5 * np.array(
        [sample(field, points - e) - sample(field, points + e) for e in axes]
    )
    length = np.linalg.norm(delta, axis=0)
    return delta / np.maximum(length, 1e-7), length


def crossings(field, margin):
    positions = []
    for axis in range(3):
        p = np.array(np.where(np.diff(field > 0.5, axis=axis)))
        p = p[:, (p.min(0) > margin + 1) & (p.max(0) < field.shape[0] - margin - 2)]
        a = field[tuple(p)]
        p[axis] += 1
        b = field[tuple(p)]
        p = p.astype(np.float32)
        p[axis] -= (b - 0.5) / (b - a)
        positions.append(p)
    return np.hstack(positions)


def measure(mask, sigma):
    # Fine lattice spacing is 2 original voxels. Coarse spacing is 4.
    fine = ndimage.gaussian_filter(mask, sigma / 2, truncate=3)
    pooled = mask.reshape(96, 2, 96, 2, 96, 2).mean((1, 3, 5))
    coarse = ndimage.gaussian_filter(pooled, sigma, truncate=3)
    p = crossings(fine, 4 * sigma)
    n, _ = normal(fine, p)
    # Correct the area bias of counting crossings in three directions.
    weights = 1 / np.maximum(abs(n).sum(0), 1)
    c = (p - 0.5) * 0.5
    q, length = normal(coarse, c)
    angle = np.degrees(np.arccos(np.clip((n * q).sum(0), -1, 1)))
    lo, hi = c - q * (1.7 * sigma), c + q * (1.7 * sigma)
    valid = (
        (sample(coarse, lo) > 0.5)
        & (sample(coarse, hi) < 0.5)
        & (length * sigma > 0.045)
    )
    for _ in range(8):
        mid = (lo + hi) * 0.5
        wet = sample(coarse, mid) > 0.5
        lo, hi = np.where(wet, mid, lo), np.where(wet, hi, mid)
    height = ((c - (lo + hi) * 0.5) * q).sum(0) * 4

    def average(values, subset=True):
        use = valid & subset
        return np.average(values[use], weights=weights[use]) if use.any() else np.nan

    return [
        sigma,
        weights.sum(),
        np.average(valid, weights=weights) if weights.size else np.nan,
        average(angle),
        average(angle > 45),
        average(angle > 75),
        average(angle > 90),
        average(np.maximum(height, 0)),
        average(height > sigma),
        average(height < -sigma),
        average(angle, height > sigma),
        average(angle, abs(height) <= sigma),
        average(angle, height < -sigma),
    ]


FORK_COLUMNS = (
    "sigma root_sigma tip_sigma volume_sigma3 tips shared shared3 interior_tips "
    "interior_shared interior_shared3 roots forks max_tips"
).split()


def support(mask, sigma):
    """Return the wet mask, smooth parent and distance past the parent interface."""
    step = sigma / 2
    wet = ndimage.gaussian_filter(mask, step, truncate=3) > 0.5
    pooled = mask.reshape(96, 2, 96, 2, 96, 2).mean((1, 3, 5))
    coarse = ndimage.gaussian_filter(pooled, sigma, truncate=3)
    body = (
        ndimage.affine_transform(
            coarse,
            np.diag([0.5] * 3),
            offset=-0.25,
            output_shape=wet.shape,
            order=1,
            mode="nearest",
        )
        > 0.5
    )
    if not body.any():
        raise ValueError("No supporting surface at this scale")
    return wet, coarse, ndimage.distance_transform_edt(~body) - 0.5


def forks(mask, sigma):
    """Count separate tips that merge when the offset from the coarse body decreases."""
    step = sigma / 2
    wet, _, distance = support(mask, sigma)

    def regions(offset):
        return ndimage.label(wet & (distance >= offset * step), np.ones((3,) * 3))

    for root in (0.5, 1.0):
        base, n = regions(root)
        for tip in (1.5, 2.0, 2.5):
            labels, m = regions(tip)
            cut = np.unique(
                np.concatenate(
                    [np.take(labels, [0, -1], axis=j).ravel() for j in range(3)]
                )
            )
            size = np.bincount(labels.ravel(), minlength=m + 1)
            size[0] = 0
            # Nested masks guarantee that every tip belongs to exactly one root.
            indices = np.flatnonzero(labels)
            parent = np.zeros(m + 1, dtype=np.int32)
            parent[labels.ravel()[indices]] = base.ravel()[indices]
            for minimum in (0.5, 2.0):
                keep = size >= minimum * step**3
                count = np.bincount(parent[keep], minlength=n + 1)
                siblings = count[parent]
                interior = keep.copy()
                interior[cut] = False
                yield [
                    sigma,
                    root,
                    tip,
                    minimum,
                    keep.sum(),
                    (keep & (siblings >= 2)).sum(),
                    (keep & (siblings >= 3)).sum(),
                    interior.sum(),
                    (interior & (siblings >= 2)).sum(),
                    (interior & (siblings >= 3)).sum(),
                    (count > 0).sum(),
                    (count >= 2).sum(),
                    count.max(),
                ]


PAIR_COLUMNS = (
    "sigma cut neighbor_cut separation horizontal spread tilt normal_angle height"
).split()


def pairs(mask, sigma):
    """Measure each tip against its closest sibling. Mutual choices count twice."""
    step = sigma / 2
    wet, coarse, distance = support(mask, sigma)
    roots, _ = ndimage.label(wet & (distance >= step * 0.5), np.ones((3,) * 3))
    tips, _ = ndimage.label(wet & (distance >= step * 2), np.ones((3,) * 3))
    counts = np.bincount(tips.ravel())
    groups = {}
    for i, box in enumerate(ndimage.find_objects(tips), 1):
        if counts[i] < step**3 * 0.5:
            continue
        points = np.argwhere(tips[box] == i) + [s.start for s in box]
        heights = distance[tuple(points.T)]
        lower, upper = np.percentile(heights, [30, 70])
        base = points[heights <= lower].mean(0)
        end = points[heights >= upper].mean(0)
        axis = normal(coarse, ((base - 0.5) * 0.5)[:, None])[0][:, 0]
        cut = any(s.start == 0 or s.stop == n for s, n in zip(box, mask.shape))
        group = roots[tuple(points[0])]
        groups.setdefault(group, []).append((end, base, axis, cut, heights.max()))

    def angle(a, b):
        length = np.linalg.norm(b)
        return (
            np.degrees(np.arccos(np.clip(np.dot(a, b) / length, -1, 1)))
            if length > 0
            else np.nan
        )

    for group in groups.values():
        if len(group) < 2:
            continue
        for i, (end, base, axis, cut, height) in enumerate(group):
            separation, j = min(
                (np.linalg.norm(end - other[0]), j)
                for j, other in enumerate(group)
                if j != i
            )
            neighbor, origin, direction, clipped, _ = group[j]
            yield [
                sigma,
                int(cut),
                int(clipped),
                2 * separation,
                2 * np.linalg.norm((end - neighbor)[[0, 2]]),
                2 * (separation - np.linalg.norm(base - origin)),
                angle(axis, end - base),
                angle(axis, direction),
                2 * height,
            ]


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("volumes", nargs="+", type=Path)
    parser.add_argument("--extinction", action="store_true")
    parser.add_argument(
        "--native", action="store_true", help="Use 384 cubed inputs with --necks"
    )
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument(
        "--necks", action="store_true", help="Measure connections after inward erosion"
    )
    mode.add_argument(
        "--pairs", action="store_true", help="Measure nearest siblings with Y up"
    )
    mode.add_argument(
        "--forks",
        action="store_true",
        help="Count tips sharing a root instead of measuring normals",
    )
    args = parser.parse_args()
    if args.native and not args.necks:
        parser.error("--native requires --necks")
    output = csv.writer(sys.stdout, lineterminator="\n")
    columns = (
        neck_columns(args.native)
        if args.necks
        else PAIR_COLUMNS
        if args.pairs
        else FORK_COLUMNS
        if args.forks
        else COLUMNS
    )
    output.writerow(["crop", *columns])
    for path in args.volumes:
        mask = connected_mask(
            np.load(path).astype(np.float32, copy=False),
            args.extinction,
            native=args.native,
        )
        if args.necks:
            for row in necks(mask, native=args.native):
                output.writerow([path.stem, *row])
        elif args.forks or args.pairs:
            evaluate = pairs if args.pairs else forks
            for sigma in (6, 12):
                for row in evaluate(mask, sigma):
                    output.writerow([path.stem, *row])
        else:
            for sigma in (3, 6, 12):
                output.writerow([path.stem, *measure(mask, sigma)])
