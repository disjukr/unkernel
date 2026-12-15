// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Pooya Parsa
//
// MMX ops (ops.MmxKind) in compiled code, on 64-bit integers: no host SIMD
// needed. The MMX registers are the x87 significands, which compiled code
// never keeps in locals: each op reads and writes the CPU state in memory,
// so MMX, x87 and generic ops interleave in any order. As the reference
// (sse_avx.zig execMmx, x87.setMm): a written register's exponent becomes
// 0xFFFF, and every op but EMMS makes all tags valid and TOS 0; EMMS
// empties the tags. A memory operand's checks come first: a failed one
// hands back before anything changes.
const std = @import("std");
const ops = @import("../ops.zig");
const state = @import("../state.zig");
const jc = @import("../../emu/jitcore.zig");
const jit = @import("emit.zig");
const cm = @import("common.zig");
const Op = ops.Op;
const MmxKind = ops.MmxKind;
const Use = jit.Use;
const Emit = jit.Emit;
const At = jit.At;
const W = jc.W;

const st_off: u64 = @offsetOf(state.Regs, "st");
const sw_off: u64 = @offsetOf(state.Regs, "fpu_sw");
const tw_off: u64 = @offsetOf(state.Regs, "fpu_tw");

comptime {
    std.debug.assert(@sizeOf(state.StReg) == 16 and @offsetOf(state.StReg, "sig") == 0 and @offsetOf(state.StReg, "exp") == 8);
}

inline fn sigOff(n: u8) u64 {
    return st_off + @as(u64, n & 7) * 16;
}

const lo32: u64 = 0xffff_ffff;
const hi32: u64 = 0xffff_ffff_0000_0000;

const l_a = cm.l_t;
const l_b = cm.l_t + 1;

fn isGpr(k: MmxKind) bool {
    return k == .movd_in or k == .movq_in or k == .movd_out or k == .movq_out;
}

pub fn usage(o: Op) Use {
    const k = ops.mmxKind(o);
    // A memory operand may hand back, which needs the flags.
    if (ops.mmxIsMem(o)) return jit.mem.memAddrUse(o).with(.{ .flags_read = true });
    return switch (k) {
        .movd_in, .movq_in => .{ .read = cm.xbit(o.e) },
        .movd_out, .movq_out => .{ .write = cm.xbit(o.e) },
        else => .{},
    };
}

fn base(e: *Emit) void {
    e.get(jc.l_x);
    e.addr();
}

fn loadMm(e: *Emit, n: u8) void {
    base(e);
    e.mem(W.i64_load, 3, sigOff(n));
}

/// MMX register n = local `l` (sig, and exponent 0xFFFF).
fn writeMm(e: *Emit, n: u8, l: u32) void {
    base(e);
    e.get(l);
    e.mem(W.i64_store, 3, sigOff(n));
    base(e);
    e.k64(0xffff);
    e.mem(W.i64_store16, 1, sigOff(n) + 8);
}

/// Tags all valid, TOS 0.
fn enterMmx(e: *Emit) void {
    base(e);
    e.k64(0);
    e.mem(W.i64_store16, 1, tw_off);
    base(e);
    base(e);
    e.mem(W.i64_load16_u, 1, sw_off);
    e.k64(0xffff & ~@as(u64, 0x3800));
    e.op(W.i64_and);
    e.mem(W.i64_store16, 1, sw_off);
}

/// The 64-bit source operand (r/m) into `l`.
fn source(e: *Emit, o: Op, at: At, l: u32) void {
    if (ops.mmxIsMem(o)) {
        jit.mem.loadScalar(e, o, at, ops.mmxMemBytes(o));
    } else {
        loadMm(e, o.e);
    }
    e.set(l);
}

fn laneMask32(left: bool, n: u8) u64 {
    const m: u64 = if (left) (lo32 << @intCast(n)) & lo32 else lo32 >> @intCast(n);
    return m * 0x1_0000_0001;
}

fn laneMask16(left: bool, n: u8) u64 {
    const m: u64 = if (left) (@as(u64, 0xffff) << @intCast(n)) & 0xffff else @as(u64, 0xffff) >> @intCast(n);
    return m * 0x0001_0001_0001_0001;
}

/// The top bit of each lane of `bytes` bytes.
fn topBits(bytes: u8) u64 {
    return if (bytes == 1) 0x8080_8080_8080_8080 else 0x8000_8000_8000_8000;
}

pub fn emit(e: *Emit, o: Op, at: At) void {
    const k = ops.mmxKind(o);
    const mem = ops.mmxIsMem(o);
    switch (k) {
        .emms => {
            base(e);
            e.k64(0xffff);
            e.mem(W.i64_store16, 1, tw_off);
            return;
        },
        .movd_in, .movq_in => {
            if (mem) {
                jit.mem.loadScalar(e, o, at, ops.mmxMemBytes(o));
            } else {
                e.get(cm.localGpr(o.e));
                if (k == .movd_in) {
                    e.k64(lo32);
                    e.op(W.i64_and);
                }
            }
            e.set(l_a);
            writeMm(e, o.d, l_a);
        },
        .movd_out, .movq_out => {
            const wide = k == .movq_out;
            if (mem) {
                const off = jit.mem.storeOperand(e, o, at, if (wide) 8 else 4);
                loadMm(e, o.d);
                e.mem(if (wide) W.i64_store else W.i64_store32, 0, off);
            } else {
                loadMm(e, o.d);
                if (!wide) {
                    e.k64(lo32);
                    e.op(W.i64_and);
                }
                e.set(cm.localGpr(o.e));
            }
        },
        .mov_load => {
            source(e, o, at, l_a);
            writeMm(e, o.d, l_a);
        },
        .mov_store => {
            if (mem) {
                const off = jit.mem.storeOperand(e, o, at, 8);
                loadMm(e, o.d);
                e.mem(W.i64_store, 0, off);
            } else {
                loadMm(e, o.d);
                e.set(l_a);
                writeMm(e, o.e, l_a);
            }
        },
        .psllq_i, .psrlq_i, .pslld_i, .psrld_i, .psllw_i, .psrlw_i => {
            const n = o.aux;
            const left = k == .psllq_i or k == .pslld_i or k == .psllw_i;
            const bits: u8 = switch (k) {
                .psllq_i, .psrlq_i => 64,
                .pslld_i, .psrld_i => 32,
                else => 16,
            };
            if (n >= bits) {
                e.k64(0);
            } else {
                loadMm(e, o.e);
                if (n != 0) {
                    e.k64(n);
                    e.op(if (left) W.i64_shl else W.i64_shr_u);
                    if (bits != 64) {
                        e.k64(if (bits == 32) laneMask32(left, n) else laneMask16(left, n));
                        e.op(W.i64_and);
                    }
                }
            }
            e.set(l_a);
            writeMm(e, o.e, l_a);
        },
        else => {
            source(e, o, at, l_b);
            loadMm(e, o.d);
            e.set(l_a);
            switch (k) {
                .paddq, .psubq => {
                    e.get(l_a);
                    e.get(l_b);
                    e.op(if (k == .paddq) W.i64_add else W.i64_sub);
                },
                .pmuludq => {
                    e.get(l_a);
                    e.k64(lo32);
                    e.op(W.i64_and);
                    e.get(l_b);
                    e.k64(lo32);
                    e.op(W.i64_and);
                    e.op(W.i64_mul);
                },
                .pand, .por, .pxor => {
                    e.get(l_a);
                    e.get(l_b);
                    e.op(switch (k) {
                        .pand => W.i64_and,
                        .por => W.i64_or,
                        else => W.i64_xor,
                    });
                },
                .pandn => {
                    e.get(l_a);
                    e.k64(~@as(u64, 0));
                    e.op(W.i64_xor);
                    e.get(l_b);
                    e.op(W.i64_and);
                },
                .psllq, .psrlq => {
                    // A count of 64 or more clears the register.
                    e.get(l_a);
                    e.get(l_b);
                    e.op(if (k == .psllq) W.i64_shl else W.i64_shr_u);
                    e.k64(0);
                    e.get(l_b);
                    e.k64(64);
                    e.op(W.i64_lt_u);
                    e.op(W.select);
                },
                .paddd, .psubd => {
                    // The high lanes' sum alone, the low lane's from the
                    // full sum (its carry or borrow dropped).
                    const wop: u8 = if (k == .paddd) W.i64_add else W.i64_sub;
                    e.get(l_a);
                    e.k64(hi32);
                    e.op(W.i64_and);
                    e.get(l_b);
                    e.k64(hi32);
                    e.op(W.i64_and);
                    e.op(wop);
                    e.get(l_a);
                    e.get(l_b);
                    e.op(wop);
                    e.k64(lo32);
                    e.op(W.i64_and);
                    e.op(W.i64_or);
                },
                .paddb, .paddw => {
                    // SWAR: the low bits' sums, then each lane's top bit.
                    const h = topBits(if (k == .paddb) 1 else 2);
                    e.get(l_a);
                    e.k64(~h);
                    e.op(W.i64_and);
                    e.get(l_b);
                    e.k64(~h);
                    e.op(W.i64_and);
                    e.op(W.i64_add);
                    e.get(l_a);
                    e.get(l_b);
                    e.op(W.i64_xor);
                    e.k64(h);
                    e.op(W.i64_and);
                    e.op(W.i64_xor);
                },
                .psubb, .psubw => {
                    // SWAR: ((a | H) - (b & ~H)) ^ ((a ^ ~b) & H).
                    const h = topBits(if (k == .psubb) 1 else 2);
                    e.get(l_a);
                    e.k64(h);
                    e.op(W.i64_or);
                    e.get(l_b);
                    e.k64(~h);
                    e.op(W.i64_and);
                    e.op(W.i64_sub);
                    e.get(l_a);
                    e.get(l_b);
                    e.op(W.i64_xor);
                    e.k64(h);
                    e.op(W.i64_xor);
                    e.k64(h);
                    e.op(W.i64_and);
                    e.op(W.i64_xor);
                },
                .punpckldq => {
                    e.get(l_a);
                    e.k64(lo32);
                    e.op(W.i64_and);
                    e.get(l_b);
                    e.k64(32);
                    e.op(W.i64_shl);
                    e.op(W.i64_or);
                },
                .punpckhdq => {
                    e.get(l_a);
                    e.k64(32);
                    e.op(W.i64_shr_u);
                    e.get(l_b);
                    e.k64(hi32);
                    e.op(W.i64_and);
                    e.op(W.i64_or);
                },
                else => unreachable,
            }
            e.set(l_a);
            writeMm(e, o.d, l_a);
        },
    }
    enterMmx(e);
}
