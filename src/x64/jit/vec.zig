// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Jeremy Su
// Copyright (C) 2026 Gabriel Pérez
const std = @import("std");
const ops = @import("../ops.zig");
const state = @import("../state.zig");
const kwemu = @import("../../emu/kwemu.zig");
const jc = @import("../../emu/jitcore.zig");
const jit = @import("emit.zig");
const cm = @import("common.zig");
const Op = ops.Op;
const H = ops.H;
const VecKind = ops.VecKind;
const Use = jit.Use;
const Emit = jit.Emit;
const At = jit.At;
const Cpu = kwemu.Cpu;
const W = jc.W;

pub const kinds = [_]H{.vec_op};

pub const Ext = struct {
    mxcsr_cached: bool = false,
};

const aes_off: u64 = jc.priv_off + @offsetOf(@FieldType(Cpu, "priv"), "jit") + @offsetOf(jc.State, "aes");
const tab_te: u64 = @offsetOf(jc.AesTab, "te");
const tab_td: u64 = @offsetOf(jc.AesTab, "td");
const tab_im: u64 = @offsetOf(jc.AesTab, "im");
const tab_s: u64 = @offsetOf(jc.AesTab, "s");
const tab_is: u64 = @offsetOf(jc.AesTab, "is");

const shift_rows = rowShift(1);
const inv_shift_rows = rowShift(3);
const identity = rowShift(0);

fn rowShift(comptime dir: u32) [16]u8 {
    var m: [16]u8 = undefined;
    for (0..16) |i| m[i] = @intCast(i % 4 + 4 * ((i / 4 + dir * (i % 4)) % 4));
    return m;
}

pub fn supported(o: Op) bool {
    return o.h == .vec_op;
}

pub fn usage(o: Op) Use {
    const vk: VecKind = @enumFromInt(o.sz & 0x3f);
    const s1: u8 = o.e >> 4;
    const s2: u8 = o.e & 0xf;
    return switch (vk) {
        .vzero => .{ .vwrite = 0xffff },
        .pmovmskb => .{ .write = cm.xbit(o.d), .vread = cm.vbit(s2) },
        .mov_g2x => .{ .read = cm.xbit(s2), .vwrite = cm.vbit(o.d) },
        .mov_x2g => .{ .write = cm.xbit(o.d), .vread = cm.vbit(s2) },
        .vmov, .movq, .pshufd, .pshufw, .psllw_i, .psrlw_i, .psraw_i, .pslld_i, .psrld_i, .psrad_i, .psllq_i, .psrlq_i, .vpbroadcastb, .vpbroadcastw, .vpbroadcastd, .vpbroadcastq, .aesimc => .{
            .vread = cm.vbit(s2),
            .vwrite = cm.vbit(o.d),
        },
        .sha256rnds2 => .{
            .vread = cm.vbit(s1) | cm.vbit(s2) | cm.vbit(0),
            .vwrite = cm.vbit(o.d),
        },
        else => .{
            .vread = cm.vbit(s1) | cm.vbit(s2),
            .vwrite = cm.vbit(o.d),
        },
    };
}

pub fn beginMember(e: *Emit, o: []const Op) void {
    _ = o;
    e.x.vec.mxcsr_cached = false;
}

pub fn sync(e: *Emit) void {
    _ = e;
}

fn storeDst(e: *Emit, dst: u8, is_vex: bool, is_256: bool) void {
    _ = is_256;
    if (is_vex) {
        cm.k128(e, 0, 0);
        e.set(cm.vhiLoc(dst));
    }
}

fn emitWidenMul(e: *Emit, dst: u32, a: u32, b: u32, add_pairs: bool) void {
    // PMULUDQ selects dwords 0 and 2 in each 128-bit lane. Move those
    // to the low half before unsigned widening multiplication. PMADDWD
    // directly matches the wrapping signed-word dot product.
    const even = [16]u8{ 0, 1, 2, 3, 8, 9, 10, 11, 4, 5, 6, 7, 12, 13, 14, 15 };
    e.get(a);
    if (!add_pairs) {
        e.get(a);
        e.vop(cm.S.i8x16_shuffle);
        e.ops(&even);
    }
    e.get(b);
    if (!add_pairs) {
        e.get(b);
        e.vop(cm.S.i8x16_shuffle);
        e.ops(&even);
    }
    e.vop(if (add_pairs) cm.S.i32x4_dot_i16x8_s else cm.S.i64x2_extmul_low_i32x4_u);
    e.set(dst);
}

fn emitSimpleBin(e: *Emit, dst: u8, s1: u8, s2: u8, is_vex: bool, is_256: bool, wop: u32, comptime swap: bool) void {
    if (swap) {
        e.get(cm.vloLoc(s2));
        e.get(cm.vloLoc(s1));
    } else {
        e.get(cm.vloLoc(s1));
        e.get(cm.vloLoc(s2));
    }
    e.vop(wop);
    e.set(cm.vloLoc(dst));
    if (is_256) {
        if (swap) {
            e.get(cm.vhiLoc(s2));
            e.get(cm.vhiLoc(s1));
        } else {
            e.get(cm.vhiLoc(s1));
            e.get(cm.vhiLoc(s2));
        }
        e.vop(wop);
        e.set(cm.vhiLoc(dst));
    } else if (is_vex) {
        cm.k128(e, 0, 0);
        e.set(cm.vhiLoc(dst));
    }
}

fn emitByteShuffle(e: *Emit, dst: u8, first: u8, second: ?u8, is_vex: bool, is_256: bool, perm: *const [16]u8) void {
    for (0..(if (is_256) @as(usize, 2) else 1)) |lane| {
        e.get(if (lane == 0) cm.vloLoc(first) else cm.vhiLoc(first));
        if (second) |reg| e.get(if (lane == 0) cm.vloLoc(reg) else cm.vhiLoc(reg)) else cm.k128(e, 0, 0);
        e.vop(cm.S.i8x16_shuffle);
        e.ops(perm);
        e.set(if (lane == 0) cm.vloLoc(dst) else cm.vhiLoc(dst));
    }
    if (!is_256) storeDst(e, dst, is_vex, false);
}

fn tabAddr(e: *Emit, q_loc: u32, b: u8, shift: u5) void {
    e.get(q_loc);
    e.vlane(cm.S.i8x16_extract_lane_u, b);
    if (shift != 0) {
        e.k32(shift);
        e.op(W.i32_shl);
    }
    if (e.mem32) {
        e.get(jc.l_cpu);
        e.op(W.i32_wrap);
        e.op(0x6a);
    } else {
        e.op(W.i64_ext_u);
        e.get(jc.l_cpu);
        e.op(W.i64_add);
    }
}

fn aesSubShift(e: *Emit, q_in: u32, tab: u64, perm: [16]u8) void {
    cm.k128(e, 0, 0);
    for (0..16) |i| {
        tabAddr(e, q_in, perm[i], 0);
        e.mem(0x2d, 0, aes_off + tab);
        e.vlane(cm.S.i8x16_replace_lane, @intCast(i));
    }
}

fn aesColumns(e: *Emit, q_in: u32, tab: u64, perm: [16]u8) void {
    for (0..4) |col| {
        for (0..4) |r| {
            tabAddr(e, q_in, perm[4 * col + r], 2);
            e.mem(W.i32_load, 2, aes_off + tab);
            if (r > 0) {
                e.k32(@intCast(8 * r));
                e.op(W.i32_rotl);
                e.op(W.i32_xor);
            }
        }
        e.set(cm.l_w + @as(u32, @intCast(col)));
    }
    cm.k128(e, 0, 0);
    for (0..4) |col| {
        e.get(cm.l_w + @as(u32, @intCast(col)));
        e.vlane(cm.S.i32x4_replace_lane, @intCast(col));
    }
}

fn shaStepRot(e: *Emit, reg_w: u32, r1: i32, r2: i32, r3: i32, is_shift: bool) void {
    e.get(reg_w);
    e.k32(r1);
    e.op(W.i32_rotr);
    e.get(reg_w);
    e.k32(r2);
    e.op(W.i32_rotr);
    e.op(W.i32_xor);
    e.get(reg_w);
    e.k32(r3);
    e.op(if (is_shift) W.i32_shr_u else W.i32_rotr);
    e.op(W.i32_xor);
}

fn sha256Rnds2Clean(e: *Emit, dst: u8, s1: u8, s2: u8) void {
    const wa = cm.l_w + 0;
    const wb = cm.l_w + 1;
    const wc = cm.l_w + 2;
    const wd = cm.l_w + 3;
    const we = cm.l_w + 4;
    const wf = cm.l_w + 5;
    const wg = cm.l_w + 6;
    const wh = cm.l_w + 7;

    e.get(cm.vloLoc(s2));
    e.tee(cm.l_q);
    e.vlane(cm.S.i32x4_extract_lane, 3);
    e.set(wa);
    e.get(cm.l_q);
    e.vlane(cm.S.i32x4_extract_lane, 2);
    e.set(wb);
    e.get(cm.l_q);
    e.vlane(cm.S.i32x4_extract_lane, 1);
    e.set(we);
    e.get(cm.l_q);
    e.vlane(cm.S.i32x4_extract_lane, 0);
    e.set(wf);

    e.get(cm.vloLoc(s1));
    e.tee(cm.l_q + 1);
    e.vlane(cm.S.i32x4_extract_lane, 3);
    e.set(wc);
    e.get(cm.l_q + 1);
    e.vlane(cm.S.i32x4_extract_lane, 2);
    e.set(wd);
    e.get(cm.l_q + 1);
    e.vlane(cm.S.i32x4_extract_lane, 1);
    e.set(wg);
    e.get(cm.l_q + 1);
    e.vlane(cm.S.i32x4_extract_lane, 0);
    e.set(wh);

    e.get(cm.vloLoc(0));
    e.set(cm.l_q + 2);

    const lt_t1 = cm.l_t;
    const lt_t2 = cm.l_t + 1;
    for (0..2) |rnd| {
        e.get(wh);
        shaStepRot(e, we, 6, 11, 25, false);
        e.op(0x6a);
        e.get(we);
        e.get(wf);
        e.op(W.i32_and);
        e.get(we);
        e.k32(-1);
        e.op(W.i32_xor);
        e.get(wg);
        e.op(W.i32_and);
        e.op(W.i32_xor);
        e.op(0x6a);
        e.get(cm.l_q + 2);
        e.vlane(cm.S.i32x4_extract_lane, @intCast(rnd));
        e.op(0x6a);
        e.op(W.i64_ext_u);
        e.set(lt_t1);

        shaStepRot(e, wa, 2, 13, 22, false);
        e.get(wa);
        e.get(wb);
        e.op(W.i32_and);
        e.get(wa);
        e.get(wc);
        e.op(W.i32_and);
        e.op(W.i32_xor);
        e.get(wb);
        e.get(wc);
        e.op(W.i32_and);
        e.op(W.i32_xor);
        e.op(0x6a);
        e.op(W.i64_ext_u);
        e.set(lt_t2);

        e.get(wg);
        e.set(wh);
        e.get(wf);
        e.set(wg);
        e.get(we);
        e.set(wf);
        e.get(wd);
        e.get(lt_t1);
        e.op(W.i32_wrap);
        e.op(0x6a);
        e.set(we);
        e.get(wc);
        e.set(wd);
        e.get(wb);
        e.set(wc);
        e.get(wa);
        e.set(wb);
        e.get(lt_t1);
        e.op(W.i32_wrap);
        e.get(lt_t2);
        e.op(W.i32_wrap);
        e.op(0x6a);
        e.set(wa);
    }

    cm.k128(e, 0, 0);
    e.get(wf);
    e.vlane(cm.S.i32x4_replace_lane, 0);
    e.get(we);
    e.vlane(cm.S.i32x4_replace_lane, 1);
    e.get(wb);
    e.vlane(cm.S.i32x4_replace_lane, 2);
    e.get(wa);
    e.vlane(cm.S.i32x4_replace_lane, 3);
    e.set(cm.vloLoc(dst));
}

fn emitSha256Msg1(e: *Emit, dst: u8, s1: u8, s2: u8) void {
    e.get(cm.vloLoc(s1));
    e.tee(cm.l_q);
    e.get(cm.vloLoc(s2));
    e.vop(cm.S.i8x16_shuffle);
    e.ops(&.{ 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19 });
    e.tee(cm.l_q + 1);

    e.k32(7);
    e.vop(cm.S.i32x4_shr_u);
    e.get(cm.l_q + 1);
    e.k32(25);
    e.vop(cm.S.i32x4_shl);
    e.vop(cm.S.v128_or);

    e.get(cm.l_q + 1);
    e.k32(18);
    e.vop(cm.S.i32x4_shr_u);
    e.get(cm.l_q + 1);
    e.k32(14);
    e.vop(cm.S.i32x4_shl);
    e.vop(cm.S.v128_or);
    e.vop(cm.S.v128_xor);

    e.get(cm.l_q + 1);
    e.k32(3);
    e.vop(cm.S.i32x4_shr_u);
    e.vop(cm.S.v128_xor);

    e.get(cm.l_q);
    e.vop(cm.S.i32x4_add);
    e.set(cm.vloLoc(dst));
}

fn emitSha256Msg2(e: *Emit, dst: u8, s1: u8, s2: u8) void {
    const w0 = cm.l_w;
    const w1 = cm.l_w + 1;
    const w2 = cm.l_w + 2;
    const w3 = cm.l_w + 3;
    const s2_w = cm.l_w + 4;
    const s3_w = cm.l_w + 5;

    e.get(cm.vloLoc(s1));
    e.tee(cm.l_q);
    e.vlane(cm.S.i32x4_extract_lane, 0);
    e.set(w0);
    e.get(cm.l_q);
    e.vlane(cm.S.i32x4_extract_lane, 1);
    e.set(w1);
    e.get(cm.l_q);
    e.vlane(cm.S.i32x4_extract_lane, 2);
    e.set(w2);
    e.get(cm.l_q);
    e.vlane(cm.S.i32x4_extract_lane, 3);
    e.set(w3);

    e.get(cm.vloLoc(s2));
    e.tee(cm.l_q + 1);
    e.vlane(cm.S.i32x4_extract_lane, 2);
    e.set(s2_w);
    e.get(cm.l_q + 1);
    e.vlane(cm.S.i32x4_extract_lane, 3);
    e.set(s3_w);

    e.get(w0);
    shaStepRot(e, s2_w, 17, 19, 10, true);
    e.op(0x6a);
    e.set(w0);

    e.get(w1);
    shaStepRot(e, s3_w, 17, 19, 10, true);
    e.op(0x6a);
    e.set(w1);

    e.get(w2);
    shaStepRot(e, w0, 17, 19, 10, true);
    e.op(0x6a);
    e.set(w2);

    e.get(w3);
    shaStepRot(e, w1, 17, 19, 10, true);
    e.op(0x6a);
    e.set(w3);

    cm.k128(e, 0, 0);
    e.get(w0);
    e.vlane(cm.S.i32x4_replace_lane, 0);
    e.get(w1);
    e.vlane(cm.S.i32x4_replace_lane, 1);
    e.get(w2);
    e.vlane(cm.S.i32x4_replace_lane, 2);
    e.get(w3);
    e.vlane(cm.S.i32x4_replace_lane, 3);
    e.set(cm.vloLoc(dst));
}

const mxcsr_off: u64 = @offsetOf(state.Regs, "mxcsr");
const op_i32_sub: u8 = 0x6b;
const op_i32_lt_u: u8 = 0x49;
const op_i32_ge_u: u8 = 0x4f;
const op_i64_lt_u: u8 = 0x54;
const op_i64_ge_u: u8 = 0x5a;
const op_i64_eqz: u8 = 0x50;

/// addss/subss/mulss/divss and the sd forms, lane 0 (fp_s). wasm computes the IEEE result in round-to-nearest; it
/// is the x86 result with default MXCSR controls, no denormal input (DE),
/// and a safe normal result or exact zero. When PE is clear we also prove
/// exactness before committing; otherwise the interpreter supplies flags.
fn emitFpScalar(e: *Emit, o: Op, at: At, dst: u8, s1: u8, s2: u8, is_vex: bool) void {
    const is_f64 = (o.aux & 4) != 0;
    if ((o.aux & 8) != 0) {
        // movss / movsd between registers: lane 0 of s2 into s1
        e.get(cm.vloLoc(s1));
        e.get(cm.vloLoc(s2));
        if (is_f64) {
            e.vlane(cm.S.i64x2_extract_lane, 0);
            e.vlane(cm.S.i64x2_replace_lane, 0);
        } else {
            e.vlane(cm.S.i32x4_extract_lane, 0);
            e.vlane(cm.S.i32x4_replace_lane, 0);
        }
        e.set(cm.vloLoc(dst));
        storeDst(e, dst, is_vex, false);
        return;
    }
    const k: u2 = @truncate(o.aux & 3);
    e.get(cm.vloLoc(s2));
    if (is_f64) {
        e.vlane(cm.S.i64x2_extract_lane, 0);
        e.set(fp_lb64);
    } else {
        e.vlane(cm.S.i32x4_extract_lane, 0);
        e.set(fp_lb32);
    }
    fpArith(e, at, k, is_f64, dst, s1, is_vex);
}

/// The second operand's bits, for fpArith: an i64 temporary for sd, an i32 one for ss.
pub const fp_lb64: u32 = cm.l_t + 1;
pub const fp_lb32: u32 = cm.l_w + 1;

/// dst = s1 with lane 0 replaced by (lane 0 of s1) op (fp_lb64 or fp_lb32), or a hand-back (see emitFpScalar).
pub fn fpArith(e: *Emit, at: At, k: u2, is_f64: bool, dst: u8, s1: u8, is_vex: bool) void {
    const zero_ok_always = k <= 1; // a sum that is zero is exact
    if (is_f64) {
        const la = cm.l_t;
        const lb = fp_lb64;
        const lr = cm.l_t + 2;
        e.get(cm.vloLoc(s1));
        e.vlane(cm.S.i64x2_extract_lane, 0);
        e.set(la);
        e.get(la);
        e.op(W.f64_reinterpret);
        e.get(lb);
        e.op(W.f64_reinterpret);
        e.op(@as(u8, 0xa0) + @as(u8, k));
        e.op(W.i64_reinterpret);
        e.set(lr);
        mxcsrFast(e);
        for ([_]u32{ la, lb }) |l| {
            // not denormal: (x << 1) - 1 >= 2^53 - 1 (unsigned)
            e.get(l);
            e.k64(1);
            e.op(W.i64_shl);
            e.k64(1);
            e.op(W.i64_sub);
            e.k64((@as(u64, 1) << 53) - 1);
            e.op(op_i64_ge_u);
            e.op(W.i32_and);
        }
        // normal result: exponent in [2, 2045]
        e.get(lr);
        e.k64(1);
        e.op(W.i64_shl);
        e.k64(@as(u64, 2) << 53);
        e.op(W.i64_sub);
        e.k64(@as(u64, 2044) << 53);
        e.op(op_i64_lt_u);
        // or an exact zero
        e.get(lr);
        e.k64(1);
        e.op(W.i64_shl);
        e.op(op_i64_eqz);
        if (!zero_ok_always) {
            zeroInput64(e, la);
            if (k == 2) {
                zeroInput64(e, lb);
                e.op(W.i32_or);
            }
            e.op(W.i32_and);
        }
        e.op(W.i32_or);
        e.op(W.i32_and);
        e.op(W.i32_eqz);
        e.open(W.@"if", W.void_t);
        e.handBack(at.k, at.pc);
        e.close();
        precisionCheck(e, at, k, true);
        e.get(cm.vloLoc(s1));
        e.get(lr);
        e.vlane(cm.S.i64x2_replace_lane, 0);
    } else {
        const la = cm.l_w;
        const lb = fp_lb32;
        const lr = cm.l_w + 2;
        e.get(cm.vloLoc(s1));
        e.vlane(cm.S.i32x4_extract_lane, 0);
        e.set(la);
        e.get(la);
        e.op(W.f32_reinterpret);
        e.get(lb);
        e.op(W.f32_reinterpret);
        e.op(@as(u8, 0x92) + @as(u8, k));
        e.op(W.i32_reinterpret);
        e.set(lr);
        mxcsrFast(e);
        for ([_]u32{ la, lb }) |l| {
            e.get(l);
            e.k32(1);
            e.op(W.i32_shl);
            e.k32(1);
            e.op(op_i32_sub);
            e.k32((1 << 24) - 1);
            e.op(op_i32_ge_u);
            e.op(W.i32_and);
        }
        // normal result: exponent in [2, 253]
        e.get(lr);
        e.k32(1);
        e.op(W.i32_shl);
        e.k32(2 << 24);
        e.op(op_i32_sub);
        e.k32(@bitCast(@as(u32, 252) << 24));
        e.op(op_i32_lt_u);
        e.get(lr);
        e.k32(1);
        e.op(W.i32_shl);
        e.op(W.i32_eqz);
        if (!zero_ok_always) {
            zeroInput32(e, la);
            if (k == 2) {
                zeroInput32(e, lb);
                e.op(W.i32_or);
            }
            e.op(W.i32_and);
        }
        e.op(W.i32_or);
        e.op(W.i32_and);
        e.op(W.i32_eqz);
        e.open(W.@"if", W.void_t);
        e.handBack(at.k, at.pc);
        e.close();
        precisionCheck(e, at, k, false);
        e.get(cm.vloLoc(s1));
        e.get(lr);
        e.vlane(cm.S.i32x4_replace_lane, 0);
    }
    e.set(cm.vloLoc(dst));
    storeDst(e, dst, is_vex, false);
}

const fp_mxcsr = cm.l_mxcsr;

/// Default rounding, masks and denormal controls; sticky flags are retained.
fn mxcsrFast(e: *Emit) void {
    // Compiled arithmetic either leaves MXCSR unchanged or hands back.
    // A successful guard therefore dominates later operations in this
    // member. Unknown helpers invalidate it through the register reload.
    if (e.x.vec.mxcsr_cached) {
        e.k32(1);
        return;
    }
    e.get(jc.l_x);
    e.addr();
    e.mem(W.i32_load, 2, mxcsr_off);
    e.tee(fp_mxcsr);
    e.k32(0xffc0);
    e.op(W.i32_and);
    e.k32(0x1f80);
    e.op(W.i32_eq);
    e.x.vec.mxcsr_cached = true;
}

fn getFloat(e: *Emit, local: u32, wide: bool, negate: bool) void {
    e.get(local);
    if (negate) {
        if (wide) e.k64(0x8000_0000_0000_0000) else e.k32(@bitCast(@as(u32, 0x8000_0000)));
        e.op(if (wide) W.i64_xor else W.i32_xor);
    }
    e.op(if (wide) W.f64_reinterpret else W.f32_reinterpret);
}

/// Use the same exactness predicates as cpu/fpu.zig's RNE fast paths.
/// No architectural state changes until both the range and this proof pass.
fn precisionCheck(e: *Emit, at: At, k: u2, wide: bool) void {
    e.get(fp_mxcsr);
    e.k32(0x20);
    e.op(W.i32_and);
    e.op(W.i32_eqz);
    e.open(W.@"if", W.void_t);
    exactScalar(e, k, wide);
    e.op(W.i32_eqz);
    e.open(W.@"if", W.void_t);
    e.handBack(at.k, at.pc);
    e.close();
    e.close();
}

fn exactScalar(e: *Emit, k: u2, wide: bool) void {
    const la = if (wide) cm.l_t else cm.l_w;
    const lb = la + 1;
    const lr = la + 2;
    if (k <= 1) {
        // Knuth TwoSum: bb = r-a; error = (a-(r-bb)) + (b-bb).
        // Its residual is exact even with gradual underflow. Subtraction
        // uses -b consistently, while r is the already computed a-b.
        const bb = la + 3;
        const sub: u8 = if (wide) W.f64_sub else 0x93;
        getFloat(e, lr, wide, false);
        getFloat(e, la, wide, false);
        e.op(sub);
        e.op(if (wide) W.i64_reinterpret else W.i32_reinterpret);
        e.set(bb);
        getFloat(e, la, wide, false);
        getFloat(e, lr, wide, false);
        getFloat(e, bb, wide, false);
        e.op(sub);
        e.op(sub);
        getFloat(e, lb, wide, k == 1);
        getFloat(e, bb, wide, false);
        e.op(sub);
        e.op(if (wide) W.f64_add else 0x92);
        e.op(if (wide) W.i64_reinterpret else W.i32_reinterpret);
        if (wide) e.k64(1) else e.k32(1);
        e.op(if (wide) W.i64_shl else W.i32_shl);
        e.op(if (wide) W.i64_eqz else W.i32_eqz);
        return;
    }
    // The preceding range check admits a zero only when it is exact.
    if (wide) zeroInput64(e, lr) else zeroInput32(e, lr);
    if (!wide) {
        // A product of binary32 significands has at most 48 bits and its
        // entire exponent range fits binary64. Both products below are
        // exact, including the division check r*b == a.
        getFloat(e, if (k == 2) la else lr, false, false);
        e.op(W.f64_promote);
        getFloat(e, lb, false, false);
        e.op(W.f64_promote);
        e.op(W.f64_mul);
        getFloat(e, if (k == 2) lr else la, false, false);
        e.op(W.f64_promote);
        e.op(W.f64_eq);
    } else {
        const ma = cm.l_t + 4;
        const mb = cm.l_t + 5;
        const za = cm.l_t + 6;
        const zb = cm.l_t + 7;
        for ([_]u32{ la, lb }, [_]u32{ ma, mb }, [_]u32{ za, zb }) |input, mantissa, zeros| {
            e.get(input);
            e.k64(0x000f_ffff_ffff_ffff);
            e.op(W.i64_and);
            e.k64(1 << 52);
            e.op(W.i64_or);
            e.tee(mantissa);
            e.op(W.i64_ctz);
            e.set(zeros);
        }
        if (k == 2) {
            // Odd-significand product fits 53 bits iff t>=53, or t==52
            // and the product is below 2^53. Only the latter case uses
            // the product comparison, and its product is at most 54 bits.
            e.get(za);
            e.get(zb);
            e.op(W.i64_add);
            e.tee(cm.l_t + 3);
            e.k64(53);
            e.op(W.i64_ge_u);
            e.get(cm.l_t + 3);
            e.k64(52);
            e.op(W.i64_eq);
        }
        e.get(ma);
        e.get(za);
        e.op(W.i64_shr_u);
        e.get(mb);
        e.get(zb);
        e.op(W.i64_shr_u);
        if (k == 2) {
            e.op(W.i64_mul);
            e.k64(1 << 53);
            e.op(W.i64_lt_u);
            e.op(W.i32_and);
            e.op(W.i32_or);
        } else {
            // The implicit bit makes both odd significands nonzero, so
            // remainder cannot trap. Division is exact iff ob divides oa.
            e.op(W.i64_rem_u);
            e.op(W.i64_eqz);
        }
    }
    e.op(W.i32_or);
}

fn zeroInput32(e: *Emit, l: u32) void {
    e.get(l);
    e.k32(1);
    e.op(W.i32_shl);
    e.op(W.i32_eqz);
}

fn zeroInput64(e: *Emit, l: u32) void {
    e.get(l);
    e.k64(1);
    e.op(W.i64_shl);
    e.op(op_i64_eqz);
}

pub fn emit(e: *Emit, o: Op, at: At) void {
    const is_vex = (o.sz & 0x80) != 0;
    const is_256 = (o.sz & 0x40) != 0;
    const vk: VecKind = @enumFromInt(o.sz & 0x3f);
    const dst: u8 = o.d;
    const s1: u8 = o.e >> 4;
    const s2: u8 = o.e & 0xf;

    switch (vk) {
        .fp_s => emitFpScalar(e, o, at, dst, s1, s2, is_vex),
        .vmov => {
            e.get(cm.vloLoc(s2));
            e.set(cm.vloLoc(dst));
            if (is_256) {
                e.get(cm.vhiLoc(s2));
                e.set(cm.vhiLoc(dst));
            } else storeDst(e, dst, is_vex, false);
        },
        .movq => {
            e.get(cm.vloLoc(s2));
            cm.k128(e, std.math.maxInt(u64), 0);
            e.vop(cm.S.v128_and);
            e.set(cm.vloLoc(dst));
            storeDst(e, dst, is_vex, false);
        },
        .unpack => {
            const perm = ops.unpackMask(o.aux);
            e.get(cm.vloLoc(s1));
            e.get(cm.vloLoc(s2));
            e.vop(cm.S.i8x16_shuffle);
            e.ops(&perm);
            e.set(cm.vloLoc(dst));
            if (is_256) {
                e.get(cm.vhiLoc(s1));
                e.get(cm.vhiLoc(s2));
                e.vop(cm.S.i8x16_shuffle);
                e.ops(&perm);
                e.set(cm.vhiLoc(dst));
            } else storeDst(e, dst, is_vex, false);
        },
        .vzero => {
            for (0..16) |i| {
                cm.k128(e, 0, 0);
                e.set(cm.vhiLoc(@intCast(i)));
                if (o.aux != 0) {
                    cm.k128(e, 0, 0);
                    e.set(cm.vloLoc(@intCast(i)));
                }
            }
        },
        .vand => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.v128_and, false),
        .vandn => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.v128_andnot, true),
        .vor => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.v128_or, false),
        .vxor => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.v128_xor, false),
        .paddb => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, switch (o.aux) {
            0 => cm.S.i8x16_add,
            1 => cm.S.i8x16_add_sat_u,
            else => cm.S.i8x16_add_sat_s,
        }, false),
        .paddw => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, switch (o.aux) {
            0 => cm.S.i16x8_add,
            1 => cm.S.i16x8_add_sat_u,
            else => cm.S.i16x8_add_sat_s,
        }, false),
        .paddd => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i32x4_add, false),
        .paddq => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i64x2_add, false),
        .psubb => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, switch (o.aux) {
            0 => cm.S.i8x16_sub,
            1 => cm.S.i8x16_sub_sat_u,
            else => cm.S.i8x16_sub_sat_s,
        }, false),
        .psubw => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, switch (o.aux) {
            0 => cm.S.i16x8_sub,
            1 => cm.S.i16x8_sub_sat_u,
            else => cm.S.i16x8_sub_sat_s,
        }, false),
        .psubd => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i32x4_sub, false),
        .psubq => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i64x2_sub, false),
        .pcmpeqb => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i8x16_eq, false),
        .pcmpeqw => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i16x8_eq, false),
        .pcmpeqd => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i32x4_eq, false),
        .pcmpeqq => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i64x2_eq, false),
        .pcmpgtb => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i8x16_gt_s, false),
        .pcmpgtw => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i16x8_gt_s, false),
        .pcmpgtd => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i32x4_gt_s, false),
        .pcmpgtq => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i64x2_gt_s, false),
        .pminub => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i8x16_min_u, false),
        .pmaxub => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i8x16_max_u, false),
        .pminsb => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i8x16_min_s, false),
        .pmaxsb => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i8x16_max_s, false),
        .pminsw => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i16x8_min_s, false),
        .pmaxsw => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i16x8_max_s, false),
        .pminud => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i32x4_min_u, false),
        .pmaxud => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i32x4_max_u, false),
        .pminsd => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i32x4_min_s, false),
        .pmaxsd => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i32x4_max_s, false),
        .pmulld => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i32x4_mul, false),
        .pmul_wide => {
            emitWidenMul(e, cm.vloLoc(dst), cm.vloLoc(s1), cm.vloLoc(s2), o.aux != 0);
            if (is_256) {
                emitWidenMul(e, cm.vhiLoc(dst), cm.vhiLoc(s1), cm.vhiLoc(s2), o.aux != 0);
            } else storeDst(e, dst, is_vex, false);
        },
        .pmovmskb => {
            e.get(cm.vloLoc(s2));
            e.vop(cm.S.i8x16_bitmask);
            if (is_256) {
                e.get(cm.vhiLoc(s2));
                e.vop(cm.S.i8x16_bitmask);
                e.k32(16);
                e.op(W.i32_shl);
                e.op(W.i32_or);
            }
            e.op(W.i64_ext_u);
            e.set(cm.localGpr(dst));
        },
        .pshufb => {
            cm.k128(e, 0x0f0f_0f0f_0f0f_0f0f, 0x0f0f_0f0f_0f0f_0f0f);
            e.set(cm.l_q);
            cm.k128(e, 0x8080_8080_8080_8080, 0x8080_8080_8080_8080);
            e.set(cm.l_q + 1);

            const swizOne = struct {
                fn f(em: *Emit, a_loc: u32, b_loc: u32, out_loc: u32) void {
                    em.get(a_loc);
                    em.get(b_loc);
                    em.get(cm.l_q);
                    em.vop(cm.S.v128_and);
                    em.get(b_loc);
                    em.get(cm.l_q + 1);
                    em.vop(cm.S.v128_and);
                    em.vop(cm.S.v128_or);
                    em.vop(cm.S.i8x16_swizzle);
                    em.set(out_loc);
                }
            }.f;

            swizOne(e, cm.vloLoc(s1), cm.vloLoc(s2), cm.vloLoc(dst));
            if (is_256) {
                swizOne(e, cm.vhiLoc(s1), cm.vhiLoc(s2), cm.vhiLoc(dst));
            } else storeDst(e, dst, is_vex, false);
        },
        .pshufw => {
            const imm: u8 = @truncate(o.imm);
            const first: usize = if (o.imm & 0x100 != 0) 8 else 0;
            var perm: [16]u8 = undefined;
            for (&perm, 0..) |*v, i| v.* = @intCast(i);
            for (0..4) |i| {
                const dest = first + i * 2;
                const from = first + ((imm >> @intCast(i * 2)) & 3) * 2;
                perm[dest] = @intCast(from);
                perm[dest + 1] = @intCast(from + 1);
            }
            emitByteShuffle(e, dst, s2, s2, is_vex, is_256, &perm);
        },
        .palignr => {
            const imm: u8 = @truncate(o.imm);
            if (imm >= 32) {
                cm.k128(e, 0, 0);
                e.set(cm.vloLoc(dst));
                if (is_256 or is_vex) {
                    cm.k128(e, 0, 0);
                    e.set(cm.vhiLoc(dst));
                }
            } else {
                var perm: [16]u8 = undefined;
                for (&perm, 0..) |*v, i| v.* = @intCast((imm & 15) + i);
                emitByteShuffle(e, dst, if (imm < 16) s2 else s1, if (imm < 16) s1 else null, is_vex, is_256, &perm);
            }
        },
        .pshufd => {
            const imm: u8 = @truncate(o.imm);
            var perm: [16]u8 = undefined;
            for (0..4) |di| {
                const sel = (imm >> @intCast(di * 2)) & 3;
                for (0..4) |bi| perm[di * 4 + bi] = @intCast(sel * 4 + bi);
            }
            e.get(cm.vloLoc(s2));
            e.get(cm.vloLoc(s2));
            e.vop(cm.S.i8x16_shuffle);
            e.ops(&perm);
            e.set(cm.vloLoc(dst));
            if (is_256) {
                e.get(cm.vhiLoc(s2));
                e.get(cm.vhiLoc(s2));
                e.vop(cm.S.i8x16_shuffle);
                e.ops(&perm);
                e.set(cm.vhiLoc(dst));
            } else storeDst(e, dst, is_vex, false);
        },
        .psllw_i, .psrlw_i, .psraw_i, .pslld_i, .psrld_i, .psrad_i, .psllq_i, .psrlq_i => {
            const sh = o.imm;
            const limit: u64 = switch (vk) {
                .psllw_i, .psrlw_i, .psraw_i => 16,
                .pslld_i, .psrld_i, .psrad_i => 32,
                else => 64,
            };
            const is_sra = vk == .psraw_i or vk == .psrad_i;
            const wop: u32 = switch (vk) {
                .psllw_i => cm.S.i16x8_shl,
                .psrlw_i => cm.S.i16x8_shr_u,
                .psraw_i => cm.S.i16x8_shr_s,
                .pslld_i => cm.S.i32x4_shl,
                .psrld_i => cm.S.i32x4_shr_u,
                .psrad_i => cm.S.i32x4_shr_s,
                .psllq_i => cm.S.i64x2_shl,
                .psrlq_i => cm.S.i64x2_shr_u,
                else => unreachable,
            };
            const emitShiftLane = struct {
                fn f(em: *Emit, src_loc: u32, dst_loc: u32, count: u64, lim: u64, sra: bool, opw: u32) void {
                    if (count >= lim) {
                        if (sra) {
                            em.get(src_loc);
                            em.k32(@intCast(lim - 1));
                            em.vop(opw);
                            em.set(dst_loc);
                        } else {
                            cm.k128(em, 0, 0);
                            em.set(dst_loc);
                        }
                    } else {
                        em.get(src_loc);
                        em.k32(@intCast(count));
                        em.vop(opw);
                        em.set(dst_loc);
                    }
                }
            }.f;
            emitShiftLane(e, cm.vloLoc(s2), cm.vloLoc(dst), sh, limit, is_sra, wop);
            if (is_256) {
                emitShiftLane(e, cm.vhiLoc(s2), cm.vhiLoc(dst), sh, limit, is_sra, wop);
            } else storeDst(e, dst, is_vex, false);
        },
        .vpbroadcastb => {
            e.get(cm.vloLoc(s2));
            e.vlane(cm.S.i8x16_extract_lane_u, 0);
            e.vop(cm.S.i8x16_splat);
            e.tee(cm.vloLoc(dst));
            if (is_256) e.set(cm.vhiLoc(dst)) else {
                e.op(W.drop);
                storeDst(e, dst, true, false);
            }
        },
        .vpbroadcastw => {
            e.get(cm.vloLoc(s2));
            e.vlane(0x19, 0);
            e.vop(cm.S.i16x8_splat);
            e.tee(cm.vloLoc(dst));
            if (is_256) e.set(cm.vhiLoc(dst)) else {
                e.op(W.drop);
                storeDst(e, dst, true, false);
            }
        },
        .vpbroadcastd => {
            e.get(cm.vloLoc(s2));
            e.vlane(cm.S.i32x4_extract_lane, 0);
            e.vop(cm.S.i32x4_splat);
            e.tee(cm.vloLoc(dst));
            if (is_256) e.set(cm.vhiLoc(dst)) else {
                e.op(W.drop);
                storeDst(e, dst, true, false);
            }
        },
        .vpbroadcastq => {
            e.get(cm.vloLoc(s2));
            e.vlane(cm.S.i64x2_extract_lane, 0);
            e.vop(cm.S.i64x2_splat);
            e.tee(cm.vloLoc(dst));
            if (is_256) e.set(cm.vhiLoc(dst)) else {
                e.op(W.drop);
                storeDst(e, dst, true, false);
            }
        },
        .mov_g2x => {
            cm.k128(e, 0, 0);
            e.get(cm.localGpr(s2));
            if (o.aux == 64) {
                e.vlane(cm.S.i64x2_replace_lane, 0);
            } else {
                e.op(W.i32_wrap);
                e.vlane(cm.S.i32x4_replace_lane, 0);
            }
            e.set(cm.vloLoc(dst));
            storeDst(e, dst, is_vex, false);
        },
        .mov_x2g => {
            e.get(cm.vloLoc(s2));
            if (o.aux == 64) {
                e.vlane(cm.S.i64x2_extract_lane, 0);
            } else {
                e.vlane(cm.S.i32x4_extract_lane, 0);
                e.op(W.i64_ext_u);
            }
            e.set(cm.localGpr(dst));
        },
        .aesenc => {
            aesColumns(e, cm.vloLoc(s1), tab_te, shift_rows);
            e.get(cm.vloLoc(s2));
            e.vop(cm.S.v128_xor);
            e.set(cm.vloLoc(dst));
            storeDst(e, dst, is_vex, false);
        },
        .aesenclast => {
            aesSubShift(e, cm.vloLoc(s1), tab_s, shift_rows);
            e.get(cm.vloLoc(s2));
            e.vop(cm.S.v128_xor);
            e.set(cm.vloLoc(dst));
            storeDst(e, dst, is_vex, false);
        },
        .aesdec => {
            aesColumns(e, cm.vloLoc(s1), tab_td, inv_shift_rows);
            e.get(cm.vloLoc(s2));
            e.vop(cm.S.v128_xor);
            e.set(cm.vloLoc(dst));
            storeDst(e, dst, is_vex, false);
        },
        .aesdeclast => {
            aesSubShift(e, cm.vloLoc(s1), tab_is, inv_shift_rows);
            e.get(cm.vloLoc(s2));
            e.vop(cm.S.v128_xor);
            e.set(cm.vloLoc(dst));
            storeDst(e, dst, is_vex, false);
        },
        .aesimc => {
            aesColumns(e, cm.vloLoc(s2), tab_im, identity);
            e.set(cm.vloLoc(dst));
            storeDst(e, dst, is_vex, false);
        },
        .sha256rnds2 => sha256Rnds2Clean(e, dst, s1, s2),
        .sha256msg1 => emitSha256Msg1(e, dst, s1, s2),
        .sha256msg2 => emitSha256Msg2(e, dst, s1, s2),
    }
}
