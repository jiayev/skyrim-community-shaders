import statistics
import struct
import unittest
from pathlib import Path


TEXTURE = (Path(__file__).resolve().parents[1] / "features" / "Physical Sky"
           / "Textures" / "PhysicalSky" / "CloudCurl.dds")


class CumulusLobeAssetTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.dds = TEXTURE.read_bytes()
        cls.size = 128
        cls.lobes = cls.dds[151:148 + 4 * cls.size**3:4]

    def test_curl_volume_contains_signed_lobe_field(self):
        self.assertEqual(self.dds[:4], b"DDS ")
        self.assertEqual(struct.unpack_from("<5I", self.dds, 12), (128, 128, 512, 128, 8))
        self.assertEqual(struct.unpack_from("<5I", self.dds, 128), (28, 4, 0, 1, 0))
        self.assertEqual(len(self.dds), 148 + 4 * sum((128 >> level)**3 for level in range(8)))
        # Half intensity is the sphere boundary. Values above .95 select
        # the fallback for older textures with a constant alpha channel.
        self.assertLess(max(self.lobes), 0.95 * 255)
        self.assertLess(min(self.lobes), 0.1 * 255)
        self.assertGreater(max(self.lobes), 0.8 * 255)
        wet = sum(v >= 128 for v in self.lobes) / len(self.lobes)
        self.assertTrue(0.25 < wet < 0.5, wet)

    def test_mixing_caps_stay_centred_across_mips(self):
        # The mixing pass subtracts the same mean at every footprint.
        # Keep the displacement and liquid exchange neutral at coarse LOD.
        offset = 148
        for level in range(8):
            count = (self.size >> level) ** 3
            alpha = self.dds[offset + 3:offset + 4 * count:4]
            with self.subTest(level=level):
                self.assertEqual(len(alpha), count)
                self.assertAlmostEqual(sum(alpha) / (255 * count), 0.389, delta=0.001)
                self.assertLess(max(alpha), 0.95 * 255)
            offset += 4 * count

    def test_lobes_do_not_repeat_at_a_cell_pitch(self):
        # The baked domain spans seven nominal cells. Periodic rows give
        # a strong peak at a full axial step or a diagonal half-step.
        n = self.size
        samples = range(0, n, 8)
        points = [(x, y, z) for z in samples for y in samples for x in samples]

        def shifted(dx, dy, dz):
            return [self.lobes[((z + dz) % n * n + (y + dy) % n) * n + (x + dx) % n]
                    for x, y, z in points]

        reference = shifted(0, 0, 0)
        directions = [(1, 0, 0), (0, 1, 0), (0, 0, 1),
                      (1, 1, 1), (1, 1, -1), (1, -1, 1), (-1, 1, 1)]
        for direction in directions:
            distance = n / 7 if 0 in direction else n / 14
            step = tuple(round(distance * v) for v in direction)
            with self.subTest(step=step):
                self.assertLess(abs(statistics.correlation(reference, shifted(*step))), 0.20)

    def test_wrapped_caps_cross_each_tile_face(self):
        n = self.size
        for axis, stride in enumerate((1, n, n * n)):
            with self.subTest(axis=axis):
                offsets = [i for base in range(0, n**3, stride * n)
                           for i in range(base, base + stride)]

                def step(x):
                    return statistics.mean(abs(self.lobes[i + x * stride] -
                                               self.lobes[i + ((x + 1) % n) * stride])
                                           for i in offsets)

                interior = statistics.mean(step(x) for x in range(0, n - 1, 16))
                seam = step(n - 1)
                self.assertGreater(seam, 0.5 * interior)
                self.assertLess(seam, 1.5 * interior)
