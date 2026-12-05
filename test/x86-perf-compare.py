#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Jeremy Su
"""Summarize a complete same-kernel run from x86-kernel-bench.mjs."""
import argparse
from collections import Counter
import itertools
import json
import math
from pathlib import Path
from statistics import median


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("report", type=Path)
    args = parser.parse_args()
    report = json.loads(args.report.read_text())
    spec = report["spec"]
    require(report["timingEligible"] and not spec.get("diagnostic") and not spec.get("profiles"),
            "Diagnostic timings are excluded")
    require(len(spec["kernels"]) == 1, "Use one common kernel for all engines")
    kernel = spec["kernels"][0]["name"]
    rounds = spec.get("rounds", 3)
    require(isinstance(rounds, int) and rounds >= 3, "Require at least three boots")
    workloads = [workload["name"] for workload in spec["workloads"]]
    engines = [engine["name"] for engine in spec["engines"]]
    require(workloads and len(set(workloads)) == len(workloads) and len(set(engines)) == len(engines),
            "Require distinct workload and engine names")
    require({"native", "box034", "box043"}.issubset(engines)
            and all(e == "native" or e.startswith(("box034", "box043")) for e in engines),
            "Require native execution and both Box64 releases")
    phases = ("first", "later")
    expected = set(itertools.product(workloads, engines, phases, range(rounds)))
    samples = {}
    for row in report["samples"]:
        key = (row["workload"], row["engine"], row["phase"], row["round"])
        require(row["kernel"] == kernel and key in expected and key not in samples,
                f"Unexpected or duplicate sample {key}")
        require(not row["warnings"] and row["jit"]["failed"] == 0,
                f"Host warning or JIT failure in {key}")
        require(not row.get("kwemu") and not row.get("kwemuBefore") and not row.get("profile"),
                f"Instrumented sample {key}")
        require(math.isfinite(row["ms"]) and row["ms"] > 0, f"Invalid elapsed time in {key}")
        samples[key] = row
    require(samples.keys() == expected, "Incomplete sample matrix")
    boots = Counter((entry["kernel"], entry["round"]) for entry in report["consoles"])
    require(boots == Counter((kernel, round_) for round_ in range(rounds)),
            "Incomplete or repeated boot records")
    require(all(not entry["warnings"] for entry in report["consoles"]), "Host warning during boot")
    valid_counts = Counter(row["engine"] for row in samples.values() if row["valid"])
    per_engine = len(workloads) * len(phases) * rounds
    require(valid_counts["native"] == per_engine, "Native execution failed its output or exit checks")
    print("Valid samples per engine")
    print(", ".join(f"{engine} {valid_counts[engine]}/{per_engine}" for engine in engines))
    print()
    print("| Workload | Phase | Native median (ms) | Best Box64 median (ms) | "
          "Fastest valid Box64 sample (ms) | Fastest Box64 / native median |")
    print("| --- | --- | --- | --- | --- | --- |")
    for workload, phase in itertools.product(workloads, phases):
        valid_times = {}
        for engine in engines:
            rows = (samples[workload, engine, phase, round_] for round_ in range(rounds))
            valid_times[engine] = [row["ms"] for row in rows if row["valid"]]
        native = median(valid_times.pop("native"))
        complete = [(median(times), engine) for engine, times in valid_times.items() if len(times) == rounds]
        candidates = [(ms, engine) for engine, times in valid_times.items() for ms in times]
        best_text, fastest_text, ratio = "—", "—", "—"
        if complete:
            ms, engine = min(complete)
            best_text = f"{ms:.2f} ({engine})"
        if candidates:
            ms, engine = min(candidates)
            fastest_text = f"{ms:.2f} ({engine})"
            ratio = f"{ms / native:.3f}×"
        print(f"| {workload} | {phase} | {native:.2f} | {best_text} | {fastest_text} | {ratio} |")


if __name__ == "__main__":
    main()
