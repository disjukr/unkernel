<!-- SPDX-License-Identifier: GPL-2.0-or-later -->
<!-- Copyright (C) 2026 Jeremy Su -->

# Native x86 ISA conformance audit

The target is x86-64-v3, i386 user mode, and all 25 selectable features plus
fixed CPUID features advertised by this frontend. Feature bits, optimization
paths and precision are retained. Intel XED supplies an offline encoding
inventory only; execution uses this repository's CPU implementation.

This is a systematic source/specification review with independent native CPU
and numerical checks, not a proof of every input or architectural state.
Encoding coverage and semantic validation are reported separately.

## References and environment

- [Intel SDM](https://www.intel.com/content/www/us/en/developer/articles/technical/intel-sdm.html),
  [Volume 2](https://cdrdv2-public.intel.com/774492/325383-sdm-vol-2abcd.pdf),
  and [transcendental accuracy and argument reduction](https://www.intel.com/content/www/us/en/developer/articles/technical/the-difference-between-x87-instructions-and-mathematical-functions.html).
- [x86-64 psABI feature levels](https://gitlab.com/x86-psABIs/x86-64-ABI/-/blob/master/x86-64-ABI/low-level-sys-info.tex).
- [RFC 8032 known-answer tests](https://www.rfc-editor.org/rfc/rfc8032.html#section-7.1).
- Intel XED revision `0bcb6237345c5066726dcc08b3d87928df3b5b26`.

2026-11-30: builds and execution were performed on a physical x86-64 host with an
Intel Core Ultra 7 270K Plus, 24 CPUs, Zig 0.16.0, Node 24.21.0, LLVM 23.1.5,
patched LLD 22.1.8 and Binaryen 133. Results are retained in the validation
checkouts' `audit-logs/` directories.

## Review and repairs

The review covers the decoder, shared legality checks, reference executor,
decoded operations, specialized execution, Wasm JIT families, register state,
feature reporting, and the x64/ia32 kernel register, TLS, signal and syscall
contract. Shared CPU/MMU integration and AArch64 regressions are checked too.
The following groups contain implemented repairs and targeted tests:

- **SIMD and integer data movement:** VTESTPS/PD sign-bit tests and flags;
  MMX packing, unpacking, shifts, SSSE3, insertion/extraction, non-temporal
  stores and MMX state; INSERTPS selectors; VMOVSS/SD merge sources;
  PHMINPOSUW, DPPS/DPPD, MPSADBW and E6 conversions; MOVNTDQ alignment;
  PCMPxSTRx ordered-boundary matching, signed lengths and VEX mask state.
- **Floating point:** all AVX compare predicates and signaling distinctions;
  COMI/UCOMI; DAZ/DE, MIN/MAX, FMA NaN signs/payloads, ROUND and F16C flags;
  reciprocal special values and flushing; precise unmasked SIMD exceptions;
  scalar and widening memory operand widths; gathers' mask normalization,
  address truncation and partial progress.
- **Encoding and widths:** LOCK legality before specialization; reserved VEX
  vvvv/L/W and register/memory forms; preservation of all encoded vvvv bits
  for i386 reserved-field checks; correct compatibility-mode VEX.W GPR widths
  in decoding, BMI specialization, scalar conversions and vector/GPR moves;
  rel32/64-bit near branches in long mode; compatibility-mode rel16 truncation;
  REX.W/66 stack priority; zero-count shift zero-extension and write checks;
  overlength #GP and modern Intel UD0's two-byte page-boundary behavior.
- **Architectural state:** component-isolated XSAVE/XRSTOR and FXSAVE,
  alignment and validation; XGETBV/CPUID state reporting; fresh RDRAND/RDSEED
  host/kernel entropy with explicit failure completion; descriptor queries,
  segment caches, bases, limits and permissions; Linux TLS slots; REP bases,
  segment boundaries and saved partial progress; canonical data/branch
  addresses and #SS distinctions; FSGSBASE canonical checks.
- **Control and observable exceptions:** precise CALL/JMP/RET state; far
  calls/returns and IRET; CPL and reserved control/debug-register checks;
  zero-count privileged REP I/O; BOUND/INTO; INT1/INT3 PC, retirement and signal
  differences; Intel SYSCALL mode restrictions and RCX/R11 effects; SYSENTER
  return state; Linux signal codes, vectors and page-fault access bits;
  PROT_NONE handling; #AC priorities and vector/masked/F16C exemptions;
  faulting scalar RMW flags; POPF NT/RF behavior; TF transitions and
  MOV/POP SS/LSS interrupt/debug shadow across interpreter, JIT and kernel.
- **Kernel shadow stack:** `CONFIG_WASM_X86` selects a 32 KiB Wasm shadow
  stack (`THREAD_SIZE_ORDER = 3`) at build time, instead of the 16 KiB
  arm64-only allocation. It applies to every kernel task in an x86-enabled
  image, not only a task currently executing x86 code. Deep x86
  reference-SIMD frames otherwise overrun the task allocation and corrupt
  SLUB metadata before a later fault. `x64-stack-audit.py` temporarily
  instruments lowered `vmlinux32.wasm`: it guards each ordinary
  `__stack_pointer` assignment against the live task allocation, while
  excluding stack-switch and new-stack entry points that establish or restore
  a task's stack. This is a test guard, not a production stack guard.
- **x87:** pending/nonwaiting exceptions, stack faults, environment metadata,
  control word normalization, NaN/unsupported arithmetic inputs, rounding and
  wrapped unmasked overflow/underflow, scalar/BCD stores and conversions,
  constants and FSCALE. Transcendentals use binary128 guard bits with final
  guest-controlled binary80 rounding and exact fixed-point reduction using
  Intel's internal Pi approximation. FPREM/FPREM1 use a carry-preserving
  remainder and report Q1 in C3 rather than the incomplete-reduction C2 bit.

The x64 contract is ABI 6, including segment caches, interrupt shadow and the
entropy completion event. AArch64's ABI remains unchanged. Compiler arithmetic
helpers are bundled into x64 objects; import checks require no unresolved
function imports. These helpers are not an external execution backend.

The original trap word `c90e79e2c4` corresponds to instruction bytes
`c4 e2 79 0e c9`, VTESTPS. Those exact bytes have a direct regression test.
Earlier packing/broadcast/shift repairs associated with the OpenSSH failure
were rechecked independently. The final amd64 Alpine regression does include
an actual public-key OpenSSH login by an amd64 client to an amd64 server, but
that successful integration check is not used as ISA-conformance evidence.

## Independent coverage

`test/x64-test.mjs` compares both output and exit status against each guest ELF
executed directly on the physical CPU. It runs seven paths: native decoded,
Wasm64 interpreted, eager Wasm64 JIT, threshold JIT, lowered Wasm32 JIT,
Wasm64 JIT with host SIMD refused, and decoded/reference lockstep. JIT retirement
also matches the interpreter. Agreement between two emulator paths alone does
not establish correctness.

| Corpus | Coverage |
| --- | --- |
| `isa-audit.c` | 3,175 named forms and 76,200 operand cases per guest mode |
| `fp-audit.c` | 629 forms and 120,768 operand/state cases per mode |
| `integer-audit.c` | 2,359,296 exhaustive byte ALU cases per mode; 442,368 wider ALU and 225,792 shift cases in x64; 294,912 and 150,528 in i386 |
| `x87-audit.c` | Aliases, tiny log1p inputs, 1,330 independent binary80 bounds across 12 precision/rounding settings (15,960 cases per mode), signed remainder/quotient flags and multi-step large-exponent reductions |
| `x87-fp-audit.c` | All 65,536 control words plus precision, rounding, masks, stack, NaN, denormal, environment, conversion, BCD and range boundaries |
| `ed25519test.zig` | Three RFC 8032 vectors, strict/cofactored verification, corrupted rejection, 32 generated key/message cases and a native SHA-512 digest |
| Fault/control/descriptor/RNG tests | Native signal frames and vectors, permissions and page boundaries, precise state, privilege, mode transitions, descriptors/TLS and entropy properties |

The FP matrix covers all 32 AVX predicates, four rounding modes, independent
DAZ/FTZ, NaNs, infinities, zeros, denormals, FMA families, ROUND and F16C.
PCMPxSTRx covers all 128 meaningful controls, four operations, SSE/VEX and
register/memory forms. Exact finite results and MXCSR are compared; DPPS/DPPD
NaN prioritization is normalized where the SDM leaves it implementation
dependent. Reciprocal approximations and x87 transcendentals use their
architectural error bounds instead of requiring one CPU's approximation bits.
The x87 decimal generator uses 160 digits; directed-rounding bounds follow
the SDM's 1.5-ulp bound, with a <1-ulp bound for nearest rounding.

Two complementary encoding inventories are retained:

- `x64-isa-inventory.py` probes 62,914,560 patterns with feature-controlled XED
  decoding and retains 194,147 representatives. Of 3,308 target decoder
  templates, 3,222 have representatives and 86 remain explicitly listed.
  Alternate UD0-long templates are unprobed; modern Intel short decoding is
  tested separately. Zero decoder errors, length mismatches or unclassified
  illegal candidates are required. This is not an ISA completeness percentage.
- `x64-vex-encoding-audit.py` executes 99 forms with every vvvv value, both
  L/W/B values, register/memory operands and both guest modes directly on the
  physical CPU: 50,688 combinations, including 42,792 #UD cases. Checked-in
  native masks drive reference/decoded/JIT unit tests, including no state,
  memory or retirement changes on #UD. The preceding implementation disagreed
  on 38,440 sampled combinations; the repaired implementation disagrees on
  none. Combination counts are not independent bug counts or semantic passes.

## Reproduction and results

Run compilation and execution on a physical x86-64 host:

```sh
zig build test -j24 -Dkwemu-arch=x64
zig build test -j24 -Dkwemu-arch=x64 -Dkwemu-atomics=true
zig build test -j24
zig build test -j24 -Dkwemu-atomics=true
python test/x64-vex-encoding-audit.py --zig vendor/toolchain/zig/zig \
  --out audit-logs/vex-oracle --runner zig-out/bin/kwemu-x64-isa-audit
KW_ARCH=x64 JOBS=24 kernel/build.sh kernel
KW_ARCH=x64 JOBS=24 kernel/build.sh smp
node test/x64-kernel-audit.mjs
python test/x64-stack-audit.py --cpus 1
python test/x64-stack-audit.py --cpus 1 --no-jit
python test/x64-stack-audit.py --cpus 2
python test/x64-stack-audit.py --cpus 2 --no-jit
KPATCH_UP=vendor/build/kernel/vmlinux32.wasm \
KPATCH_SMP=vendor/build/kernel-smp/vmlinux32.wasm pnpm test:kpatch
UNKERNEL_TEST_CPUS=2 pnpm test:api
python test/x86-userland-root.py /tmp/amd64-root
node test/x86-userland.mjs /tmp/amd64-root audit-logs/userland
```

The full x64 matrix contains 28 guest/mode entries across seven runners,
196 physical comparisons per build, both object-import checks and 45 Wasm JIT
unit tests with and without host SIMD. Native tests also run through Zig's
unit harness. Final logs and source/artifact hashes are collected under the
local ignored `vendor/build/x64-audit/` directory.

The final implementation matrices pass:

| Validation | Result | Final log |
| --- | --- | --- |
| x64/i386 normal | 196/196 native comparisons; 45/45 units in each JIT configuration; import checks pass | `completed-dual-x64.log` |
| x64/i386 atomics | 196/196 native comparisons; 45/45 units in each JIT configuration; import checks pass | `completed-dual-x64-atomics.log` |
| VEX physical oracle | 50,688 combinations; zero classification differences | `completed-vex/summary.json` |
| XED target representatives | 194,147; zero decode, length or unclassified-UD errors | `completed-xed-dispatch.tsv` |
| A64 normal and atomics | 77 runner checks each; 138 passed, one expected skip, zero failures with/without host SIMD; import checks pass | `completed-dual-a64.log`, `completed-dual-a64-atomics.log` |
| Rebuilt UP/SMP kernels | Build and bundle complete | `completed-dual-up-build.log`, `completed-dual-smp-build.log` |
| Kernel patch | 5/5, including real UP-to-SMP and SMP-to-UP remapping and bundle checks | `completed-kpatch-real.log` |
| Final kernel matrix | 79/79: 36 UP, 18 regular SMP-2, 5 SMP-4, and 20 repeated SMP cases | `completed-dual-kernel/summary.json` |
| x86 shadow-stack audit | Five x86 workloads; 14,637 guarded lowered writes in each UP JIT/no-JIT run and 15,052 in each two-CPU SMP JIT/no-JIT run | `completed-stack-{up,smp}-{jit,nojit}.log` |
| Two-CPU API suite | 156 pass, 0 fail, 3 optional skips | `completed-api-smp.log` |
| amd64 Alpine userland | 1/2 CPUs × JIT/no-JIT: public-key OpenSSH login plus 12 Python native-output comparisons per configuration | `completed-userland/summary.json` |

A64/shared source files are unchanged by the final x64-only decoder/BMI delta.
The final kernel matrix uses a host vCPU budget of eight. Its 36 UP cases run
all nine programs in memory32/memory64 with JIT on/off; its 18 regular SMP-2
cases repeat that set with JIT on/off; the five SMP-4 cases are `kwtest`,
`kwtest-x86_64`, `atomic-audit`, `mixed-a64` and `mixed-x86_64`; and its 20
additional cases run each ISA's `kwtest` SMP subset five times at two and four
CPUs. The first review kernel matrix was 41/42: the migration assertion sampled
one CPU despite 182 moves, with zero bad computations. Its isolated repeat
sampled both CPUs and passed. A later matrix's RNG output comparison failed
because asynchronous host stderr split a guest output line in the merged log.
The driver now preserves both streams and compares the guest stdout stream
exactly; all property assertions, panic checks and exit checks remain. These
failed records are retained; the 79/79 result does not explain them away.

The 79-case kernel matrix covers UP memory32/memory64 with JIT on/off,
SMP 2/4 CPUs, dual-ABI abitest, native fault-frame comparisons, RNG and
atomic tests, mixed A64/x86 exec, and the 20 repetitions above. PID 1 test
programs that successfully
exit cause Linux's `Attempted to kill init! exitcode=0` panic and CLI status
253; only the exact successful-exit case with matching output is accepted.
An arbitrary panic or failed assertion is rejected.

## Remaining verification limits

- Inputs, invalid prefix combinations, feature-mask combinations, segmentation
  and memory-restart states are not exhaustive. Testing one physical Intel
  CPU does not establish identical approximation or undocumented behavior on
  every Intel/AMD CPU. Non-default descriptor configurations are less covered.
- Historical kernel runs include intermittent SMP wakeup-placement timing
  and migration-sampling failures, including a 41/42 serial checkpoint and a
  42/42 parallel checkpoint.
  Their cause is unresolved; passing runs do not erase the failures or prove
  that they predate the repairs. No register, FP, TLS, atomic or coherence
  corruption was reported by those failing placement assertions. The final
  affinity and migration coverage, including its 20 SMP repetitions, does not
  establish that scheduler or placement issues are resolved.
- The x86-host SMP matrix does not establish x86 TSO on an AArch64 host or all
  unaligned atomic interactions. Physical AArch64/qemu-aarch64 differential
  evidence is unavailable on the validation host; the available A64 regressions are run.
- Browser tests were not requested and are not run; browser data is preserved.
  The original Arch llama CLI/model/browser invocation has not been rerun.
  The separate amd64 Alpine regression did rerun its public-key OpenSSH login,
  but not an OpenSSH distribution or workload matrix. Earlier llama CPU-backend
  validation covered 115 unary and 30 IQ2_XXS matrix cases in UP/SMP with JIT
  on/off; no further llama build work is part of this review.
- Release/deployment, distro/network and persistent-disk matrices are not
  covered by these results. The test bundle has no persistent data-disk template.

This audit is complete under the requested stopping criterion: the observed
ISA defects are repaired and the final meaningful checks pass. The limitations
above remain explicit; the results do not prove theoretical absolute correctness.
Further repeated runs without a new failure or hypothesis are not part of this
completion.
