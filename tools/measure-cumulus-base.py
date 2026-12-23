"""Measure cloud bases in 384^3 Z,Y,X volumes with Y up.

Supply WDAS density, or use --extinction for CS samples in inverse km.
See docs/physical-sky/cumulus-base.md for crop selection and interpretation.
"""

import argparse
import csv
from pathlib import Path
import sys

import numpy as np


LAGS = (4, 16, 64, 128)
DEPTHS = (0, 4, 12, 32, 64)
COLUMNS = [
    "kept",
    "h10",
    "h50",
    "h90",
    *(f"delta{lag}_p{p}" for lag in LAGS for p in (50, 90)),
    *(f"rho{d}" for d in DEPTHS),
    "half_steps",
    "half_within64",
    "dry_again64",
    "stdev32_64",
    "wet_length",
    "mean_density",
]


def base_columns(density, cutoff):
    if density.shape != (384,) * 3 or not np.isfinite(density).all():
        raise ValueError("Expected a finite 384 cubed array")
    wet = density > cutoff
    length = wet.sum(axis=1)
    height = wet.argmax(axis=1)
    # Keep substantial chords with room for the 64-sample profile.
    keep = (length >= 96) & (height > 6) & (height < 310)
    keep[:8] = keep[-8:] = False
    keep[:, :8] = keep[:, -8:] = False
    if not keep.any():
        raise ValueError("No eligible bottom-facing columns")
    z, x = np.where(keep)
    y = height[z, x]
    profile = np.stack([density[z, y + step, x] for step in range(65)])
    return length, height, keep, profile


def segments(mask):
    return mask[0].astype(int) + (mask[1:] & ~mask[:-1]).sum(axis=0)


def folds(density):
    # Hold the entry and the population fixed while raising the density level.
    profile = base_columns(density, 0.1)[3]
    for level in (0.1, 0.25, 0.5):
        wet = profile > level
        count = segments(wet)
        persistent = segments(wet[1:] & wet[:-1])
        yield [
            level,
            (count >= 1).mean(),
            (count >= 2).mean(),
            (persistent >= 2).mean(),
            count.mean(),
        ]


def measure(density, cutoff):
    length, height, keep, profile = base_columns(density, cutoff)
    row = [keep.mean(), *np.percentile(height[keep], (10, 50, 90))]
    for lag in LAGS:
        deltas = []
        for h, valid in ((height, keep), (height.T, keep.T)):
            pairs = valid[lag:] & valid[:-lag]
            deltas.append(abs(h[lag:] - h[:-lag])[pairs])
        differences = np.concatenate(deltas)
        row.extend(
            np.percentile(differences, (50, 90)) if differences.size else [np.nan] * 2
        )
    dense = profile > 0.5
    reached = dense.any(axis=0)
    return [
        *row,
        *profile[list(DEPTHS)].mean(axis=1),
        np.median(dense.argmax(axis=0)[reached]) if reached.any() else np.nan,
        reached.mean(),
        (profile[1:] <= cutoff).any(axis=0).mean(),
        profile[32:].std(axis=0).mean(),
        length.mean(),
        density.mean(),
    ]


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("volumes", nargs="+", type=Path)
    parser.add_argument("--extinction", action="store_true")
    parser.add_argument("--folds", action="store_true", help="Count separate wet runs")
    args = parser.parse_args()
    writer = csv.writer(sys.stdout, lineterminator="\n")
    if args.folds:
        writer.writerow(
            ["crop", "level", "reached", "multiple", "multiple_two_voxels", "segments"]
        )
    else:
        writer.writerow(["crop", "cutoff", *COLUMNS])
    for path in args.volumes:
        density = np.load(path).astype(np.float32, copy=False)
        if args.extinction:
            density /= 57.75
        if args.folds:
            for row in folds(density):
                writer.writerow([path.stem, *row])
        else:
            for threshold in (0.05, 0.1, 0.25):
                writer.writerow([path.stem, threshold, *measure(density, threshold)])
