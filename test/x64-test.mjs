// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Jeremy Su
import { readFile, mkdtemp, rm } from "node:fs/promises";
import { existsSync } from "node:fs";
import { spawnSync } from "node:child_process";
import { availableParallelism } from "node:os";
import { join, resolve } from "node:path";
import { tmpdir } from "node:os";
import { fileURLToPath } from "node:url";
import { Worker, isMainThread, parentPort, workerData } from "node:worker_threads";
import { createJitHost } from "./kwemu-jit-host.mjs";

const dec = new TextDecoder();
const env = { HOME: "/", PATH: "/bin", TERM: "dumb" };

function runHost(elf, args) {
  const p = spawnSync(elf, args, { encoding: "utf8", env, timeout: 120000, maxBuffer: 64 << 20 });
  return { status: p.status, out: p.stdout ?? "", err: p.stderr ?? "" };
}

function runNative(prefix, elf, args) {
  const p = spawnSync(join(prefix, "bin", "kwemu-x64-harness"), ["--stats", elf, ...args], { encoding: "utf8", timeout: 120000, maxBuffer: 64 << 20 });
  return { status: p.status, out: p.stdout ?? "", err: p.stderr ?? "" };
}

function runLockstep(prefix, elf, args) {
  const p = spawnSync(join(prefix, "bin", "kwemu-x64-harness"), ["--stats", "--lockstep", "1", elf, ...args], { encoding: "utf8", timeout: 120000, maxBuffer: 64 << 20 });
  return { status: p.status, out: p.stdout ?? "", err: p.stderr ?? "" };
}

async function runWasm(elf, args, module, jit = null, eagerRequired = false) {
  let out = "", err = "", mem;
  if (!jit && WebAssembly.Module.imports(module).some((i) => i.module === "unkernel")) jit = createJitHost({ available: false });
  const imports = {
    env: {
      host_write: (fd, ptr, len) => {
        const s = dec.decode(new Uint8Array(mem.buffer, Number(ptr), Number(len)));
        if (fd === 2) err += s; else out += s;
      },
      host_now_ns: () => Number(process.hrtime.bigint()),
      host_entropy: (ptr, len) => {
        crypto.getRandomValues(new Uint8Array(mem.buffer, Number(ptr), Number(len)));
        return 1;
      },
    },
  };
  if (jit) imports.unkernel = jit.imports;
  const inst = await WebAssembly.instantiate(module, imports);
  const ex = inst.exports;
  mem = ex.memory;
  jit?.attach(ex);
  const image = await readFile(elf);
  const argBytes = new TextEncoder().encode([elf, ...args].join("\0") + "\0");
  const total = image.length + argBytes.length;
  const ptr = Number(ex.kwh_buf(BigInt(total)));
  if (!ptr) throw new Error("image too large");
  new Uint8Array(mem.buffer, ptr, total).set(image);
  new Uint8Array(mem.buffer, ptr + image.length, argBytes.length).set(argBytes);
  const status = ex.kwh_run(BigInt(image.length), BigInt(argBytes.length), 1);
  if (jit) {
    const s = jit.stats;
    if (s.errors.length || s.failures > 0 || (eagerRequired && s.compiles === 0)) {
      if (s.failures > 0) err += `jit host: failures=${s.failures}\n`;
      if (eagerRequired && s.compiles === 0) err += `jit host: zero compiles in eager mode\n`;
      err += s.errors.map((e) => `jit host: ${e}\n`).join("");
      return { status: -1, out, err };
    }
    if (s.compiles) return { status, out, err, jit: `${s.compiles} compiled, ${(s.bytes / 1024).toFixed(0)} KiB, ${(Number(s.compileNs) / 1e6).toFixed(0)} ms` };
  }
  return { status, out, err };
}

if (!isMainThread) {
  const { prefix } = workerData;
  const wasmModule = workerData.wasmModule ?? await WebAssembly.compile(workerData.wasmBytes);
  const jitModule = workerData.jitModule ?? await WebAssembly.compile(workerData.jitBytes);
  const jit32Module = workerData.jit32Module ?? (workerData.jit32Bytes ? await WebAssembly.compile(workerData.jit32Bytes) : null);

  async function runMode(modeName, elf, args) {
    switch (modeName) {
      case "native": return runNative(prefix, elf, args);
      case "wasm64": return runWasm(elf, args, wasmModule);
      case "wasm64+jit": return runWasm(elf, args, jitModule, createJitHost({ eager: true, strict: true }), true);
      case "wasm64+jit/thr": return runWasm(elf, args, jitModule, createJitHost({ strict: true }), false);
      case "wasm32+jit": return runWasm(elf, args, jit32Module, createJitHost({ eager: true, mem32: true, strict: true }), true);
      case "wasm64+jit/nosimd": return runWasm(elf, args, jitModule, createJitHost({ eager: true, strict: true, simd: false }), true);
      case "lockstep": return runLockstep(prefix, elf, args);
      default: throw new Error(`unknown mode: ${modeName}`);
    }
  }

  parentPort.on("message", async (msg) => {
    try {
      const result = msg.kind === "host"
        ? runHost(msg.elf, msg.args)
        : await runMode(msg.modeName, msg.elf, msg.args);
      parentPort.postMessage({ id: msg.id, result });
    } catch (error) {
      parentPort.postMessage({ id: msg.id, error: error?.stack ?? String(error) });
    }
  });
} else {
  const prefix = resolve(process.argv[2] ?? "zig-out");
  const jobs = Number(process.env.KWEMU_X64_TEST_JOBS ?? availableParallelism());
  if (!Number.isInteger(jobs) || jobs < 1) throw new Error("KWEMU_X64_TEST_JOBS must be a positive integer");

  const cases = [
    { dir: "x64", guest: "hello", args: ["x", "y z"], status: 42 },
    { dir: "x64", guest: "inttest", args: [], status: 0 },
    { dir: "x64", guest: "x87test", args: [], status: 0 },
    { dir: "x64", guest: "ssetest", args: [], status: 0 },
    { dir: "x64", guest: "avxtest", args: [], status: 0 },
    { dir: "x64", guest: "cryptotest", args: [], status: 0 },
    { dir: "x64", guest: "atomictest", args: [], status: 0 },
    { dir: "x64", guest: "edgetest", args: [], status: 0 },
    { dir: "x64", guest: "isa-audit", args: [], status: 0 },
    { dir: "x64", guest: "integer-audit", args: [], status: 0 },
    { dir: "x64", guest: "fp-audit", args: [], status: 0 },
    { dir: "x64", guest: "ed25519test", args: [], status: 0 },
    { dir: "x64", guest: "rng-audit", args: [], status: 0 },
    { dir: "x64", guest: "descriptor-audit", args: [], status: 0 },
    { dir: "x64", guest: "control-audit", args: [], status: 0 },
    { dir: "x64", guest: "x87-audit", args: [], status: 0 },
    { dir: "x64", guest: "x87-fp-audit", args: [], status: 0 },
    { dir: "x64", guest: "fpscalar", args: ["60"], status: 0 },
    { dir: "i386", guest: "hello32", args: ["a", "b c"], status: 7 },
    { dir: "i386", guest: "ia32test", args: [], status: 0 },
    { dir: "i386", guest: "isa-audit", args: [], status: 0 },
    { dir: "i386", guest: "integer-audit", args: [], status: 0 },
    { dir: "i386", guest: "fp-audit", args: [], status: 0 },
    { dir: "i386", guest: "fpscalar", args: ["60"], status: 0 },
    { dir: "i386", guest: "ed25519test", args: [], status: 0 },
    { dir: "i386", guest: "rng-audit", args: [], status: 0 },
    { dir: "i386", guest: "descriptor-audit", args: [], status: 0 },
    { dir: "i386", guest: "control-audit", args: [], status: 0 },
    { dir: "i386", guest: "x87-audit", args: [], status: 0 },
    { dir: "i386", guest: "x87-fp-audit", args: [], status: 0 },
  ].filter((c) => !process.env.KWEMU_X64_TEST_FILTER || c.guest.includes(process.env.KWEMU_X64_TEST_FILTER));
  if (!cases.length) throw new Error("KWEMU_X64_TEST_FILTER selected no guests");

  let failed = 0;

  for (const name of ["kwemu.o", "kwemu-jit.o"]) {
    const obj = await WebAssembly.compile(await readFile(join(prefix, "lib", name)));
    const bad = WebAssembly.Module.imports(obj).filter((i) => i.kind === "function" && !i.name.startsWith("kw_host_jit_"));
    if (bad.length) {
      failed++;
      console.log(`FAIL x64 ${name} imports functions: ${bad.map((i) => i.name).join(", ")}`);
    } else {
      console.log(`ok   x64 ${name} imports no functions`);
    }
  }

  const wasmBytes = await readFile(join(prefix, "bin", "kwemu-x64-harness.wasm"));
  const jitPath = join(prefix, "bin", "kwemu-x64-harness-jit.wasm");
  const jitBytes = await readFile(jitPath);
  const wasmModule = await WebAssembly.compile(wasmBytes);
  const jitModule = await WebAssembly.compile(jitBytes);

  let jit32Bytes = null, jit32Module = null, jit32Note = "";
  {
    const wasmOpt = process.env.WASM_OPT ?? fileURLToPath(new URL("../vendor/toolchain/binaryen/bin/wasm-opt", import.meta.url));
    if (!existsSync(wasmOpt)) jit32Note = `skipped x64 wasm32+jit: ${wasmOpt} not found (set WASM_OPT)`;
    else {
      const dir = await mkdtemp(join(tmpdir(), "kwemu-x64-jit32-"));
      const out = join(dir, "kwemu-harness-jit32.wasm");
      const p = spawnSync(wasmOpt, ["-g", "--enable-memory64", "--enable-bulk-memory", "--enable-sign-ext", "--enable-nontrapping-float-to-int", "--enable-mutable-globals", "--enable-threads", "--memory64-lowering", "--table64-lowering", jitPath, "-o", out], { encoding: "utf8" });
      if (p.status !== 0) jit32Note = `FAIL x64 wasm-opt lowering: ${p.stderr}`;
      else {
        jit32Bytes = await readFile(out);
        jit32Module = await WebAssembly.compile(jit32Bytes);
      }
      await rm(dir, { recursive: true, force: true });
    }
  }

  function firstDiff(a, b) {
    const x = a.split("\n"), y = b.split("\n");
    for (let i = 0; i < Math.max(x.length, y.length); i++) {
      if (x[i] !== y[i]) return `line ${i + 1}: host ${JSON.stringify(x[i])}, kwemu ${JSON.stringify(y[i])}`;
    }
    return "";
  }

  function stats(r) {
    const m = /instret=(\d+).*MIPS=([\d.]+)/.exec(r.err);
    return (m ? `${(Number(m[1]) / 1e6).toFixed(2)}M insns, ${m[2]} MIPS` : "") + (r.jit ? `; jit: ${r.jit}` : "");
  }

  const modeNames = ["native", "wasm64", "wasm64+jit", "wasm64+jit/thr", "wasm64+jit/nosimd", "lockstep"];
  if (jit32Module) modeNames.splice(4, 0, "wasm32+jit");
  const width = Math.max(...modeNames.map((m) => m.length));
  const wasm64Index = modeNames.indexOf("wasm64");

  const selfUrl = new URL(import.meta.url);
  let useBytes = false;
  function spawnPoolWorker() {
    if (!useBytes) {
      try {
        return new Worker(selfUrl, { workerData: { prefix, wasmModule, jitModule, jit32Module } });
      } catch {
        useBytes = true;
      }
    }
    return new Worker(selfUrl, { workerData: { prefix, wasmBytes, jitBytes, jit32Bytes } });
  }

  const poolSize = Math.min(jobs, Math.max(cases.length * modeNames.length, cases.length, 1));
  const workers = Array.from({ length: poolSize }, spawnPoolWorker);

  async function runPool(tasks) {
    if (!tasks.length) return [];
    const results = new Array(tasks.length);
    let next = 0;
    await Promise.all(workers.map((worker) => new Promise((resolveWorker, rejectWorker) => {
      let current = -1;
      const onMessage = (msg) => {
        if (msg.error) {
          cleanup();
          rejectWorker(new Error(msg.error));
          return;
        }
        results[msg.id] = msg.result;
        dispatch();
      };
      const onError = (err) => {
        cleanup();
        rejectWorker(err);
      };
      const onExit = (code) => {
        if (current !== -1) {
          cleanup();
          rejectWorker(new Error(`worker exited with code ${code}`));
        }
      };
      function cleanup() {
        worker.off("message", onMessage);
        worker.off("error", onError);
        worker.off("exit", onExit);
      }
      function dispatch() {
        if (next >= tasks.length) {
          current = -1;
          cleanup();
          resolveWorker();
          return;
        }
        current = next++;
        worker.postMessage({ id: current, ...tasks[current] });
      }
      worker.on("message", onMessage);
      worker.on("error", onError);
      worker.on("exit", onExit);
      dispatch();
    })));
    return results;
  }

  try {
    const refs = await runPool(cases.map((c) => ({
      kind: "host",
      elf: join(prefix, "guest", c.dir, `${c.guest}.elf`),
      args: c.args,
    })));

    const weight = { "fp-audit": 5, "isa-audit": 4, "integer-audit": 3, "x87-fp-audit": 2, "x87-audit": 1 };
    const modeTasks = [];
    for (let ci = 0; ci < cases.length; ci++) {
      if (refs[ci].status !== cases[ci].status) continue;
      const elf = join(prefix, "guest", cases[ci].dir, `${cases[ci].guest}.elf`);
      for (let mi = 0; mi < modeNames.length; mi++) {
        modeTasks.push({ ci, mi, kind: "mode", modeName: modeNames[mi], elf, args: cases[ci].args });
      }
    }
    modeTasks.sort((a, b) => (weight[cases[b.ci].guest] ?? 0) - (weight[cases[a.ci].guest] ?? 0) || a.ci - b.ci || a.mi - b.mi);

    const flatResults = await runPool(modeTasks);
    const modeResults = Array.from({ length: cases.length }, () => new Array(modeNames.length));
    for (let i = 0; i < modeTasks.length; i++) {
      modeResults[modeTasks[i].ci][modeTasks[i].mi] = flatResults[i];
    }

    for (let ci = 0; ci < cases.length; ci++) {
      const c = cases[ci];
      const ref = refs[ci];
      if (ref.status !== c.status) {
        failed++;
        console.log(`FAIL x64 host ${c.guest}: status ${ref.status}, want ${c.status}\n${ref.err}`);
        continue;
      }
      if (c.guest === "isa-audit" || c.guest === "fp-audit") {
        const lines = ref.out.trimEnd().split("\n");
        const field = c.guest === "isa-audit" ? 1 : 0;
        const forms = new Set(lines.map((line) => line.split(" ")[field]));
        console.log(`coverage ${c.dir}/${c.guest}: ${forms.size} named forms, ${lines.length} operand/state cases, physical CPU oracle`);
      }
      const instret = /instret=(\d+)/.exec(modeResults[ci][wasm64Index].err)?.[1];
      for (let mi = 0; mi < modeNames.length; mi++) {
        const mode = modeNames[mi];
        const r = modeResults[ci][mi];
        const n = /instret=(\d+)/.exec(r.err)?.[1];
        let why = "";
        if (r.status !== c.status) why = `status ${r.status}, want ${c.status}`;
        else if (r.out !== ref.out) why = `stdout differs from physical CPU (${firstDiff(ref.out, r.out)})`;
        else if (mode.includes("jit") && n !== instret) why = `instret ${n}, the wasm64 interpreter retired ${instret}`;
        if (why) {
          failed++;
          console.log(`FAIL x64 ${mode.padEnd(width)} ${c.guest}: ${why}\n--- stdout (first 4096 characters) ---\n${r.out.slice(0, 4096)}--- stderr ---\n${r.err}`);
        } else {
          console.log(`ok   x64 ${mode.padEnd(width)} ${c.guest.padEnd(11)} = physical CPU (${stats(r)})`);
        }
      }
    }
  } finally {
    await Promise.all(workers.map((w) => w.terminate()));
  }

  if (jit32Note) {
    console.log(jit32Note);
    if (jit32Note.startsWith("FAIL")) failed++;
  }

  if (failed) {
    console.log(`${failed} x64 test(s) failed`);
    process.exit(1);
  }
}
