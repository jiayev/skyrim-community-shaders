"""Pack a painted low-cloud map and its optional undiluted ascent ceiling."""

import argparse
import json
import struct
from pathlib import Path

import numpy as np


MAX_DEPTH = 5700.0


def pack(output, span, footprint, height, billow, origin=(0, 0), ceiling=None):
    fields = (footprint, height, billow) if ceiling is None else (footprint, height, billow, ceiling)
    if any(field.ndim != 2 or field.shape != footprint.shape for field in fields):
        raise ValueError("Column fields must be 2D arrays with identical dimensions.")
    if not all(np.isfinite(field).all() for field in fields):
        raise ValueError("Column fields must contain finite values.")
    if not all(1 <= size <= 16384 for size in footprint.shape):
        raise ValueError("A D3D11 texture dimension must be in [1, 16384].")
    height = np.clip(height, 0, MAX_DEPTH) / MAX_DEPTH
    room = np.zeros_like(height) if ceiling is None else np.maximum(np.clip(ceiling, 0, MAX_DEPTH) / MAX_DEPTH - height, 0)
    footprint = np.where(height > 0, np.clip(footprint, 0, 1), 0)
    pixels = np.stack((footprint, footprint * height, footprint * np.clip(billow, 0, 1),
                       footprint * room), axis=-1).astype("<f2")
    rows, cols = footprint.shape
    header = struct.pack("<7I11I", 124, 0x100F, rows, cols, cols * 8, 0, 1, *([0] * 11))
    header += struct.pack("<2I4s5I", 32, 4, b"DX10", 0, 0, 0, 0, 0)
    header += struct.pack("<5I", 0x1000, 0, 0, 0, 0)
    header += struct.pack("<5I", 10, 3, 0, 1, 0)  # RGBA16F Texture2D
    output.mkdir(parents=True, exist_ok=True)
    (output / "Weather.dds").write_bytes(b"DDS " + header + pixels.tobytes())
    metadata = {"encoding": "column-v1" if ceiling is None else "column-v2", "spanMeters": span, "originMeters": origin, "ordinaryAddress": "finite"}
    (output / "Weather.json").write_text(json.dumps(metadata, indent=2) + "\n", encoding="utf-8")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path, help="Directory for Weather.dds and Weather.json")
    parser.add_argument("--span", nargs=2, type=float, default=(12000, 12000), metavar=("X", "Y"))
    parser.add_argument("--origin", nargs=2, type=float, default=(0, 0), metavar=("X", "Y"),
                        help="Map centre in wind-relative world metres")
    parser.add_argument("--input", required=True, type=Path, help="NPZ containing footprint, heightMeters, billow and optionally ceilingMeters above the same base")
    args = parser.parse_args()
    if not all(1 <= axis <= 4e7 for axis in args.span):
        parser.error("Both spans must be in [1, 40000000] metres.")
    if not np.isfinite(args.origin).all():
        parser.error("Both origin coordinates must be finite.")
    with np.load(args.input) as data:
        fields = tuple(data[key] for key in ("footprint", "heightMeters", "billow"))
        ceiling = data.get("ceilingMeters")
    pack(args.output, args.span, *fields, origin=args.origin, ceiling=ceiling)


if __name__ == "__main__":
    main()
