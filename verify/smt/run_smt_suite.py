"""Check reviewed production spans, then prove every corresponding SMT model."""

import argparse
import hashlib
import json
from pathlib import Path
import subprocess

SUITE = Path(__file__).resolve().parent
ROOT = SUITE.parent.parent


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="verify without updating pins (default)")
    parser.parse_args()
    pins = json.loads((SUITE / "model_pins.json").read_text())
    proofs = {p.name for p in (SUITE / "proofs").glob("*.smt2")}
    if not proofs or proofs != set(pins):
        raise SystemExit("proof inventory differs from model pins")
    for name in sorted(proofs):
        spans = pins[name]
        if not spans:
            raise SystemExit(f"{name}: missing production spans")
        for span in spans:
            source = (ROOT / span["path"]).read_bytes()
            start, end = (span[key].encode() for key in ("start", "end"))
            if source.count(start) != 1 or source.count(end) != 1:
                raise SystemExit(f"{name}: ambiguous or missing span")
            body = source[source.index(start):source.index(end)]
            if hashlib.sha256(body).hexdigest() != span["sha256"]:
                raise SystemExit(f"{name}: source drift in {span['path']}")
        result = subprocess.run(
            ["z3", "-smt2", SUITE / "proofs" / name],
            capture_output=True, text=True, timeout=60, check=True,
        )
        if result.stderr or result.stdout.split() != ["sat", "unsat"]:
            raise SystemExit(f"{name}: unexpected solver result {result.stdout} {result.stderr}")
        print(f"{name}: satisfiable domain, no counterexample")


if __name__ == "__main__":
    main()
