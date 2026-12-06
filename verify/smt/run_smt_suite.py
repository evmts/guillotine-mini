#!/usr/bin/env python3
"""Fail-closed SMT-LIB2 suite for the guillotine-mini Zig EVM.

Each file in `verify/smt/proofs/` states its domain hypotheses, runs
`(check-sat)` (expected `sat`: the hypotheses are satisfiable, so the proof
is not vacuous), then asserts the NEGATION of the claim and runs
`(check-sat)` again (expected `unsat`: no counterexample exists).

`model_pins.json` maps every proof to the production Zig spans it models.
A span is the text from a unique `start` marker up to a unique `end`
marker, hashed with SHA-256. Any edit to a pinned span fails the suite
until a person re-reviews the model and runs `--update-pins`.

    python3 verify/smt/run_smt_suite.py --check        # verify (default)
    python3 verify/smt/run_smt_suite.py --self-test    # prove the gate fails closed
    python3 verify/smt/run_smt_suite.py --update-pins  # after re-reviewing a model

Dependencies: Python 3 standard library and `z3` on PATH.
"""

import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import time

SUITE = Path(__file__).resolve().parent
ROOT = SUITE.parent.parent
PINS = SUITE / "model_pins.json"
PROOFS = SUITE / "proofs"
TIMEOUT_SECONDS = 120
FORBIDDEN = ("(exit)", "(assert false)", "(reset)", "(pop", "(push", "(set-option")


class SuiteError(Exception):
    pass


def span_hash(root, name, span):
    path = root / span["path"]
    if not path.is_file():
        raise SuiteError(f"{name}: pinned file {span['path']} is missing")
    source = path.read_bytes()
    start, end = (span[key].encode() for key in ("start", "end"))
    if source.count(start) != 1:
        raise SuiteError(f"{name}: start marker is missing or ambiguous in {span['path']}")
    begin = source.index(start)
    stop = source.find(end, begin + len(start))
    if stop < 0:
        raise SuiteError(f"{name}: end marker is missing after start in {span['path']}")
    return hashlib.sha256(source[begin:stop]).hexdigest()


def check_pins(root, pins, proofs):
    if not proofs:
        raise SuiteError("no proofs found")
    if set(proofs) != set(pins):
        extra = sorted(set(proofs) ^ set(pins))
        raise SuiteError(f"proof inventory differs from model pins: {extra}")
    count = 0
    for name in sorted(pins):
        spans = pins[name]
        if not spans:
            raise SuiteError(f"{name}: missing production spans")
        for span in spans:
            if not span["path"].startswith("src/"):
                raise SuiteError(f"{name}: {span['path']} is not production source")
            if span_hash(root, name, span) != span.get("sha256"):
                raise SuiteError(f"{name}: source drift in {span['path']} (re-review, then --update-pins)")
            count += 1
    return count


def solve(path):
    text = path.read_text()
    if text.count("(check-sat)") != 2:
        raise SuiteError(f"{path.name}: expected exactly two (check-sat) commands")
    for token in FORBIDDEN:
        if token in text:
            raise SuiteError(f"{path.name}: forbidden command {token}")
    if "(assert" not in text.split("(check-sat)")[1]:
        raise SuiteError(f"{path.name}: no negated claim between the two (check-sat) commands")
    started = time.monotonic()
    try:
        result = subprocess.run(
            ["z3", f"-T:{TIMEOUT_SECONDS}", "-smt2", str(path)],
            capture_output=True, text=True, timeout=TIMEOUT_SECONDS + 30,
        )
    except subprocess.TimeoutExpired as error:
        raise SuiteError(f"{path.name}: solver timeout") from error
    if result.returncode != 0 or result.stderr or result.stdout.split() != ["sat", "unsat"]:
        raise SuiteError(
            f"{path.name}: expected `sat unsat`, got {result.stdout.split()} {result.stderr.strip()}"
        )
    return time.monotonic() - started


def check(root=ROOT, proofs_dir=PROOFS, quiet=False):
    pins = json.loads(PINS.read_text())
    proofs = sorted(p.name for p in proofs_dir.glob("*.smt2"))
    spans = check_pins(root, pins, proofs)
    for name in proofs:
        seconds = solve(proofs_dir / name)
        if not quiet:
            print(f"{name}: satisfiable domain, no counterexample ({seconds:.2f}s)")
    return len(proofs), spans


def expect_failure(label, needle, action):
    try:
        action()
    except SuiteError as error:
        if needle not in str(error):
            raise SuiteError(f"self-test {label}: wrong failure: {error}") from error
        print(f"self-test {label}: rejected ({error})")
        return
    raise SuiteError(f"self-test {label}: mutation was accepted")


def self_test():
    """Mutate copies of the inputs and require every mutation to be rejected."""
    pins = json.loads(PINS.read_text())
    proofs = sorted(pins)
    mutations = 0
    with tempfile.TemporaryDirectory() as scratch:
        scratch = Path(scratch)
        # 1. One changed byte inside every pinned production span.
        for name in proofs:
            for span in pins[name]:
                source = (ROOT / span["path"]).read_bytes()
                at = source.index(span["start"].encode()) + len(span["start"])
                mutated = scratch / "tree" / span["path"]
                mutated.parent.mkdir(parents=True, exist_ok=True)
                mutated.write_bytes(source[:at] + b"/*drift*/" + source[at:])
                expect_failure(
                    f"drift {name} {span['path']}", "source drift",
                    lambda: check_pins(scratch / "tree", {name: [span]}, [name]),
                )
                mutations += 1
        # 2. Proof inventory must equal the pin inventory in both directions.
        expect_failure("unpinned proof", "inventory", lambda: check_pins(ROOT, pins, proofs + ["extra.smt2"]))
        expect_failure("orphan pin", "inventory", lambda: check_pins(ROOT, pins, proofs[1:]))
        # 3. A false claim (counterexample exists) must be rejected by the solver gate.
        false_claim = scratch / "false_claim.smt2"
        false_claim.write_text(
            "(set-logic QF_BV)\n(declare-const x (_ BitVec 8))\n(check-sat)\n"
            "(assert (distinct (bvadd x #x01) #x00))\n(check-sat)\n"
        )
        expect_failure("false claim", "expected `sat unsat`", lambda: solve(false_claim))
        # 4. Contradictory hypotheses (vacuous proof) must be rejected.
        vacuous = scratch / "vacuous.smt2"
        vacuous.write_text(
            "(set-logic QF_BV)\n(declare-const x (_ BitVec 8))\n(assert (distinct x x))\n"
            "(check-sat)\n(assert (= x x))\n(check-sat)\n"
        )
        expect_failure("vacuous hypotheses", "expected `sat unsat`", lambda: solve(vacuous))
        # 5. Dropping the negated claim or the second query must be rejected.
        first = PROOFS / proofs[0]
        head, claim, tail = first.read_text().split("(check-sat)")
        truncated = scratch / "truncated.smt2"
        truncated.write_text(head + "(check-sat)" + claim)
        expect_failure("missing query", "exactly two", lambda: solve(truncated))
        hollow = scratch / "hollow.smt2"
        hollow.write_text(head + "(check-sat)\n(check-sat)" + tail)
        expect_failure("missing claim", "no negated claim", lambda: solve(hollow))
        mutations += 6
    print(f"SMT self-test: {mutations} mutations rejected")


def update_pins():
    pins = json.loads(PINS.read_text())
    for name, spans in pins.items():
        for span in spans:
            span["sha256"] = span_hash(ROOT, name, span)
    PINS.write_text(json.dumps(dict(sorted(pins.items())), indent=2) + "\n")
    print(f"updated {sum(len(s) for s in pins.values())} pins")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--check", action="store_true", help="verify pins and proofs (default)")
    mode.add_argument("--self-test", action="store_true", help="require mutated inputs to fail")
    mode.add_argument("--update-pins", action="store_true", help="re-hash spans after model review")
    args = parser.parse_args()
    try:
        if args.update_pins:
            update_pins()
        elif args.self_test:
            self_test()
        else:
            version = subprocess.run(["z3", "--version"], capture_output=True, text=True).stdout.strip()
            proofs, spans = check()
            print(f"SMT suite: {proofs} proofs, {spans} pinned production spans, 0 failures ({version})")
    except SuiteError as error:
        sys.exit(f"SMT suite FAILED: {error}")


if __name__ == "__main__":
    main()
