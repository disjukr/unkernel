#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Jeremy Su
"""Check a complete native ISA application report and print its medians.

Ratios are x86-64 time / AArch64 time; values above one favor AArch64.
"""
import argparse
from collections import Counter
import json
from pathlib import Path
import re
import statistics

p = argparse.ArgumentParser(description=__doc__)
p.add_argument("report", type=Path)
p.add_argument("--json", type=Path, help="also save numeric summaries and ranges")
a = p.parse_args()
report = json.loads(a.report.read_text())
spec = report["spec"]


def require(condition, reason):
    if not condition:
        p.error(reason)


require(report.get("timingEligible") is True and not spec.get("diagnostic") and not spec.get("profiles"), "ineligible timings")
require(len(spec["kernels"]) == 1, "expected one common kernel")
require({e["name"] for e in spec["engines"]} == {"x86-64", "aarch64"} and len(spec["engines"]) == 2, "expected two native ISA engines")
rounds = spec.get("rounds", 3)
require(isinstance(rounds, int) and rounds >= 3, "at least three boots required")
kernel = spec["kernels"][0]["name"]
names = [w["name"] for w in spec["workloads"]]
require(len(set(names)) == len(names), "duplicate workloads")
references = {r["name"]: r for r in report["references"]}
require(set(references) == set(names) and len(report["references"]) == len(names), "incomplete or duplicate physical references")
expected = {(r, kernel, name, engine, phase) for r in range(rounds) for name in names
            for engine in ("x86-64", "aarch64") for phase in ("first", "later")}
seen = set()
groups = {}
for s in report["samples"]:
    key = (s["round"], s["kernel"], s["workload"], s["engine"], s["phase"])
    require(key in expected and key not in seen, "unexpected or duplicate sample")
    seen.add(key)
    ref = references[s["workload"]]
    require(s.get("valid") is True and not s.get("error") and s.get("signal") is None and
            s["status"] == ref["status"] and s["comparedSha256"] == ref["sha256"], "invalid execution or output")
    require(not s.get("warnings") and s["jit"]["failed"] == 0 and s["jitBefore"]["failed"] == 0, "host JIT failure or warning")
    require(not s.get("profile") and not s.get("kwemu") and not s.get("kwemuBefore"), "instrumented sample")
    require(isinstance(s["ms"], (float, int)) and 0 < s["ms"] < float("inf"), "invalid elapsed time")
    groups.setdefault((s["workload"], s["engine"], s["phase"]), []).append(s["ms"])
require(seen == expected, "incomplete sample matrix")
expected_setups = Counter((r, kernel, tuple(command)) for r in range(rounds) for command in spec["setup"])
setups = report.get("setups", [])
require(Counter((s["round"], s["kernel"], tuple(s["command"])) for s in setups) == expected_setups and
        all(s["status"] == 0 for s in setups), "incomplete or unsuccessful setup")
require(len(report["consoles"]) == rounds and
        {(c["round"], c["kernel"]) for c in report["consoles"]} == {(r, kernel) for r in range(rounds)} and
        all(not c["warnings"] and not re.search(r"Kernel panic|BUG:|Bad page map", c["text"]) for c in report["consoles"]),
        "boot failure, warning or missing console")

summary = []
print("Times are first/later medians in milliseconds; ratio > 1 favors AArch64.\n")
print("| Workload | AArch64 | x86-64 | x86-64 / AArch64 |")
print("| --- | ---: | ---: | ---: |")
for name in names:
    cells = {"aarch64": [], "x86-64": [], "ratio": []}
    for phase in ("first", "later"):
        row = {"workload": name, "phase": phase}
        for engine in ("aarch64", "x86-64"):
            times = groups[name, engine, phase]
            row[engine] = dict(median=statistics.median(times), minimum=min(times), maximum=max(times))
            cells[engine].append(f'{row[engine]["median"]:.2f}')
        row["ratio"] = row["x86-64"]["median"] / row["aarch64"]["median"]
        cells["ratio"].append(f'{row["ratio"]:.2f}')
        summary.append(row)
    print(f'| {name} | {" / ".join(cells["aarch64"])} | {" / ".join(cells["x86-64"])} | {" / ".join(cells["ratio"])} |')
if a.json:
    a.json.write_text(json.dumps(summary, indent=2) + "\n")
