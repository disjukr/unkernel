<!-- SPDX-License-Identifier: GPL-2.0-or-later -->
<!-- Copyright (C) 2026 Jeremy Su -->

# Native x86 performance investigation

The native x86 front end retains the reference executor and uses the
shared kwemu MMU, decoded block cache and Wasm JIT. Box64 is a comparison
workload running through the AArch64 front end in the same kernel.
It is never part of the native executor.

The acceptance target is the fastest correct result from Box64 0.3.4 and
0.4.3 for every comparable workload in [upstream PR #100](https://github.com/pithings/unkernel/pull/100),
while preserving startup and compatibility. This target is not yet met.
The original maintainer's scripts and input files are unavailable. The
reconstructed workloads cover the published categories and sizes.
[Upstream PR #111](https://github.com/pithings/unkernel/pull/111) and
`test/x64-audit.md` define the correctness baseline.

## Measurement rules

Run builds and measurements on a physical x86-64 host. Use the same Node,
guest executables, inputs, kernel configuration and runtime flags for
each comparison. Keep timings separate from statistics and CPU profiling
builds, whose counters measurably affect generic instruction execution.
Do not run builds, audits or other benchmark jobs alongside a timed run.

`x64-bench.mjs` measures the CPU harness without Linux. It checks stdout,
exit status, guest instruction count and JIT errors against physical
execution. Each sample uses a fresh Wasm instance. Round zero is retained
as warmup; at least three measured rounds rotate variant order. Optional
inspector profiles run in an additional round excluded from the median.
Statistics instrumentation observed in harness output marks the report
`timingEligible: false` and replaces timing summaries with `DIAGNOSTIC`.
Keep per-sample eligibility as well, so profile rounds cannot be mistaken
for accepted timings when reading raw JSON.
Set `"diagnostic": "REASON"` in either driver's specification for a run
with concurrent validation, a custom preload or another reason to exclude
all timings. This forces the report, and CPU harness samples, to be
ineligible while retaining every correctness check.
`variableInstructions` is only for a workload with variable diagnostic
output such as CoreMark's elapsed time; deterministic workloads must have
identical retirement counts. `compareLines` selects validated outputs
when a workload also prints elapsed time.

`x86-kernel-bench.mjs` measures full guest processes. Every configured
engine runs the same executable and input on every configured kernel.
Each of three boots records first and immediately repeated executions;
kernel and engine order rotate between boots. These labels describe this
sequence, not a claim of completely cold host or guest caches. Box64's
default cache behavior remains enabled in disposable guest RAM. Wrong
output, a signal, a timeout or a kernel panic invalidates the sample.
A configuration with any invalid sample is reported as `INVALID`;
it cannot count as a speed win. Raw stdout hashes, stderr, timing samples,
input hashes, specifications, Node/V8 versions and hardware are retained
in JSON. Binary output, including gzip, is compared byte for byte.
Every sample also retains the starting and ending JIT counters and new
host warnings. The whole boot must retain zero JIT failures for a timing
to be accepted; a failure in an earlier workload can therefore invalidate
a later correct output. Keep both counter snapshots to identify the
originating sample. Do not silently discard host compilation warnings.
For a separate diagnostic run, preload `test/kwemu-jit-capture.mjs` with
`node --import ./test/kwemu-jit-capture.mjs ...`. Set
`KWEMU_JIT_CAPTURE_DIR` to choose the output directory; its default is
`vendor/build/jit-failures`. It saves the failed synchronous Wasm module
and original error without replacing that error or changing successful
module construction. Diagnostic timings do not count for acceptance.

For per-process CPU profiles, add `"profiles": "vendor/build/app-profiles"`
to a separate application specification. The driver starts and stops the
Node inspector around each guest execution, saves its `.cpuprofile`, and
retains the file name in the sample. It records before/after kwemu words
when the kernel exposes statistics (`kernel/build.sh stats`). Such a
profiled report, or one with observed kwemu instrumentation, sets
`timingEligible` to false and prints `DIAGNOSTIC` instead of timing medians.
Output, signal and cumulative host-JIT validation remain mandatory.

For generated-module names in CPU profiles, preload
`test/kwemu-jit-names.mjs` and set `KWEMU_PROFILE_MODULES` to an empty
output directory. It saves original module bytes under their SHA256 and
appends only a custom function-name section to the instantiated module.
Profiles then identify generated functions by that original hash. The
manifest records original and named sizes. This is a diagnostic run:
set the specification's `diagnostic` reason and exclude its timings.
The preload selects modules with the emitter's sole function export `f`
and requires their current no-function-import contract. Other synchronous
modules, including Node's TypeScript compiler, retain their normal
construction. `node --test test/kwemu-jit-names.test.mjs` checks actual
TypeScript initialization, unrelated imports, original captured bytes and
the strict generated-entry import check. The preload does not alter
instructions or supply an execution backend.

CoreMark must receive `0 0 0x66 3000`: setting `ITERATIONS` at build time
does not prevent the argument-based port from auto-calibrating when
invoked without arguments. Check both the reported iteration count and
the list/matrix/state/final CRCs. A 3000-iteration elapsed time comparison
does not claim an official CoreMark score when the minimum duration is
not reached.

## Reproduce the inputs

Use Node 24, Zig 0.16.0, the project's patched linker/Binaryen toolchain,
`dpkg-deb`, Git and Python 3. Prepare the normal base initramfs and two
kernel binaries before measuring, and retain separate original and
modified CPU harness installation prefixes. All paths below are relative
to the checkout; choose output paths in the JSON specification explicitly.

```sh
zig build install-x64 --prefix vendor/perf-after
test/x86-perf-image.py python:3.13-slim vendor/perf-python-amd64 --arch amd64
test/x86-perf-image.py python:3.13-slim vendor/perf-python-arm64 --arch arm64
test/x86-perf-image.py node:24-slim vendor/perf-node-amd64 --arch amd64
test/x86-perf-prepare.sh vendor/perf-python-arm64
python3 test/x86-perf-workloads.py vendor/build/x86-perf \
  vendor/perf-python-amd64 vendor/perf-node-amd64 \
  vendor/perf-baseline/kernel.wasm vendor/build/kernel/vmlinux32.wasm
node test/x86-kernel-bench.mjs vendor/build/x86-perf/applications.json \
  vendor/build/x86-perf/applications-results.json
```

The image downloader resolves official Docker Hub images without a
container daemon or emulator and records the selected platform manifest
in `.oci-manifest.json`. For another run of the same inputs, replace the
mutable image tag with `python@sha256:...` or `node@sha256:...` from that
record. Layer and configuration sizes and digests are verified. Extraction
does not run package hooks. Existing unrelated output roots are rejected.
The preparation script pins both Box64 Debian packages by SHA256 and
CoreMark by source revision. Application inputs are deterministic and
their actual bytes are hashed, including every regular file in the
runtime roots. The benchmark copies files into RAM and uses no persistent
guest disk. Guest `/bin/sh` in these disposable copies is an AArch64 shell
so Box64 can run its host CPU discovery command; the spawn workload
explicitly executes x86 dash.

Each chroot bind-mounts the guest's `/proc`, `/sys` and `/dev` and checks
CPU discovery before timing. A preliminary application run omitted these
mounts and produced Box64 discovery errors; its timings and failures are
rejected, including the apparent Python/Node failures in that run.

The selected platform manifests on 2026-12-01 were:

| Root | Manifest SHA256 |
| --- | --- |
| python 3.13 slim, amd64 | `e123d49d13f666b842ae2b925bf30703910481c67c89edc0a6b42e09d2b2168d` |
| python 3.13 slim, arm64 | `23b1477718ab33f0a4ce93553ba085a09ac7ea65171c7f4af028a9aca223ab5d` |
| node 24 slim, amd64 | `e0e989b967dacc279681ed81774b2ce9eeebbb0efb8e0c427573235bebf1eda1` |

The generated application specification includes CoreMark 3000, gzip -6
on 8 MiB, sha256sum on 4 MiB, numeric sort of 200,000 lines, Python integer
and mixed library workloads, Node CPU and crypto workloads, Python and
Node startup, and dash spawning 40 external `true` processes. It tests
both Box64 releases with their defaults and with `DYNAREC_CALLRET=1`.
This is an explicit set of measured settings, not an exhaustive search
of Box64's configuration space.

For the same-kernel comparison, pass one kernel path to
`x86-perf-workloads.py`. Run the complete specification and retain its
JSON even if one of the Box64 configurations fails a compatibility or
output check. Then run the comparison on the test host:

```sh
python3 test/x86-perf-compare.py vendor/build/x86-perf/applications-results.json
```

The summary requires a complete sample matrix, eligible timings, every
native output check to pass, and zero host warnings or JIT failures.
It reports both the best median among configurations that pass every
sample in that phase and the fastest individual correct Box64 sample.
They answer different questions when the timing ranges overlap or a Box64
configuration intermittently produces invalid output.

For a CPU-only comparison, write a specification such as:

```json
{
  "rounds": 5,
  "variants": [
    { "name": "before-decoded", "mode": "decoded", "prefix": "vendor/perf-before" },
    { "name": "before-jit", "mode": "jit", "prefix": "vendor/perf-before" },
    { "name": "after-decoded", "mode": "decoded", "prefix": "vendor/perf-after" },
    { "name": "after-jit", "mode": "jit", "prefix": "vendor/perf-after" }
  ],
  "workloads": [
    { "name": "x64-sha", "elf": "vendor/build/x86-perf/assets/bench/kbench-x64", "args": ["sha", "1"] },
    { "name": "i386-sha", "elf": "vendor/build/x86-perf/assets/bench/kbench-i386", "args": ["sha", "1"] }
  ]
}
```

```sh
node test/x64-bench.mjs vendor/build/x86-perf/harness.json \
  vendor/build/x86-perf/harness-results.json
```

Use a separate `-Dkwemu-stats=true` installation prefix and a `profiles`
directory in the specification for diagnosis. Statistics builds preserve
Wasm function names and report decoded operation and generic encoding
families as well as compiled instruction and handback counts. x86 encoding
keys combine operand-register numbers while preserving ModRM.reg for opcode
extension groups (including integer, packed-shift, BMI and x87 groups).
Register and memory forms remain distinct. These normalized per-family keys
cannot be compared directly with earlier keys that retained every ModRM.reg;
total generic counts remain comparable. The last dictionary entry counts
unclassified overflow and must be included when reporting totals.
Statistics harnesses also print `[kwemu-cross]` dispatch counts by mode
and 48-bit PC; histogram handler `step_cross` separates these attempts
from budget-tail single steps. These are dispatch attempts, including
faults, rather than a count of retired instructions. Keys use tags 4/5 in
bits 48-63 and fit exactly in the SDK's numeric words. They share the
encoding dictionary, whose overflow must still be retained.

## Measured execution paths

2026-12-01: Intel Core Ultra 7 270K Plus, 24 logical CPUs, Node 24.21.0,
Zig 0.16.0, LLVM 23.1.5, patched LLD 22.1.8 and Binaryen 133. Timing
builds use ReleaseFast and no statistics. Portable kbench uses generic
x86-64/i686, `-O2`, and disabled loop/SLP vectorization for both versions.
The table shows five rotated measured rounds, median wall milliseconds,
before and after register rotations, memory-source register ALU operations
and memory-indirect branches were added to the decoded/JIT tiers.

| Workload | Before decoded | After decoded | Before JIT | After JIT |
| --- | ---: | ---: | ---: | ---: |
| x64 mem 2 | 80.47 | 63.83 | 27.74 | 14.17 |
| x64 fib 27 | 39.13 | 38.90 | 7.99 | 8.74 |
| x64 sha 1 | 923.17 | 268.62 | 561.34 | 31.69 |
| x64 interp 5 | 1076.17 | 714.63 | 665.49 | 253.73 |
| x64 fp 1 | 233.36 | 230.95 | 217.21 | 212.33 |
| i386 mem 2 | 443.06 | 416.97 | 254.48 | 232.48 |
| i386 fib 27 | 42.40 | 41.65 | 11.25 | 11.22 |
| i386 sha 1 | 1150.42 | 423.26 | 705.89 | 167.68 |
| i386 interp 5 | 1269.47 | 882.42 | 843.04 | 394.38 |
| i386 fp 1 | 295.67 | 302.10 | 281.11 | 289.30 |

These gains do not establish the Box64 acceptance target. The short x64
fib run becomes slower and i386 FP also becomes slower; longer runs and
profiles are needed to distinguish fixed compilation costs from sustained
execution regressions. These measurements precede the scalar FP paths below.
No instruction count, output or JIT compilation validation failed in this
CPU-only table.

With byte/word register ALU and TEST operations compiled, and with the
shared-TLB canonical-address correction enabled, a second five-round
comparison on the same host gives the following JIT medians (ms). The
control includes rotations, memory-source register ALU and indirect
branches. Both variants use the same input executable in each row.

| Workload | Control | Narrow ALU + address validation |
| --- | ---: | ---: |
| CoreMark 3000 | 7413.53 | 3409.09 |
| x64 mem 2 | 13.29 | 14.58 |
| x64 fib 34 | 114.83 | 126.70 |
| x64 sha 1 | 31.57 | 31.72 |
| x64 interp 5 | 248.80 | 254.90 |
| x64 fp 1 | 219.59 | 217.37 |
| i386 mem 2 | 238.83 | 234.49 |
| i386 fib 34 | 215.24 | 228.35 |
| i386 sha 1 | 166.71 | 140.69 |
| i386 interp 5 | 403.53 | 407.56 |
| i386 fp 1 | 292.32 | 289.27 |

All outputs, retirement counts and JIT checks pass. CoreMark's count is
allowed to vary only with its timing diagnostics; the selected output
still checks 3000 iterations and its CRCs. The longer fib run confirms a
sustained regression rather than only a short-run timing concern. Added
address checks and generated-code costs need further investigation.
These regressions remain part of the optimization target.

The narrow operations preserve unrelated GPR bits, distinguish AH..BH
from REX byte registers, and compute lazy arithmetic flags at their true
operand width. Differential tests cover accumulator, register, group
immediate and sign-extended immediate encodings, both operand directions,
partial-register aliases, every condition code and carry chains. The
shared-TLB regression fails with its address hook disabled and passes with
it enabled. Full normal/atomics x86 suites retain 196 physical guest
comparisons each and now pass 53 Wasm JIT units with and without SIMD;
both AArch64 configurations retain 77 oracle comparisons and 138 passing
JIT units with one expected skip. This does not replace the outstanding
final kernel and application validation.

A statistics/profile CoreMark 3000 run retires 1,098,207,098 instructions,
including 137,676,430 generic operations and 4,709,927 reference single
steps. Its most frequent remaining generic families are byte immediate
ALU (42.51 M), byte TEST register (16.87 M), byte XOR register (13.90 M),
byte TEST immediate (13.33 M), memory immediate ALU (12.75 M), word memory
CMP (8.77 M) and accumulator byte CMP (5.89 M). V8 samples put decoding,
generic dispatch and operand access among the largest costs. Statistics
accounting itself is visible, so those samples guide source investigation
and are not used as timing claims. The portable FP case executes 3.105 M
generic operations out of 4.76 M instructions, with scalar SIMD execution
and exact FP helpers prominent in the samples. The portable interpreter
case still calls memory ALU and multiply helpers 2.5 M times.

The added rotations preserve count masking, zero-count behavior and the
reference executor's CF/OF rules without changing SZAP. Memory-source
ALU operations validate the load before changing flags or the destination.
Memory-indirect branches validate the source and target before changing
the stack. All use the existing MMU and precise fault handback paths.
The reference instruction executor remains the oracle. Shared code-store
completion and compatibility-mode CS-limit corrections also have explicit
regressions.

## Scalar floating point

Scalar SSE/AVX moves and register add/subtract/multiply/divide now have
decoded operations. Legacy arithmetic also accepts memory operands; VEX
arithmetic with a memory operand retains the reference path. Scalar loads
and stores use the shared MMU and retain alignment, segment, canonical
address, page-fault and code-store handling. Register merges and zeroing
follow the legacy/VEX distinction, including the upper half of YMM.
The initial scalar design is adapted from
[upstream PR #113](https://github.com/pithings/unkernel/pull/113).

The decoded tier uses the existing exact FP helpers, with reference
execution whenever an exception is unmasked. The Wasm JIT accepts only
default rounding, exception masks and denormal controls, non-denormal
inputs, and results safely inside the normal exponent range or provably
exact zero. All other cases return to the existing executor before
changing architectural state. NaN handling, underflow/overflow boundaries,
nondefault rounding and unmasked exceptions retain that executor's behavior.

A scalar profile found 1,797,121 decoded double add/multiply attempts with
the precision flag clear in the portable FP workload. Requiring that flag
already be set would repeatedly reject exact arithmetic. The JIT therefore
proves exactness when PE is clear, without setting PE to enable a fast path:

- Add/subtract use a TwoSum residual at the operand's actual precision;
  subtraction consistently uses the negated second operand. A zero
  residual proves exactness under the guarded conditions. See Algorithm
  3.1 and Theorem 3.4 of
  [Ogita, Rump and Oishi, Accurate Sum and Dot Product (2005)](https://ogilab.w.waseda.jp/ogita/math/doc/2005_OgRuOi.pdf).
- Double multiply removes powers of two from both significands and
  checks whether their odd product fits 53 bits. Double divide checks
  divisibility of the odd significands. These are the predicates already
  used by `src/cpu/fpu.zig`; the guarded product comparison cannot accept
  an overflowing integer product, and the remainder divisor is nonzero.
- Single multiply compares its exact double product to the single result;
  single divide compares the exact double product of result and divisor
  to the dividend. Binary32 products fit within binary64's precision and
  exponent range. A guarded zero result is handled separately.

A successful guard leaves MXCSR unchanged. Its value can consequently
be reused within a compiled block member, in a dedicated local that SIMD
scratch operations cannot overwrite. Every member entry and unknown
helper reload invalidates this cache. Disabling the helper invalidation
makes the new LDMXCSR differential regression fail. The reference
executor and its precise exception path remain unchanged.

The first scalar implementation also slowed integer decoded execution.
V8 profiles showed the central dispatch function growing from a 936-byte
native frame to 1344 bytes, with SIMD temporaries contributing to the
larger frame. Keeping vector execution in a non-inlined function recovers
decoded integer throughput. A separate scalar-only helper did not recover
it and is not used. These profiler observations guide the change; the
following uninstrumented five-round measurements establish its effect.

The control below includes narrow ALU and canonical-address validation;
the scalar candidate includes exactness proofs and vector outlining,
before the additional MXCSR control cache. All times are median ms.

| Workload | Control decoded | Scalar decoded | Control JIT | Scalar JIT |
| --- | ---: | ---: | ---: | ---: |
| x64 fib 34 | 1082.46 | 824.20 | 126.37 | 126.56 |
| x64 interp 5 | 725.50 | 646.42 | 251.00 | 261.84 |
| x64 fp 1 | 237.24 | 43.41 | 214.47 | 20.09 |
| i386 fib 34 | 1163.41 | 912.92 | 227.00 | 226.60 |
| i386 interp 5 | 881.29 | 823.70 | 419.94 | 412.27 |
| i386 fp 1 | 306.17 | 298.34 | 293.60 | 292.04 |

The x64 interpreter workload's JIT regression is retained; this candidate
does not improve every path. Portable i386 FP uses x87, so scalar SSE
compilation does not remove its main execution cost. A separate rotated
comparison of the outlined candidate and the control-cache candidate
gives x64 FP 1 JIT 19.51 to 19.46 ms and FP 8 JIT 84.26 to 82.09 ms;
i386 FP JIT changes from 276.38 to 280.82 ms. These small variations do
not establish a general gain from control caching.

A subsequent five-round comparison covers the whole portable matrix,
including the cache. The earlier x64 interpreter JIT slowdown does not
recur in this run; retain both observations rather than attributing the
difference without further evidence. The longer fib regression relative
to the earlier rotation/memory implementation remains unresolved.

| Workload | Narrow decoded | Scalar decoded | Narrow JIT | Scalar JIT |
| --- | ---: | ---: | ---: | ---: |
| x64 mem 2 | 64.28 | 63.49 | 13.74 | 13.69 |
| x64 fib 34 | 1083.96 | 818.72 | 127.01 | 126.88 |
| x64 sha 1 | 281.15 | 257.62 | 33.02 | 32.38 |
| x64 interp 5 | 734.68 | 632.67 | 250.29 | 248.82 |
| x64 fp 1 | 237.97 | 42.97 | 219.91 | 19.31 |
| x64 fp 8 | 1857.76 | 314.67 | 1666.04 | 81.76 |
| i386 mem 2 | 416.58 | 370.86 | 233.13 | 233.13 |
| i386 fib 34 | 1164.59 | 912.22 | 226.88 | 225.83 |
| i386 sha 1 | 392.99 | 375.24 | 140.68 | 140.06 |
| i386 interp 5 | 900.15 | 846.68 | 408.65 | 405.75 |
| i386 fp 1 | 303.45 | 303.70 | 293.87 | 286.90 |

A separate interleaved CoreMark 3000 JIT comparison gives 3422.19 ms
with narrow ALU, 3397.09 ms with outlined scalar arithmetic, and
3375.47 ms with the control cache. None of these measurements establishes
the application or Box64 acceptance target.

`fpscalar.c` retains its edge-value, rounding and merge matrix and adds
393,216 randomized single-operation result/MXCSR comparisons per guest
mode. Each operation resets and immediately captures MXCSR, preventing
a later inexact operation from hiding a missing precision flag. JIT
differential tests cover masked/unmasked exceptions, nondefault controls,
memory fault priority, warmed noncanonical TLB entries and helper cache
invalidation. Full normal and atomics x86 suites each pass 210 physical
comparisons and 56 JIT units in both SIMD configurations. Both AArch64
builds each pass 77 guest comparisons and 138 JIT units with one expected
skip per SIMD configuration. Kernel integration checks are tracked below.

## Memory arithmetic

Unlocked memory-destination ALU and TEST, including immediate operands,
now use decoded operations and the shared JIT memory paths at every
integer width. Register-destination memory-source arithmetic also accepts
bytes and words, including AH..BH and REX byte registers. Locked operations
retain the existing serialized reference path. The 16-byte operation
format is retained: immediate forms pack the raw disp32 and imm32 together,
then reconstruct RIP/EIP-relative addresses at execution or emission time.
SIB, address-size truncation, partial registers and FS retain their existing
address and register rules.

The JIT loads the operand and completes write protection checks before
changing flags or registers. CMP/TEST require only read access. A temporary
value destination reuses the register ALU's exact lazy flag formulas;
address-check scratch locals cannot overwrite that value. Code writes
retain the shared code-store handback and completed-store invalidation.
Differentials cover aliases, all widths, group immediates, signed
displacements, relative addressing, partial writes, memory/segment faults,
alignment, noncanonical warm translations and self-modifying code.

The stronger fault checks found an existing reference error: an ALU
read-modify-write fault in its read phase reported a read access. Physical
execution reports a write fault, including when the second page is absent.
The old kernel's fault error code was 4 instead of 6 in the added cases;
the rebuilt kernel matches the physical CPU. The correction changes only
that fault classification, retaining the address, flags, retirement and
exception-validation order. CMP/TEST and register-destination reads retain
read faults. Explicit read/write fault assertions fail before this fix and
pass afterward in both guest modes and both SIMD configurations.

The added physical fault cases also exercise simultaneous page and
alignment faults. Intel SDM volume 3A, section 6.9, permits processors to
order exceptions within one priority class differently. Their raw outcomes
are retained on stderr; the physical comparison checks a permitted fault,
the precise instruction, preserved flags and unchanged memory. Separate
tier/JIT differentials require the reference executor's exact choice and
metadata, including these coincident faults. The existing audit tests are
unchanged. See
[Intel's priority classes](https://www.intel.it/content/dam/www/public/us/en/documents/manuals/64-ia-32-architectures-software-developer-vol-3a-part-1-manual.pdf#page=194).

A statistics/inspector CoreMark 3000 run reduces generic executions from
36,095,145 before memory arithmetic to 9,466,328. Crossing instructions
still take 4,709,927 reference steps. The two largest remaining generic
families are byte SHR with an immediate count (5,255,971) and count one
(875,980). Profiler samples still expose generic dispatch and decoding.
These counts guide the next investigation; the run's timings are excluded
because application diagnostics ran concurrently. A later isolated
five-round comparison measures CoreMark at 3414.48 ms before memory
arithmetic and 1887.09 ms afterward. x64 interpreter JIT time falls from
247.16 to 110.48 ms, and i386 from 407.97 to 189.95 ms. The same comparison
retains regressions: x64 decoded fib rises from 815.40 to 834.45 ms and
i386 JIT FP from 285.95 to 291.44 ms. Full application acceptance remains
outstanding.

## Narrow register shifts and rotations

Decode and compile byte/word SHL/SAL, SHR, SAR, ROL and ROR, including
immediate, count-one and CL forms, high bytes and REX aliases. Latch CL
before an aliased destination changes. Preserve zero masked counts,
nonzero full-width rotations, partial registers and the reference's
choices for undefined flags and oversized counts. Constant shifts defer
SZAP while keeping CF/OF exact; variable shifts and rotates preserve the
incoming flags whenever required. Memory shifts and RCL/RCR still use
the existing reference path.

Keep narrow execution in a separate helper and retain the original
specialized 32/64-bit rotations. Generalizing all widths in the central
decoded dispatcher increased decoded x64 SHA from 257.97 to 278.41 ms,
with unchanged retirement, decode and cache counts. Profiles locate the
extra time in `runOps`. A separate five-round comparison after separating
the narrow helper gives the complete table below (ms). All samples pass
the physical output, retirement-count and host-JIT checks.

| Workload | Memory decoded | Narrow decoded | Memory JIT | Narrow JIT |
| --- | ---: | ---: | ---: | ---: |
| x64 mem 2 | 66.35 | 66.39 | 13.76 | 14.10 |
| x64 fib 34 | 836.30 | 834.54 | 126.54 | 126.61 |
| x64 sha 1 | 258.86 | 261.35 | 27.48 | 27.69 |
| x64 interp 5 | 473.14 | 473.42 | 112.49 | 112.96 |
| x64 fp 1 | 43.61 | 43.75 | 19.24 | 19.43 |
| x64 fp 8 | 320.22 | 319.32 | 82.51 | 82.40 |
| i386 mem 2 | 372.62 | 375.06 | 237.40 | 238.43 |
| i386 fib 34 | 936.55 | 936.86 | 225.40 | 224.93 |
| i386 sha 1 | 360.54 | 366.83 | 133.27 | 132.94 |
| i386 interp 5 | 545.93 | 546.71 | 183.53 | 186.51 |
| i386 fp 1 | 299.82 | 302.63 | 288.85 | 290.62 |

CoreMark in that batch falls from 1851.27 to 1572.50 ms. Separating the
helper recovers most of the initial decoded SHA regression, but the table
retains smaller decoded SHA, i386 FP and i386 JIT interpreter regressions.
These results do not establish the Box64 target.

Two new differentials cover all widths, aliases, count forms, edge counts,
all 16 conditions and ADC/SBB carry chains after a lazy producer. The
physical integer guest adds low/high-byte shifts and rotates for every
CL value, retaining its existing cases and defined-flag masks. Normal and
atomics x86 builds pass 210 physical comparisons and 63 JIT units per
SIMD configuration; A64 builds pass 77 comparisons and 140 JIT units with
one expected skip per SIMD configuration.

## Kernel scheduling validation

The combined candidate passes the 79-case kernel matrix (2026-12-01),
including every repeated A64/x86 SMP placement check. Two independent
issues explain the earlier placement and unobserved-preemption failures.

WF_SYNC names a waker expected to sleep, as in `wake_affine_idle()`.
The held-task scheduler selected its CPU when it had only that waker,
but the arch later rejected the hint unless the CPU was already idle.
A fast wakee can reach user return before the waker sleeps. Preserve the
synchronous property in the hint and recheck that the target remains
active, allowed and idle or has only the synchronous waker. Ordinary
hints still require an idle target, and the source must have other work.
Keep the existing movable-stack migration and affinity machinery.

An eight-handshake regression deliberately keeps the waker runnable until
the reader returned from `read()` and `getcpu()`. All readers must leave
the busy CPU with intact messages; at least one must follow a placement
hint. With identical guest binaries, the old kernel fails all three
controlled boots with zero hints followed. The correction passes three
boots each of A64/x86 on two/four CPUs: 96/96 hinted handoffs, with all
original SMP checks passing. A retry-only experiment still failed the
original A64 placement checks and is excluded from the implementation.

A separate diagnostic reproduces two A64 vregs failures in 30 executions.
Its second child runs only about 11 ms and outlives the first competitor,
so it need not be involuntarily switched. Retain all original state
comparisons and at least six million spin iterations per child. Keep the
two children runnable until each observes an increased involuntary-switch
counter while its complete state is live, with a ten-second failure bound.
The handshake passes 30 JIT and three no-JIT diagnostic executions;
preventing preemption acknowledgment fails at the bound, and deliberately
corrupting V0 fails the state comparison. No assertion is removed or
converted to a skip.

## Integer moves and immediate stores

The Python mixed-workload diagnostic exposes byte-immediate stores,
word stores, SIMD unpack and MOVQ among the hot generic families. A
representative execution retires 6,954,958,351 instructions and enters
generic handling 403,535,341 times. SIMD and immediate-store costs appear
in both the encoding counters and the inspector profile, rather than
being inferred from the workload's name.

Extend register MOV and memory loads/stores to bytes and words, including
high-byte and REX aliases. Add immediate register forms and all widths of
memory-immediate stores. Pack raw disp32 and imm32 in one 16-byte op,
resolve RIP/EIP-relative addresses at execution/emission, and sign extend
imm32 only where the architectural destination requires it. Retain the
shared MMU, alignment/segment checks, precise flags on faults and completed
code-store publication. The reference executor is unchanged.

New differentials cover partial registers, direction aliases, relative,
indexed and segmented addressing, cold/warm faults after a lazy producer,
invalid LOCK prefixes, and writes into the current or a compiled target
instruction. The physical integer guest adds register, memory and
immediate MOV matrices, checking register values, the surrounding eight
memory bytes and unchanged flags. Normal and atomics builds each pass
210 physical comparisons and 69 JIT units in both SIMD configurations.

A second six-sample Python diagnostic produces correct output with zero
host JIT failures. Its representative generic count falls to 206,826,747;
reference steps remain about 11.76 million. SIMD unpack and MOVQ remain
large visible families. The dictionary is nearly full (250/255 entries),
with about 110 million generic calls in the overflow bucket; those calls
remain unclassified. These instrumented timings are excluded from
acceptance. Isolated application and broad CPU timing comparisons after
these moves remain outstanding.

## SIMD interleaves and scalar vector moves

The mixed Python diagnostic after integer MOV still identifies about
41.78 million register PUNPCKLWD operations, 21.56 million MOVQ stores and
20.95 million MOVQ loads in one representative execution. Add decoded and
JIT support for the complete register unpack family: low/high halves of
byte, word, dword and qword elements, legacy SSE2, VEX.128 and AVX2.256.
The Wasm shuffle is applied independently within each 128-bit lane. Read
both aliased sources before replacing their destination lane; preserve the
legacy upper half and zero it for VEX.128. Memory unpack forms retain the
reference path.

Add register MOVQ and scalar MOVD/MOVQ memory transfers through the existing
four/eight-byte vector memory operations. Preserve exact access widths,
legacy/VEX upper-lane rules, compatibility-mode VEX.W behavior, flags,
MXCSR, precise faults and completed code-store publication. No floating
point operation or approximate conversion implements a bitwise move.
The reference executor is unchanged.

Differentials cover all eight unpack operations, operand aliases and
extended registers, both modes, VEX.W and lane widths, randomized full
register canaries, feature/reserved-field faults before memory access,
cold/warm protection and split-page faults after a lazy ADD, and stores
into current/cached instructions. Add the twelve qword-unpack physical
forms at the end of the existing audit table, preserving previous form
indexes and cases. The physical audit covers 3,007 forms and 72,168 operand
cases per guest mode. Normal and atomics builds each pass 210 physical
comparisons and 75 JIT units in both host SIMD configurations; the combined
kernel matrix passes 79/79. The fresh XED sweep retains 194,147
representatives with no decode/length/unclassified-illegal errors and 86
explicitly unprobed templates. All 50,688 physical VEX combinations match.
The extended A64 fuzz and isolated performance comparisons remain pending.

A six-sample statistics-only diagnostic remains correct, with no host
warnings or JIT failures. One representative execution retires
6,954,621,911 instructions and performs 58,263,020 generic operations,
against 206,826,747 after integer MOV. Normalizing operand-register keys
leaves 157/255 dictionary entries occupied and only 324 unclassified
executions, rather than about 110 million. The largest remaining visible
families are PSHUFLW (41,834,219) and PALIGNR (4,533,574). This batch runs
beside correctness fuzzing to collect exact counters; all its timings are
ineligible. These are operation counts, not measured application speedups.

## Word shuffles and byte alignment

With interleaves and MOVQ specialized, the representative mixed Python
diagnostic attributes 41,834,219 remaining generic operations to PSHUFLW
and 4,533,574 to PALIGNR. Extend register PSHUFLW/PSHUFHW and PALIGNR across
legacy, VEX.128 and VEX.256 encodings. Keep memory operands on the reference
path. Word shuffles preserve the unselected half of each 128-bit lane;
byte alignment concatenates each lane's two sources, shifts by the full
unsigned imm8 and inserts zeros above that concatenation. Every immediate
of 32 or more produces zero, including 255. Legacy upper lanes, VEX
clearing, aliases, flags and MXCSR retain their architectural behavior.

JIT emission uses constant byte-shuffle masks, with a zero source for
alignments of 16 through 31 and constant zero for larger alignments. The
decoded executor independently selects source words/bytes. Preserve the
previous PSHUFD implementation. The 16-byte decoded slot and shared
multi-ISA core are unchanged.

Differentials cover all 256 immediates, lane widths, both guest modes,
operand aliases, extended registers and ignored W bits with randomized
full-state canaries and cold/warm executions. The physical audit appends
word-shuffle controls and missing byte-alignment boundaries without
renumbering old forms: 3,175 forms and 76,200 operand cases per guest mode.
Normal and atomics builds pass 210 physical comparisons each. Their 79-unit JIT runs pass with and without host SIMD, including the
complete alias/immediate cross-product and availability regressions.
The combined kernel matrix passes 79/79, and all five programs pass the
UP/SMP stack guards with JIT on/off. The preceding vector revision also passes 20,000-seed A64 fuzz runs in
each normal/atomics and host SIMD configuration; the availability update
passes the regular full A64 suites. Final extended audit and application
acceptance remain outstanding.

After word shuffles and the availability correction, six correct
statistics-only Python mixed-workload samples record no host warnings or
JIT failures. The representative generic count falls from 58,263,020 to
11,915,168 among 6,955,978,736 retired instructions; 6,790,301,189 execute
compiled. Only 340 executions remain unclassified. LEAVE, implicit MUL/DIV
and memory VPCMPEQB are the largest remaining families. These exact counts
are collected alongside correctness tests and provide no timing comparison.

A separate CoreMark statistics diagnostic now records 648,312 generic
operations among 1,098,207,108 retired instructions; 1,083,027,090 run in
compiled code. PMULUDQ and PMADDWD account for most of the remaining
generic calls. Exact counters identify this distribution but do not show
where compiled execution spends its time. All four diagnostic samples
reject timing acceptance. An isolated measurement and profile must guide
further CoreMark changes.

## Isolated move and SIMD measurements

2026-12-01, the same Core Ultra 7 270K Plus and Node 24.21.0 toolchain,
with the measurement process pinned to CPUs 0-7. No builds, audits or
other benchmark jobs overlap. Five rotated measured rounds follow a
retained warmup round; all 528 CPU samples and 24 CoreMark samples are
valid and timing-eligible. The four installations retain their binary
hashes. Each entry below is decoded / JIT median wall milliseconds.

| Workload | Outlined shifts | Integer MOV | Interleave/MOVQ | Word shuffle/align |
| --- | ---: | ---: | ---: | ---: |
| x64 mem 2 | 66.47 / 13.65 | 65.84 / 13.41 | 66.03 / 13.57 | 66.10 / 13.94 |
| x64 fib 34 | 831.84 / 126.63 | 829.16 / 126.74 | 830.85 / 126.60 | 830.62 / 125.92 |
| x64 sha 1 | 261.26 / 26.88 | 260.43 / 26.80 | 260.74 / 26.80 | 260.27 / 27.22 |
| x64 interp 5 | 459.14 / 110.43 | 460.13 / 111.34 | 465.16 / 111.99 | 470.68 / 111.64 |
| x64 fp 1 | 42.74 / 19.02 | 43.11 / 19.09 | 43.46 / 18.96 | 43.26 / 19.22 |
| x64 fp 8 | 314.64 / 82.09 | 315.92 / 81.93 | 317.81 / 81.81 | 316.72 / 81.45 |
| i386 mem 2 | 373.42 / 235.58 | 317.43 / 183.73 | 318.92 / 185.05 | 316.18 / 183.27 |
| i386 fib 34 | 933.90 / 225.11 | 932.61 / 225.40 | 934.36 / 225.08 | 934.33 / 224.74 |
| i386 sha 1 | 368.67 / 132.38 | 350.70 / 121.29 | 350.54 / 121.38 | 350.23 / 121.93 |
| i386 interp 5 | 525.64 / 188.40 | 533.11 / 190.70 | 530.29 / 180.78 | 537.45 / 186.22 |
| i386 fp 1 | 299.31 / 291.71 | 292.81 / 290.00 | 302.20 / 292.58 | 299.60 / 294.59 |

CoreMark 3000 JIT medians in the same comparison are 1576.35, 1550.39,
1381.77 and 1382.69 ms respectively. Word shuffles target the separately
identified Python generic work; this CoreMark result does not establish
a benefit from them. The table retains decoded interpreter and several
small JIT regressions instead of claiming uniform improvements. All
inputs use normal enabled vector state; these installations precede the
execution-window availability check. Its timing effect and the complete
application comparison appear below.

## XCR0 and cached AVX availability

The reference checks XCR0 XMM/YMM enable bits before SIMD VEX execution.
Decoded/JIT blocks were specialized only by hardware ISA features, so a
warm AVX block could run after the caller disabled YMM state. A directed
control reproduces two retired instructions and INT3 where the reference
raises #UD before retirement. This affects the existing VEX specialization
as well as the added vector paths.

Track AVX-state availability at the x86 execution-window boundary. When
it changes, release cached specializations using the same shared cache
reset used for an ISA change. Mask AVX only for decoded specialization;
keep raw hardware features intact for CPUID and reference execution.
XSETBV is privileged, so user code cannot change this availability inside
the window. Legacy instructions and integer BMI VEX forms continue to use
the decoded/JIT paths. A reserved private byte holds the availability flag;
compile-time layout checks retain the existing offsets and size, with no
change to `kw_emu.h` or the public ABI.

New differentials warm and toggle availability across calls for thirteen
VEX register/load/store families in both modes, including unmapped operands
when unavailable. Compare state, memory, exception metadata and retirement,
then re-enable the fast paths. CPUID, ANDN, RORX and SHLX controls keep their
hardware behavior and compiled integer paths with AVX state disabled.
The original control and separate copies with either cache reset or the
specialization mask removed all reproduce the error. The corrected native
differential passes. Normal and atomics x86 builds each pass 210 physical
comparisons and 79 JIT units with and without host SIMD; A64 builds each
pass 77 oracle comparisons and 140 JIT units with one expected skip per
configuration. The combined kernel matrix also passes 79/79 and all four UP/SMP stack
guards pass. The API rerun passes 156 tests with three optional skips;
five kernel patch/bundle checks pass. Disposable amd64 Alpine SSH and
twelve Python comparisons per configuration pass on one/two CPUs with
and without the JIT.

A separate enabled-state comparison on the same host, pinned to its eight
performance cores, retains 264 correct CPU samples and twelve correct
CoreMark samples. Five measured rounds rotate the two installations;
neither has statistics enabled and no other validation runs concurrently.
Columns show decoded/JIT median milliseconds before and after availability
tracking. These results measure the guard's cost, not the SIMD work above.

| Workload | Before XCR0 tracking | After XCR0 tracking |
| --- | --- | --- |
| x64 memory, 2 | 66.16 / 13.73 | 66.03 / 13.79 |
| x64 fib, 34 | 832.29 / 126.63 | 837.18 / 126.37 |
| x64 sha, 1 | 260.87 / 26.65 | 259.65 / 26.63 |
| x64 interp, 5 | 472.25 / 109.68 | 465.96 / 111.20 |
| x64 fp, 1 | 43.17 / 18.72 | 43.11 / 18.95 |
| x64 fp, 8 | 316.93 / 81.74 | 314.17 / 81.74 |
| i386 memory, 2 | 319.48 / 181.38 | 324.57 / 182.74 |
| i386 fib, 34 | 939.36 / 225.36 | 944.34 / 224.92 |
| i386 sha, 1 | 350.02 / 121.74 | 350.32 / 121.96 |
| i386 interp, 5 | 538.50 / 186.06 | 518.88 / 184.78 |
| i386 fp, 1 | 298.07 / 287.47 | 299.86 / 295.67 |

CoreMark JIT changes from 1385.60 to 1389.78 ms. Retain regressions,
including i386 FP and interpreter costs; these measurements do not
establish that the guard improves performance. The full application
comparison below still does not meet the fastest-valid Box64 target.

## Full application comparison

2026-12-01, the same physical host and Node 24.21.0, pinned to performance
cores 0-7. Run the word-shuffle/XCR0 kernel without statistics or a profiler,
with no concurrent builds, validation or other benchmarks. Three boots,
eleven reconstructed workloads, five engines and first/later executions
produce 330 samples. All 66 native samples pass. In total 246 samples are
valid and 84 fail output or compatibility checks; every boot retains zero
host warnings and zero cumulative JIT failures. The expected nonzero driver
exit retains all samples, including invalid Box64 configurations.

The comparison below selects the lowest median among four independently
validated Box64 configurations for each workload and execution phase:
0.3.4 and 0.4.3 with defaults and with `DYNAREC_CALLRET=1`. A configuration
must pass all three samples in that phase. Times are median milliseconds;
the first/later labels have the sequence meaning defined above.

| Workload | Native first / later | Fastest valid Box64 first / later | Selected Box64 first / later |
| --- | --- | --- | --- |
| CoreMark 3000 | 1411.42 / 1386.35 | 1303.35 / 1291.93 | 0.3.4 callret / same |
| gzip -6, 8 MiB | 939.98 / 940.04 | 923.32 / 962.39 | 0.4.3 callret / same |
| SHA256, 4 MiB | 40.41 / 40.28 | 78.04 / 78.92 | 0.4.3 default / same |
| numeric sort, 200k | 946.79 / 918.49 | 1188.47 / 1303.63 | 0.4.3 callret / same |
| Python loop | 12301.19 / 11048.80 | 18934.21 / 17403.23 | 0.3.4 default / 0.3.4 callret |
| Python mix | 9511.69 / 9729.57 | 10722.80 / 9542.72 | 0.4.3 callret / same |
| Python startup | 257.26 / 261.89 | 815.86 / 564.61 | 0.4.3 callret / same |
| dash spawning 40 true | 89.83 / 90.09 | 1087.14 / 1090.90 | 0.3.4 default / same |
| Node 24 CPU | 3597.99 / 3187.11 | invalid / invalid | no valid configuration |
| Node 24 crypto | 5528.54 / 5282.54 | invalid / invalid | no valid configuration |
| Node 24 startup | 374.36 / 418.89 | invalid / invalid | no valid configuration |

Both 0.3.4 configurations return incorrect Python mix output despite
status zero: twelve invalid samples. Every Box64 configuration fails all
three Node 24 workloads: 72 invalid samples. Those failures establish
compatibility differences, not speed ratios. The native executor retains
its process-start advantage, but CoreMark still loses to 0.3.4 callret,
gzip is near parity, and the later Python mix median is slightly slower
than 0.4.3 callret. The requirement to substantially exceed the fastest
valid Box64 result on every comparable workload is not met.

A separate comparison rotates the original ISA-audited kernel from before
this performance work and the same word-shuffle/XCR0 kernel across three
boots per kernel, using native execution only. All 132 samples pass with
eligible timings, zero host warnings and zero JIT failures. The same input
hashes, host, affinity and quiet-run rules apply. Keep this comparison
separate from the Box64 table: its native medians differ between runs.

| Workload | Original first / later (ms) | Optimized first / later (ms) |
| --- | --- | --- |
| CoreMark 3000 | 7730.68 / 7647.87 | 1397.83 / 1281.89 |
| gzip -6, 8 MiB | 4143.43 / 4325.41 | 942.26 / 944.70 |
| SHA256, 4 MiB | 114.21 / 113.11 | 41.91 / 40.35 |
| numeric sort, 200k | 3151.73 / 3137.70 | 933.61 / 919.26 |
| Python loop | 35127.82 / 33183.13 | 10873.09 / 12224.37 |
| Python mix | 46152.05 / 46267.79 | 9371.38 / 9848.60 |
| Python startup | 419.15 / 419.96 | 252.66 / 249.90 |
| dash spawning 40 true | 119.54 / 116.04 | 95.21 / 94.39 |
| Node 24 CPU | 6771.87 / 5895.80 | 3622.63 / 3270.98 |
| Node 24 crypto | 11779.94 / 11659.17 | 5500.71 / 5294.49 |
| Node 24 startup | 728.24 / 798.52 | 393.75 / 407.54 |

These medians show improvements across the reconstructed application
categories and retained startup behavior. They do not establish the
required advantage over the fastest valid Box64 configurations.

## Crossing instruction decode

A statistics-only CoreMark 3000 diagnostic retains four correct samples
and rejects all its timings. A representative run records 4,709,927
single-step dispatches, including 4,704,003 `step_cross` attempts. PC
counts identify 3,888,000 CMP dispatches at `0x1004fff`, 816,000 immediate
MOV dispatches at `0x1005ffc`, and three CALL dispatches at `0x1006ffd`.
Disassembly confirms that each instruction straddles a 4 KiB boundary.
This identifies repeated instruction fetching and decoding independently
of remaining unsupported SIMD families or the budget-tail path.

Cache a full decoded instruction in private slots after the wrapper's op
and first-page raw fragment. The existing nursery owns the storage;
crossing wrappers are not JIT-supported and cannot become compiled region
members. Preserve one active op per instruction, the one-page block
generation invariant, shared cache capacity, public CPU size and ABI.

On every reuse, fetch the current executable mapping of the first
fragment and compare its bytes, then do the same for the second fragment.
Never infer second-page validity from the first page's generation, a code
mark or a saved host pointer. A changed first fragment falls back to fresh
decoding before fetching the second page: shorter instructions and illegal
encodings must retain their original fetch/fault priority. This also
handles an unmarked second-page store, permission changes, remapping and
different address spaces sharing only the first code page. A mismatch
or empty entry decodes through the existing CPU reader. Both cases call
the unchanged reference instruction semantics with live task state.
The reference executor itself continues to fetch and decode afresh.

Nine differential groups cover all split positions of representative
integer, memory, vector, x87, branch and trap instructions, including a
fifteen-byte encoding; cold/hit reuse, live operands and MXCSR, unmasked
#XM, exact event metadata and retirement; both fragments' direct/tracked
stores, execute-permission removal/restoration and physical remapping;
address spaces sharing only the first page, short/illegal replacement
instructions before an absent second page, overlength prefix priority,
compatibility PC wrapping, partial REP progress, SS shadow/TF boundaries,
modified following code and nursery churn. Reference execution stays fresh.

Removing just the second-fragment byte comparisons in a separate control
returns old EAX `0x04030201` where the reference observes `0x0403aa01`.
The directed native test fails; retaining the comparisons passes. An
earlier new REPNE fixture incorrectly expected a fault after equal bytes,
which correctly stop the repeat. Change its input to unequal bytes while
retaining the partial-progress and fault assertions; retain those fixture
failures separately from the actual stale-decode negative control.

Normal/atomics x86 builds each pass 210 physical comparisons. The final
units, including the additional SS/TF boundary group, pass 88 tests per
host SIMD configuration with no host compile failures or module leaks.
Both A64 20,000-seed normal/atomics runs pass 77 oracle comparisons and
140 Wasm units with one expected skip per SIMD configuration. Their
identical cached native test executable independently reports 197 passed,
eight expected skips and zero failures without Zig's listener protocol.
This resolves the misleading `failed command` text printed after native
fuzz progress despite successful build exits. The kernel passes 79/79;
all four stack audits pass 14,653 UP or 15,068 SMP assignments and all five
programs. API passes 156 with three optional skips, kernel patch checks
pass five with no skips, and all four Alpine SSH/Python configurations pass.

Isolated, statistics-free timing on performance cores 0-7 retains 264 valid
CPU samples and twelve valid CoreMark samples over five measured rounds.
Long correctness jobs are stopped for the entire measurement interval and
resumed afterward, retaining their original tests. Columns show decoded/JIT
median milliseconds before and after crossing-decode caching.

| Workload | Before crossing cache | After crossing cache |
| --- | --- | --- |
| x64 memory, 2 | 66.22 / 13.56 | 66.02 / 13.57 |
| x64 fib, 34 | 866.03 / 126.57 | 829.94 / 125.86 |
| x64 sha, 1 | 262.43 / 26.92 | 260.03 / 26.90 |
| x64 interp, 5 | 479.43 / 112.21 | 461.26 / 110.66 |
| x64 fp, 1 | 43.85 / 19.05 | 43.97 / 18.92 |
| x64 fp, 8 | 321.85 / 81.18 | 323.78 / 81.32 |
| i386 memory, 2 | 317.77 / 181.93 | 318.78 / 183.43 |
| i386 fib, 34 | 960.81 / 225.22 | 935.40 / 225.18 |
| i386 sha, 1 | 351.01 / 121.92 | 349.82 / 122.04 |
| i386 interp, 5 | 527.06 / 185.74 | 522.49 / 181.26 |
| i386 fp, 1 | 298.16 / 292.97 | 298.12 / 297.84 |

CoreMark JIT changes from 1381.16 to 1291.20 ms. A separate isolated
application comparison retains 132 correct samples over three boots per
kernel, with zero warnings or JIT failures. These kernels both retain the
XCR0 guard; this comparison isolates the crossing cache.

| Workload | Before first / later (ms) | After first / later (ms) |
| --- | --- | --- |
| CoreMark 3000 | 1389.09 / 1281.24 | 1318.66 / 1260.64 |
| gzip -6, 8 MiB | 941.52 / 938.19 | 935.18 / 933.57 |
| SHA256, 4 MiB | 40.84 / 40.50 | 40.89 / 40.16 |
| numeric sort, 200k | 915.61 / 915.24 | 913.89 / 913.40 |
| Python loop | 11932.35 / 11232.50 | 12070.97 / 13304.62 |
| Python mix | 9598.20 / 9532.54 | 9144.69 / 9422.15 |
| Python startup | 251.36 / 249.95 | 254.25 / 254.51 |
| dash spawning 40 true | 96.78 / 90.45 | 95.98 / 94.03 |
| Node 24 CPU | 3839.24 / 3147.10 | 3519.93 / 3295.36 |
| Node 24 crypto | 5406.82 / 5317.20 | 5384.47 / 5186.22 |
| Node 24 startup | 394.17 / 426.23 | 389.77 / 378.48 |

Retain the Python loop, startup, i386 FP and other regressions. This is
not a uniform improvement and does not satisfy the Box64 acceptance target.
Three-boot Python loop ranges are wide: before first/later
11267.04–12368.82 / 11127.17–11883.09 ms; after
10600.02–15117.77 / 12283.80–13709.65 ms. Further diagnosis is required.

Twelve correct statistics-only Python loop samples observe about 8–20
million read page-table walks in both kernels, despite nearly identical
generic totals. A separate twelve-sample causal control disables guest
ASLR only in disposable diagnostic VMs: both kernels then record about
16.225 million read walks, matching single-step and generic counts and
almost identical guest instruction counts. Root block-entry counts still
vary. Twelve normal-code process profiles also pass and exclude all their
timings; these diagnostics run alongside correctness validation. Layout
explains a source of variation, but this does not establish the cause of
every regression or justify removing the original default-ASLR results.

Normal process profiles spend substantial time in `kw_x64_run`. Inspecting
the same unlowered and lowered kernel shows its disassembly growing from
about 1,400 to 57,000 lines during lowering and `-O2`, with decoder and
memory helpers inlined into the driver. [Binaryen 133's inlining policy](https://github.com/WebAssembly/binaryen/blob/version_133/src/passes/Inlining.cpp)
permits unlimited inlining for functions with one caller by default. An
isolated control lowers the identical unlowered kernel with the normal
options and with `--one-caller-inline-max-function-size=0`, `100` or `1000`
added to `wasm-opt` before `-O2`. The corresponding driver disassemblies
shrink to about 1,565, 1,700 and 4,284 lines. Three rotated boots per
variant retain 120 correct application samples with zero warnings or JIT
failures, statistics and profiling disabled, default guest ASLR and no
overlapping validation (2026-12-02).

| Workload | Default first / later (ms) | Limit 0 | Limit 100 | Limit 1000 |
| --- | --- | --- | --- | --- |
| CoreMark 3000 | 1288.39 / 1193.58 | 1326.10 / 1279.38 | 1323.16 / 1277.20 | 1313.70 / 1219.12 |
| gzip -6, 8 MiB | 867.01 / 939.21 | 935.71 / 826.52 | 932.02 / 933.20 | 957.04 / 956.29 |
| Python loop | 11017.46 / 11237.35 | 12280.00 / 11887.97 | 11407.40 / 10833.26 | 12314.67 / 11104.32 |
| Python startup | 246.12 / 250.09 | 249.00 / 249.56 | 251.23 / 248.46 | 244.63 / 247.12 |
| Node 24 startup | 482.72 / 423.19 | 438.87 / 390.57 | 458.01 / 368.58 | 443.50 / 400.89 |

Smaller driver code does not establish an overall speed improvement: every
limit regresses CoreMark, and Python loop results are mixed. Keep the
existing lowering policy. A final Box64 comparison must use the eventual common kernel and
cannot infer wins by mixing these separate runs' medians.

## Packed widening multiply

The CoreMark statistics diagnostic above identifies register PMULUDQ and
PMADDWD as the largest remaining generic families: 423,772 and 211,894
calls from compiled code, plus 8,222 and 4,106 decoded executions. Add a
shared decoded vector kind for these two operations, selected by its
auxiliary field, retaining the 16-byte op and existing CPU/ABI layout.
Legacy XMM, VEX.128 and AVX2 VEX.256 register forms specialize; MMX and
memory operands retain the reference path and its access checks.

The decoded executor computes unsigned dword-to-qword products or signed
word products with wrapping dword pair sums. Wasm SIMD emits an even-dword
shuffle followed by unsigned widening multiplication, or the signed-word
dot product. Each YMM half is independent. Read both source operands
before writing a destination half, retain legacy upper halves and clear
the VEX.128 upper half. Preserve flags and MXCSR. The
[Wasm SIMD specification](https://github.com/WebAssembly/simd/blob/main/proposals/simd/SIMD.md)
defines the corresponding widening and wrapping operations. Hosts without
SIMD use the existing generic JIT fallback or decoded executor.

New differential groups exercise both modes, widths, ignored W bits,
source/destination aliases and high registers, cold/warm runs, randomized
full-register canaries and a cross-product of integer edge values.
Independent assertions cover the signed minimum-word overflow and the
maximum unsigned-dword product. Feature-disabled and memory-fault cases
retain exact event metadata and retirement; warm XCR0 changes include both
new families. A separate scalar FP loop regression verifies #XM at a
repeated loop head preserves the preceding iteration's flags. The
suspected flag-liveness defect does not reproduce: the existing unmasked
MXCSR guard hands back before compiled arithmetic, so no FP semantics
change is needed.

The new illegal-prefix test exposes an existing reference error: invalid
VEX `pp` values for these two opcodes can read an operand before rejecting
the encoding, or execute it. Add their `pp == 1` condition to the shared
encoding validator, before either executor accesses memory. Retain fresh
reference decoding and its arithmetic implementation. The expanded
physical oracle covers 107 forms, 54,784 combinations and 45,864 #UD
results; 1,536 additional invalid-prefix accesses to an unmapped operand
all raise #UD. Both modes cover every vvvv, L, W and B value. Append the
native masks without renumbering existing forms. With the shared check
omitted, both the directed differential and native-mask test fail; with
it restored, the encoding dispatcher has zero mismatches. These counts
are encoding checks, not exhaustive semantic coverage.

On 2026-12-02, normal and atomics builds each pass 210 physical x86 guest
comparisons and 92 Wasm JIT units with and without host SIMD, without
compilation failures or module leaks. Both AArch64 configurations pass 77
oracle comparisons, 140 Wasm units with one expected skip per SIMD setting
and the 300-seed block fuzz. The identical cached native test executable
also passes independently: 197 passed, eight skipped and zero failures.
The extended 20,000-seed run remains part of final acceptance. XED's
194,147 representatives retain zero decode, length or unclassified-UD
mismatches. The kernel matrix passes 79/79. All four stack guards pass
their five programs, checking 14,653 UP or 15,068 SMP assignments.

The first API attempt incorrectly uses Node's file-concurrency option
instead of `UNKERNEL_TEST_CONCURRENCY`: it runs with host-sized suite
concurrency, lacks the existing Alpine image path, records four
camera/recording failures and skips ten tests. Retain it. With the image
available, `UNKERNEL_TEST_CPUS=2 UNKERNEL_TEST_CONCURRENCY=4` passes the full
suite: 156 passed, three optional skips and zero failures. No assertions
or timeouts change.

Eighteen correct statistics-only CoreMark, gzip and Python mix samples
retain zero warnings or JIT failures. All timings are ineligible because
instrumentation is enabled and correctness jobs overlap. A representative
CoreMark run retires 1,098,267,161 instructions with 1,125 generic
operations; six runs range from 1,011 to 1,126 generic operations. The
previous diagnostic's 648,312 generic operations mostly disappear. The
rebuilt kernel also passes all five patch/bundle checks and four disposable
Alpine SSH configurations, with twelve native Python comparisons each.

An isolated, statistics-free five-round comparison retains 264 correct
CPU harness samples and twelve correct CoreMark samples, rotating the
installations after the recorded warmup. No build, test, profile or other
workload overlaps; the measurement process runs on host CPUs 0-7. Values
are decoded / JIT medians:

| Workload | Crossing cache (ms) | With widening multiply (ms) |
| --- | --- | --- |
| x64 memory | 66.36 / 13.75 | 66.21 / 13.88 |
| x64 fibonacci | 830.17 / 126.84 | 832.77 / 125.58 |
| x64 SHA256 | 259.58 / 27.15 | 259.97 / 26.97 |
| x64 interpreter | 460.03 / 110.39 | 473.43 / 109.91 |
| x64 FP, scale 1 | 43.24 / 18.82 | 43.07 / 18.89 |
| x64 FP, scale 8 | 317.82 / 81.67 | 315.08 / 81.09 |
| i386 memory | 317.40 / 184.79 | 320.70 / 183.29 |
| i386 fibonacci | 935.88 / 224.86 | 942.42 / 225.36 |
| i386 SHA256 | 349.93 / 121.99 | 349.90 / 122.78 |
| i386 interpreter | 520.53 / 179.05 | 531.60 / 184.46 |
| i386 FP | 301.87 / 288.57 | 298.74 / 292.96 |

CoreMark JIT changes from 1289.03 to 1254.41 ms. This modest improvement
also demonstrates why generic counts alone cannot establish a large
speedup. Retain the interpreter, i386 FP and other regressions.

A separate isolated application comparison retains 132 correct samples
over three rotated boots per kernel, without instrumentation, warnings or
JIT failures. Both kernels use default guest ASLR and the same inputs:

| Workload | Crossing cache first / later (ms) | With widening multiply first / later (ms) |
| --- | --- | --- |
| CoreMark 3000 | 1327.19 / 1256.60 | 1345.56 / 1233.95 |
| gzip -6, 8 MiB | 937.82 / 936.71 | 951.38 / 940.46 |
| SHA256, 4 MiB | 41.37 / 40.19 | 40.21 / 40.48 |
| numeric sort, 200k | 919.06 / 910.39 | 918.96 / 918.17 |
| Python loop | 11821.32 / 12468.39 | 11947.99 / 12150.21 |
| Python mix | 9157.65 / 9448.41 | 9498.92 / 9406.92 |
| Python startup | 251.65 / 256.79 | 254.76 / 252.64 |
| dash spawning 40 true | 96.29 / 91.11 | 95.63 / 92.21 |
| Node 24 CPU | 3759.78 / 3231.06 | 3576.26 / 3314.18 |
| Node 24 crypto | 5304.68 / 5213.77 | 4683.29 / 4594.19 |
| Node 24 startup | 371.48 / 371.29 | 393.86 / 382.19 |

The cold CoreMark, gzip, sort, Python mix and Node startup regressions
remain visible. No uniform improvement or final Box64 acceptance is
established. The final comparison must run Box64 on the eventual common
kernel rather than reuse medians from earlier installations.

## Saturating packed arithmetic

The statistics-only gzip run after widening multiply records 2,095,196
generic operations among 820,578,235 retired instructions. PSUBUSW accounts
for 2,088,889 of them: 2,055,549 compiled calls and 33,340 decoded
executions. Implement the complete byte/word, signed/unsigned saturating
add/subtract family: PADDUSB, PADDUSW, PADDSB, PADDSW, PSUBUSB, PSUBUSW,
PSUBSB and PSUBSW. This is an instruction-family optimization, without
workload addresses, inputs or output substitutions.

Reuse the byte/word add/subtract vector kinds with auxiliary modes for
wrapping, unsigned saturation and signed saturation. Existing wrapping
forms keep auxiliary zero and their previous decoded arithmetic. No
selector renumbering, op growth or shared CPU layout change is needed.
The decoded helper saturates in the appropriate signed or unsigned type;
the SIMD JIT selects the matching standard Wasm saturating instruction
while emitting code, without adding a guest runtime mode branch. Legacy
XMM, VEX.128 and AVX2 VEX.256 register forms retain independent lanes,
source snapshots, flags, MXCSR and upper-half rules. MMX and memory forms
remain reference operations.

Differentials cover the existing wrapping forms as well as all eight
new operations, both modes, widths, ignored W bits, high registers and
aliases, cold/warm execution, full-state canaries and edge-value pairs.
An independent widened-integer oracle also checks every active lane.
Feature-disabled and invalid LOCK cases compare exact exceptions,
retirement and state. Extend XCR0 changes across all eight families.

The expanded physical VEX oracle adds 32 forms without renumbering the
previous ones: 139 forms, 71,168 combinations and 58,152 #UD results.
Another 6,144 invalid saturating-prefix accesses to an unmapped operand
all raise #UD, in addition to the previous 1,536 multiply cases. The old
shared validator misclassifies 12,288 new combinations; adding `pp == 1`
for these eight opcodes produces zero dispatcher mismatches. Reference
decoding and arithmetic remain independent of the optimized paths. An
initial test fixture incorrectly expects the generic handler for LOCK
before VEX; the raw decoder already rejects that prefix combination as
`trap_ill`. Correct the fixture to require that exact handler while
retaining all full-state, event and retirement comparisons. Keep its
failure separately from the actual prefix-validator defect.

The complete event comparison then exposes a distinct cached-decode
metadata error: `trap_ill` stores the first prefix byte although fresh
reference decoding returns zero when no instruction can be completed.
Keep the consumed raw bytes for invalidation, but emit zero metadata for
that cached failure. Leave the reference executor unchanged. The common
x86 machine comparison now includes `ev.insn` for every existing and new
differential. Add cold and repeated cached failures for LOCK, 66/F2/F3,
REX and invalid VEX maps in both applicable modes; require zero retirement
and unchanged state. The retained pre-fix test reports reference zero
against cached `0xf0`.

Normal and atomics builds pass 210 physical x86 comparisons each and 95
Wasm JIT units per SIMD setting, with zero compilation failures or module
leaks after the metadata correction. Both AArch64 configurations pass 77
oracle comparisons, 140 Wasm units with one expected skip per setting and
300-seed fuzz. The identical cached native image independently reports
197 passed, eight skipped and zero failures. The final rebuilt kernel
matrix passes 79/79; all four stack guards pass all five programs and
check 14,653 UP or 15,068 SMP assignments. All five final patch/bundle
checks pass, including byte-identical UP/SMP remapping. All four disposable
Alpine SSH configurations and their twelve Python comparisons pass.

Retain two API failures rather than changing assertions: a timed-out
snapshot commit's background counter under concurrent validation, and
capture replay already reporting `stop` during a separate suite run. A
full comparison using the preceding bundle passes 156 tests with three
optional skips; that control initially overlaps the patch check. A
subsequent isolated run of the unchanged final bundle also passes 156
with three skips. Both use two guest CPUs and suite concurrency four.
The intermittent snapshot causes remain unresolved verification limits.

Eighteen correct statistics samples have zero warnings or JIT failures;
their timings remain ineligible. The representative gzip generic count
falls to 6,307 with the same 820,578,235 retired instructions. CoreMark
records 1,126 generic operations and Python mix 11,895,215. A separate
normal-code diagnostic retains five correct CoreMark samples, excludes
every timing through the explicit diagnostic flag, and captures 43
original generated modules totaling 417,419 bytes. All saved SHA256
digests match their original bytes. Three C ABI anchors verify the
function-index offset used to symbolize the root module; the profile
still spends substantial time in generated code and `kw_x64_run`.
These profiles run alongside validation and cannot establish speedups.

An isolated five-round CPU comparison retains 264 correct harness samples
and twelve correct CoreMark samples, all statistics-free and eligible.
The process runs on host CPUs 0-7 without overlapping builds, tests or
profiles. Values below are decoded / JIT medians:

| Workload | Widening multiply (ms) | With saturating arithmetic (ms) |
| --- | --- | --- |
| x64 memory | 66.08 / 13.53 | 66.22 / 13.52 |
| x64 fibonacci | 832.19 / 126.17 | 832.03 / 125.93 |
| x64 SHA256 | 260.10 / 26.54 | 260.38 / 26.96 |
| x64 interpreter | 475.90 / 110.15 | 464.11 / 111.47 |
| x64 FP, scale 1 | 42.99 / 18.61 | 43.69 / 18.88 |
| x64 FP, scale 8 | 313.39 / 81.30 | 323.60 / 81.49 |
| i386 memory | 322.73 / 182.57 | 320.62 / 180.43 |
| i386 fibonacci | 935.88 / 224.14 | 941.41 / 224.48 |
| i386 SHA256 | 350.73 / 121.67 | 350.34 / 121.97 |
| i386 interpreter | 520.05 / 183.99 | 524.53 / 189.60 |
| i386 FP | 298.56 / 292.61 | 298.78 / 286.11 |

CoreMark JIT is effectively unchanged: 1252.81 to 1252.85 ms. The preceding
instruction distribution does not identify saturating arithmetic as a
CoreMark hot path. Retain the i386 interpreter, x64 FP and other regressions.

A separate isolated application comparison retains 132 correct samples
over three rotated boots per kernel, default guest ASLR, zero host
warnings and zero JIT failures:

| Workload | Widening multiply first / later (ms) | With saturating arithmetic first / later (ms) |
| --- | --- | --- |
| CoreMark 3000 | 1304.58 / 1234.43 | 1258.82 / 1163.68 |
| gzip -6, 8 MiB | 834.39 / 937.67 | 800.65 / 797.12 |
| SHA256, 4 MiB | 40.76 / 40.55 | 40.50 / 40.11 |
| numeric sort, 200k | 920.85 / 924.99 | 911.10 / 909.79 |
| Python loop | 12526.53 / 12001.05 | 11002.26 / 12043.97 |
| Python mix | 9542.90 / 9524.33 | 9145.11 / 9784.76 |
| Python startup | 256.41 / 254.51 | 250.92 / 254.07 |
| dash spawning 40 true | 97.83 / 91.83 | 94.96 / 95.12 |
| Node 24 CPU | 3822.90 / 3132.32 | 3341.50 / 2320.39 |
| Node 24 crypto | 4756.92 / 4550.37 | 4731.37 / 4626.06 |
| Node 24 startup | 418.93 / 439.26 | 440.80 / 395.40 |

These are net results of the complete implementation, including the
opcode-emission change and correctness repairs; improvements in workloads
without substantial saturating execution cannot be attributed to that
instruction family alone. Later Python mix, process spawning and crypto,
and first Node startup still regress. This is not a uniform improvement.
The final common-kernel fastest-valid Box64 comparison remains pending;
the overall acceptance target is not met.

## Unconditional branch state synchronization

Normal-code profiling after saturating arithmetic still identifies
generated code and the execution driver as substantial costs. Source
inspection finds repeated full flag materialization: several branch
terminators synchronize unconditionally, but retain the old symbolic flag
kind. Their subsequent region-target checks synchronize that same state
again. Conditional fault and side-exit arms need to retain symbolic state
when their arm is not taken; changing every synchronization to mark exact
would therefore be incorrect.

Add a separate `syncExact` emitter operation for unconditional paths. It
materializes the same complete state, then retains that knowledge for the
remaining emitted branch code. Use it at the existing unconditional
conditional-terminator, return and indirect-branch synchronization points,
and immediately before non-self direct exits. Keep conditional arms and
self-loop handling unchanged. No flags are discarded, and the shared
region guards, instruction charges, reference executor and CPU layout are
unchanged.

Two new differential groups cover all lazy flag widths and kinds, incoming
carry, partial flag writes, all sixteen conditions, direct and indirect
transfers, return, synthetic fallthrough, cold/warm execution and exact
budget boundaries. Require actual shared-region membership. A warm load
between the producer and branch skips its conditional hand-back arm,
exercising the distinction between unconditional and conditional state
knowledge. Subsequent stack, operand, noncanonical-target and target-fetch
faults compare complete state, metadata and retirement to fresh reference
execution.

Separate deliberately incorrect copies run only the directed fault test;
production suites remain unfiltered. Marking conditional synchronization
exact, or omitting the actual flag computation, both fail with cached
flags `0xad6` against reference `0x202`, with and without host SIMD. The
correct implementation passes 97 Wasm JIT units in each normal/atomics and
SIMD setting, with zero compilation failures or module leaks, plus 210
physical comparisons per build. AArch64 configurations retain 77 oracle
comparisons, 140 Wasm units with one expected skip per SIMD setting and
300-seed fuzz. The rebuilt kernel matrix passes 79/79 and all four stack
guards pass their complete workloads. The rebuilt native AArch64 image
independently reports 197 passed, eight skips and zero failures. The
isolated API suite passes 156 tests with three optional skips; all five
kernel patch checks and all four Alpine SSH/Python configurations pass.
Earlier intermittent snapshot failures remain recorded above; this pass
does not establish their cause or claim to fix them.

Five correct diagnostic CoreMark samples capture 43 modules with the same
ordered checked-entry PC sets as before. Their combined original size
changes from 417,419 to 388,851 bytes. One matching sixteen-member module
changes from 22,453 to 17,249 bytes and from 157 to 91 writes to the flag
local. The capture adds only function-name metadata and retains the
original bytes. These runs overlap validation and explicitly exclude all
timings. Smaller emitted code establishes no speedup by itself.

2026-12-02, isolated statistics-free measurements on the same physical
host, pinned to CPUs 0-7 with no concurrent builds, validation or profiles,
retain 264 correct CPU samples, twelve correct CoreMark samples and 132
correct application samples. All reports and samples are timing-eligible,
with zero host warnings or JIT failures. CPU values are decoded / JIT
medians over five rotated rounds after warmup:

| Workload | Before (ms) | With unconditional synchronization (ms) |
| --- | --- | --- |
| x64 memory | 66.19 / 13.88 | 66.06 / 13.81 |
| x64 fibonacci | 833.74 / 126.14 | 834.35 / 122.90 |
| x64 SHA256 | 260.20 / 26.83 | 260.61 / 26.53 |
| x64 interpreter | 462.23 / 110.88 | 463.87 / 104.66 |
| x64 FP, scale 1 | 43.19 / 18.79 | 42.91 / 18.79 |
| x64 FP, scale 8 | 315.23 / 81.32 | 315.48 / 81.28 |
| i386 memory | 321.96 / 181.73 | 321.81 / 182.84 |
| i386 fibonacci | 943.17 / 224.69 | 944.36 / 224.25 |
| i386 SHA256 | 350.54 / 122.37 | 350.70 / 121.48 |
| i386 interpreter | 517.00 / 185.30 | 517.75 / 177.06 |
| i386 FP | 299.56 / 291.94 | 299.56 / 289.43 |

CoreMark harness JIT changes from 1255.83 to 1242.05 ms. The i386 memory
JIT median regresses, and small decoded-tier differences remain in the
table although this change modifies only JIT emission.

The application comparison uses three boots per kernel with rotated
kernel order and default guest ASLR. Values are first / later medians:

| Workload | Before (ms) | With unconditional synchronization (ms) |
| --- | --- | --- |
| CoreMark, 3000 | 1308.33 / 1225.53 | 1221.83 / 1146.70 |
| gzip, 8 MiB | 794.47 / 794.78 | 783.92 / 782.00 |
| sha256sum, 4 MiB | 42.83 / 40.35 | 40.31 / 40.04 |
| sort, 200k | 913.10 / 912.18 | 891.65 / 897.05 |
| Python loop | 12517.23 / 11812.87 | 11689.37 / 10598.11 |
| Python mix | 9407.51 / 9656.55 | 9266.34 / 9086.78 |
| Python start | 256.16 / 260.72 | 253.88 / 249.03 |
| spawn 40 | 98.56 / 91.81 | 96.17 / 94.10 |
| Node CPU | 3693.21 / 3440.40 | 3453.93 / 3165.54 |
| Node crypto | 4781.88 / 4673.73 | 4993.12 / 4530.19 |
| Node start | 354.22 / 370.19 | 398.47 / 409.05 |

Retain the later spawn, first Node crypto and both Node startup
regressions. First CoreMark ranges from 1300.56 to 2125.52 ms before the
change and 1221.60 to 1246.55 ms after it; the Python loop also varies
substantially between boots. Raw ranges and all samples remain retained;
three boots do not explain every layout or startup effect. This is a net
implementation comparison, not proof that byte-count reductions predict
each workload's speed. The final fastest-valid Box64 comparison on one
common kernel and extended AArch64 audit remain pending. The overall
performance acceptance target is not met.

Per-process differences of the retained host JIT counters help bound
compilation costs. First CoreMark compiles for a median 7.146 ms before
the change and 6.557 ms after it; later CoreMark compiles for 0 and
0.163 ms respectively. These differences do not explain its much larger
elapsed-time improvement. Node startup compilation medians are 6.141 ms
for both kernels on first runs, and 6.995 versus 6.129 ms on later runs,
with no new GC nudges. The observed Node startup regression therefore
cannot be explained by increased synchronous JIT compilation time alone.
Spawn records no new compilations or GC nudges in either implementation.
These counters do not isolate all runtime, GC, layout or host effects.

## Forward region transfers

Generated-code profiles and source inspection identify a dispatcher round
trip at every non-self region transfer: set a member index, branch to
the region loop and dispatch through `br_table` to a checked entry.
Later members' checked entries are already enclosed by open Wasm blocks.
Branch directly to that existing label for forward transfers, keeping
the same state synchronization, interrupt poll, op-index and generation
validation, and exact instruction charge. Earlier and self transfers keep
their existing routes. Both ISAs use the shared implementation.

New x86-64/i386 and AArch64 component differentials cover every one of
the fifteen forward target positions in a sixteen-member region. Enter
the real compiled module directly so the caller cannot repair a rejected
entry before it is inspected. Compare complete registers and memory to
fresh reference execution, and check the returned budget, stop code and
last executed member for insufficient budget, a pending interrupt,
changed decoded ops, an invalid generation and an exactly charged
successful target. The caller's retirement accounting remains separate
and is checked explicitly.

These tests first pass with the original dispatcher route: 98 x86 Wasm
units and 141 AArch64 units with one expected skip per SIMD setting.
A separate deliberately incorrect copy branches to the unchecked member
body; the new test fails on both ISAs with and without SIMD, returning
zero extra budget where two must remain. It compiles successfully and
leaks no modules, distinguishing the guard failure from a rejected Wasm
module. Production suites remain unfiltered.

The correct route passes 210 physical comparisons per normal/atomics x86
build and 98 Wasm JIT units per SIMD setting, without compile failures or
leaks. The kernel matrix passes all 79 cases and assertions; all four
stack guards pass their five workloads with 14,653 UP or 15,068 SMP
assignments. Regenerating the XED inventory retains identical 194,147
representatives from 62,914,560 probes; dispatch has zero decode, length
or unclassified-UD errors. The physical VEX audit retains 139 forms,
71,168 combinations, 58,152 UD cases, 1,536 unmapped multiply checks and
6,144 unmapped saturation checks, with zero dispatcher mismatches.

Both AArch64 builds pass 77 oracle comparisons each and 141 Wasm units
with one expected skip per SIMD setting, including all four 20,000-seed
fuzz runs. The corresponding rebuilt native image independently reports
197 passes, nine skips and zero failures with the same extended fuzz setting.
Retain the Zig listener's misleading native `failed command` line despite
its zero exit; do not substitute a previous native image. All five patch
checks and four Alpine SSH/Python configurations pass.

The first isolated API invocation incorrectly supplies a bare SMP kernel
without bundled boot metadata: ten tests pass, 120 fail and 25 skip,
including missing data-disk-template errors. Retain it. Supplying the
complete bundle with its SMP patch, initramfs and template passes all
156 applicable tests with three optional skips, two guest CPUs and suite
concurrency four. No assertion or timeout changes. No accepted timing
starts after the incorrect invocation; the corrected suite passes first.

Normal-code application profiles retain 36 correct diagnostic samples
across CoreMark, Python mix and Node startup on both kernels, with zero
host warnings or JIT failures. All timings are excluded because inspector,
custom names and concurrent validation are enabled. The initial attempt
stops before any guest sample because the preload captures Node's own
TypeScript compiler; the scoped preload and regression above repair that
diagnostic startup. Retain its failed log and empty manifest.

Across six later Python mix profiles, generated functions account for
47.79-53.98% of sampled weight and `kw_x64_run` for 25.25-27.47%.
The latter includes inlined decoded execution and is not solely dispatch
overhead. These samples identify substantial remaining costs but do not
establish a speedup or isolate their causes. Preserve the profiles and
8,052 original captured modules totalling 114,627,295 bytes. Further
diagnostics must distinguish flag materialization, region transfers,
crossing instructions and generic execution rather than assume one is
the sole bottleneck.

2026-12-02, a five-round isolated CPU comparison and three-boot application
comparison retain 408 correct, statistics-free and timing-eligible samples,
with zero host warnings or JIT failures. The measurement process uses
CPUs 0-7 and overlaps no other project execution. CPU medians are decoded
/ JIT:

| Workload | Unconditional synchronization (ms) | Forward transfers (ms) |
| --- | --- | --- |
| x64 memory | 66.40 / 13.94 | 66.47 / 13.90 |
| x64 fibonacci | 832.87 / 123.39 | 832.51 / 120.38 |
| x64 SHA256 | 260.73 / 26.89 | 260.36 / 26.57 |
| x64 interpreter | 474.23 / 106.14 | 473.35 / 104.27 |
| x64 FP, scale 1 | 42.83 / 18.70 | 42.84 / 18.75 |
| x64 FP, scale 8 | 314.07 / 81.15 | 313.52 / 81.12 |
| i386 memory | 321.33 / 181.74 | 320.85 / 182.69 |
| i386 fibonacci | 941.57 / 224.31 | 942.14 / 214.11 |
| i386 SHA256 | 350.59 / 121.89 | 350.28 / 120.77 |
| i386 interpreter | 538.51 / 175.75 | 538.87 / 177.67 |
| i386 FP | 297.58 / 289.55 | 297.81 / 292.94 |

CoreMark harness JIT changes from 1238.39 to 1217.13 ms. Retain the x64
FP scale-one and i386 memory, interpreter and FP JIT regressions. The
following application values are first / later medians:

| Workload | Unconditional synchronization (ms) | Forward transfers (ms) |
| --- | --- | --- |
| CoreMark, 3000 | 1206.49 / 1150.00 | 1219.77 / 1123.60 |
| gzip, 8 MiB | 783.86 / 780.61 | 763.72 / 763.90 |
| sha256sum, 4 MiB | 39.82 / 40.01 | 40.72 / 39.87 |
| sort, 200k | 894.94 / 895.40 | 875.94 / 894.40 |
| Python loop | 11773.01 / 11765.77 | 11252.03 / 11257.38 |
| Python mix | 9123.22 / 9299.44 | 9098.66 / 9307.48 |
| Python start | 247.37 / 245.66 | 254.56 / 254.01 |
| spawn 40 | 96.84 / 91.22 | 96.73 / 90.38 |
| Node CPU | 3601.07 / 3106.85 | 3823.03 / 3050.65 |
| Node crypto | 4707.88 / 4584.86 | 4657.19 / 4575.23 |
| Node start | 360.06 / 490.04 | 372.93 / 389.81 |

First CoreMark and SHA, later Python mix, both Python starts, and first
Node CPU and startup regress. Later CoreMark retains one 2048.47 ms sample
alongside 1122.78 and 1123.60 ms; no correct outlier is removed.

A separate startup comparison rotates all three kernels over nine boots
each, retaining another 162 correct timing-eligible samples with zero
warnings or JIT failures. It runs only Python start, spawn and Node start
in that order, so its cache and process history differ from the complete
application sequence. Values are first / later medians:

| Workload | Saturating arithmetic (ms) | Unconditional synchronization (ms) | Forward transfers (ms) |
| --- | --- | --- | --- |
| Python start | 245.94 / 245.11 | 243.43 / 242.53 | 242.72 / 242.54 |
| spawn 40 | 90.65 / 90.60 | 97.50 / 90.55 | 98.27 / 90.52 |
| Node start | 431.22 / 419.29 | 448.67 / 382.36 | 399.97 / 399.54 |

Keep the higher first spawn medians against saturating arithmetic and
the later Node regression against unconditional synchronization. Node
first-run ranges are 379.30-541.71, 390.07-521.36 and 376.90-561.60 ms
respectively. These runs do not reproduce a uniform Node startup regression
or establish a uniform winner; the earlier complete-sequence regressions
remain recorded. The final complete fastest-valid Box64 comparison on the
common kernel remains pending, and the overall target is not met.

A fresh isolated comparison on this common kernel focuses on CoreMark,
gzip and Python mix, with both Box64 versions' default and CALLRET modes,
three rotated boots and first/later runs. It retains ninety samples:
seventy-eight correct and twelve incorrect Box64 0.3.4 Python mix outputs,
including CALLRET. Those incorrect outputs exit zero and still invalidate
their configurations; the driver exits one after retaining the entire run.
All native samples pass, with zero host warnings or JIT failures in the
whole comparison. Statistics and profiles are disabled, with CPUs 0-7 and
no concurrent work.

The best correct Box64 median is selected across the four configurations;
the fastest individual correct Box64 sample is also retained:

| Workload / phase | Native median (ms) | Best Box64 median (ms) | Fastest Box64 sample (ms) |
| --- | --- | --- | --- |
| CoreMark first | 1195.87 | 1259.51, 0.3.4 CALLRET | 1246.61 |
| CoreMark later | 1159.35 | 1253.41, 0.3.4 CALLRET | 1251.22 |
| gzip first | 757.92 | 914.95, 0.4.3 CALLRET | 909.86 |
| gzip later | 774.61 | 917.08, 0.4.3 CALLRET | 912.76 |
| Python mix first | 9148.39 | 11712.51, 0.4.3 CALLRET | 11228.37 |
| Python mix later | 9344.84 | 9548.31, 0.4.3 CALLRET | 9121.21 |

Native medians lead all six focused comparisons, but later Python mix
leads by only about 2.2% against the best Box64 median and does not beat
Box64's fastest individual valid sample. CoreMark leads by about 5.3%
first and 8.1% later. These are not uniform substantial improvements,
and three focused workloads do not replace the final eleven-workload
comparison. The overall performance target remains unmet.

## Flag-transfer diagnostic

A separate statistics-only observer counts non-self transfers, complete
flag materializations and transfers from a lazy producer into a target
that overwrites every arithmetic flag before any possible fault or use.
The target analysis conservatively excludes vector guards. It uses spare
operation-counter entries with assertions preventing overlap with either
ISA's existing counters. The source patch and raw report are retained
with the diagnostic evidence; it is not an alternative executor.

All eighteen CoreMark, gzip and Python mix samples pass, with zero
warnings or JIT failures. Every timing is ineligible because instrumentation
and concurrent validation are enabled. The observer adds generated code
and can change region membership. Counts before the target check also
include transfers that fail that check and still require exact flags;
they are an opportunity bound, not a promised number of removable updates.

CoreMark records 136.3-137.8 million full flag materializations and
25.2-31.6 million qualifying transfers per run. Gzip records 88.8-88.9
million materializations and 23.8-29.6 million qualifying transfers;
Python mix records 464.1-466.9 million and 76.0-88.9 million respectively.
These observations justify investigating broader deferral across member
boundaries while keeping every guard, fault and consumer exact. They do
not demonstrate a speedup, and no deferred execution path is accepted
on the strength of these counts alone.

## Deferred arithmetic state across members

The x86 emitter can retain pending arithmetic flags across member and
self-loop transfers in four private `i64` locals: mode, left operand,
right operand and actual result. Mode zero means architectural flags;
the low four bits otherwise identify the existing arithmetic kind, and
bit four records an already computed carry. The compiler's `dynamic`
kind describes an unknown incoming mode and is never encoded at runtime.
The CPU layout, 16-byte ops, ABI, reference executor, guest memory accesses
and memory ordering remain unchanged.

A transfer saves pending operands without calculating unused flags.
Flag-preserving operations can reuse ordinary ALU and vector temporaries
without destroying that saved state. A later complete producer can replace
it. A flag consumer, fault, checked-entry rejection or module exit recovers
complete architectural flags. Unmatched regional targets synchronize before
returning to `run`. Generic execution still receives and returns exact
state. Existing IRQ, budget, decoded-op and generation checks and instruction
charges remain in place; no unchecked entry is introduced.

The recovery helper uses the same factored formula emitter as static flag
synchronization. It receives flags, both operands, the actual result and
mode. Recomputing ADC or SBB's result from just the operands would lose the
incoming carry. Carry-preserving producers restore the architectural carry;
narrow shifts retain their existing CF/OF treatment and masks. Only kinds
actually saved by a module receive dispatch cases. Exact incoming mode
skips recovery, while conditional recovery retains the compiler's dynamic
knowledge for paths that did not take that arm.

The shared core provides optional transfer, helper-signature and warmup
hooks. Their defaults preserve AArch64's synchronization and three-argument
helper signature; x86 uses a five-argument helper. The root/table-call ABI
stays unchanged. The x86 helper's mode-zero path is called by `f(cpu = 0)`
before it returns, inside `jit_busy`. It touches no CPU or guest memory.
Warming only the root function would allow a lazy engine to compile the
helper during real guest execution outside that window.

New differentials cover every lazy kind and operand width, incoming carry,
all conditions, partial producers, preserving loads and scalar FP guards,
every budget boundary, precise operand/stack/FP faults, and IRQ rejection
after a compiled store. Another group places all kinds in one module,
enters every producer and repeatedly takes an indirect member self branch
through carry and parity consumers. Tests require actual region membership
and compare complete registers, memory, event metadata and retirement with
fresh reference execution. Existing tests remain unchanged.

The IRQ fixture selects ordinary writable frames through the real MMU and
verifies `writeFast`: shared code-page marks can survive earlier test machines
and flag allocator-reused pages. Such a store legitimately hands back and
polls before the next checked entry. The initial fixture assumed otherwise;
retain its failure rather than changing the expected instruction count or
disabling code tracking. A separate initial const-pointer fixture error is
also retained.

Two deliberate controls fail with zero host compile failures in both SIMD
settings: replacing saved ADC32 results with masked `lhs + rhs`, and treating
pending flags as exact at a rejected checked entry. A first version of the
mixed-kind test consumed only carry and did not catch the former, because
carry was correctly restored. Adding parity consumption makes that control
fail on full register comparison; retain the inadequate control's successful
result as part of the test-development evidence.

On 2026-12-02, normal and atomics x86 builds each pass 210 physical guest
comparisons and 101 Wasm units per SIMD setting, without compile failures
or installed-module leaks. Both AArch64 builds pass 77 oracle comparisons
and 141 Wasm units plus one expected skip per setting, including all four
20,000-seed JIT fuzz runs. The corresponding native executable independently
reports 197 passes, nine skips and zero failures. The kernel matrix passes
79/79; all four complete stack guards pass, checking 14,655 UP and 15,070
SMP assignments. XED regenerates identical representatives and all 194,147
dispatch checks pass; the 71,168-case physical VEX audit and unmapped-prefix
checks retain zero mismatches. Five kernel patch checks and all four Alpine
SSH/Python configurations pass.

The complete bundle passes 156 isolated API tests with three expected skips.
An earlier invocation used a directory lacking its Alpine image and passed
145 tests with ten skips; retain that invocation but do not count it as full
API verification. The corrected run uses a verified existing image without
changing assertions, concurrency or timeouts. These correctness results do
not establish the performance target.

### Late FP control changes at a loop head

A further directed case executes an exact scalar division, ADD, LDMXCSR,
PXOR, another ADD and a self branch. The next division has a zero divisor
and an unmasked exception. Its fault must retain the second ADD's flags,
even though an earlier ADD overwrites flags after the head's FP operations.
Require exactly one compiled entry, eight retired instructions and the
precise fault PC, with complete reference-state comparison in both modes.

The deferred path passes with and without SIMD. The preceding executor,
and a separate control that blindly restores its `head_dead` skip, fail
the SIMD case: flags `0xa96` instead of `0x202`, with zero module compile
failures. The no-SIMD control passes because its vector prefix prevents
that skip. A first fixture used an initially exceptional division and
handed back before taking the compiled back edge; retain its inadequate
negative-control result. The corrected fixture starts with exact `1 / 1`,
then changes both MXCSR and the divisor before the next pass.

The physical fault audit independently checks the defined arithmetic
flags for both overflow directions. A bounded, flag-preserving LOOP
prevents a missing exception from hanging that oracle. The physical CPU
reports divide-by-zero SIGFPE, vector 19, error zero, MXCSR `0x1d84`, an
unchanged `1.0` destination, and arithmetic flags `0x000` or `0x894` as
determined by the last ADD. Thus the regression is a real precision gap,
not a requirement to reproduce an incorrect old result.

### Deferred-state measurements

2026-12-02, the same physical host, Node and CPUs 0-7, statistics and
profiling disabled, without overlapping builds, validation or analysis.
All 420 samples pass output and retirement checks, with zero warnings or
JIT failures: 264 CPU samples, twelve CoreMark harness samples, 36 focused
application samples and 108 startup samples. Five CPU rounds rotate the
variants after retained warmup; application controls use three rotated
boots per kernel and the startup subset uses nine.

Median CPU milliseconds, forward-entry baseline against deferred flags:

| Workload | Baseline decoded | Deferred decoded | Baseline JIT | Deferred JIT |
| --- | --- | --- | --- | --- |
| x64 memory 2 | 66.08 | 66.22 | 13.78 | 13.19 |
| x64 fib 34 | 839.09 | 839.15 | 119.78 | 102.90 |
| x64 SHA 1 | 260.63 | 260.79 | 26.88 | 25.99 |
| x64 interpreter 5 | 476.18 | 475.78 | 105.29 | 87.27 |
| x64 FP 1 | 42.93 | 42.76 | 18.90 | 18.86 |
| i386 memory 2 | 326.03 | 325.52 | 185.73 | 187.26 |
| i386 fib 34 | 945.78 | 947.33 | 214.21 | 215.33 |
| i386 SHA 1 | 349.70 | 350.02 | 122.19 | 120.44 |
| i386 interpreter 5 | 536.52 | 534.48 | 179.56 | 183.53 |
| i386 FP 1 | 299.09 | 299.31 | 289.09 | 290.66 |
| x64 FP 8 | 313.24 | 313.04 | 80.58 | 78.43 |

The x64 fib and interpreter times fall by 14.10% and 17.11%, while
CoreMark's harness time changes from 1216.82 to 1189.20 ms, only 2.27%.
Retain every i386 regression and decoded control variation. Decoded
execution is unchanged; these small control differences are not JIT gains.

The focused application sequence uses CoreMark, gzip and Python mix;
it does not replace the full eleven-workload sequence or a new Box64 run.
Default guest ASLR remains enabled. First/later median milliseconds:

| Workload | Baseline first / later | Deferred first / later |
| --- | --- | --- |
| CoreMark 3000 | 1232.51 / 1134.13 | 1237.62 / 1155.49 |
| gzip -6, 8 MiB | 763.89 / 764.48 | 761.28 / 648.94 |
| Python mix | 9097.67 / 9288.71 | 9189.39 / 9293.48 |

CoreMark and Python mix regress. Keep the correct 3372.45 ms first
CoreMark outlier. Gzip's ranges overlap: baseline first 668.92-765.29 ms,
deferred later 646.76-763.63 ms. Do not attribute every layout-dependent
result to flag deferral or substitute the lower gzip median for a uniform
application improvement.

The separate startup sequence contains only these three workloads:

| Workload | Baseline first / later | Deferred first / later |
| --- | --- | --- |
| Python startup | 247.26 / 242.93 | 246.43 / 243.87 |
| dash spawning 40 true | 96.34 / 90.29 | 95.88 / 91.01 |
| Node 24 startup | 442.40 / 396.60 | 432.33 / 410.28 |

Later startup medians regress. Node's ranges remain broad and overlapping:
baseline first/later 392.10-488.63 / 357.38-471.57 ms, deferred
381.68-501.96 / 345.23-434.35 ms. Neither the application nor startup
results establish uniform improvement. The overall target remains unmet;
the final complete common-kernel Box64 comparison is still required.

A separate normal-code diagnostic retains 36 correct profiled samples
and 7,586 hash-verified original modules, totaling 111,519,584 bytes. Its
inspector, custom names and concurrent validation exclude all timings.
Of 3,517 captured x86 modules with a five-argument helper, 214 have an
identity-only helper. Those modules total 1,035,496 bytes; that is not
the helpers' combined size. This motivates the isolated helper-pruning
control below.

A separate memory64 diagnostic with inspector and V8 compilation tracing
passes all six Python mix output checks. In its later samples, generated
code accounts for 49.78–53.02% of sampled weight, `kw_x64_run` for
14.51–16.63%, decoded execution in `runOps` for 8.03–10.23%, decode and
reference execution for 1.98–2.01% and 1.54–1.96%, and `enter` for
1.73–1.92%. `stepCross` accounts for 0.73–0.80%. Memory lowering and
inlining can change this attribution, so the `kw_x64_run` share does not
measure block lookup alone. Retain 3,586 original module hashes and
53,425,925 bytes of original modules. All timings are excluded.

### Safe loop heads and necessary helpers

Only a proven nonfaulting GPR prefix followed by a complete flag overwrite
can discard incoming loop flags. Vector operations cannot establish that
property: a later generic instruction can change MXCSR before the next pass,
making an earlier vector guard hand back with the preceding pass's flags.
The late-MXCSR differential above exercises that case.

The selected emitter saves pending state at preserving or faulting heads,
but skips that save at proven dead heads. It emits a recovery helper only
when flags are written in a region or a complete plain loop with live
incoming flags. Plain prefixes, nonloops and safe plain loops retain the
existing static synchronization. Helpers that are emitted still receive
their compile-window warmup. This changes no architectural storage or
instruction semantics.

2026-12-02, CPUs 0-7, statistics and profiling disabled, with no overlapping
builds, validation or analysis. Compare the initial deferred emitter,
safe-head saves alone, and safe-head saves with unnecessary helpers pruned.
All 432 samples are correct and timing-eligible, with zero warnings or
JIT failures: 198 CPU samples, eighteen CoreMark harness samples, 54 focused
application samples and 162 startup samples. CPU rounds rotate variants;
applications use three rotated boots and the startup subset uses nine.
Median JIT milliseconds:

| Workload | Initial deferred | Safe heads | Pruned helpers |
| --- | --- | --- | --- |
| x64 memory 2 | 11.93 | 12.13 | 12.07 |
| x64 fib 34 | 102.43 | 102.68 | 102.28 |
| x64 SHA 1 | 23.90 | 23.84 | 24.08 |
| x64 interpreter 5 | 87.61 | 87.16 | 87.32 |
| x64 FP 1 | 16.82 | 16.54 | 16.87 |
| i386 memory 2 | 186.76 | 186.25 | 187.18 |
| i386 fib 34 | 215.09 | 214.95 | 215.04 |
| i386 SHA 1 | 120.94 | 121.08 | 120.57 |
| i386 interpreter 5 | 182.03 | 185.81 | 178.08 |
| i386 FP 1 | 293.50 | 292.50 | 292.01 |
| x64 FP 8 | 79.02 | 79.24 | 79.09 |
| CoreMark 3000 harness | 1190.90 | 1184.21 | 1185.61 |

First/later application median milliseconds, with default guest ASLR:

| Workload | Initial deferred | Safe heads | Pruned helpers |
| --- | --- | --- | --- |
| CoreMark 3000 | 1211.62 / 1159.59 | 1190.59 / 1157.79 | 1209.40 / 1124.91 |
| gzip -6, 8 MiB | 765.15 / 759.34 | 764.63 / 763.67 | 765.45 / 764.06 |
| Python mix | 9023.22 / 9310.06 | 9478.07 / 9341.46 | 9212.00 / 9149.44 |

Retain every regression and correct outlier: safe-head Python mix first
reaches 11629.26 ms; pruned gzip later ranges from 654.89 to 817.94 ms.
The lower warm CoreMark and Python mix medians do not imply a uniform gain.
Gzip and first Python mix regress with pruning.

The separate startup subset retains all first/later medians:

| Workload | Initial deferred | Safe heads | Pruned helpers |
| --- | --- | --- | --- |
| Python startup | 242.93 / 250.54 | 249.40 / 243.55 | 245.58 / 246.91 |
| dash spawning 40 true | 95.54 / 91.14 | 96.18 / 91.08 | 97.48 / 91.33 |
| Node 24 startup | 435.81 / 426.30 | 443.92 / 395.14 | 473.59 / 364.10 |

Pruned Node first regresses while later improves; its first/later ranges
are 399.69-515.93 / 320.86-465.97 ms, against the initial deferred emitter's
383.28-498.56 / 372.96-447.73 ms. Retain Python first and both spawn
regressions. Select pruning as the smaller implementation with fewer
unnecessary helpers and improved warm CoreMark/Python medians in this run;
it is not a universal performance winner. The full eleven-workload
common-kernel Box64 comparison and the overall performance target remain open.

The selected implementation's integration rerun passes 210 physical x86
comparisons in each normal/atomics build and 102 Wasm units in each SIMD
setting, including the late-MXCSR loop regression. Both AArch64 builds pass
77 oracle comparisons and 141 Wasm units plus one expected skip in each
SIMD setting. Each build completes its native, SIMD and no-SIMD 20,000-seed
fuzz runs. Independently executing the corresponding extended native image
reports 197 passes, nine skips and zero failures; retain the listener's
misleading `failed command` line despite the successful build exit.

Matching rebuilt UP/SMP kernels pass the 79-case matrix, including the new
physical fault-frame comparisons. All four complete stack guards pass
(14,655 UP or 15,070 SMP assignments and five programs per configuration),
as do five patch/bundle checks and all four Alpine SSH/Python regressions.
An isolated API run on the complete two-CPU bundle with the Alpine image
passes 156 tests, with three optional skips and zero failures.
The regenerated XED inventory remains identical, with 194,147 successful
dispatch checks. The physical VEX audit retains zero mismatches across
71,168 combinations over 139 forms, including 58,152 #UD cases and the
1,536/6,144 unmapped-prefix checks.

## Indirect region target selection

An indirect return, call or jump currently compares the full target PC
with each member's PC in emission order. A private statistics build
counts the matching index, misses, and misses that disagree with a bit
shared by every member PC. A match at index `i` costs `i + 1` comparisons
in the linear emitter. A miss costs the full region size. The observer
counts before checked entry, including matches rejected by an entry
guard. Its emitted counters can change which members fit in the module.

All 18 diagnostic samples pass their output checks. Estimated fractions
of linear comparisons that a common-bit prefilter would skip range from
3.63–4.61% for CoreMark, 10.36–14.86% for gzip, and 54.45–75.05% for
Python mix. These fractions count comparisons on the instrumented
regions. Every diagnostic timing is excluded.

The normal-code control compares the linear search with two variants
on the same kernel configuration. The prefilter finds all varying
bits by OR-ing each member PC XOR the first PC. An indirect target
that disagrees with the first PC on any remaining bit can skip the
search. A target that passes still goes through full PC comparisons.
The balanced search sorts member indexes by full unsigned PC at
emission time, then emits comparisons that lead to one full equality
check. Both preserve the original checked entries and the architectural
state on an unmatched exit.

The decoded engine and all existing tests are common to the three
variants. An additional full-state differential uses all five indirect
forms and six region sizes in both modes. It targets every member and
nearby, distant and aliasing nonmembers, then checks returned budget,
last member and full register and memory state against the reference.
It also exercises IRQ, stale-op, generation and code-epoch rejections.
All three builds pass 103 Wasm units per SIMD setting, with no module
failures or leaks. Controls that omit the tree's final equality or
falsely reject a valid member fail in both SIMD settings. The initial
fixture failed on the unmodified search too. It bypassed normal entry
housekeeping after setup had changed the code epoch. The corrected
fixture performs that housekeeping without retiring a guest
instruction and tests the changed epoch separately.

2026-12-02, 06:31–06:42 UTC, Node 24.21.0 pinned to CPUs 0–7 on the
same physical host. All 432 samples are correct and eligible, with zero
warnings or JIT failures. This includes retained warmups. CPU and
CoreMark harnesses use five measured rounds. The focused application
sequence uses three rotated boots and the startup sequence uses nine.

| CPU harness | Linear (ms) | Prefilter (ms) | Balanced (ms) |
| --- | --- | --- | --- |
| x64 memory 2 | 11.79 | 11.86 | 12.13 |
| x64 fib 34 | 102.73 | 103.36 | 103.84 |
| x64 SHA 1 | 23.90 | 23.71 | 23.78 |
| x64 interpreter 5 | 86.51 | 87.60 | 86.68 |
| x64 FP 1 | 16.65 | 16.59 | 16.76 |
| i386 memory 2 | 186.90 | 188.22 | 186.46 |
| i386 fib 34 | 215.42 | 231.06 | 197.17 |
| i386 SHA 1 | 120.92 | 120.75 | 121.44 |
| i386 interpreter 5 | 178.97 | 178.47 | 181.61 |
| i386 FP 1 | 291.50 | 290.82 | 294.16 |
| x64 FP 8 | 78.75 | 78.93 | 79.13 |
| CoreMark 3000 | 1202.23 | 1202.59 | 1196.48 |

| Application | Linear first / later (ms) | Prefilter first / later (ms) | Balanced first / later (ms) |
| --- | --- | --- | --- |
| CoreMark 3000 | 1237.66 / 1201.48 | 1195.18 / 1202.40 | 1220.17 / 1154.90 |
| gzip -6, 8 MiB | 763.79 / 764.24 | 766.63 / 762.86 | 764.27 / 764.87 |
| Python mix | 9331.20 / 9439.16 | 9252.90 / 9069.41 | 8971.25 / 9260.25 |
| Python startup | 246.31 / 244.97 | 244.88 / 243.27 | 248.09 / 248.55 |
| dash spawning 40 true | 95.56 / 90.71 | 95.86 / 90.24 | 97.38 / 90.59 |
| Node 24 startup | 444.81 / 405.70 | 436.05 / 378.72 | 454.09 / 402.01 |

The balanced search reduces i386 fib median time by 8.5%, first Python
mix by 3.9%, and later CoreMark by 3.9%. All five i386 fib samples for
the prefilter lose to the linear search, with a 7.3% higher median.
Several CPU and startup medians also regress with the balanced search.
The raw runs include a correct 2031.70 ms later CoreMark sample for
the prefilter. Balanced gzip later spans 651.06–850.81 ms. Retain these
alongside the other samples. The measured tradeoffs favor advancing
the balanced variant to the full comparison for its i386 fib,
CoreMark and Python mix results.

### Full comparison with balanced target search

2026-12-02, three rotated boots, identical benchmark inputs and the same
physical host, Node version and CPU affinity as above. The balanced-search
kernel runs the native executor and four Box64 configurations. All 66
native outputs match the physical reference. The complete report contains
330 samples, 246 valid, with zero host warnings or JIT failures. All
11,270 non-kernel input hashes match the earlier full comparison.
Physical reference status and checked output hashes also match. An initial
invocation used an invalid affinity option and produced zero samples.
The corrected run uses `taskset -c 0-7`. The timed UP image and the
subsequent integration build differ only in their four embedded
build-stamp strings.

Times are first/later milliseconds. The Box64 medians require three
valid samples per phase. The last column includes the fastest individual
valid sample from any tested configuration.

| Workload | Native median | Best Box64 median | Fastest valid Box64 sample |
| --- | --- | --- | --- |
| CoreMark 3000 | 1201.72 / 1134.76 | 1260.38 / 1249.84 (0.3.4 CALLRET) | 1253.70 / 1247.67 |
| gzip -6, 8 MiB | 773.15 / 759.36 | 915.87 / 909.21 (0.4.3 CALLRET) | 908.37 / 907.23 |
| SHA256, 4 MiB | 41.76 / 41.11 | 81.38 (0.4.3 CALLRET) / 78.23 (0.4.3) | 80.95 / 76.92 |
| numeric sort, 200k | 880.55 / 886.54 | 1218.45 / 1189.28 (0.4.3 CALLRET) | 1158.13 / 1156.18 |
| Python loop | 10896.41 / 12171.94 | 18193.27 / 16634.05 (0.3.4 CALLRET) | 16288.84 / 16590.95 |
| Python mix | 9304.36 / 9394.64 | 10045.45 / 9463.87 (0.4.3 CALLRET) | 9877.87 / 9119.01 |
| Python startup | 267.06 / 262.38 | 805.52 / 540.81 (0.4.3 CALLRET) | 765.61 / 514.03 |
| dash spawning 40 true | 90.48 / 90.00 | 1113.63 / 1093.19 (0.3.4) | 1078.25 / 1077.57 |
| Node 24 CPU | 3516.33 / 3235.79 | — | — |
| Node 24 crypto | 4822.52 / 4700.39 | — | — |
| Node 24 startup | 382.78 / 397.09 | — | — |

Both 0.3.4 configurations produce incorrect Python mix output in all
twelve executions despite exit status zero. All 72 Box64 Node 24 samples
fail execution, leaving no valid speed comparison for those workloads.
Native medians lead in all sixteen comparable workload phases against
Box64 medians. Against the fastest valid single samples, native leads
in fifteen phases. Later Python mix still takes 3.0% longer, while
first CoreMark and first Python mix lead by only 4.3% and 6.2% in the
Box64-to-native time ratio. The requirement for a substantial lead on
every comparable workload remains unmet.

A separate six-boot native comparison runs the original ISA-audited
kernel and the balanced-search kernel with the same inputs. All 132
samples are correct and eligible with zero warnings or JIT failures.
First/later medians in milliseconds improve in every workload:

| Workload | Original | Balanced search and preceding optimizations |
| --- | --- | --- |
| CoreMark 3000 | 7745.62 / 7664.73 | 1204.61 / 1155.51 |
| gzip -6, 8 MiB | 4158.04 / 4155.82 | 763.15 / 756.46 |
| SHA256, 4 MiB | 114.82 / 114.08 | 42.02 / 41.35 |
| numeric sort, 200k | 3177.48 / 3189.32 | 867.07 / 866.78 |
| Python loop | 35714.09 / 34128.49 | 10934.87 / 10714.17 |
| Python mix | 46219.09 / 46050.95 | 9647.01 / 9303.66 |
| Python startup | 427.67 / 419.48 | 253.45 / 254.75 |
| dash spawning 40 true | 120.72 / 116.75 | 96.04 / 94.13 |
| Node 24 CPU | 6836.52 / 6816.68 | 3153.22 / 3267.48 |
| Node 24 crypto | 11715.50 / 11664.43 | 4757.64 / 4649.99 |
| Node 24 startup | 801.88 / 738.61 | 432.07 / 376.88 |

The before/after improvements describe the complete optimization series.
The isolated three-way control above measures the search change on its own.
The balanced executor passes 210 physical comparisons in each normal and
atomics x86 build, plus 103 Wasm tests per SIMD setting. Rebuilt UP/SMP
kernels pass all 79 kernel cases and five patch and bundle checks.

### Native AArch64 comparison

The same driver can compare the native AArch64 and x86-64 front ends in
one kernel. An engine's optional `roots` mapping selects its architecture's
Python or Node chroot without changing workload arguments, inputs or
physical x86-64 reference checks. Both front ends run directly; no user-space
emulator participates in this comparison.

`isa-perf-workloads.py` derives the eleven application workloads from a
prepared one-kernel specification. It requires Python and Node platform
roots from matching pinned image indexes, checks ELF machine types and
the versions of libc, zlib, coreutils, dash and gzip, and compiles both
CoreMark binaries from the same clean pinned source with Zig `-O2` and
baseline target CPUs. Each boot checks that both Python/zlib version
strings and both Node `process.versions` objects agree before timing.
Setup outputs remain in the report. AArch64 roots retain their own
distribution libraries; x86 roots receive only the additional AArch64
libraries needed by the common command wrapper.

After preparing the x86 inputs above, use a one-kernel application
specification and the matching AArch64 images. Prepare the amd64 roots
from these same image indexes with `--arch amd64` as well:

```sh
test/x86-perf-image.py python@sha256:168d3a5d10f2152f8e8d77b6843ac82c22a846cfefeef7afdf9aa630404e82a7 \
  vendor/perf-python-arm64 --arch arm64
test/x86-perf-image.py node@sha256:873f586f3794f52281bd039bf02c048a0be08fde619338f9941bad1eb6b34530 \
  vendor/perf-node-arm64 --arch arm64
python3 test/x86-perf-workloads.py vendor/build/x86-perf \
  vendor/perf-python-amd64 vendor/perf-node-amd64 vendor/build/kernel/vmlinux32.wasm
python3 test/isa-perf-workloads.py vendor/build/x86-perf/applications.json \
  vendor/build/isa-perf --python-arm64 vendor/perf-python-arm64 \
  --node-arm64 vendor/perf-node-arm64 --coremark-source vendor/src/coremark-perf
taskset -c 0-7 node test/x86-kernel-bench.mjs \
  vendor/build/isa-perf/applications.json vendor/build/isa-perf/results.json
python3 test/isa-perf-compare.py vendor/build/isa-perf/results.json \
  --json vendor/build/isa-perf/summary.json
```

Use three rotated boots and retain first and immediately repeated runs
separately. These first runs follow the version preflight, which already
executes both language runtimes; they do not represent completely cold
interpreter startup. The comparison measures complete programs under the
two front ends, including the architecture's compiler output, libraries
and guest JIT. It does not isolate an instruction's implementation cost
or compare physical AArch64 and x86 processors.

2026-12-02, Intel Core Ultra 7 270K Plus, host Node 24.21.0, affinity
`0-7`, one guest CPU and 2 GiB, ordinary balanced-search kernel, no
concurrent builds, tests, profiling or analysis. All 132 executions across
three boots match eleven physical references, with zero host warnings or
JIT failures. The report retains 21,457 input hashes. Both roots run
Python 3.13.18 with zlib 1.3.1, and Node 24.22.3 with matching V8
13.6.233.17-node.63 and OpenSSL 3.5.9. The Python roots use coreutils
9.7-3, gzip 1.13-1+deb13u1 and dash 0.5.12-12. Their libc versions agree
within each pair: 2.41-12+deb13u5 for Python and 2.36-9+deb12u14 for Node.
The Node AArch64 platform manifest is
`221646a62126710eec41d5acdb3e220ce1f16fa0a5ae223ebe339853a78b4824`.

First/later medians in milliseconds; a time ratio above one favors AArch64:

| Workload | AArch64 | x86-64 | x86-64 / AArch64 time |
| --- | ---: | ---: | ---: |
| CoreMark 3000 | 675.44 / 648.84 | 1177.38 / 1128.83 | 1.74 / 1.74 |
| gzip -6, 8 MiB | 635.07 / 640.51 | 761.02 / 762.50 | 1.20 / 1.19 |
| SHA256, 4 MiB | 28.02 / 28.29 | 41.59 / 40.99 | 1.48 / 1.45 |
| numeric sort, 200k | 706.00 / 699.96 | 873.56 / 876.44 | 1.24 / 1.25 |
| Python loop | 6062.80 / 6083.85 | 10745.95 / 11756.36 | 1.77 / 1.93 |
| Python mix | 6019.20 / 4982.95 | 9187.09 / 9581.74 | 1.53 / 1.92 |
| Python startup | 136.77 / 135.42 | 256.25 / 263.66 | 1.87 / 1.95 |
| dash spawning 40 true | 33.42 / 33.52 | 91.56 / 91.48 | 2.74 / 2.73 |
| Node 24 CPU | 1651.51 / 1445.69 | 4105.28 / 3155.00 | 2.49 / 2.18 |
| Node 24 crypto | 1208.27 / 1085.63 | 5165.21 / 4992.46 | 4.27 / 4.60 |
| Node 24 startup | 155.90 / 148.00 | 395.76 / 439.42 | 2.54 / 2.97 |

AArch64 leads every first/later median in this set. The repeated-run
ratios span 1.19–4.60; startup and Node crypto retain substantial gaps.
The Box64 comparison above remains a separate experiment with its own
process history.
All ranges and individual samples remain in the raw report. The summary
tool rejects incomplete or duplicate sample matrices, ineligible or
instrumented timings, incorrect outputs or exit codes, missing physical
references, JIT warnings or failures, incomplete setup and missing or
troubled boot consoles. Fifteen separate corrupted-report controls are
rejected. Supplying an amd64 Node root as the AArch64 input is also
rejected before compilation or output creation.

### Deferred operand lifetime

A separate statistics build based on the linear search counts writes of
new pending state and recoveries that actually call the flag helper.
It distinguishes condition codes and separates those calls from recovery
for another consumer or exit. All eighteen CoreMark, gzip and Python mix
results are correct. Every timing is excluded. The added counter code
can change which members fit in a region.

| Workload | Pending saves per run | Pending recoveries per run | Pending ZF/PF condition reads |
| --- | --- | --- | --- |
| CoreMark 3000 | 79.8–87.0 million | 5.30–5.47 million | 874–875 thousand |
| gzip -6, 8 MiB | 62.9–70.5 million | 3.59–6.83 million | 0 |
| Python mix | 222.9–224.3 million | 39.9–53.2 million | 89.8–90.0 thousand |

The counts favor examining the cost of saving operands. In the current
emitter, the three arithmetic operand locals are private to ALU production
and recovery. A partial flag producer consumes incoming state before
writing them. Memory producers finish all faulting checks before replacing
the values. A control retains those operands across checked transfers and
saves only the mode.

Both implementations pass 210 physical comparisons and 104 Wasm tests
per SIMD setting. The new differential enters compiled regions with
pending flags before memory-source and memory-destination ADC and SBB.
It checks successful writes, misalignment, read-only, unmapped and
straddling operands in both modes. A control that clobbers the result
before a fault fails with flags `0x203` instead of `0x212` in both
SIMD settings, with no module compilation failures.

2026-12-02, 07:30–07:42 UTC, 384 correct and eligible samples, with the
same host and affinity as above and zero warnings or JIT failures. CPU
medians in milliseconds are from five measured rounds, after one
retained warmup per variant.

| CPU harness | Saved operand locals | Reused ALU locals |
| --- | --- | --- |
| x64 memory 2 | 13.16 | 12.11 |
| x64 fib 34 | 103.66 | 100.92 |
| x64 SHA 1 | 25.76 | 24.19 |
| x64 interpreter 5 | 86.81 | 86.72 |
| x64 FP 1 | 18.97 | 17.01 |
| i386 memory 2 | 188.30 | 189.05 |
| i386 fib 34 | 197.31 | 206.30 |
| i386 SHA 1 | 121.30 | 121.29 |
| i386 interpreter 5 | 182.85 | 180.62 |
| i386 FP 1 | 295.88 | 294.05 |
| x64 FP 8 | 78.97 | 79.07 |
| CoreMark 3000 | 1178.11 | 1170.80 |

The full native comparison uses three rotated boots per kernel.
First/later medians in milliseconds follow.

| Application | Saved operand locals | Reused ALU locals |
| --- | --- | --- |
| CoreMark 3000 | 1196.02 / 1122.21 | 1223.85 / 1150.51 |
| gzip -6, 8 MiB | 764.85 / 762.36 | 748.00 / 750.80 |
| SHA256, 4 MiB | 41.32 / 41.98 | 41.63 / 41.49 |
| numeric sort, 200k | 873.71 / 874.62 | 864.91 / 864.57 |
| Python loop | 10580.49 / 11633.14 | 10769.87 / 10966.49 |
| Python mix | 9030.56 / 9490.57 | 9467.37 / 9476.03 |
| Python startup | 254.92 / 252.19 | 249.88 / 255.83 |
| dash spawning 40 true | 96.59 / 90.92 | 97.55 / 90.38 |
| Node 24 CPU | 3512.38 / 3338.57 | 3773.90 / 3222.11 |
| Node 24 crypto | 4802.53 / 4625.25 | 4724.54 / 4726.17 |
| Node 24 startup | 360.20 / 399.06 | 393.31 / 424.32 |

The separate nine-boot startup sequence gives first/later medians of
243.35 / 245.90 ms versus 245.11 / 243.80 for Python, 95.59 / 90.38
versus 97.32 / 90.71 for spawn, and 426.28 / 414.94 versus 425.02 /
431.21 for Node. Retain the correct 1469.23 ms later sort sample and
73.86 ms later SHA sample in the saved-local group. The measured increase
in i386 fib, both CoreMark application phases, first Python mix and
several startup results outweighs the gains. Keep separate saved operands.

### Where compiled regions still exit

An instrumented balanced-search build counts transitions that leave one
compiled region and select a block compiled in another region. It counts
in the outer execution loop, after target lookup and prior to attempting
growth. Its source classes distinguish the member limit, the emission
limit, an open region, and a closed module for a plain self loop.
Closed nonsingleton regions below the member limit include both initial
emission retries and failed growth attempts.

All eighteen process outputs match the physical reference. The source
classes sum to the existing cross-region transition counters. Measurements
use timing-ineligible statistics and concurrent validation.

| Workload | Cross-region transitions per run | Full source region | Closed by emission size |
| --- | --- | --- | --- |
| CoreMark 3000 | 31.4–37.7 million | 21.0–29.9 million | 1.98–2.14 million |
| gzip -6, 8 MiB | 16.2–25.2 million | 5.92–16.45 million | 1.22–2.99 million |
| Python mix | 133.7–165.1 million | 9.24–11.37 million | 84.1–101.1 million |

The two limits affect different workloads. The emitter currently repeats
the PC search and flag-state transfer at each indirect branch. A shared
search can reduce the bytes needed for a region. Its lookup has to go back
through checked dispatch, adding a branch to some hot paths. Measure both
effects with ordinary code before choosing the search layout.

## PALIGNR feature checks

The reference PALIGNR case lacked a legacy SSSE3 check and a VEX.256
AVX2 check. [Intel's instruction reference](https://cdrdv2-public.intel.com/835757/325383-sdm-vol-2abcd.pdf#page=959)
and the retained XED templates assign SSSE3, AVX and AVX2 to the legacy,
VEX.128 and VEX.256 forms respectively. Check the required feature before
reading an operand, including an immediate that would otherwise zero the
result. Preserve the reference implementation as the execution oracle.

A new fourteen-case feature-disabled differential covers both modes,
register/unmapped-memory operands and immediate boundaries, together with
packed-shuffle controls. The original implementation reaches INT3 instead
of raising #UD with SSSE3 absent; fixing that check alone exposes the same
error with AVX2 absent. Both checks pass the native differential. Retain
those actual red/green controls separately from an earlier invalid fixture
that had not set the start PC. The combined normal/atomics x86, A64 and
kernel validation described above includes these checks.

## Shared region ISA identity

A longer application diagnostic captures malformed A64 JIT modules while
running Box64 and native x86 tasks in the same kernel. Errors include
`local count too large` and integer instructions receiving SIMD locals.
The block hash distinguishes A64 and x86 at the same PC, but either ISA
can occupy any set at different PCs. Region lookup previously matched
only the virtual page, and region rebuilding treated a reused guest slot
as if it still contained the compiling front end's ops. For example,
A64 `maddl` and x86 `vec_op` have the same handler number but incompatible
operand fields. Interpreting those fields as A64 register slots corrupts
the emitted local indexes and counts.

Record the ISA in unused high bits of the existing region page metadata.
Page joins and exit growth require that identity. Before reusing a guest
entry during rebuilding, verify its block hash belongs to this front end
before reading its decoded ops. This preserves the shared core, cache
sizes, ABI and existing execution-time op-index checks.

New differentials alternate A64 and x86 within one page in both orders,
and force an A64 region guest's block slot to be replaced by x86 code
before rebuilding. The first fails before region tagging. With tags kept
but the reused-slot check removed, the second fails in both SIMD modes,
reporting a mixed region with A64 owner PC `0x20040` and x86 member PC
`0x44014`. Restoring both checks passes 140 A64 Wasm units with one
expected skip in each SIMD mode, zero host compile failures and no
installed-module leaks. Both normal and atomics builds pass those units,
77 A64 guest comparisons and 210 x86 physical comparisons each. The
rebuilt kernel matrix passes 79/79. The complete application comparison
above uses this repair and retains zero host compilation failures.

## Correctness evidence and remaining limits

2026-12-01, the same physical host and Node 24.21.0:

- Normal and atomics x86 builds: 210 physical guest comparisons each;
  79 Wasm JIT unit tests each with SIMD enabled and disabled after the
  word-shuffle and XCR0 changes, no failures.
- Normal and atomics AArch64 builds: 77 guest comparisons each against
  qemu-aarch64; 140 Wasm JIT units pass with one expected skip per SIMD
  configuration. Both 20,000-seed normal/atomics block-fuzz runs pass,
  including SIMD and no-SIMD JITs. Independently rerunning each cached
  native fuzz executable reports 197 passed, eight expected skips and
  zero failures. Native unit and import checks also pass.
- XED inventory: 62,914,560 patterns, 194,147 representatives, 86 explicitly
  unprobed templates; zero decode, length or unclassified-UD mismatches.
  Physical VEX audit: 50,688 combinations over 99 forms, no mismatches.
  Regenerating the inventory after scalar FP changes produces identical
  representatives; dispatch and physical VEX checks still have zero errors.
- The rebuilt word-shuffle/XCR0 kernel matrix passes 79/79, including the
  stronger native fault and synchronous-handoff comparisons. The preceding scalar-FP matrix passed
  77/79: two x86 repeated cases, on two/four CPUs, failed wakeup placement
  with all 60 wakeups on the busy CPU and no incorrect read results. An
  earlier modified matrix passed 76/79 with three four-CPU placement
  failures. Retain those failures. The synchronous wakeup placement cause
  and controlled kernel correction are described above; this does not
  establish unrestricted scheduler-placement guarantees.
- All four UP/SMP JIT/no-JIT shadow-stack audits pass after word shuffles
  and XCR0 tracking, checking 14,649 UP or 15,064 SMP stack assignments and five
  workloads per configuration. The preceding scalar-FP SMP JIT audit
  stopped at a placement assertion, without a stack-overflow report; that
  incomplete run remains retained.
  All five rebuilt kernel patch/lowering/bundle checks pass. Disposable
  amd64 Alpine SSH and 12 Python comparisons per configuration pass on
  one/two CPUs, JIT and no JIT, after the word-shuffle/XCR0 changes.
- API suite: 156 pass, three optional skips with two guest CPUs and four
  concurrent tests. Default host-sized concurrency previously had two
  snapshot/audio timing failures, retained as a verification limitation.

The API rerun after scalar FP again passes 156 tests with three optional
skips. A corrected application run encountered one host JIT failure during
Box64 sort while its output still matched. Its cumulative counter also
invalidated later correct outputs. That run was interrupted and retained;
it is not an accepted application comparison. A six-boot diagnostic over
CoreMark, gzip, SHA and sort captures warnings and failing Wasm modules;
all 240 samples pass without reproducing the failure. Its timings are
excluded because CPU validation ran concurrently. The longer diagnostic
finishes 660 samples across six boots, with eight host compile warnings
across five boots, and captures the cross-ISA region failure described
above; its timings are also excluded. The corrected full application
comparison after that repair retains 330 samples with zero warnings or
JIT failures, as detailed above. i386 has CPU-harness coverage;
the unified Linux
kernel still has no CONFIG_COMPAT for i386 tasks. Tests on an x86 host do
not establish x86 memory ordering on a physical AArch64 host. Browser
tests have not been run. No existing ISA tests are removed or relaxed.
