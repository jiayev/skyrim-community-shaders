import importlib.util
import json
import struct
import tempfile
import unittest
from pathlib import Path


@unittest.skipUnless(importlib.util.find_spec("numpy"), "NumPy is required by the column map packer")
class ColumnWeatherMapTests(unittest.TestCase):
    def test_optional_ceiling_round_trip(self):
        import numpy as np

        tool = Path(__file__).resolve().parents[1] / "tools" / "bake-column-weather-map.py"
        spec = importlib.util.spec_from_file_location("bake_column_map", tool)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        footprint = np.array([[0.5, 0.0, 1.0]])
        depth = np.full_like(footprint, 2850.0)
        billow = np.full_like(footprint, 0.5)
        cases = (
            ("column-v1", None, [0.0, 0.0, 0.0]),
            ("column-v2", np.array([[5700.0, 5700.0, 1000.0]]), [0.25, 0.0, 0.0]),
        )
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory)
            for encoding, ceiling, expected_room in cases:
                with self.subTest(encoding=encoding):
                    module.pack(output, [900, 300], footprint, depth, billow, ceiling=ceiling)
                    metadata = json.loads((output / "Weather.json").read_text(encoding="utf-8"))
                    self.assertEqual(metadata["encoding"], encoding)
                    dds = (output / "Weather.dds").read_bytes()
                    self.assertEqual(struct.unpack_from("<2I", dds, 12), (1, 3))
                    pixels = np.frombuffer(dds, "<f2", offset=148).reshape(3, 4)
                    np.testing.assert_array_equal(pixels[:, :3], [[0.5, 0.25, 0.25], [0, 0, 0], [1, 0.5, 0.5]])
                    np.testing.assert_array_equal(pixels[:, 3], expected_room)
