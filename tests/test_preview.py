"""Exercise the packaged preview helper with synthetic inputs only."""
import os
from pathlib import Path
import struct
import subprocess
import unittest
import zlib


HELPERS = os.environ.get("MP_TEST_HELPERS")


def chunk(tag, data):
    return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data))


def png(w=128, h=64, extra=b"", pixels=None):
    if pixels is None:
        pixels = ((b"\0" + b"\xff\0\0" * w) * (h // 2)
                  + (b"\0" + b"\0\0\xff" * w) * (h - h // 2))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
            + extra + chunk(b"IDAT", zlib.compress(pixels)) + chunk(b"IEND", b""))


def jpeg_size(data):
    if not data.startswith(b"\xff\xd8") or not data.endswith(b"\xff\xd9"):
        raise ValueError("Expected one complete JPEG")
    i = 2
    while i + 4 <= len(data) and data[i] == 255:
        tag = data[i+1]
        size = int.from_bytes(data[i+2:i+4], "big")
        if size < 2 or tag == 0xda:
            break
        if tag in (0xc0, 0xc2):
            height, width = struct.unpack_from(">HH", data, i+5)
            return width, height
        i += size + 2
    raise ValueError("Missing JPEG dimensions")


@unittest.skipUnless(HELPERS, "set MP_TEST_HELPERS to the directory of test binaries")
class PreviewTests(unittest.TestCase):
    def invoke(self, data, *args, expected=0):
        result = subprocess.run([Path(HELPERS) / "mp_preview", *args], input=data,
                                capture_output=True, timeout=12)
        if expected == 0 and args == ("gpu",) and result.returncode == 69:
            self.assertEqual(result.stdout, b"")
            self.skipTest("No usable Metal device")
        self.assertEqual(result.returncode, expected, result.stderr[:200])
        if expected:
            self.assertEqual(result.stdout, b"")
        else:
            self.assertTrue(0 < len(result.stdout) <= 2 << 20)
        return result.stdout

    def test_cpu_downsampling_and_metadata(self):
        original = png(2048, 128, extra=chunk(b"tEXt", b"Comment\0private-preview-sample"))
        jpeg = self.invoke(original, "cpu")
        self.assertEqual(jpeg_size(jpeg), (1024, 64))
        self.assertNotIn(b"private-preview-sample", jpeg)
        marker = b"metadata-to-remove"
        exif = b"Exif\0\0II*\0\x08\0\0\0\1\0\x12\1\3\0\1\0\0\0\6\0\0\0\0\0\0\0"
        with_orientation = (jpeg[:2] + b"\xff\xe1" + struct.pack(">H", len(exif)+2) + exif
                            + b"\xff\xfe" + struct.pack(">H", len(marker)+2) + marker + jpeg[2:])
        upright = self.invoke(with_orientation, "cpu")
        self.assertEqual(jpeg_size(upright), (64, 1024))
        self.assertNotIn(marker, upright)
        self.assertNotIn(b"Exif\0\0", upright)

    def test_gpu_texture_downsampling_and_jpeg(self):
        result = self.invoke(png(256, 2048), "gpu")
        self.assertEqual(jpeg_size(result), (128, 1024))
        self.assertEqual(jpeg_size(self.invoke(result, "gpu")), (128, 1024))

    def test_small_and_non_aligned_sizes(self):
        for w, h in [(1, 1), (31, 41)]:
            with self.subTest(w=w, h=h):
                self.assertEqual(jpeg_size(self.invoke(png(w, h), "cpu")), (w, h))

    def test_cli_is_closed(self):
        for args in [(), ("auto",), ("cpu", "example.png"), ("gpu", "--filter")]:
            with self.subTest(args=args):
                self.invoke(png(), *args, expected=64)

    def test_only_one_complete_bounded_image(self):
        jpg = self.invoke(png(), "cpu")
        valid = png()
        cases = {
            "empty": b"", "format": b"%PDF-1.7", "over-limit": b"x" * ((2 << 20) + 1),
            "truncated-png": valid[:-3], "truncated-jpeg": jpg[:-2],
            "stacked-png": valid + valid, "stacked-jpeg": jpg + jpg,
            "huge-side": png(8193, 1, pixels=b""),
            "too-many-pixels": png(4097, 4097, pixels=b""),
            "inflated-overrun": png(1, 1, pixels=b"x" * (1 << 20)),
            "bad-crc": valid[:31] + bytes([valid[31] ^ 1]) + valid[32:],
            "animation": png(extra=chunk(b"acTL", struct.pack(">II", 2, 0))),
        }
        for name, data in cases.items():
            with self.subTest(case=name):
                self.invoke(data, "cpu", expected=65)


if __name__ == "__main__":
    unittest.main()
