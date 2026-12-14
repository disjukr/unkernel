// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Jeremy Su
//! Interpreter regressions: interrupt shadow chains, REP string yielding,
//! x87 special operands. Each runs on the reference loop and on the
//! decoded tier (the JIT is only in the wasm build).
const std = @import("std");
const t = std.testing;
const kw = @import("kw_h");
const kwemu = @import("emu/kwemu.zig");
const c = @import("x64/state.zig");
const xrun = @import("x64/run.zig");
const segment = @import("x64/segment.zig");

const Cpu = kwemu.Cpu;
const pa_base: u64 = 0x8000_0000;
const PTE_V: u64 = 1 << 0;
const PTE_R: u64 = 1 << 1;
const PTE_W: u64 = 1 << 2;
const PTE_X: u64 = 1 << 3;
const PTE_U: u64 = 1 << 4;
const PTE_A: u64 = 1 << 6;
const PTE_D: u64 = 1 << 7;

pub const Machine = struct {
    mem: []align(4096) u8,
    next: u64 = 0,
    root: u64 = 0,
    cpu: *Cpu,
    regs: c.Regs = .{},

    pub fn init(is_compat: bool) !Machine {
        const mem = try t.allocator.alignedAlloc(u8, .fromByteUnits(4096), 4 << 20);
        @memset(mem, 0);
        const cpu_mem = try t.allocator.alignedAlloc(u8, .fromByteUnits(8), kwemu.cpu_size);
        const cpu: *Cpu = @ptrCast(cpu_mem.ptr);
        xrun.cpuInit(cpu);
        var m: Machine = .{ .mem = mem, .cpu = cpu };
        if (is_compat) {
            m.regs.is_compat = 1;
            m.regs.cs = 0x23;
            m.regs.ss = 0x2b;
            _ = segment.load(&m.regs, 0, 0x2b);
            _ = segment.load(&m.regs, 3, 0x2b);
            _ = segment.load(&m.regs, 1, 0x23);
        }
        cpu.phys_base = @intFromPtr(mem.ptr) -% pa_base;
        m.root = m.frame();
        kwemu.setPgd(cpu, m.root);
        return m;
    }

    pub fn deinit(m: *Machine) void {
        m.cpu.resetCache();
        t.allocator.free(m.mem);
        const p: [*]align(8) u8 = @ptrCast(m.cpu);
        const sl: []align(8) u8 = p[0..kwemu.cpu_size];
        t.allocator.free(sl);
    }

    fn frame(m: *Machine) u64 {
        const pa = pa_base + m.next;
        m.next += 4096;
        return pa;
    }

    fn bytes(m: *Machine, pa: u64) []u8 {
        return m.mem[@intCast(pa - pa_base)..][0..4096];
    }

    fn slot(m: *Machine, va: u64) *u64 {
        var tp = m.root;
        var level: u6 = 3;
        while (level > 0) : (level -= 1) {
            const tbl: *[512]u64 = @ptrCast(@alignCast(m.bytes(tp).ptr));
            const e = &tbl[@intCast((va >> (12 + 9 * level)) & 511)];
            if (e.* & PTE_V == 0) e.* = ((m.frame() >> 12) << 10) | PTE_V;
            tp = (e.* >> 10) << 12;
        }
        const leaf: *[512]u64 = @ptrCast(@alignCast(m.bytes(tp).ptr));
        return &leaf[@intCast((va >> 12) & 511)];
    }

    pub fn mapPage(m: *Machine, va: u64, perms: u64) []u8 {
        const s = m.slot(va);
        if (s.* & PTE_V == 0) s.* = ((m.frame() >> 12) << 10) | PTE_V | PTE_U | PTE_A | PTE_D;
        s.* |= perms;
        return m.bytes((s.* >> 10) << 12);
    }

    pub fn unmap(m: *Machine, va: u64) void {
        m.slot(va).* = 0;
        m.cpu.flushRange(va, va + 4096);
    }

    pub fn mapData(m: *Machine, va: u64, npages: usize) void {
        for (0..npages) |i| _ = m.mapPage(va + i * 4096, PTE_R | PTE_W);
    }

    pub fn code(m: *Machine, va: u64, bs: []const u8) void {
        var off: usize = 0;
        while (off < bs.len) {
            const cur = va + off;
            const page = m.mapPage(cur & ~@as(u64, 0xfff), PTE_R | PTE_X);
            const p_off: usize = @intCast(cur & 0xfff);
            const n = @min(4096 - p_off, bs.len - off);
            @memcpy(page[p_off..][0..n], bs[off..][0..n]);
            off += n;
        }
        m.cpu.flushRange(va, va + bs.len + 4096);
    }

    pub fn stack(m: *Machine, top: u64) void {
        m.mapData(top - 8192, 2);
        m.regs.gpr[c.RSP] = top - 256;
    }

    pub fn run(m: *Machine, reference: bool, budget: u64) u32 {
        m.cpu.budget = budget;
        return if (reference) xrun.runRef(m.cpu, &m.regs) else xrun.run(m.cpu, &m.regs);
    }
};

test "x64 interrupt shadow: consecutive SS loads inhibit one instruction only" {
    // 16 x MOV SS, EAX; then (compat) 16 x POP SS; then NOPs.
    var prog: [16 * 2 + 16 + 16]u8 = undefined;
    for (0..16) |i| prog[2 * i ..][0..2].* = .{ 0x8e, 0xd0 };
    @memset(prog[32..48], 0x17);
    @memset(prog[48..], 0x90);
    // A chained SS load ends as a jump, so every loop polls right after it.
    for ([_]bool{ false, true }) |compat| for ([_]bool{ true, false }) |reference| {
        var m = try Machine.init(compat);
        defer m.deinit();
        errdefer std.debug.print("compat={} reference={} rip={x} shadow={}\n", .{ compat, reference, m.regs.rip, m.regs.interrupt_shadow });
        m.code(0x10000, &prog);
        m.stack(0x40000);
        const sp_page = m.mapPage(0x3f000, PTE_R | PTE_W);
        for (0..1024) |i| std.mem.writeInt(u32, sp_page[i * 4 ..][0..4], 0x2b, .little);
        m.regs.rip = 0x10000;
        m.regs.gpr[c.RAX] = 0x2b;
        // The first SS load sets the shadow.
        try t.expectEqual(@as(u32, kw.KW_EV_BUDGET), m.run(reference, 1));
        try t.expectEqual(@as(u64, 1), m.regs.interrupt_shadow);
        var irq: u32 = 1;
        m.cpu.irq_pending = &irq;
        // The second one runs in it and sets none: the interrupt comes next.
        try t.expectEqual(@as(u32, kw.KW_EV_INTERRUPT), m.run(reference, 1000));
        try t.expectEqual(@as(u64, 0x10004), m.regs.rip);
        try t.expectEqual(@as(u64, 0), m.regs.interrupt_shadow);
        // A new chain after the interrupt starts with a shadow again.
        irq = 0;
        try t.expectEqual(@as(u32, kw.KW_EV_BUDGET), m.run(reference, 1));
        try t.expectEqual(@as(u64, 1), m.regs.interrupt_shadow);
        irq = 1;
        try t.expectEqual(@as(u32, kw.KW_EV_INTERRUPT), m.run(reference, 1000));
        try t.expectEqual(@as(u64, 0x10008), m.regs.rip);
        // A whole chain with an interrupt pending throughout: at most one
        // shadowed instruction after each unshadowed SS load.
        irq = 0;
        m.regs.rip = 0x10000;
        _ = m.run(reference, 1);
        irq = 1;
        var stops: u32 = 0;
        while (m.regs.rip < 0x10000 + (if (compat) @as(u64, 48) else 32)) : (stops += 1) {
            const before = m.regs.rip;
            try t.expectEqual(@as(u32, kw.KW_EV_INTERRUPT), m.run(reference, 1000));
            try t.expect(m.regs.rip - before <= (if (before < 0x10020) @as(u64, 2) else 1));
            irq = 0;
            _ = m.run(reference, 1);
            irq = 1;
        }
        try t.expect(stops >= 8);
        // POP SS chains with MOV SS too: the shadow does not carry over.
        if (compat) try t.expectEqual(@as(u64, 0x2b), m.regs.ss);
    };
}

test "x64 jit: a chain of SS loads takes a pending interrupt after its second load" {
    // (named for the wasm JIT test run, which filters on "x64 jit"; natively
    // it runs on the decoded tier)
    const jc = @import("emu/jitcore.zig");
    var prog: [64 + 2]u8 = undefined;
    for (0..32) |i| prog[2 * i ..][0..2].* = .{ 0x8e, 0xd0 };
    prog[64..66].* = .{ 0xeb, 0xbe }; // jmp back to the start
    for ([_]bool{ false, true }) |compat| {
        var m = try Machine.init(compat);
        defer m.deinit();
        m.code(0x10000, &prog);
        m.regs.gpr[c.RAX] = 0x2b;
        var irq: u32 = 0;
        m.cpu.irq_pending = &irq;
        // Warm the loop up until it is compiled (with the JIT).
        m.regs.rip = 0x10000;
        for (0..400) |_| _ = m.run(false, 1000);
        if (jc.enabled) try t.expect(m.cpu.priv.jit.compiles > 0);
        for (0..64) |_| {
            irq = 0;
            m.regs.interrupt_shadow = 0;
            _ = m.run(false, 1);
            const before = m.regs.rip;
            const shadow = m.regs.interrupt_shadow;
            irq = 1;
            try t.expectEqual(@as(u32, kw.KW_EV_INTERRUPT), m.run(false, 1 << 20));
            // At most the SS load in the shadow ran (and the jump).
            const ran = (m.regs.rip -% before) & 0xffff;
            if (shadow != 0) try t.expect(ran <= 2 or m.regs.rip == 0x10000) else try t.expectEqual(@as(u64, 0), ran);
            try t.expectEqual(@as(u64, 0), m.regs.interrupt_shadow);
        }
    }
}

test "x64 interrupt shadow: an SS load retried after a fault sets the shadow" {
    for ([_]bool{ true, false }) |reference| {
        var m = try Machine.init(true);
        defer m.deinit();
        // MOV SS, EAX; POP SS (the stack page is missing first); NOP
        m.code(0x10000, &.{ 0x8e, 0xd0, 0x17, 0x90, 0x90 });
        m.regs.rip = 0x10000;
        m.regs.gpr[c.RAX] = 0x2b;
        m.regs.gpr[c.RSP] = 0x3f000;
        try t.expectEqual(@as(u32, kw.KW_EV_BUDGET), m.run(reference, 1));
        try t.expectEqual(@as(u32, kw.KW_EV_FAULT), m.run(reference, 10));
        try t.expectEqual(@as(u64, 0x10002), m.regs.rip);
        m.mapData(0x3f000, 1);
        @as(*align(1) u32, @ptrCast(m.mapPage(0x3f000, PTE_R | PTE_W).ptr)).* = 0x2b;
        m.cpu.flushRange(0x3f000, 0x40000);
        try t.expectEqual(@as(u32, kw.KW_EV_BUDGET), m.run(reference, 1));
        try t.expectEqual(@as(u64, 0x10003), m.regs.rip);
        try t.expectEqual(@as(u64, 1), m.regs.interrupt_shadow);
    }
}

const F80 = struct { sig: u64, exp: u16 };
const X87Out = struct { res: F80, sw: u16, mem: u64 };

/// fninit; fld b; fld a (st0 = a, st1 = b); `op`; fnstsw [rbx+48];
/// fstp tbyte [rbx+32]; int3. `cw` replaces the control word when nonzero;
/// `op` may store to [rbx+56] (`mem`).
fn x87Run(a: F80, b: F80, op: []const u8, cw: u16) !X87Out {
    for ([_]bool{ true, false }) |reference| {
        var m = try Machine.init(false);
        defer m.deinit();
        var prog: [64]u8 = undefined;
        var n: usize = 0;
        const head = [_]u8{ 0xdb, 0xe3, 0xd9, 0x6b, 0x40, 0xdb, 0x6b, 0x10, 0xdb, 0x2b };
        @memcpy(prog[n..][0..head.len], &head);
        n += head.len;
        @memcpy(prog[n..][0..op.len], op);
        n += op.len;
        const tail = [_]u8{ 0xdd, 0x7b, 0x30, 0xdb, 0x7b, 0x20, 0xcc };
        @memcpy(prog[n..][0..tail.len], &tail);
        n += tail.len;
        m.code(0x10000, prog[0..n]);
        const data = m.mapPage(0x20000, PTE_R | PTE_W);
        std.mem.writeInt(u64, data[0..8], a.sig, .little);
        std.mem.writeInt(u16, data[8..10], a.exp, .little);
        std.mem.writeInt(u64, data[16..24], b.sig, .little);
        std.mem.writeInt(u16, data[24..26], b.exp, .little);
        std.mem.writeInt(u16, data[0x40..0x42], if (cw != 0) cw else 0x37f, .little);
        m.regs.rip = 0x10000;
        m.regs.gpr[c.RBX] = 0x20000;
        try t.expectEqual(@as(u32, kw.KW_EV_BREAKPOINT), m.run(reference, 100000));
        const out: X87Out = .{
            .res = .{ .sig = std.mem.readInt(u64, data[32..40], .little), .exp = std.mem.readInt(u16, data[40..42], .little) },
            .sw = std.mem.readInt(u16, data[48..50], .little),
            .mem = std.mem.readInt(u64, data[56..64], .little),
        };
        if (!reference) return out;
    }
    unreachable;
}

const indefinite: F80 = .{ .sig = 0xc000_0000_0000_0000, .exp = 0xffff };
const one: F80 = .{ .sig = 1 << 63, .exp = 0x3fff };

test "x64 x87: addition with exponents 64 apart rounds like hardware" {
    // 2^64 + 1: the addend is exactly half an ulp, ties to even.
    const r = try x87Run(.{ .sig = 1 << 63, .exp = 0x403f }, one, &.{ 0xd8, 0xc1 }, 0);
    try t.expectEqual(F80{ .sig = 1 << 63, .exp = 0x403f }, r.res);
    try t.expectEqual(@as(u16, 0x20), r.sw & 0x023f);
    // 2^64 + 1.5 rounds up; 2^64 - 1 is exact at 64 bits.
    const up = try x87Run(.{ .sig = 1 << 63, .exp = 0x403f }, .{ .sig = 0xc000_0000_0000_0000, .exp = 0x3fff }, &.{ 0xd8, 0xc1 }, 0);
    try t.expectEqual(F80{ .sig = (1 << 63) | 1, .exp = 0x403f }, up.res);
    try t.expectEqual(@as(u16, 0x220), up.sw & 0x023f);
    const sub = try x87Run(.{ .sig = 1 << 63, .exp = 0x403f }, one, &.{ 0xd8, 0xe1 }, 0);
    try t.expectEqual(F80{ .sig = ~@as(u64, 0), .exp = 0x403e }, sub.res);
    try t.expectEqual(@as(u16, 0), sub.sw & 0x003f);
}

test "x64 x87: unsupported encodings raise #IA and give the indefinite" {
    const unnormal: F80 = .{ .sig = 0x4000_0000_0000_0000, .exp = 0x4000 };
    const pseudo_zero: F80 = .{ .sig = 0, .exp = 0x1234 };
    const ops = [_][]const u8{
        &.{ 0xd9, 0xf4 }, // FXTRACT
        &.{ 0xd9, 0xf8 }, // FPREM
        &.{ 0xd9, 0xf5 }, // FPREM1
        &.{ 0xd9, 0xfe }, // FSIN
        &.{ 0xd9, 0xff }, // FCOS
        &.{ 0xd9, 0xfa }, // FSQRT
        &.{ 0xd9, 0xf3 }, // FPATAN
        &.{ 0xd9, 0xf1 }, // FYL2X
        &.{ 0xd9, 0xf9 }, // FYL2XP1
        &.{ 0xd9, 0xf0 }, // F2XM1
        &.{ 0xd9, 0xfd }, // FSCALE
        &.{ 0xd9, 0xfc }, // FRNDINT
        &.{ 0xd8, 0xc1 }, // FADD
        &.{ 0xd8, 0xf1 }, // FDIV
    };
    for ([_]F80{ unnormal, pseudo_zero }) |bad| for (ops) |op| {
        errdefer std.debug.print("op={x} operand={x}:{x}\n", .{ op, bad.exp, bad.sig });
        const r = try x87Run(bad, one, op, 0);
        try t.expectEqual(indefinite, r.res);
        try t.expect(r.sw & 1 != 0);
    };
    // FXAM reports an unsupported encoding as C3:C2:C0 = 000.
    const fxam = try x87Run(unnormal, one, &.{ 0xd9, 0xe5 }, 0);
    try t.expectEqual(@as(u16, 0), fxam.sw & 0x4500);
}

test "x64 x87: FPATAN terminates over the whole argument range" {
    // atan(y / x) for y / x around 0.41 and others; the result is checked
    // against the double-precision value.
    for ([_]f64{ 0.0001, 0.1, 0.4, 0.41, 0.42, 0.4285, 0.5, 1.0, 2.0, 2.4, 1e10 }) |z| {
        const bits: u64 = @bitCast(z);
        const e: i64 = @intCast(bits >> 52);
        const y: F80 = .{ .sig = (1 << 63) | ((bits & ((1 << 52) - 1)) << 11), .exp = @intCast(e - 1023 + 0x3fff) };
        // st0 = x = 1, st1 = y
        const r = try x87Run(one, y, &.{ 0xd9, 0xf3 }, 0);
        const got = std.math.ldexp(@as(f64, @floatFromInt(r.res.sig)), @as(i32, r.res.exp) - 0x3fff - 63);
        try t.expect(@abs(got - std.math.atan(z)) <= 1e-15 * @abs(got));
    }
}

test "x64 x87: FSQRT, FPREM and FCOM edge results" {
    // sqrt(2) rounds to nearest at 64 bits.
    const two: F80 = .{ .sig = 1 << 63, .exp = 0x4000 };
    const sq = try x87Run(two, one, &.{ 0xd9, 0xfa }, 0);
    try t.expectEqual(F80{ .sig = 0xb504_f333_f9de_6484, .exp = 0x3fff }, sq.res);
    // 2^100 mod 3 = 1, reached through partial remainders (C2 set until
    // the last): fprem; fnstsw ax; test ah, 4; jnz back.
    const big: F80 = .{ .sig = 1 << 63, .exp = 0x3fff + 100 };
    const three: F80 = .{ .sig = 0xc000_0000_0000_0000, .exp = 0x4000 };
    const partial = try x87Run(big, three, &.{ 0xd9, 0xf8 }, 0);
    try t.expect(partial.sw & 0x400 != 0);
    // (one pass reduces the exponent by 32 + 99 mod 32 = 35 at most)
    try t.expect(partial.res.exp <= 0x4000 + 99 - 35 and partial.res.exp > 0x4000);
    const rem = try x87Run(big, three, &.{ 0xd9, 0xf8, 0xdf, 0xe0, 0xf6, 0xc4, 0x04, 0x75, 0xf7 }, 0);
    try t.expectEqual(one, rem.res);
    try t.expectEqual(@as(u16, 0), rem.sw & 0x400);
    // FPREM1 of 1.625 by 2: 1.625 - 2 = -0.375, quotient 1 (C1).
    const near = try x87Run(.{ .sig = 0xd000_0000_0000_0000, .exp = 0x3fff }, .{ .sig = 1 << 63, .exp = 0x4000 }, &.{ 0xd9, 0xf5 }, 0);
    try t.expectEqual(F80{ .sig = 0xc000_0000_0000_0000, .exp = 0xbffd }, near.res);
    try t.expectEqual(@as(u16, 0x200), near.sw & 0x4700);
    // FIST of a negative value that rounds to the most negative integer
    // fits (only #P), one that rounds past it is invalid.
    const fist32 = try x87Run(.{ .sig = (1 << 63) | 1, .exp = 0xc01e }, one, &.{ 0xdb, 0x53, 0x38 }, 0);
    try t.expectEqual(@as(u64, 0x8000_0000), fist32.mem & 0xffff_ffff);
    try t.expectEqual(@as(u16, 0x20), fist32.sw & 0x3f);
    const fist16 = try x87Run(.{ .sig = 0x8000_8000_0000_0000, .exp = 0xc00e }, one, &.{ 0xdf, 0x53, 0x38 }, 0x0f7f);
    try t.expectEqual(@as(u64, 0x8000), fist16.mem & 0xffff); // (round toward zero: -32768.5 -> -32768)
    try t.expectEqual(@as(u16, 0x20), fist16.sw & 0x3f);
    const past = try x87Run(.{ .sig = 0x8000_8000_0000_0000, .exp = 0xc00e }, one, &.{ 0xdf, 0x53, 0x38 }, 0x077f);
    try t.expectEqual(@as(u16, 0x01), past.sw & 0x3f); // (round down: -32769)
    // +0 compared with a positive denormal is below it.
    const cmp = try x87Run(.{ .sig = 0, .exp = 0 }, .{ .sig = 1, .exp = 0 }, &.{ 0xd8, 0xd1 }, 0);
    try t.expectEqual(@as(u16, 0x0100), cmp.sw & 0x4500);
}

const ctrl = @import("x64/ctrl.zig");

test "x64 REP string: huge counts yield per chunk and resume" {
    const n_pages = 40;
    const src: u64 = 0x100000;
    const dst: u64 = 0x200000;
    const len: u64 = n_pages * 4096;
    // (code, DF, element size)
    const cases = [_]struct { code: []const u8, df: bool, size: u64 }{
        .{ .code = &.{ 0xf3, 0xa4, 0xcc }, .df = false, .size = 1 }, // rep movsb (bulk)
        .{ .code = &.{ 0xf3, 0x48, 0xa5, 0xcc }, .df = false, .size = 8 }, // rep movsq
        .{ .code = &.{ 0xfd, 0xf3, 0x48, 0xa5, 0xfc, 0xcc }, .df = true, .size = 8 }, // std; rep movsq; cld
        .{ .code = &.{ 0xfd, 0xf3, 0xa4, 0xfc, 0xcc }, .df = true, .size = 1 }, // std; rep movsb; cld
    };
    for (cases) |case| for ([_]bool{ true, false }) |reference| {
        var m = try Machine.init(false);
        defer m.deinit();
        errdefer std.debug.print("code={x} reference={} rip={x} rcx={x} rsi={x} rdi={x}\n", .{ case.code, reference, m.regs.rip, m.regs.gpr[c.RCX], m.regs.gpr[c.RSI], m.regs.gpr[c.RDI] });
        m.code(0x10000, case.code);
        m.mapData(src, n_pages);
        m.mapData(dst, n_pages);
        for (0..n_pages) |p| {
            const page = m.mapPage(src + p * 4096, PTE_R);
            for (page, 0..) |*b, i| b.* = @truncate(i *% 7 +% p *% 13 +% 1);
        }
        // The destination's last page is missing at first: the copy faults
        // there (forward) or at once (backward), progress committed.
        m.unmap(dst + len - 4096);
        const count = len / case.size;
        m.regs.gpr[c.RCX] = count;
        m.regs.gpr[c.RSI] = if (case.df) src + len - case.size else src;
        m.regs.gpr[c.RDI] = if (case.df) dst + len - case.size else dst;
        m.regs.rip = 0x10000;
        // Budget 1 per call (2 for the leading STD): one chunk each.
        if (case.df) try t.expectEqual(@as(u32, kw.KW_EV_BUDGET), m.run(reference, 1));
        const insn_pc = m.regs.rip;
        var calls: u32 = 0;
        var faults: u32 = 0;
        while (true) {
            const before = m.regs.gpr[c.RCX];
            const ev = m.run(reference, 1);
            calls += 1;
            if (ev == kw.KW_EV_FAULT) {
                faults += 1;
                try t.expectEqual(insn_pc, m.regs.rip);
                try t.expectEqual(dst + len - 4096, m.cpu.ev.addr & ~@as(u64, 0xfff));
                // The registers describe exactly the elements done.
                const done = count - m.regs.gpr[c.RCX];
                try t.expectEqual(if (case.df) src + len - case.size - done * case.size else src + done * case.size, m.regs.gpr[c.RSI]);
                _ = m.mapPage(dst + len - 4096, PTE_R | PTE_W);
                m.cpu.flushRange(dst + len - 4096, dst + len);
                continue;
            }
            try t.expectEqual(@as(u32, kw.KW_EV_BUDGET), ev);
            if (m.regs.rip != insn_pc) break;
            const done = before - m.regs.gpr[c.RCX];
            errdefer std.debug.print("done={}\n", .{done});
            try t.expect(done > 0 and done * case.size <= 64 * 1024 and (!case.df or done <= ctrl.rep_chunk));
        }
        try t.expectEqual(@as(u32, 1), faults);
        // (a forward copy is a bulk one: 64 bytes a unit)
        try t.expect(calls >= (if (case.df) count / ctrl.rep_chunk else len / (64 * ctrl.rep_chunk)));
        try t.expectEqual(@as(u64, 0), m.regs.gpr[c.RCX]);
        for (0..n_pages) |p| {
            try t.expectEqualSlices(u8, m.mapPage(src + p * 4096, PTE_R), m.mapPage(dst + p * 4096, PTE_R | PTE_W));
        }
        // The work is charged to the budget, an element (64 bytes of a bulk
        // copy) per instruction, through Priv.rep_charge, which the loops
        // take (it stays there when no loop takes it).
        m.regs.gpr[c.RCX] = count;
        m.regs.gpr[c.RSI] = if (case.df) src + len - case.size else src;
        m.regs.gpr[c.RDI] = if (case.df) dst + len - case.size else dst;
        m.regs.rip = 0x10000;
        const before = m.cpu.icount + m.cpu.priv.x64.rep_charge;
        try t.expectEqual(@as(u32, kw.KW_EV_BREAKPOINT), m.run(reference, 1 << 40));
        const charged = m.cpu.icount + m.cpu.priv.x64.rep_charge - before;
        try t.expect(charged >= (if (case.df) count else len / 64));
    };
}

test "x64 REP string: a pending interrupt is taken between chunks" {
    for ([_]bool{ true, false }) |reference| {
        var m = try Machine.init(false);
        defer m.deinit();
        // rep stosb over 1 MiB, rep lodsb over 64 KiB, int3
        m.code(0x10000, &.{ 0xf3, 0xaa, 0xbe, 0x00, 0x00, 0x10, 0x00, 0xb9, 0x00, 0x00, 0x01, 0x00, 0xf3, 0xac, 0xcc });
        m.mapData(0x100000, 256);
        m.regs.gpr[c.RCX] = 1 << 20;
        m.regs.gpr[c.RDI] = 0x100000;
        m.regs.gpr[c.RAX] = 0x5a;
        m.regs.rip = 0x10000;
        var irq: u32 = 1;
        m.cpu.irq_pending = &irq;
        // (the entry check would stop at once: let the first chunk start)
        try t.expectEqual(@as(u32, kw.KW_EV_BUDGET), blk: {
            irq = 0;
            break :blk m.run(reference, 1);
        });
        irq = 1;
        var stops: u32 = 0;
        while (m.regs.rip == 0x10000) : (stops += 1) {
            irq = 0;
            _ = m.run(reference, 1);
            irq = 1;
            const ev = m.run(reference, 1 << 30);
            if (m.regs.rip == 0x10000) try t.expectEqual(@as(u32, kw.KW_EV_INTERRUPT), ev);
        }
        try t.expect(stops >= 4);
        irq = 0;
        try t.expectEqual(@as(u32, kw.KW_EV_BREAKPOINT), m.run(reference, 1 << 30));
        try t.expectEqual(@as(u64, 0), m.regs.gpr[c.RCX]);
        try t.expectEqual(@as(u64, 0x110000), m.regs.gpr[c.RSI]);
        try t.expectEqual(@as(u64, 0x5a), m.regs.gpr[c.RAX] & 0xff);
        try t.expectEqual(@as(u8, 0x5a), m.mapPage(0x1ff000, PTE_R)[4095]);
    }
}

/// Runs `code` once at 0x10000 (64-bit) with RAX = `rax`, a writable page
/// at 0x20000, a read-only one at 0x30000 and nothing at 0x40000; returns
/// the event.
fn runOnce(code: []const u8, rax: u64, reference: bool, m: *Machine) u32 {
    m.code(0x10000, code);
    _ = m.mapPage(0x20000, PTE_R | PTE_W);
    _ = m.mapPage(0x30000, PTE_R);
    m.regs.rip = 0x10000;
    m.regs.gpr[c.RAX] = rax;
    return m.run(reference, 1);
}

test "x64 SSE: misaligned legacy m128 operands raise #GP before #PF" {
    const Case = struct { code: []const u8, rax: u64, ev: u32 };
    const cases = [_]Case{
        .{ .code = &.{ 0x66, 0x0f, 0xfe, 0x00 }, .rax = 0x20008, .ev = kw.KW_EV_GPF }, // paddd xmm0, [rax]
        .{ .code = &.{ 0x66, 0x0f, 0xfe, 0x00 }, .rax = 0x40008, .ev = kw.KW_EV_GPF }, // (unmapped too)
        .{ .code = &.{ 0x66, 0x0f, 0xfe, 0x00 }, .rax = 0x40000, .ev = kw.KW_EV_FAULT },
        .{ .code = &.{ 0x66, 0x0f, 0xfe, 0x00 }, .rax = 0x20010, .ev = kw.KW_EV_BUDGET },
        .{ .code = &.{ 0x0f, 0x58, 0x00 }, .rax = 0x20004, .ev = kw.KW_EV_GPF }, // addps
        .{ .code = &.{ 0xf3, 0x0f, 0x58, 0x00 }, .rax = 0x20004, .ev = kw.KW_EV_BUDGET }, // addss (m32)
        .{ .code = &.{ 0x0f, 0x10, 0x00 }, .rax = 0x20004, .ev = kw.KW_EV_BUDGET }, // movups
        .{ .code = &.{ 0xf3, 0x0f, 0x6f, 0x00 }, .rax = 0x20004, .ev = kw.KW_EV_BUDGET }, // movdqu
        .{ .code = &.{ 0xf2, 0x0f, 0xf0, 0x00 }, .rax = 0x20004, .ev = kw.KW_EV_BUDGET }, // lddqu
        .{ .code = &.{ 0x0f, 0x5a, 0x00 }, .rax = 0x20004, .ev = kw.KW_EV_BUDGET }, // cvtps2pd (m64)
        .{ .code = &.{ 0x66, 0x0f, 0x38, 0x00, 0x00 }, .rax = 0x20004, .ev = kw.KW_EV_GPF }, // pshufb
        .{ .code = &.{ 0x66, 0x0f, 0x38, 0x20, 0x00 }, .rax = 0x20004, .ev = kw.KW_EV_BUDGET }, // pmovsxbw (m64)
        .{ .code = &.{ 0xc5, 0xf9, 0xfe, 0x00 }, .rax = 0x20004, .ev = kw.KW_EV_BUDGET }, // vpaddd (VEX)
        .{ .code = &.{ 0x66, 0x0f, 0x38, 0x2a, 0x00 }, .rax = 0x20004, .ev = kw.KW_EV_GPF }, // movntdqa
        .{ .code = &.{ 0xc4, 0xe2, 0x79, 0x2a, 0x00 }, .rax = 0x20004, .ev = kw.KW_EV_GPF }, // vmovntdqa
        .{ .code = &.{ 0x0f, 0x38, 0xf6, 0x00 }, .rax = 0x40000, .ev = kw.KW_EV_ILLEGAL }, // ADCX without 66: #UD, not #PF
    };
    for (cases) |case| for ([_]bool{ true, false }) |reference| {
        errdefer std.debug.print("code={x} rax={x} reference={}\n", .{ case.code, case.rax, reference });
        var m = try Machine.init(false);
        defer m.deinit();
        try t.expectEqual(case.ev, runOnce(case.code, case.rax, reference, &m));
    };
}

test "x64 CMPXCHG16B: a locked write of all 16 bytes" {
    // lock cmpxchg16b [rdi]
    const code = [_]u8{ 0xf0, 0x48, 0x0f, 0xc7, 0x0f };
    for ([_]bool{ true, false }) |reference| {
        var m = try Machine.init(false);
        defer m.deinit();
        m.regs.gpr[c.RDI] = 0x30010;
        // A failing compare still needs write access (read-only page).
        try t.expectEqual(@as(u32, kw.KW_EV_FAULT), runOnce(&code, 0, reference, &m));
        try t.expectEqual(@as(u32, kw.KW_ACCESS_WRITE), m.cpu.ev.access);
        const page = m.mapPage(0x20000, PTE_R | PTE_W);
        std.mem.writeInt(u64, page[16..24], 5, .little);
        std.mem.writeInt(u64, page[24..32], 6, .little);
        m.regs.gpr[c.RDI] = 0x20010;
        m.regs.gpr[c.RDX] = 6;
        m.regs.gpr[c.RBX] = 7;
        m.regs.gpr[c.RCX] = 8;
        try t.expectEqual(@as(u32, kw.KW_EV_BUDGET), runOnce(&code, 5, reference, &m));
        try t.expect(m.regs.rflags & c.ZF != 0);
        try t.expectEqual(@as(u64, 7), std.mem.readInt(u64, page[16..24], .little));
        try t.expectEqual(@as(u64, 8), std.mem.readInt(u64, page[24..32], .little));
        try t.expectEqual(@as(u32, kw.KW_EV_BUDGET), runOnce(&code, 5, reference, &m));
        try t.expect(m.regs.rflags & c.ZF == 0);
        try t.expectEqual(@as(u64, 7), m.regs.gpr[c.RAX]);
        try t.expectEqual(@as(u64, 8), m.regs.gpr[c.RDX]);
    }
}

// Random instructions through the reference loop and the decoded tier with
// Zig's safety checks on (the kernel's ReleaseFast build has none, so any
// panic here is undefined behaviour a guest can reach there). The options
// x64_fuzz (iterations, default 20000) and x64_fuzz_seed come from
// kwemu_options when the build defines them.
const options = @import("kwemu_options");

const fuzz = struct {
    var bytes: [16]u8 = @splat(0);
    var iter: u64 = 0;
    var seed: u64 = 0;
    var compat: bool = false;
    var tier: bool = false;

    const code_va: u64 = 0x40_0000;
    const data_va: u64 = 0x1000_0000;
    const data_pages: u64 = 32;
    const ro_va: u64 = 0x2000_0000;
    const prefixes = [_]u8{ 0x26, 0x2e, 0x36, 0x3e, 0x64, 0x65, 0x66, 0x67, 0xf0, 0xf2, 0xf3 };

    fn ptrish(rnd: std.Random) u64 {
        return switch (rnd.uintLessThan(u8, 10)) {
            0...4 => data_va + rnd.uintLessThan(u64, data_pages * 4096),
            5 => rnd.int(u64),
            6 => rnd.uintLessThan(u64, 64),
            7 => 0 -% rnd.uintLessThan(u64, 64),
            8 => @as(u64, 1) << rnd.int(u6),
            else => rnd.int(u32),
        };
    }

    fn randomRegs(rnd: std.Random, is_compat: bool) c.Regs {
        var r: c.Regs = .{};
        if (is_compat) {
            r.is_compat = 1;
            r.cs = 0x23;
            r.ss = 0x2b;
            r.ds = 0x2b;
            r.es = 0x2b;
            r.seg_attr = .{ 0x00cf_f300, 0x00cf_fb00, 0x00cf_f300, 0x00cf_f300, 0x00cf_f300, 0x00cf_f300 };
            if (rnd.boolean()) {
                r.seg_base[rnd.uintLessThan(usize, 4)] = rnd.int(u32);
                r.seg_limit[rnd.uintLessThan(usize, 6)] = rnd.int(u32);
                r.seg_attr[rnd.uintLessThan(usize, 6)] = rnd.int(u32);
            }
        }
        for (&r.gpr) |*g| g.* = ptrish(rnd);
        if (is_compat) for (&r.gpr) |*g| {
            if (rnd.boolean()) g.* &= 0xffff_ffff;
        };
        r.gpr[c.RSP] = data_va + 16 * 4096 + rnd.uintLessThan(u64, 64) * 8;
        if (rnd.uintLessThan(u8, 8) == 0) r.gpr[c.RSP] = ptrish(rnd);
        r.rflags = 0x202 | (rnd.int(u64) & (if (rnd.uintLessThan(u8, 4) == 0) @as(u64, 0x4_4ed5) else 0x8d5));
        r.mxcsr = if (rnd.boolean()) 0x1f80 else rnd.int(u16);
        if (rnd.boolean()) {
            r.fpu_cw = rnd.int(u16);
            r.fpu_sw = rnd.int(u16);
            r.fpu_tw = rnd.int(u16);
            for (&r.st) |*st| {
                st.sig = rnd.int(u64);
                st.exp = rnd.int(u16);
                switch (rnd.uintLessThan(u8, 12)) {
                    0 => st.sig = 0,
                    1 => st.sig = 0x8000_0000_0000_0000,
                    2 => st.sig = 0xc000_0000_0000_0000,
                    3 => st.exp = 0,
                    4 => st.exp = 0x7fff | (st.exp & 0x8000),
                    5 => st.sig >>= rnd.int(u6),
                    6 => st.exp = 0x3fff + rnd.uintLessThan(u16, 80),
                    7 => st.sig |= 0x8000_0000_0000_0000,
                    else => {},
                }
            }
        }
        for (&r.ymm) |*y| for (y) |*w| {
            w.* = switch (rnd.uintLessThan(u8, 14)) {
                0 => 0x7ff8_0000_0000_0000,
                1 => 0x7ff0_0000_0000_0001,
                2 => 0x7f80_0001_7fc0_0000,
                3 => 0x8000_0000_8000_0000,
                4 => 0x0000_0001_0000_0001,
                5 => 0x7ff0_0000_0000_0000,
                6 => 0x4f00_0000_cf00_0000,
                7 => 0x43e0_0000_0000_0000,
                8 => 0xffff_ffff_ffff_ffff,
                9 => 0,
                10, 11 => rnd.int(u64),
                else => ptrish(rnd),
            };
        };
        r.fs_base = ptrish(rnd);
        r.gs_base = ptrish(rnd);
        r.xcr0 = switch (rnd.uintLessThan(u8, 8)) {
            0 => 3,
            1 => 1,
            else => 7,
        };
        for (0..3) |i| {
            r.tls_flags[i] = rnd.int(u32);
            r.tls_base[i] = rnd.int(u32);
            r.tls_limit[i] = rnd.int(u32);
        }
        return r;
    }

    fn instruction(rnd: std.Random, is_compat: bool) [16]u8 {
        var buf: [16]u8 = undefined;
        rnd.bytes(&buf);
        var n: usize = 0;
        for (0..rnd.uintLessThan(usize, 4)) |_| {
            buf[n] = prefixes[rnd.uintLessThan(usize, prefixes.len)];
            n += 1;
        }
        if (!is_compat and rnd.boolean()) {
            buf[n] = 0x40 | @as(u8, rnd.int(u4));
            n += 1;
        }
        switch (rnd.uintLessThan(u8, 20)) {
            0...5 => {},
            6...10 => {
                buf[n] = 0x0f;
                n += 1;
            },
            11...12 => {
                buf[n..][0..2].* = .{ 0x0f, 0x38 };
                n += 2;
            },
            13...14 => {
                buf[n..][0..2].* = .{ 0x0f, 0x3a };
                n += 2;
            },
            15...16 => {
                buf[n] = 0xc5;
                if (is_compat) buf[n + 1] |= 0xc0;
                n += 2;
            },
            17...18 => {
                buf[n] = 0xc4;
                buf[n + 1] = (buf[n + 1] & 0xe0) | (1 + rnd.uintLessThan(u8, 3));
                if (is_compat) buf[n + 1] |= 0xc0;
                n += 3;
            },
            else => {
                buf[n] = 0xd8 + rnd.uintLessThan(u8, 8);
                n += 1;
            },
        }
        // Bias ModRM toward register forms now and then.
        if (n + 1 < 16 and rnd.uintLessThan(u8, 3) == 0) buf[n + 1] = (buf[n + 1] & 0x3f) | 0xc0;
        return buf;
    }

    fn run(first_seed: u64, iters: u64) !void {
        var m = try Machine.init(false);
        defer m.deinit();
        const code = m.mapPage(code_va, PTE_R | PTE_W | PTE_X);
        _ = m.mapPage(code_va - 4096, PTE_R | PTE_W | PTE_X);
        var data: [data_pages][]u8 = undefined;
        for (0..data_pages) |i| data[i] = m.mapPage(data_va + i * 4096, PTE_R | PTE_W);
        _ = m.mapPage(ro_va, PTE_R);
        _ = m.mapPage(0x7fff_ffff_f000, PTE_R | PTE_W | PTE_X);
        _ = m.mapPage(0, PTE_R | PTE_W);
        var prng = std.Random.DefaultPrng.init(first_seed);
        const rnd = prng.random();
        seed = first_seed;
        var it: u64 = 0;
        while (it < iters) : (it += 1) {
            iter = it;
            compat = rnd.uintLessThan(u8, 4) == 0;
            var r = randomRegs(rnd, compat);
            bytes = instruction(rnd, compat);
            const off: u64 = if (rnd.uintLessThan(u8, 8) == 0) 4096 - 1 - rnd.uintLessThan(u64, 15) else 0x100;
            const n: usize = @intCast(@min(16, 4096 - off));
            @memcpy(code[@intCast(off)..][0..n], bytes[0..n]);
            rnd.bytes(data[rnd.uintLessThan(usize, data_pages)][0..256]);
            r.rip = code_va + off;
            m.cpu.flushRange(code_va, code_va + 4096);
            tier = rnd.boolean();
            m.regs = r;
            m.cpu.irq_pending = null;
            _ = m.run(!tier, 1 + rnd.uintLessThan(u64, 3));
        }
    }
};

test "x64 fuzz: random instructions under safety checks" {
    const iters: u64 = if (@hasDecl(options, "x64_fuzz") and options.x64_fuzz != 0) options.x64_fuzz else 20_000;
    const seed: u64 = if (@hasDecl(options, "x64_fuzz_seed")) options.x64_fuzz_seed else 1;
    errdefer std.debug.print("x64 fuzz: seed={d} iteration={d} compat={} tier={} bytes={x}\n", .{ fuzz.seed, fuzz.iter, fuzz.compat, fuzz.tier, fuzz.bytes });
    try fuzz.run(seed, iters);
}
