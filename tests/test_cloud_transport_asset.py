import statistics
import struct
import unittest
from pathlib import Path


TEXTURE = (Path(__file__).resolve().parents[1] / "features" / "Physical Sky"
           / "Textures" / "PhysicalSky" / "CloudTransport.dds")


class CloudTransportAssetTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.dds = TEXTURE.read_bytes()

    def test_frame_layout_and_format(self):
        self.assertEqual(self.dds[:4], b"DDS ")
        self.assertEqual(struct.unpack_from("<5I", self.dds, 12), (64, 64, 256, 32 * 24, 1))
        self.assertEqual(struct.unpack_from("<5I", self.dds, 128), (28, 4, 0, 1, 0))
        self.assertEqual(len(self.dds), 148 + 24 * 32 * 64 * 64 * 4)

    def texel(self, frame, z, y, x):
        offset = 148 + ((((frame * 32 + z) * 64 + y) * 64 + x) * 4)
        return self.dds[offset:offset + 4]

    def test_rising_air_retains_more_boundary_layer_moisture(self):
        rising, sinking = [], []
        for frame in range(0, 24, 3):
            for z in range(6, 18, 3):
                for y in range(0, 64, 4):
                    for x in range(0, 64, 4):
                        _, _, lift, moisture = self.texel(frame, z, y, x)
                        if lift > 145:
                            rising.append(moisture)
                        elif lift < 110:
                            sinking.append(moisture)
        self.assertTrue(rising and sinking)
        self.assertGreater(statistics.mean(rising), statistics.mean(sinking))

    def test_loop_seam_is_one_advection_step(self):
        steps = []
        for frame in range(24):
            differences = []
            for z in range(4, 24, 5):
                for y in range(0, 64, 8):
                    for x in range(0, 64, 8):
                        a = self.texel(frame, z, y, x)
                        b = self.texel((frame + 1) % 24, z, y, x)
                        differences.extend(abs(i - j) for i, j in zip(a, b))
            steps.append(statistics.mean(differences))
        self.assertGreater(steps[-1], 0)
        self.assertLessEqual(steps[-1], max(steps[:-1]))
