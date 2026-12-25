import json
from pathlib import Path
import tempfile
import unittest

from replay import BLOCK, HEADER, ROOT, capture, compare, parse_roots


def fixture(count):
    return {"profile": "synthetic/raw", "ops": [["a0", f"{i:08x}"] for i in range(count)]}


class TapeTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.left = Path(temp.name) / "left"
        self.right = Path(temp.name) / "right"

    def pair(self, n, differences=()):
        manifest = fixture(n)
        roots = [i.to_bytes(ROOT, "big") for i in range(n + 1)]
        observed = roots.copy()
        for i in differences:
            observed[i] = bytes([255]) * ROOT
        capture(self.left, manifest, roots)
        capture(self.right, manifest, observed)
        return manifest

    def test_equal_empty(self):
        self.pair(0)
        for mode in ("linear", "block"):
            self.assertEqual(compare(self.left, self.right, mode), {"status": "match"})

    def test_initial_checkpoint(self):
        self.pair(1, (0,))
        result = compare(self.left, self.right, replay=True)
        self.assertEqual(result["prefix"], 0)
        self.assertEqual(result["replay"]["ops"], [])

    def test_reconvergence_and_shortest_prefix(self):
        manifest = self.pair(9, (2, 6))
        terminal = compare(self.left, self.right, "terminal")
        self.assertEqual(terminal["status"], "terminal-match")
        expected = compare(self.left, self.right, "linear", replay=True)
        actual = compare(self.left, self.right, replay=True)
        self.assertEqual(expected, actual)
        self.assertEqual(actual["prefix"], 2)
        self.assertEqual(actual["replay"]["ops"], manifest["ops"][:2])
        self.assertEqual(actual["left"], (2).to_bytes(ROOT, "big").hex())
        self.assertEqual(actual["right"], "ff" * ROOT)

    def test_block_boundary_and_final(self):
        n = BLOCK // ROOT
        self.pair(n, (n,))
        self.assertEqual(compare(self.left, self.right), compare(self.left, self.right, "linear"))
        self.assertEqual(compare(self.left, self.right)["prefix"], n)
        self.assertEqual(compare(self.left, self.right, "terminal")["status"], "terminal-mismatch")

    def test_reject_different_input_with_same_size(self):
        roots = [bytes(ROOT)] * 2
        manifest = fixture(1)
        capture(self.left, manifest, roots)
        manifest["ops"][0][0] = "b0"
        capture(self.right, manifest, roots)
        with self.assertRaisesRegex(ValueError, "manifests differ"):
            compare(self.left, self.right)

    def test_reject_trailing_and_truncated(self):
        self.pair(2)
        data = self.right.read_bytes()
        for bad in (data + b"x", data[:-1], data[:HEADER.size - 1]):
            with self.subTest(size=len(bad)):
                self.right.write_bytes(bad)
                with self.assertRaises(ValueError):
                    compare(self.left, self.right)

    def test_bad_capture_count_and_existing_file(self):
        for roots in ([bytes(ROOT)], [bytes(ROOT)] * 3, [b"wrong", bytes(ROOT)]):
            with self.assertRaises(ValueError):
                capture(self.left, fixture(1), roots)
            self.assertFalse(self.left.exists())
        self.left.write_bytes(b"existing")
        with self.assertRaises(FileExistsError):
            capture(self.left, fixture(0), [bytes(ROOT)])
        self.assertEqual(self.left.read_bytes(), b"existing")

    def test_roots_text(self):
        self.assertEqual(list(parse_roots(["0x" + "00" * ROOT + "\n"])), [bytes(ROOT)])
        with self.assertRaises(ValueError):
            list(parse_roots(["0"]))

    def test_profile_and_delete_validation(self):
        manifest = {"profile": "x", "ops": [["61", None], ["61", ""]]}
        capture(self.left, manifest, [bytes(ROOT)] * 3)
        manifest = json.loads(json.dumps(manifest))
        manifest["profile"] = "y"
        capture(self.right, manifest, [bytes(ROOT)] * 3)
        with self.assertRaisesRegex(ValueError, "manifests differ"):
            compare(self.left, self.right)


if __name__ == "__main__":
    unittest.main()
