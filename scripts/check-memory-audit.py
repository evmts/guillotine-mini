"""Check production memory operations and C/WASM export inventory in MEMORY.md.

Scanner adapted from evmts/guillotine scripts/check-memory-audit.py (MIT).
"""
import argparse
import collections
import difflib
from fnmatch import fnmatchcase
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parent.parent


# Allocation, container-growth, OS-memory, allocator-init, and free primitives.
# Every call site matching `.name(` (or bare `name(`) is tracked with exact counts.
ALLOC_METHODS = (
    "alloc",
    "allocWithOptions",
    "allocSentinel",
    "alignedAlloc",
    "rawAlloc",
    "create",
    "dupe",
    "dupeZ",
    "realloc",
    "remap",
    "resize",
    "allocPrint",
    "allocPrintZ",
    "allocPrintSentinel",
    "parseFromSlice",
    "parseFromSliceLeaky",
    "valueAlloc",
    "readToEndAlloc",
    "readFileAlloc",
)

CONTAINER_METHODS = (
    "initCapacity",
    "ensureTotalCapacity",
    "ensureTotalCapacityPrecise",
    "ensureUnusedCapacity",
    "append",
    "appendSlice",
    "appendNTimes",
    "insert",
    "insertSlice",
    "toOwnedSlice",
    "toOwnedSliceSentinel",
    "put",
    "putNoClobber",
    "getOrPut",
    "getOrPutValue",
    "fetchPut",
    "clone",
    "cloneWithAllocator",
)

OS_AND_THREAD_METHODS = (
    "mmap",
    "VirtualAlloc",
    "malloc",
    "calloc",
    "spawn",
)

FREE_METHODS = (
    "free",
    "destroy",
    "rawFree",
    "deinit",
    "clearAndFree",
    "shrinkAndFree",
    "munmap",
    "VirtualFree",
)

ALL_CALL_OPS = set(ALLOC_METHODS + CONTAINER_METHODS + OS_AND_THREAD_METHODS + FREE_METHODS)

ALLOCATOR_CONSTRUCTORS = (
    "ArenaAllocator",
    "FixedBufferAllocator",
    "GrowingArenaAllocator",
    "SlabPool",
    "DebugAllocator",
    "GeneralPurposeAllocator",
    "page_allocator",
    "c_allocator",
    "raw_c_allocator",
    "smp_allocator",
    "wasm_allocator",
)

TEST_DECL_RE = re.compile(
    r'(?<![\w@.])test\b[ \t\r\n]*'
    r'(?:"[^"\n]*"|@"[^"\n]*"|[A-Za-z_]\w*(?:\.[A-Za-z_]\w*)*)?'
    r'[ \t\r\n]*\{'
)

FN_DECL_RE = re.compile(
    r'(?<![\w@.])(?P<pub>pub[ \t]+)?'
    r'(?:(?:inline|noinline|export)[ \t]+|extern[ \t]+(?:"[^"]*"[ \t]+)?)*'
    r'fn[ \t]+(?P<name>@"[^"\n]*"|[A-Za-z_]\w*)[ \t]*\('
)

TYPE_DECL_RE = re.compile(
    r'(?<![\w@.])(?:pub[ \t]+)?const[ \t]+(?P<name>[A-Za-z_]\w*)[ \t]*=[ \t]*'
    r'(?:packed[ \t]+|extern[ \t]+)?(?:struct|union|enum)\b[^{;]*\{'
)

CALL_OP_RE = re.compile(
    r'(?P<dot>\.)?(?<![\w@])(?P<op>' + "|".join(sorted(ALL_CALL_OPS, key=len, reverse=True)) + r')[ \t]*\('
)

ALLOCATOR_TOKEN_RE = re.compile(
    r'(?<![\w@])(?P<tok>' + "|".join(sorted(ALLOCATOR_CONSTRUCTORS, key=len, reverse=True)) + r')(?![\w@])'
)

TEST_ONLY_MARKERS_RE = re.compile(
    r'\b(?:std\.testing|testing\.allocator|testing\.expect|testing\.FailingAllocator)\b'
)


def blank_noncode(text: str) -> str:
    """Replace comments and string/char literal bodies with spaces, preserving offsets/newlines."""
    out = list(text)
    i = 0
    n = len(text)
    while i < n:
        c = text[i]
        two = text[i : i + 2]
        if two == "//" or two == "\\\\":
            end = text.find("\n", i)
            end = n if end == -1 else end
            for k in range(i, end):
                out[k] = " "
            i = end
        elif c == '"' or c == "'":
            # Keep @"identifier" intact so escaped Zig identifiers like @"return" still parse.
            if c == '"' and i > 0 and text[i - 1] == "@":
                k = i + 1
                while k < n and text[k] != '"' and text[k] != "\n":
                    k += 2 if text[k] == "\\" else 1
                i = min(k, n) + 1
                continue
            k = i + 1
            while k < n and text[k] != c and text[k] != "\n":
                k += 2 if text[k] == "\\" else 1
            for j in range(i + 1, min(k, n)):
                out[j] = " "
            i = min(k, n) + 1
        else:
            i += 1
    return "".join(out)


def matching_close(code: str, open_pos: int, open_ch: str, close_ch: str) -> int:
    """Return index just past matching `close_ch` for `open_ch` at `open_pos`."""
    depth = 0
    for k in range(open_pos, len(code)):
        ch = code[k]
        if ch == open_ch:
            depth += 1
        elif ch == close_ch:
            depth -= 1
            if depth == 0:
                return k + 1
    return len(code)


def _find_fn_body(code: str, paren_pos: int) -> tuple[int, int] | None:
    """Given the `(` of a function declaration, return `(brace_start, brace_end)` or None."""
    k = matching_close(code, paren_pos, "(", ")")
    n = len(code)
    while k < n and code[k] not in "{;":
        if code[k] == "(":
            k = matching_close(code, k, "(", ")")
            continue
        k += 1
    # Skip inline `error{...}` return type braces before the function body `{`.
    while k < n and code[k] == "{" and code[max(0, k - 20) : k].rstrip().endswith("error"):
        k = matching_close(code, k, "{", "}")
        while k < n and code[k] not in "{;":
            if code[k] == "(":
                k = matching_close(code, k, "(", ")")
                continue
            k += 1
    if k < n and code[k] == "{":
        return (k, matching_close(code, k, "{", "}"))
    return None


def _blank_span(buf: list[str], start: int, end: int) -> None:
    for i in range(start, min(end, len(buf))):
        if buf[i] != "\n":
            buf[i] = " "


def scan_zig_source(text: str) -> dict[str, dict[str, int]]:
    """Return `{qualified_scope: {op_name: count}}` for every production memory op in `text`."""
    raw_code = blank_noncode(text)
    buf = list(raw_code)

    # 1. Blank all `test ... { ... }` blocks (including nested ones).
    for m in TEST_DECL_RE.finditer(raw_code):
        brace = m.end() - 1
        end = matching_close(raw_code, brace, "{", "}")
        _blank_span(buf, m.start(), end)

    code = "".join(buf)

    # 2. Collect all type containers (`const Foo = struct { ... }`) and function bodies.
    containers: list[tuple[int, int, str]] = []
    for m in TYPE_DECL_RE.finditer(code):
        brace = m.end() - 1
        end = matching_close(code, brace, "{", "}")
        containers.append((brace, end, m.group("name")))

    fn_spans: list[tuple[int, int, int, str, bool]] = []
    for m in FN_DECL_RE.finditer(code):
        body = _find_fn_body(code, m.end() - 1)
        if body is None:
            continue
        b_start, b_end = body
        is_pub = m.group("pub") is not None
        fn_spans.append((m.start(), b_start, b_end, m.group("name"), is_pub))

    # 3. Blank private test-only helper functions that directly reference `std.testing` / `testing.*`.
    #    (Production Zig functions never reference `std.testing`.)
    test_helper_ranges: list[tuple[int, int]] = []
    for decl_start, b_start, b_end, _name, is_pub in fn_spans:
        if not is_pub and TEST_ONLY_MARKERS_RE.search(code[b_start:b_end]):
            test_helper_ranges.append((decl_start, b_end))
            _blank_span(buf, decl_start, b_end)

    # Also blank private `const <Name> = struct { ... }` test-only mock types that use `std.testing`.
    for c_start, c_end, _cname in containers:
        prefix = code[max(0, c_start - 80) : c_start]
        if "pub const " not in prefix and TEST_ONLY_MARKERS_RE.search(code[c_start:c_end]):
            _blank_span(buf, c_start, c_end)

    code = "".join(buf)

    # 4. Rebuild surviving functions and containers on the cleaned code.
    containers = []
    for m in TYPE_DECL_RE.finditer(code):
        brace = m.end() - 1
        end = matching_close(code, brace, "{", "}")
        containers.append((brace, end, m.group("name")))

    live_fns: list[tuple[int, int, int, str]] = []
    fn_decl_name_spans: set[tuple[int, int]] = set()
    for m in FN_DECL_RE.finditer(code):
        fn_decl_name_spans.add((m.start("name"), m.end("name")))
        body = _find_fn_body(code, m.end() - 1)
        if body is None:
            continue
        live_fns.append((m.start(), body[0], body[1], m.group("name")))

    # Compute unique qualified names for every live function.
    fn_records: list[tuple[int, int, str]] = []
    seen_qnames: collections.Counter[str] = collections.Counter()
    for decl_start, b_start, b_end, fname in sorted(live_fns, key=lambda x: x[1]):
        enclosing: list[tuple[int, str]] = []
        for c_start, c_end, cname in containers:
            if c_start < decl_start and b_end <= c_end:
                enclosing.append((c_start, cname))
        for _o_decl, o_start, o_end, oname in live_fns:
            if o_start < decl_start and b_end <= o_end:
                enclosing.append((o_start, oname))
        enclosing.sort(key=lambda x: x[0])
        parts = [name for _, name in enclosing] + [fname]
        base_qname = ".".join(parts)
        seen_qnames[base_qname] += 1
        qname = base_qname if seen_qnames[base_qname] == 1 else f"{base_qname}#{seen_qnames[base_qname]}"
        fn_records.append((b_start, b_end, qname))

    def scope_at(pos: int) -> str:
        best: tuple[int, str] | None = None
        for b_start, b_end, qname in fn_records:
            if b_start <= pos < b_end:
                span = b_end - b_start
                if best is None or span < best[0]:
                    best = (span, qname)
        return best[1] if best is not None else "<module>"

    # 5. Extract every memory operation call and allocator constructor/reference.
    scope_ops: dict[str, collections.Counter[str]] = collections.defaultdict(collections.Counter)

    for m in CALL_OP_RE.finditer(code):
        op = m.group("op")
        op_start, op_end = m.start("op"), m.end("op")
        # Ignore function declarations `fn alloc(...)` / `fn free(...)` / `fn deinit(...)`.
        if (op_start, op_end) in fn_decl_name_spans:
            continue
        # Ignore struct field / function-pointer type declarations or `.free = free` vtable assignments
        # (only real calls have `(` immediately following, which CALL_OP_RE requires).
        # Ignore `extern fn ...` / `fn (` prototypes where `fn` precedes `op`.
        before = code[max(0, op_start - 16) : op_start].rstrip()
        if re.search(r'(?<![\w@])fn$', before):
            continue
        # Ignore `std.mem.Allocator.VTable` method pointers or `@field` / `errdefer` keywords? No, calls inside `errdefer` MUST be counted!
        # Exclude `append` on non-allocating `FixedBuffer`? No — conservatively count ALL matches so zero false negatives occur.
        scope = scope_at(op_start)
        scope_ops[scope][op] += 1

    for m in ALLOCATOR_TOKEN_RE.finditer(code):
        tok = m.group("tok")
        pos = m.start("tok")
        # Skip `const SlabPool = struct` / `const GrowingArenaAllocator = struct` self-declarations,
        # and skip type annotations (`: SlabPool`, `*SlabPool`, `?*SlabPool`) unless followed by `.init` or `(`.
        after = code[m.end("tok") : m.end("tok") + 16].lstrip()
        before = code[max(0, pos - 24) : pos].rstrip()
        if tok in ("ArenaAllocator", "FixedBufferAllocator", "GrowingArenaAllocator", "SlabPool", "DebugAllocator", "GeneralPurposeAllocator"):
            if not (after.startswith(".init(") or after.startswith("(") or after.startswith(".{")):
                continue
            if re.search(r'\bconst\s+$', before):
                continue
        scope = scope_at(pos)
        scope_ops[scope][tok] += 1

    return {scope: dict(sorted(counts.items())) for scope, counts in sorted(scope_ops.items()) if counts}


def format_op_sig(counts: dict[str, int]) -> str:
    return ", ".join(f"{op}:{counts[op]}" for op in sorted(counts))


def registry():
    rows = ["| Production file | Scope | Memory operations or ABI boundary |",
            "|---|---|---|"]
    for path in sorted((ROOT / "src").rglob("*.zig")):
        if path.stem.startswith("bench_") or path.stem.endswith(("_test", "_tests", ".test")) or path.name == "test_helpers.zig":
            continue
        source = path.read_text()
        scopes = scan_zig_source(source)
        code = blank_noncode(source)
        # Mask tests for ABI callbacks too.
        buf = list(code)
        for test in TEST_DECL_RE.finditer(code):
            _blank_span(buf, test.start(), matching_close(code, test.end() - 1, "{", "}"))
        code = "".join(buf)
        for match in FN_DECL_RE.finditer(code):
            head = match.group(0)
            after_params = matching_close(code, match.end() - 1, "(", ")")
            if (re.search(r"\b(?:extern|export)\b", head)
                    or re.match(r"\s*callconv\(\.c\)", code[after_params:])):
                scopes.setdefault(match["name"], {})["ABI"] = 1
        for scope, counts in sorted(scopes.items()):
            rows.append(f"| `{path.relative_to(ROOT)}` | `{scope}` | {format_op_sig(counts)} |")
    return "\n".join(rows)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--inventory", action="store_true")
    expected = registry()
    if parser.parse_args().inventory:
        print(expected)
        return
    text = (ROOT / "MEMORY.md").read_text()
    begin, end = "<!-- inventory begin -->", "<!-- inventory end -->"
    if text.count(begin) != 1 or text.count(end) != 1:
        raise SystemExit("missing or duplicate inventory delimiter")
    actual = text.split(begin)[1].split(end)[0].strip()
    reviews = []
    for line in text.split("## Review coverage", 1)[-1].split("## Production inventory", 1)[0].splitlines():
        if not line.startswith("| ") or line.startswith("| File "):
            continue
        path, scope, evidence, argument = (cell.strip() for cell in line.strip("|").split("|"))
        match = re.fullmatch(r"\[(FV|FUZZ|TEST|ARG)\] `([^`]+)`", evidence)
        if not match or not (ROOT / match[2]).is_file() or len(argument) < 30:
            raise SystemExit(f"missing audit evidence for {path} {scope}")
        reviews.append((f"src/{path}", scope))
    used = set()
    for row in expected.splitlines()[2:]:
        path, scope, _ = (cell.strip().strip("`") for cell in row.strip("|").split("|"))
        matches = {(file, pattern) for file, pattern in reviews if path == file and fnmatchcase(scope, pattern)}
        if len(matches) != 1:
            raise SystemExit(f"missing or ambiguous ownership contract for {path} {scope}")
        used.update(matches)
    if len(used) != len(reviews):
        raise SystemExit("duplicate or stale ownership contract")
    if expected != actual:
        diff = difflib.unified_diff(actual.splitlines(), expected.splitlines(), lineterm="")
        raise SystemExit("\n".join(diff))
    print(f"Memory inventory matches {len(expected.splitlines()) - 2} production scopes")


if __name__ == "__main__":
    main()
