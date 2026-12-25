#!/usr/bin/env python3
"""Benchmark comparison only, with deterministic synthetic checkpoint labels."""
import argparse
import hashlib
import json
import math
from pathlib import Path
import random
import statistics
import tempfile
from time import perf_counter_ns

from replay import ROOT, capture, compare

MODES = ("terminal", "linear", "block")
FIXTURE_ROOT = "0x5991bb8c6514148a29db676a14ac506cd2cd5775ace63c30a4fe457715e9ac84"


def scenario(n):
    ops = []
    for i in range(n):
        bucket = (i // 4) if i % 4 else (i // 4) // 2
        key = f"ab{bucket:08x}"
        value = None if i % 4 == 3 else f"{i + 1:08x}"
        ops.append([key, value])
    return {"profile": "synthetic/byte-key-byte-value/v1", "ops": ops}


def labels(n):
    # Pseudorandom opaque byte labels, not any kind of trie or root calculation.
    rng = random.Random(4240)
    return [rng.randbytes(ROOT) for _ in range(n + 1)]


def changed(roots, slots):
    out = roots.copy()
    for slot in slots:
        out[slot] = bytes([roots[slot][0] ^ 1]) + roots[slot][1:]
    return out


def check_pair(left, right, expected, terminal):
    for mode in MODES:
        report = compare(left, right, mode)
        target = terminal if mode == "terminal" else expected
        status = ("terminal-match" if target is None else "terminal-mismatch") if mode == "terminal" else (
            "match" if target is None else "first-mismatch"
        )
        if (report["status"], report.get("prefix")) != (status, target):
            raise AssertionError((report, mode, status, target))


def measure(tmp, repetitions):
    rng = random.Random(4241)
    cases = [
        ("typical-transient", 4096, (733, 734)),
        ("typical-terminal", 4096, (4096,)),
        ("long-equal", 131072, ()),
        ("long-late-transient", 131072, (131069,)),
    ]
    for name, n, slots in cases:
        manifest, roots = scenario(n), labels(n)
        left, right = tmp / (name + ".left"), tmp / (name + ".right")
        other = changed(roots, slots)
        start = perf_counter_ns()
        capture(left, manifest, roots)
        capture(right, manifest, other)
        capture_ms = (perf_counter_ns() - start) / 1e6
        check_pair(left, right, min(slots) if slots else None, n if n in slots else None)
        durations = {mode: [] for mode in MODES}
        order = list(MODES)
        for _ in range(repetitions):
            rng.shuffle(order)
            for mode in order:
                start = perf_counter_ns()
                compare(left, right, mode)
                durations[mode].append((perf_counter_ns() - start) / 1e6)
        print(json.dumps({
            "case": name, "operations": n, "first_injected_difference": min(slots) if slots else None,
            "terminal_detected": n in slots, "capture_pair_ms": round(capture_ms, 3),
            "single_tape_bytes": left.stat().st_size,
            "ms": {mode: {"p50": round(statistics.median(times), 3),
                          "p95": round(sorted(times)[math.ceil(0.95 * len(times)) - 1], 3)}
                   for mode, times in durations.items()},
        }, sort_keys=True))


def demo(tmp):
    manifest, roots = scenario(3), labels(3)
    left, right = tmp / "demo.left", tmp / "demo.right"
    capture(left, manifest, roots)
    capture(right, manifest, changed(roots, (2,)))
    check_pair(left, right, 2, None)
    print(json.dumps({"terminal": compare(left, right, "terminal"),
                      "offline": compare(left, right, replay=True)}, sort_keys=True))


def fixture_check(tmp, path):
    data = path.read_bytes()
    fixture = json.loads(data)["emptyValues"]
    if fixture["root"] != FIXTURE_ROOT or len(fixture["in"]) != 8:
        raise AssertionError("unexpected known fixture")

    def hex_bytes(s):
        return s[2:].lower() if s.startswith("0x") else s.encode("utf-8").hex()

    manifest = {"profile": "ethereum/tests/emptyValues fixture transport; non-oracle prefixes",
                "ops": [[hex_bytes(k), None if v is None else hex_bytes(v)] for k, v in fixture["in"]]}
    roots = labels(len(manifest["ops"]))
    roots[-1] = bytes.fromhex(fixture["root"][2:])
    left, right = tmp / "fixture.left", tmp / "fixture.right"
    capture(left, manifest, roots)
    capture(right, manifest, changed(roots, (5,)))
    check_pair(left, right, 5, None)
    result = compare(left, right, replay=True)
    if result["replay"]["ops"] != manifest["ops"][:5]:
        raise AssertionError("wrong fixture replay")
    print(json.dumps({"fixture": "emptyValues", "input_sha256": hashlib.sha256(data).hexdigest(),
                      "published_terminal_label": fixture["root"], "synthetic_first_difference": 5}))


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--demo", action="store_true")
    cli.add_argument("--repetitions", type=int, default=21)
    cli.add_argument("--fixture", type=Path, help="optional local ethereum/tests TrieTests/trietest.json")
    args = cli.parse_args()
    if args.repetitions < 1:
        cli.error("repetitions must be at least one")
    with tempfile.TemporaryDirectory(prefix="port-4240-bench-") as directory:
        tmp = Path(directory)
        if args.fixture:
            fixture_check(tmp, args.fixture)
        if args.demo:
            demo(tmp)
        else:
            measure(tmp, args.repetitions)


if __name__ == "__main__":
    main()
