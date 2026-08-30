#!/usr/bin/env python3
"""Audit the fixed S2603 function denominator against a source tree."""
import argparse
import re
import subprocess
from pathlib import Path

BASELINE = "5a693aaed0842c4eef21c706b79fa49938ca9f6c"  # Redis 8.8.0
MANIFEST = Path(__file__).with_name("s2603-function-denominator.tsv")
# Pinned counts make parser drift fail closed instead of shrinking the scope.
EXPECTED_BASELINE_FUNCTIONS = 95
EXPECTED_BASELINE_CALLS = 132
FILES = [
    "networking.c", "server.c", "db.c", "dict.c", "object.c", "sds.c",
    "resp_parser.c", "t_string.c", "t_list.c", "t_set.c", "t_zset.c",
    "t_hash.c", "t_stream.c", "t_array.c", "rdb.c", "aof.c", "rio.c",
    "replication.c", "bitops.c", "sort.c", "geo.c", "hyperloglog.c",
    "expire.c", "lzf_c.c", "lzf_d.c",
]
MEM = re.compile(r"\b(?:memcpy|memset|memmove|memcmp|memchr)\s*\(")
CALL = re.compile(r"\b(?P<name>[A-Za-z_]\w*)\s*\(")
CONTROL = {"if", "for", "while", "switch", "catch", "defined", "do"}
MARKERS = ("S2603_MEM", "respScanFindByte", "redisRespScanFindByteRvv", "redisPopCountRvv",
           "redisBitposRvv", "bitopCommandRvv", "lzfMatchLength", "lzfMatchLengthRvv",
           "hllMergeDenseRvv", "hllDenseCompressRvv", "s2603Rvv")


def strip_test_sections(text):
    out, depth = [], 0
    for line in text.splitlines(True):
        directive = re.match(r"\s*#\s*(if|ifdef|ifndef|elif|else|endif)\b(.*)", line)
        if depth:
            if directive and directive.group(1) in ("if", "ifdef", "ifndef"):
                depth += 1
            elif directive and directive.group(1) == "endif":
                depth -= 1
            continue
        test_guard = directive and (
            directive.group(1) == "ifdef" and directive.group(2).strip() == "REDIS_TEST" or
            directive.group(1) == "if" and re.fullmatch(r"\s*defined\s*\(\s*REDIS_TEST\s*\)\s*", directive.group(2)))
        if test_guard:
            depth = 1
            continue
        out.append(line)
    return "".join(out)


def scrub(text):
    text = strip_test_sections(text)
    out = list(text)
    state = "code"
    i = 0
    while i < len(text):
        c = text[i]
        if state == "code":
            if text.startswith("//", i):
                out[i:i + 2] = "  "; i += 2; state = "line"; continue
            if text.startswith("/*", i):
                out[i:i + 2] = "  "; i += 2; state = "block"; continue
            if c in "\"'":
                out[i] = " "; state = c; i += 1; continue
            i += 1; continue
        if state == "line":
            if c == "\n": state = "code"
            else: out[i] = " "
            i += 1; continue
        if state == "block":
            if text.startswith("*/", i):
                out[i:i + 2] = "  "; i += 2; state = "code"
            else:
                if c != "\n": out[i] = " "
                i += 1
            continue
        if c == "\\":
            out[i] = " "; i += 1
            if i < len(text) and text[i] != "\n": out[i] = " "; i += 1
        elif c == state:
            out[i] = " "; i += 1; state = "code"
        else:
            if c != "\n": out[i] = " "
            i += 1
    clean = "".join(out)
    clean = re.sub(r"(?m)^[ \t]*#.*$",
                   lambda m: " " * len(m.group()), clean)
    return re.sub(r"(?m)^[ \t]*(?:[A-Z_][A-Z0-9_]*\s*\([^{}\n]*\)\s*)+$",
                  lambda m: " " * len(m.group()), clean)


def functions(text):
    clean = scrub(text)
    found = []
    for m in CALL.finditer(clean):
        name = m.group("name")
        if name in CONTROL:
            continue
        depth = 0
        close = m.end() - 1
        while close < len(clean):
            depth += clean[close] == "("
            depth -= clean[close] == ")"
            if depth == 0:
                break
            close += 1
        if depth or clean[close + 1:].lstrip()[:1] != "{":
            continue
        start = clean.find("{", close)
        depth = 0
        end = start
        while end < len(clean):
            depth += clean[end] == "{"
            depth -= clean[end] == "}"
            if depth == 0:
                break
            end += 1
        if depth == 0:
            found.append((name, m.start(), end + 1))
    return found, clean


def git_source(root, commit, path):
    return subprocess.check_output(
        ["git", "-C", str(root), "show", f"{commit}:src/{path}"],
        text=True, encoding="utf-8", errors="replace")


def read_manifest(path, commit):
    if not path.exists(): return None
    rows = []
    seen_baseline = None
    for line in path.read_text(encoding="utf-8").splitlines():
        if line.startswith("# baseline="):
            seen_baseline = line.split("=", 1)[1]
        if not line or line.startswith("#") or line.startswith("file\t"):
            continue
        fields = line.split("\t")
        if len(fields) != 3: raise ValueError(f"bad denominator row: {line}")
        if fields[0] not in FILES or int(fields[2]) < 1:
            raise ValueError(f"bad denominator row: {line}")
        rows.append((fields[0], fields[1], int(fields[2])))
    if seen_baseline != commit:
        raise ValueError(f"denominator baseline mismatch: {seen_baseline} != {commit}")
    if len({(p, n) for p, n, _ in rows}) != len(rows):
        raise ValueError("denominator contains duplicate functions")
    return rows


def call_functions(text, token, fs):
    clean = scrub(text)
    names = {}
    for m in re.finditer(token, clean):
        owner = next((n for n, a, b in fs if a <= m.start() < b), None)
        if owner: names[owner] = names.get(owner, 0) + 1
    return names


def baseline_rows(root, commit):
    rows = []
    for path in FILES:
        base = git_source(root, commit, path)
        fs, _ = functions(base)
        rows += [(path, name, calls)
                 for name, calls in call_functions(base, MEM, fs).items()]
    return sorted(rows)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", default=".")
    ap.add_argument("--baseline", default=BASELINE)
    ap.add_argument("--manifest", default=str(MANIFEST))
    ap.add_argument("--output")
    args = ap.parse_args()
    root = Path(args.root).resolve()
    manifest = Path(args.manifest).resolve()
    # Always derive the denominator from the pinned baseline; the TSV is a
    # reviewable record, not an input that can silently shrink the denominator.
    expected = baseline_rows(root, args.baseline)
    if args.baseline == BASELINE:
        if len(expected) != EXPECTED_BASELINE_FUNCTIONS:
            raise ValueError(f"baseline function count drift: {len(expected)}")
        if sum(c for _, _, c in expected) != EXPECTED_BASELINE_CALLS:
            raise ValueError(f"baseline callsite count drift: {sum(c for _, _, c in expected)}")
    rows = read_manifest(manifest, args.baseline)
    if rows is None:
        rows = expected
    elif sorted(rows) != expected:
        raise ValueError("denominator manifest does not match baseline-derived functions")
    current = {}
    current_raw = []
    row_paths = {path for path, _, _ in rows}
    for path in FILES:
        source = root / "src" / path
        if not source.exists(): continue
        text = source.read_text(encoding="utf-8", errors="replace")
        fs, clean = functions(text)
        current_raw += [(path, m.start()) for m in MEM.finditer(clean)]
        if path in row_paths:
            current[path] = {name: clean[a:b] for name, a, b in fs}
    covered = []
    for path, name, calls in rows:
        covered.append(any(x in current[path].get(name, "") for x in MARKERS))
    total = len(rows)
    good = sum(covered)
    call_total = sum(c for _, _, c in rows)
    # A callsite is covered only when its owning function is covered.
    call_good = sum(c for (_, _, c), ok in zip(rows, covered) if ok)
    ratio = 100.0 * good / total if total else 0.0
    call_ratio = 100.0 * call_good / call_total if call_total else 0.0
    try: manifest_label = manifest.relative_to(root).as_posix()
    except ValueError: manifest_label = str(manifest)
    print(f"S2603_BASELINE_COMMIT={args.baseline}")
    print(f"S2603_SCOPE_FILES={len(FILES)}")
    print(f"S2603_BASELINE_FUNCTIONS_REBUILT={len(expected)}")
    print(f"S2603_BASELINE_CALLS_REBUILT={sum(c for _, _, c in expected)}")
    print(f"S2603_FUNCTION_DENOMINATOR_SOURCE={manifest_label}")
    print(f"S2603_FUNCTION_DENOMINATOR={total}")
    print(f"S2603_FUNCTION_RVV={good}")
    print(f"S2603_FUNCTION_RATIO={ratio:.2f}%")
    print(f"S2603_CALLSITE_DENOMINATOR={call_total}")
    print(f"S2603_CALLSITE_RVV={call_good}")
    print(f"S2603_CALLSITE_RATIO={call_ratio:.2f}%")
    print(f"S2603_CURRENT_UNWRAPPED_MEM_CALLS={len(current_raw)}")
    print(f"S2603_FUNCTION_COVERAGE_PASS={int(ratio >= 70.0)}")
    for (path, name, calls), ok in zip(rows, covered):
        print(f"{path}\t{name}\t{calls}\t{'RVV' if ok else 'SCALAR'}")
    if args.output:
        output = Path(args.output)
        output.parent.mkdir(parents=True, exist_ok=True)
        output.write_text("file\tfunction\tbaseline_calls\tstatus\n" +
                          "\n".join(f"{p}\t{n}\t{c}\t{'RVV' if ok else 'SCALAR'}"
                                    for (p, n, c), ok in zip(rows, covered)) + "\n",
                          encoding="utf-8")
    return 0 if ratio >= 70.0 and not current_raw else 1


if __name__ == "__main__":
    raise SystemExit(main())
