#!/usr/bin/env python3
"""Summarize paired scalar/RVV memtier JSON evidence without hiding any round."""

import argparse
import json
import re
import statistics
import tarfile
from pathlib import Path


NAME = re.compile(r"memtier-(base|high|pipeline|large)-(scalar|rvv)-(\d+)\.json$")
CPU_NAME = re.compile(r"memtier-cpu-(base|high|pipeline|large)-(scalar|rvv)-(\d+)\.out$")


def read_evidence(path, prefix="logs/memtier-", suffix=".json", glob="memtier-*.json"):
    path = Path(path)
    if path.is_dir():
        for candidate in sorted(path.glob(glob)):
            yield candidate.name, candidate.read_text(encoding="utf-8", errors="replace")
        return
    with tarfile.open(path, "r:gz") as archive:
        for member in sorted(archive.getmembers(), key=lambda item: item.name):
            if member.isfile() and member.name.startswith(prefix) and member.name.endswith(suffix):
                handle = archive.extractfile(member)
                if handle is not None:
                    yield Path(member.name).name, handle.read().decode("utf-8", errors="replace")


def parse_cpu_records(evidence):
    """Server CPU-us/op per scenario/variant/round.

    The shared board runs at load average ~25 on 8 cores, so wall-clock QPS
    largely reports scheduler luck. Server CPU time per operation is immune to
    that contention, so it is reported alongside QPS as a cross-check rather
    than as a replacement.
    """
    records = {}
    for name, raw in read_evidence(
        evidence, prefix="logs/memtier-cpu-", suffix=".out", glob="memtier-cpu-*.out"
    ):
        match = CPU_NAME.fullmatch(name)
        if not match:
            continue
        scenario, variant, round_number = match.groups()
        fields = {}
        for line in raw.splitlines():
            if "=" in line:
                key, _, value = line.partition("=")
                fields[key.strip()] = value.strip()
        try:
            per_op = float(fields["server_cpu_us_per_op"])
        except (KeyError, ValueError):
            continue
        if per_op <= 0:
            continue
        try:
            sys_fraction = float(fields.get("server_cpu_sys_fraction", "0"))
        except ValueError:
            sys_fraction = 0.0
        # User-only CPU per op isolates what this project can actually change.
        # Total CPU/op still moves with contention because kernel syscall time
        # inflates under load (sys_fraction was observed swinging 0.44-0.74
        # across rounds on the shared board), whereas every RVV path we added
        # lives in user space.
        user_per_op = 0.0
        try:
            ops = float(fields.get("total_ops", "0"))
            user_s = float(fields.get("server_cpu_user_s", "0"))
            if ops > 0:
                user_per_op = user_s * 1e6 / ops
        except ValueError:
            user_per_op = 0.0
        records[(scenario, variant, int(round_number))] = (per_op, sys_fraction, user_per_op)
    return records


def metric(document, operation):
    stats = document["ALL STATS"][operation]
    return float(stats["Ops/sec"]), float(stats["Percentile Latencies"]["p99.00"])


def verify_get_hits(document, name):
    gets = document["ALL STATS"]["Gets"]
    ops_per_second = float(gets["Ops/sec"])
    misses_per_second = float(gets["Misses/sec"])
    if ops_per_second <= 0:
        raise ValueError(f"GET ops/sec is zero: {name}")
    miss_ratio = misses_per_second / ops_per_second
    if miss_ratio > 0.01:
        raise ValueError(f"GET miss ratio exceeds 1%: {name} ({miss_ratio:.2%})")


def median(values):
    return statistics.median(values)


def percent_delta(scalar, rvv):
    return (rvv / scalar - 1.0) * 100.0


def coefficient_variation(values):
    if len(values) < 2:
        return 0.0
    return statistics.stdev(values) * 100.0 / statistics.mean(values)


def parse_records(evidence):
    records = {}
    ignored = []
    for name, raw in read_evidence(evidence):
        match = NAME.fullmatch(name)
        if not match:
            ignored.append(name)
            continue
        scenario, variant, round_number = match.groups()
        document = json.loads(raw)
        if str(document["ALL STATS"]["Runtime"]["Interrupted"]).lower() != "false":
            raise ValueError(f"interrupted memtier round: {name}")
        verify_get_hits(document, name)
        records[(scenario, variant, int(round_number))] = {
            "SET": metric(document, "Sets"),
            "GET": metric(document, "Gets"),
        }
    if not records:
        raise ValueError("no complete memtier JSON records found")
    return records, ignored


def verify_pairs(records):
    scenarios = sorted({scenario for scenario, _, _ in records})
    for scenario in scenarios:
        scalar_rounds = {key[2] for key in records if key[:2] == (scenario, "scalar")}
        rvv_rounds = {key[2] for key in records if key[:2] == (scenario, "rvv")}
        if scalar_rounds != rvv_rounds:
            raise ValueError(f"unpaired {scenario} rounds: scalar={sorted(scalar_rounds)}, rvv={sorted(rvv_rounds)}")
    return scenarios


def render(records, scenarios, evidence, ignored):
    lines = [
        "# S2603 memtier 配对汇总",
        "",
        f"- 原始证据：`{evidence}`",
        "- 聚合：每个场景、操作和变体的逐轮原始 JSON 的中位数。P99 单位为毫秒；P99 变化为 `(RVV / 标量 - 1)`，负值表示延迟降低。",
        "- 本汇总不替代原始 JSON，也不将共享板预研数据写成最终验证平台结论。",
        "- 筛选门：同一场景的 SET、GET 均须 QPS ≥ +20%、P99 不退化、两变体 QPS CV ≤ 5%；仅通过筛选门才扩大轮次。",
        "",
        "| 场景 | 操作 | 轮次 | 标量 QPS | RVV QPS | QPS 变化 | 标量 CV | RVV CV | 标量 P99 (ms) | RVV P99 (ms) | P99 变化 |",
        "| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |",
    ]
    screening = []
    for scenario in scenarios:
        rounds = sorted(key[2] for key in records if key[:2] == (scenario, "scalar"))
        scenario_pass = True
        for operation in ("SET", "GET"):
            scalar_qps_values = [records[(scenario, "scalar", round_number)][operation][0] for round_number in rounds]
            rvv_qps_values = [records[(scenario, "rvv", round_number)][operation][0] for round_number in rounds]
            scalar_qps = median(scalar_qps_values)
            rvv_qps = median(rvv_qps_values)
            scalar_p99 = median([records[(scenario, "scalar", round_number)][operation][1] for round_number in rounds])
            rvv_p99 = median([records[(scenario, "rvv", round_number)][operation][1] for round_number in rounds])
            qps_delta = percent_delta(scalar_qps, rvv_qps)
            p99_delta = percent_delta(scalar_p99, rvv_p99)
            scalar_cv = coefficient_variation(scalar_qps_values)
            rvv_cv = coefficient_variation(rvv_qps_values)
            scenario_pass &= qps_delta >= 20.0 and p99_delta <= 0.0 and scalar_cv <= 5.0 and rvv_cv <= 5.0
            lines.append(
                f"| {scenario} | {operation} | {len(rounds)} | {scalar_qps:.2f} | {rvv_qps:.2f} | "
                f"{qps_delta:+.2f}% | {scalar_cv:.2f}% | {rvv_cv:.2f}% | {scalar_p99:.3f} | {rvv_p99:.3f} | "
                f"{p99_delta:+.2f}% |"
            )
        screening.append((scenario, scenario_pass))
    lines.extend(["", "## 三轮筛选门"])
    for scenario, passed in screening:
        lines.append(f"- {scenario}: {'通过，可扩大至六轮（3:3 顺序平衡）' if passed else '未通过，冻结当前代码，不扩大轮次'}")
    if ignored:
        lines.extend(["", "- 未纳入的 memtier 文件：" + ", ".join(f"`{name}`" for name in ignored)])
    return "\n".join(lines) + "\n"


def render_cpu(cpu_records, scenarios):
    if not cpu_records:
        return "\n## 服务端 CPU-µs/op\n\n- 本轮证据未包含 `memtier-cpu-*.out`，无法给出 CPU 口径。\n"
    lines = [
        "",
        "## 服务端 CPU-µs/op",
        "",
        "共享板 load average ≈ 25，wall-clock QPS 主要反映调度竞争，因此并列给出每次操作消耗的",
        "服务端 CPU 时间作为交叉验证。负值表示 RVV 每操作更省 CPU。",
        "",
        "> **⚠️ 这个口径优于 QPS，但在本共用板上仍不足以支撑个位数结论。** `nstrop-r4b` 实测逐轮",
        "> user µs/op 的 CV 为 19%–26%；同一份二进制在两种变体顺序下甚至给出方向相反的结果。",
        "> 「可分辨?」列把观测差异与两个变体 CV 的较大者比较，为「否」时该差异不是信号。",
        "",
        "> **「可分辨?」为「是」也不等于结论成立。** 该列只检验**随机噪声**，检验不了**系统性偏差**。",
        "> 反例就是 `nstrop-r2`：它固定先跑 scalar，产生的是一个稳定的偏移，因而 CV 很低（base",
        "> 14.3%/11.9%）、本列判为「是」，但 `nstrop-r4b` 用同一份二进制在顺序平衡后把符号翻了过来。",
        "> 因此必须同时确认 `bench-order-<n>.env` 显示变体顺序在轮次间交替，且轮次为偶数。",
        "",
        "| 场景 | 轮次 | 标量 总µs/op | RVV 总µs/op | 总变化 | 标量 用户µs/op | RVV 用户µs/op | 用户变化 | 用户CV(标量/RVV) | 可分辨? | 标量 sys% | RVV sys% |",
        "| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :-: | ---: | ---: |",
    ]
    for scenario in scenarios:
        rounds = sorted(
            key[2] for key in cpu_records if key[:2] == (scenario, "scalar")
        )
        paired = [
            r for r in rounds if (scenario, "rvv", r) in cpu_records
        ]
        if not paired:
            continue
        vals = lambda v, i: [cpu_records[(scenario, v, r)][i] for r in paired]
        get = lambda v, i: median(vals(v, i))
        s_tot, v_tot = get("scalar", 0), get("rvv", 0)
        s_usr, v_usr = get("scalar", 2), get("rvv", 2)
        usr_delta = percent_delta(s_usr, v_usr) if s_usr > 0 else 0.0
        s_cv, v_cv = coefficient_variation(vals("scalar", 2)), coefficient_variation(vals("rvv", 2))
        # A difference smaller than the run-to-run spread is not a signal. Compare
        # the observed delta against the larger of the two CVs rather than letting
        # a median alone imply a direction.
        resolvable = "是" if abs(usr_delta) > max(s_cv, v_cv) else "**否**"
        lines.append(
            f"| {scenario} | {len(paired)} | {s_tot:.3f} | {v_tot:.3f} | "
            f"{percent_delta(s_tot, v_tot):+.2f}% | {s_usr:.3f} | {v_usr:.3f} | "
            f"{usr_delta:+.2f}% | {s_cv:.1f}% / {v_cv:.1f}% | {resolvable} | "
            f"{get('scalar', 1) * 100:.1f}% | {get('rvv', 1) * 100:.1f}% |"
        )
    lines.extend([
        "",
        "两个口径的用途不同：",
        "",
        "- **用户 µs/op** 是本项目能改变的部分，也是判断 RVV 改动是否生效的主口径。",
        "- **总 µs/op** 含内核 syscall 与网络栈；它在共享板上会随竞争漂移（实测 sys 占比在轮次间",
        "  摆动于 0.44–0.74），因此单看总口径可能把调度噪声误读为代码变化。",
        "- **sys 占比** 直接给出上限：sys 越高，任何用户态优化（包括 RVV）能影响的总量越小。",
    ])
    return "\n".join(lines) + "\n"


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--evidence", required=True, help="remote-evidence.tgz or an extracted logs directory")
    parser.add_argument("--output", required=True, help="Markdown output path")
    args = parser.parse_args()
    records, ignored = parse_records(args.evidence)
    scenarios = verify_pairs(records)
    cpu_records = parse_cpu_records(args.evidence)
    text = render(records, scenarios, args.evidence, ignored) + render_cpu(cpu_records, scenarios)
    Path(args.output).write_text(text, encoding="utf-8")


if __name__ == "__main__":
    main()
