<!-- SPDX-License-Identifier: GPL-2.0-or-later -->
<!-- Copyright (C) 2026 Jeremy Su -->

# x86 module chaining and v2 regions

The native x86 front end uses the ISA-neutral chaining and v2 emitter in
`src/emu/jitcore.zig`. These implement the x86-modules TODO in
[upstream PR #100](https://github.com/pithings/unkernel/pull/100).
The kernel ABI, slot pool, cache sizes and host capability bits are unchanged.

## Execution contract

Chaining performs the dispatcher's fast lookup using the full
`blockSetFor` hash: `(pc >> 1) ^ (pc >> 15) ^ (pc >> 63)`, masked to the
set count, with the x86 set bit flipped. The high key bit distinguishes
i386 from x86-64; it remains present in compiled control flow and is
removed when writing i386's architectural RIP. The exec-TLB generation
and compiled-state checks still precede entry. A successful chain charges
the destination, marks it referenced, and updates both `cur` and `cur_slot`.
Side exits refund only the source's unexecuted instructions.

Only normal completed and side exits may chain. A checked-entry stop
returns to the dispatcher, including when its op identity is stale but
its PC and exec-TLB generation still match. x86 also checks debug-state
changes and the interrupt shadow before chaining: a destination prologue
must not consume an SS shadow or pass a TF transition. Far transfers,
including IRET, execute at the dispatcher boundary because they can
change CS and the block's execution mode. Near transfers retain their
compiled implementations.

Module format v2 partitions the region's control-flow graph into strongly
connected components. Direct and conditional branches, fallthroughs and
call return sites retain mode-tagged keys. Indirect jumps and stack returns
conservatively reach every member, keeping recursive and return-threaded
cycles in one cluster. Cluster transfers
materialize lazy arithmetic state and spill the source cluster's written
registers before entering the destination's checked entry. Local counts
are patched separately for each cluster. A single module-level flags
helper follows all cluster functions, with the union of their required
flag kinds; both normal recovery and compile-window warming use its
actual function index. All exits use the front end's PC writer, including
the bounded nesting fallback when tail calls are unavailable.

Cross-module calls use `return_call_indirect`; v2 transfers use
`return_call` when supported. This follows the
[WebAssembly execution rules](https://webassembly.github.io/spec/core/exec/instructions.html#exec-return-call-indirect)
and [validation rules](https://webassembly.github.io/spec/core/valid/instructions.html#valid-return-call-indirect).
Without tail calls chaining is disabled and v2 retains the shared core's
bounded call depth. A single strongly connected cluster retains v1 layout.

## Reproduction

Run commands on a physical x86-64 test host with the prerequisites in
`kernel/README.md` and the pinned toolchain. SHA-NI is needed by the
existing physical x86 reference tests. Do not run timed measurements
concurrently with builds, tests or profiling.

Preserve the unmodified checkout's CPU harness and guests before applying
the change:

```sh
zig build install-x64 --prefix baseline
KW_BUILD="$PWD/kernel-before" kernel/build.sh kernel
```

Then build and validate the changed checkout:

```sh
zig build install-x64
zig build test-x64
zig build test-x64 -Dkwemu-atomics=true --prefix atomics
QEMU_AARCH64=qemu-aarch64-static zig build test -Dkwemu-a64-fuzz=20000
KW_BUILD="$PWD/kernel-build" kernel/build.sh kernel
KW_BUILD="$PWD/kernel-build" kernel/build.sh smp
KW_BUILD="$PWD/kernel-build" guest/build.sh base
KW_BUILD="$PWD/kernel-build" kernel/build.sh datadisk
KW_BUILD="$PWD/kernel-build" KWEMU_KERNEL_JOBS=8 node test/x64-kernel-audit.mjs
KW_BUILD="$PWD/kernel-build" KW_JIT_V2=1 KWEMU_KERNEL_JOBS=8 node test/x64-kernel-audit.mjs
```

`test-x64` includes v1, chained v1, v2 with chaining, and v2 without tail
calls, each with SIMD enabled and disabled. New differentials force
separate modules, check destination charging and final-block ownership,
exercise IRQ/generation/budget refusals, verify v2 actually emits distinct
clusters plus a shared helper, and cover debug changes, SS shadows and
far-return mode switches with both destination decodes precompiled.
Existing tests retain full register/memory comparisons, fault and
self-modification checks, checked-entry guards, and seeded instruction
fuzzing in both modes.

CPU measurements use the checked-in specification:

```sh
taskset -c 0-7 node test/x64-bench.mjs test/x64-module-bench.json cpu-results.json
```

The specification rotates eight JIT variants and a decoded control over
five measured rounds, with
one retained warmup per workload/variant. It covers memory, Fibonacci,
SHA, interpreter dispatch and floating point in x86-64 and i386. Each
variant records its explicit JIT capability overrides; output, exit status,
retirement counts and host compilation failures are checked. Raw reports
include input hashes, hardware, Node/V8 versions and every timing sample.
For the AArch64 regression control, set `"isa": "a64"`, select the five
AArch64 builds of the same workloads, and retain the same variants. The
driver then uses the AArch64 harness and qemu-aarch64 as the output oracle.
Application measurements use the existing `x86-kernel-bench.mjs` protocol
and pinned inputs described in [x64-performance.md](x64-performance.md).
After preparing those inputs, extract the exact AArch64 and application
specifications from the evidence and run them with the same affinity:

```sh
python3 - <<'PYCODE'
import gzip, json
with gzip.open('test/results/x64-module-chaining.json.gz', 'rt') as f:
    reports = json.load(f)['reports']
for name, target in [('a64_cpu', 'a64-module-bench.json'),
                     ('applications', 'applications.json')]:
    with open(target, 'w') as f:
        json.dump(reports[name]['spec'], f, indent=2)
        f.write('\n')
PYCODE
QEMU_AARCH64=qemu-aarch64-static taskset -c 0-7 node test/x64-bench.mjs a64-module-bench.json a64-cpu-results.json
taskset -c 0-7 node test/x86-kernel-bench.mjs applications.json application-results.json
```

## Correctness results

2026-12-04 (UTC+8), Intel Core Ultra 7 270K Plus, 24 CPUs, Zig 0.16.0,
LLVM 23.1.5, patched LLD 22.1.8, Binaryen 133 and qemu-aarch64 11.1.4. Formal timing runs use
Node 24.21.0. The host's default Node 26.13.1 also supplies additional
regression coverage. No browser tests were run.

- Native x86 units: 110 passed, 12 expected skips, zero failures.
- x86 Wasm units on Node 26: all sixteen normal/atomics, format and SIMD
  combinations pass 108 tests each. Every configuration reports zero
  host compile failures and zero installed slots left over. Node 24's
  normal v2 configuration separately passes the same 108 tests. After
  the final RET graph correction, all eight affected v2 configurations
  repeat fourteen focused differential tests on Node 24, including the
  200 seeded x86/i386 programs and the new RET-cycle assertion.
- Physical guest differentials: 210 comparisons each for normal v2 on
  Node 26, atomics v2 on Node 24, and normal v2 without tail calls on
  Node 24. Every runner, including lowered modules, no-SIMD and lockstep,
  retains the physical CPU's output.
- AArch64: the native unit suite and 99 guest comparisons pass. Node 24
  runs six complete Wasm configurations: v1, no-SIMD, no-FMA, chaining,
  v2 with chaining, and v2 without tail calls. Each passes 158 units with
  one expected skip and runs 20,000 seeded soups against the reference,
  including budgets, IRQs, SMC, remaps, faults and flushes during compilation.
  All six report zero host compile failures and zero installed slots.
  The v2 run includes 331,311 fuzz compiles, 171,788 region grows,
  52,218,307 compiled entries and 160,430 flushes during compilation.
- Rebuilt UP/SMP kernel matrices: 79/79 each with chaining, v2 with
  chaining, and v2 without tail calls: 237 accepted cases. These include
  both guest ISAs, memory32/memory64, JIT/no-JIT, mixed execs, atomic and
  fault differentials, and repeated two/four-CPU SMP checks.
- Node 24 SDK suite with two guest CPUs and explicit
  `UNKERNEL_TEST_CONCURRENCY=2`: 159 passed, ten optional skips, zero
  failures. Three additional v2 snapshot/restore checks pass, including
  a busy SMP machine restored twice.
- Five isolated mutation controls fail as intended: wrong x86 set hash,
  chaining after a checked-entry stop, missing debug/shadow protection,
  a hard-coded v2 helper index, and executing far transfers inside the
  old mode's module. The unmodified focused suite passes all six feature
  and entry-guard differentials.

The first SDK run used the suite's default host-sized concurrency despite
Node's separate `--test-concurrency` argument. Its worker host-command
abort-notification assertion failed: guest output and exit status matched,
but the host callback was not observed within the test's deadline. That
run is retained as a failure. The complete rerun with the suite's explicit
two-way concurrency passes without changing assertions. This establishes
the controlled run, not unrestricted timing guarantees under host load.
The ten optional skips include unavailable distro images and optional
network cases. Physical AArch64 memory ordering and browser engines are
not established by these x86-host results.

## Performance results

2026-12-04 (UTC+8), Node 24.21.0, CPUs 0–7, one guest CPU, and 2 GiB
for the application VMs. No builds, validation or profiling overlap the
accepted timings. All 540 final x86 CPU samples, 330 final AArch64 CPU
samples and 132 final application samples are correct and eligible.
Warmups remain in the CPU data and are excluded from medians. Application
first/later executions remain separate, with three rotated boots per kernel.
There are zero application host warnings or JIT compilation failures.

CPU medians in milliseconds follow. `before` is the unmodified front end;
`v1` disables chaining, `chain` is the default enabled chaining path,
`v2-chain` combines both features, and `v2-notail` exercises bounded cluster
calls. The no-SIMD columns deliberately disable vector lowering and are
capability controls, not an equivalent-speed comparison to SIMD-enabled
execution. `decoded` disables the JIT.

| Workload | before | v1 | chain | v2 | v2-chain | v2-notail | chain-nosimd | v2-nosimd | decoded |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| x64-mem | 13.96 | 12.30 | 13.64 | 13.34 | 13.48 | 13.30 | 68.64 | 67.43 | 58.83 |
| x64-fib | 96.62 | 96.85 | 96.55 | 96.52 | 96.76 | 97.24 | 96.09 | 96.25 | 838.33 |
| x64-sha | 34.75 | 35.37 | 34.73 | 35.27 | 34.44 | 34.62 | 33.79 | 33.80 | 263.53 |
| x64-interp | 126.42 | 125.25 | 125.36 | 125.59 | 123.97 | 125.43 | 125.68 | 125.12 | 531.40 |
| x64-fp | 105.17 | 104.71 | 104.93 | 104.44 | 104.35 | 104.39 | 162.58 | 162.35 | 117.57 |
| i386-mem | 146.56 | 145.93 | 146.22 | 145.97 | 146.48 | 145.71 | 201.94 | 201.92 | 221.67 |
| i386-fib | 193.61 | 193.69 | 191.51 | 193.75 | 191.36 | 194.04 | 191.18 | 191.31 | 976.56 |
| i386-sha | 128.91 | 128.51 | 129.70 | 128.63 | 130.10 | 128.79 | 129.73 | 130.20 | 362.66 |
| i386-interp | 181.76 | 177.38 | 182.92 | 177.10 | 182.62 | 177.39 | 260.14 | 259.29 | 536.10 |
| i386-fp | 108.84 | 108.74 | 108.66 | 107.87 | 107.91 | 107.89 | 165.76 | 165.61 | 119.31 |

### RET graph correction

The initial v2 graph separated call/return cycles into different functions.
That forced complete arithmetic-flag materialization and register spills
on frequent transfers. Stack return targets have no fixed static member;
the final graph conservatively connects RET to every member, just as an
indirect jump does. Recursive and return-threaded cycles then stay within
one strongly connected cluster and retain deferred flags. A one-cluster
region uses the shared core's normal v1 layout. This is a general graph
policy, not a Fibonacci-specific exception.

The initial and final CPU experiments both retain their own interleaved
unmodified controls. Median milliseconds:

| Workload / configuration | Initial graph | Conservative RET graph |
| --- | ---: | ---: |
| x64-fib / before | 96.50 | 96.62 |
| x64-fib / v1 | 96.70 | 96.85 |
| x64-fib / v2 | 126.66 | 96.52 |
| x64-fib / v2-chain | 125.31 | 96.76 |
| x64-fib / v2-notail | 133.92 | 97.24 |
| i386-fib / before | 192.97 | 193.61 |
| i386-fib / v1 | 192.61 | 193.69 |
| i386-fib / v2 | 227.37 | 193.75 |
| i386-fib / v2-chain | 227.16 | 191.36 |
| i386-fib / v2-notail | 236.48 | 194.04 |

The corrected v2 Fibonacci timings return to the unmodified control's
range. The regression test checks both actual multi-cluster emission and
merging a RET cycle back into a single cluster. After this policy change,
eight affected normal/atomics v2/SIMD/tail configurations each pass fourteen
focused tests on Node 24, including both seeded instruction fuzzers,
deferred-state consumers, entry guards, budgets and far-mode transfers.
The rebuilt final v2 kernel matrix passes another 79/79 cases.

### AArch64 regression control

The same driver selects `isa: "a64"` and qemu-aarch64 11.1.4 as the output
oracle. `before-chain` and `before-v2` enable those existing capabilities
on the unmodified AArch64 implementation, so their corresponding final
columns compare the same configurations. All variants retain the same
five workloads and five measured rounds.

| Workload | before | before-chain | before-v2 | v1 | chain | v2 | v2-chain | v2-notail | chain-nosimd | v2-nosimd | decoded |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| a64-mem | 12.58 | 12.83 | 11.93 | 12.60 | 12.83 | 12.52 | 12.86 | 12.49 | 12.89 | 12.07 | 42.60 |
| a64-fib | 53.48 | 54.27 | 54.06 | 53.43 | 53.97 | 53.52 | 54.29 | 53.47 | 54.06 | 53.88 | 292.51 |
| a64-sha | 17.67 | 17.12 | 16.84 | 17.13 | 17.27 | 17.08 | 17.12 | 17.21 | 17.07 | 16.64 | 100.78 |
| a64-interp | 37.94 | 37.72 | 37.86 | 37.86 | 37.05 | 37.16 | 37.00 | 37.19 | 37.01 | 35.48 | 202.01 |
| a64-fp | 23.75 | 23.91 | 23.24 | 23.61 | 23.95 | 23.77 | 23.95 | 23.68 | 23.72 | 23.05 | 29.25 |

### Complete applications

The prepared eleven-workload specification and pinned Python/Node roots
follow `x64-performance.md`. Both kernels use the same current initramfs,
inputs, mounts, arguments and physical x86 output references. Disposable
RAM roots leave persistent disks untouched. Raw evidence retains every
input hash, setup result, console, warning counter and individual sample.
First/later median milliseconds:

| Workload | Before first / later | Chaining first / later | Time change first / later |
| --- | ---: | ---: | ---: |
| coremark3000 | 1213.07 / 1131.29 | 1084.72 / 991.02 | -10.58% / -12.40% |
| gzip8m | 783.67 / 780.85 | 694.93 / 707.09 | -11.32% / -9.45% |
| sha256sum4m | 42.79 / 41.32 | 42.70 / 42.09 | -0.21% / +1.85% |
| sort200k | 892.70 / 889.07 | 800.79 / 812.43 | -10.30% / -8.62% |
| python-loop | 11754.22 / 12085.61 | 12721.05 / 11265.70 | +8.23% / -6.78% |
| python-mix | 9273.98 / 9342.02 | 8664.17 / 8899.27 | -6.58% / -4.74% |
| python-start | 258.82 / 256.91 | 258.67 / 257.64 | -0.06% / +0.28% |
| spawn40 | 94.71 / 94.84 | 95.42 / 94.23 | +0.75% / -0.65% |
| node-cpu | 3574.52 / 3242.75 | 3469.36 / 3054.47 | -2.94% / -5.81% |
| node-crypto | 4743.77 / 4558.99 | 4790.26 / 4561.87 | +0.98% / +0.06% |
| node-start | 380.24 / 380.68 | 404.26 / 355.32 | +6.32% / -6.66% |

The geometric mean speed ratio over the 22 first/later medians is 1.039×. This does not establish a uniform win. In particular, first Python loop
and first Node startup regress in the final set, while their repeated
executions improve. The initial complete application control and final
set retain those variations rather than deleting unfavorable samples.
Startup and ASLR-dependent layout variation remain material.

The following ranges retain all three boot samples for the cases with
opposing first/later results; no outlier is discarded:

| Workload / phase | Before range (ms) | Chaining range (ms) |
| --- | ---: | ---: |
| python-loop / first | 10939.19–12777.99 | 11698.03–13205.69 |
| python-loop / later | 11291.55–12207.02 | 11144.98–13057.62 |
| node-start / first | 348.23–427.65 | 333.07–433.93 |
| node-start / later | 367.49–409.28 | 345.08–399.26 |
| sha256sum4m / first | 41.62–42.79 | 42.67–43.41 |
| sha256sum4m / later | 41.23–42.11 | 41.95–42.15 |

These overlapping ranges do not resolve a small startup/layout regression
from run-to-run variation. They are a verification limit, not evidence of
an improvement. The substantial repeatable v2 recursion regression is
resolved by the RET graph correction; the report does not claim every
application phase becomes faster. The existing default remains v1 with
chaining, with v2 explicitly selected by the host capability.

## Review evidence

[Compressed evidence](results/x64-module-chaining.json.gz) contains the
source patch, source-file hashes, exact benchmark specifications, all raw
samples and ranges, complete and focused unit logs, physical/QEMU guest
logs, kernel matrix summaries, SDK failure/rerun logs and the five negative
controls. Checkout paths are normalized and host names removed. Original
specification hashes are retained separately where path normalization
changes a specification; binary and workload hashes remain unchanged.

Inspect it with Python's standard library, for example:

```sh
python3 - <<'PYCODE'
import gzip, json
with gzip.open('test/results/x64-module-chaining.json.gz', 'rt') as f:
    evidence = json.load(f)
for name in ('cpu', 'a64_cpu', 'applications'):
    report = evidence['reports'][name]
    print(name, len(report['samples']), all(s['valid'] for s in report['samples']))
PYCODE
```
