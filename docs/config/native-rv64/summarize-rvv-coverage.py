#!/usr/bin/env python3
"""Aggregate INFO s2603 counters from a fixed S2603 coverage workload set."""

import argparse
from pathlib import Path


# lzf_copy_disjoint was retired on 2026-07-26 (measurably cost RDB LOAD CPU with
# no upside; see the note at the top of src/lzf_d.c), so the candidate set is
# seven paths. Older evidence archived before that date still contains its
# counters; those runs must be summarized with the historical eight-path
# version of this script, not this one, or the totals will not match their
# recorded figures.
PATHS = (
    "resp_scan",
    "lzf_match",
    "hll_dense_merge",
    "hll_dense_compress",
    "bitcount",
    "bitpos",
    "bitop_basic",
)


def read_info(path):
    values = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        if ":" not in line:
            continue
        key, value = line.split(":", 1)
        if key.startswith("s2603_"):
            try:
                values[key] = int(value)
            except ValueError:
                continue
    return values


def ratio(numerator: int, denominator: int) -> float:
    return 0.0 if denominator == 0 else 100.0 * numerator / denominator


def main() -> int:
    parser = argparse.ArgumentParser(
        description="sum the fixed seven S2603 INFO coverage paths"
    )
    parser.add_argument("info_files", nargs="+", type=Path)
    parser.add_argument(
        "--require-all-paths",
        action="store_true",
        help="fail when any fixed path has zero observed calls",
    )
    args = parser.parse_args()

    totals = {
        path: {"calls_total": 0, "calls_rvv": 0, "bytes_total": 0, "bytes_rvv": 0}
        for path in PATHS
    }
    for info_path in args.info_files:
        values = read_info(info_path)
        for path in PATHS:
            for field in ("calls_total", "calls_rvv", "bytes_total", "bytes_rvv"):
                key = f"s2603_{path}_{field}"
                if key not in values:
                    raise SystemExit(f"{info_path}: missing {key}")
                totals[path][field] += values[key]

    calls_total = sum(item["calls_total"] for item in totals.values())
    calls_rvv = sum(item["calls_rvv"] for item in totals.values())
    bytes_total = sum(item["bytes_total"] for item in totals.values())
    bytes_rvv = sum(item["bytes_rvv"] for item in totals.values())
    all_observed = all(item["calls_total"] > 0 for item in totals.values())

    print(f"S2603_COVERAGE_INFO_FILES={len(args.info_files)}")
    for path in PATHS:
        item = totals[path]
        print(
            "S2603_COVERAGE_PATH="
            f"{path} calls={item['calls_rvv']}/{item['calls_total']}"
            f" call_ratio={ratio(item['calls_rvv'], item['calls_total']):.2f}"
            f" bytes={item['bytes_rvv']}/{item['bytes_total']}"
            f" byte_ratio={ratio(item['bytes_rvv'], item['bytes_total']):.2f}"
        )
    print(
        "S2603_COVERAGE_TOTAL="
        f"calls={calls_rvv}/{calls_total} call_ratio={ratio(calls_rvv, calls_total):.2f}"
        f" bytes={bytes_rvv}/{bytes_total} byte_ratio={ratio(bytes_rvv, bytes_total):.2f}"
    )
    print(f"S2603_COVERAGE_ALL_PATHS_OBSERVED={int(all_observed)}")
    if args.require_all_paths and not all_observed:
        return 2
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
