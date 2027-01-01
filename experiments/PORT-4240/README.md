# PORT-4240 — offline trie diff flight recorder

The repository's optional contributor-side C# project is a fixed two-insert smoke
producer: it prints one final root, with no operations in the output. This
prototype targets a different job: hand another developer the first observable
disagreement and the shortest failing prefix, even when later roots agree.
It is detached from production and does not implement, compute, or validate
Ethereum trie roots. A prefix is not a minimized subsequence.

## Run (Python 3.9+, standard library only)

```sh
cd experiments/PORT-4240
python3 -m unittest -v
python3 bench.py --demo
python3 bench.py --repetitions 21
```

For actual captures use two trusted, independent offline runners. Give them the
same manifest and adapter profile, run from the same defined initial state, and
have each emit a 32-byte root in hex at start and after each operation. The
profile must describe operation encoding (including empty values vs deletion),
initial state, and when checkpoints are read. ROOT producer adapters are outside
this slice. The tooling compares bytes only; it cannot certify how they were
generated. Do not change tapes while comparing them.

```sh
python3 replay.py capture manifest.json left.roots.txt left.tape
python3 replay.py capture manifest.json right.roots.txt right.tape
python3 replay.py compare left.tape right.tape --replay
```

Manifest example: `{"profile":"demo/empty/raw/v1","ops":[["61","01"],["61",null]]}`.
Keys and values are lowercase hexadecimal bytes; null means delete. Checkpoint
0 is the initial root. Checkpoint N is the root **after** N operations. The replay
field is itself a manifest. Exit codes: 0 agrees, 1 differs, 2 invalid capture
length/header, input mismatch, or I/O/parse failure. This is a trusted local
artifact, not a signed or authenticated interchange format.

`--mode terminal` models terminal-only observability on the *same* inputs; it
is **not** a .NET runtime benchmark. `--mode linear` models lockstep
checkpoint comparison; it does not time producing checkpoints on either stack.
The default compares mmap-backed byte blocks, then bisects interval equality
within the first unequal block. Unlike binary search over individual roots, it
cannot miss an earlier mismatch because a later root agrees. Capture cost is
printed separately. Replay materialization is opt-in and not included in timings.

The workloads use generated mixed writes/deletes and opaque synthetic root
labels; agreement, injected disagreement, and reconvergence are known by
construction. Optionally pass `--fixture /path/to/trietest.json` to exercise
the public ethereum/tests emptyValues operation shape and published terminal
label (revision c67e485ff8b5be9abc8ad15345ec21aa22e290d9, TrieTests/trietest.json).
Intermediate labels there are synthetic too; this only checks fixture transport.

Pilot gate: compare both real offline engines on the same ordered fixture suite
and 20 seeded mixed-operation cases. Require equality with a direct checkpoint
comparator on every case, recovery of all injected nonterminal disagreements,
at least 5x warm comparison speedup over the same-format linear control on
100k+ operations, and under 10% overhead when recording versus computing the
same checkpoints without capture on each engine. Otherwise keep the smoke
producer and try the streaming comparator rather than replacing it.
