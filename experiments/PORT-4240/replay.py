#!/usr/bin/env python3
"""Offline comparison of opaque trie checkpoints; never computes a root."""
import argparse
from contextlib import contextmanager
from itertools import zip_longest
import json
import mmap
from pathlib import Path
import re
import struct

MAGIC = b"TRIEDF01"
HEADER = struct.Struct(">8sQQ")
ROOT = 32
BLOCK = 64 * 1024  # multiple of ROOT
HEX = re.compile(r"(?:[0-9a-f]{2})*")
ROOT_HEX = re.compile(r"(?:0x)?([0-9a-fA-F]{64})")


def encode(manifest):
    if not isinstance(manifest, dict) or set(manifest) != {"profile", "ops"}:
        raise ValueError("expected profile and ops")
    if not isinstance(manifest["profile"], str) or not manifest["profile"]:
        raise ValueError("expected a nonempty adapter profile")
    if not isinstance(manifest["ops"], list):
        raise ValueError("expected an ordered operation list")
    for row in manifest["ops"]:
        if not isinstance(row, list) or len(row) != 2:
            raise ValueError("expected [hex-key, hex-value-or-null]")
        key, value = row
        if not isinstance(key, str) or not HEX.fullmatch(key):
            raise ValueError("expected lowercase byte-aligned hex key")
        if value is not None and (not isinstance(value, str) or not HEX.fullmatch(value)):
            raise ValueError("expected lowercase byte-aligned hex value or null")
    return json.dumps(manifest, sort_keys=True, separators=(",", ":")).encode("ascii")


def capture(path, manifest, checkpoints):
    data = encode(manifest)
    count = len(manifest["ops"])
    created = False
    try:
        with path.open("xb") as out:
            created = True
            out.write(HEADER.pack(MAGIC, len(data), count))
            out.write(data)
            for slot, root in zip_longest(range(count + 1), checkpoints):
                if slot is None or type(root) is not bytes or len(root) != ROOT:
                    raise ValueError("expected one 32-byte root for start and after every operation")
                out.write(root)
    except BaseException:
        if created:
            path.unlink()
        raise


def parse_roots(lines):
    for line in lines:
        match = ROOT_HEX.fullmatch(line.strip())
        if not match:
            raise ValueError("expected one 32-byte hex root per line")
        yield bytes.fromhex(match[1])


@contextmanager
def tape(path):
    with path.open("rb") as inp:
        if inp.seek(0, 2) < HEADER.size:
            raise ValueError("missing tape header")
        with mmap.mmap(inp.fileno(), 0, access=mmap.ACCESS_READ) as buf:
            magic, size, count = HEADER.unpack_from(buf)
            start = HEADER.size + size
            if magic != MAGIC or not size or start + (count + 1) * ROOT != len(buf):
                raise ValueError("bad tape version or length")
            yield buf, start, count


def unequal_block(a, b, start, end):
    for pos in range(start, end, BLOCK):
        stop = min(pos + BLOCK, end)
        if a[pos:stop] != b[pos:stop]:
            return pos, stop
    return None


def locate(a, b, start, end, mode):
    if mode == "terminal":
        return end - ROOT if a[end - ROOT:end] != b[end - ROOT:end] else None
    if mode == "linear":
        for pos in range(start, end, ROOT):
            if a[pos:pos + ROOT] != b[pos:pos + ROOT]:
                return pos
        return None
    if mode != "block":
        raise ValueError("unknown comparison mode")
    unequal = unequal_block(a, b, start, end)
    if unequal is None:
        return None
    lo, hi = unequal
    # Bisect exact interval equality, not point root agreement: later
    # reconvergence cannot hide a difference earlier in the interval.
    while hi - lo > ROOT:
        mid = lo + ((hi - lo) // ROOT // 2) * ROOT
        if a[lo:mid] == b[lo:mid]:
            lo = mid
        else:
            hi = mid
    return lo


def compare(left, right, mode="block", replay=False):
    with tape(left) as (a, start, count), tape(right) as (b, other_start, other_count):
        if (start, count) != (other_start, other_count) or unequal_block(a, b, HEADER.size, start):
            raise ValueError("capture input manifests differ")
        pos = locate(a, b, start, len(a), mode)
        if pos is None:
            return {"status": "terminal-match" if mode == "terminal" else "match"}
        prefix = (pos - start) // ROOT
        result = {
            "status": "terminal-mismatch" if mode == "terminal" else "first-mismatch",
            "prefix": prefix, "left": a[pos:pos + ROOT].hex(), "right": b[pos:pos + ROOT].hex(),
        }
        if replay and mode != "terminal":
            manifest = json.loads(a[HEADER.size:start])
            if encode(manifest) != a[HEADER.size:start] or len(manifest["ops"]) != count:
                raise ValueError("malformed capture manifest")
            result["replay"] = {"profile": manifest["profile"], "ops": manifest["ops"][:prefix]}
        return result


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    sub = cli.add_subparsers(dest="action", required=True)
    writer = sub.add_parser("capture")
    for name in ("manifest", "roots", "output"):
        writer.add_argument(name, type=Path)
    diff = sub.add_parser("compare")
    diff.add_argument("left", type=Path)
    diff.add_argument("right", type=Path)
    diff.add_argument("--mode", choices=("terminal", "linear", "block"), default="block")
    diff.add_argument("--replay", action="store_true")
    args = cli.parse_args()
    try:
        if args.action == "capture":
            manifest = json.loads(args.manifest.read_text(encoding="utf-8"))
            with args.roots.open(encoding="ascii") as roots:
                capture(args.output, manifest, parse_roots(roots))
            return 0
        report = compare(args.left, args.right, args.mode, args.replay)
        print(json.dumps(report, sort_keys=True))
        return int(report["status"].endswith("mismatch"))
    except (ValueError, OSError, RecursionError) as exc:
        cli.exit(2, f"{cli.prog}: {exc}\n")


if __name__ == "__main__":
    raise SystemExit(main())
