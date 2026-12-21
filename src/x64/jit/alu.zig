// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Jeremy Su
const std = @import("std");
const ops = @import("../ops.zig");
const state = @import("../state.zig");
const jc = @import("../../emu/jitcore.zig");
const jit = @import("emit.zig");
const cm = @import("common.zig");
const Op = ops.Op;
const H = ops.H;
const Use = jit.Use;
const Emit = jit.Emit;
const At = jit.At;
const W = jc.W;

pub const kinds = [_]H{
    .nop,
    .mov_rr,
    .mov_ri,
    .movzx_rr,
    .movsx_rr,
    .alu_rr,
    .alu_ri,
    .test_rr,
    .test_ri,
    .shift_ri,
    .shift_rc,
    .imul_rr,
    .imul_ri,
    .mul_r,
    .neg_not_r,
    .inc_dec_r,
    .cmov_rr,
    .setcc_r,
    .shd_r,
    .bscan_r,
    .bit_r,
};

pub const FlagKind = enum { exact, add8, add16, add32, add64, sub8, sub16, sub32, sub64, logic8, logic16, logic32, logic64, shift8, shift16, dynamic };

fn flagSize(kind: FlagKind) u8 {
    return switch (kind) {
        .add8, .sub8, .logic8, .shift8 => 8,
        .add16, .sub16, .logic16, .shift16 => 16,
        .add32, .sub32, .logic32 => 32,
        else => 64,
    };
}

fn aluKind(comptime operation: enum { add, sub, logic }, size: u8) FlagKind {
    return switch (operation) {
        .add => switch (size) {
            8 => .add8,
            16 => .add16,
            32 => .add32,
            else => .add64,
        },
        .sub => switch (size) {
            8 => .sub8,
            16 => .sub16,
            32 => .sub32,
            else => .sub64,
        },
        .logic => switch (size) {
            8 => .logic8,
            16 => .logic16,
            32 => .logic32,
            else => .logic64,
        },
    };
}

fn widthMask(size: u8) u64 {
    return @as(u64, std.math.maxInt(u64)) >> @intCast(64 - size);
}

fn getSized(e: *Emit, code: u8, size: u8) void {
    if (size == 8) cm.getGprCode(e, code) else e.get(cm.localGpr(code));
    if (size < 64) {
        e.k64(widthMask(size));
        e.op(W.i64_and);
    }
}

fn signedOperand(e: *Emit, local: u32, size: u8) void {
    e.get(local);
    if (size == 32) {
        e.op(W.i32_wrap);
    } else if (size < 64) {
        e.k64(64 - size);
        e.op(W.i64_shl);
        e.k64(64 - size);
        e.op(W.i64_shr_s);
    }
}

pub const Ext = struct {
    kind: FlagKind = .exact,
    cf_kept: bool = false,
    head_dead: bool = false,
};

const l_lhs = cm.l_alu;
const l_rhs = cm.l_alu + 1;
const l_res = cm.l_alu + 2;
const l_cf = cm.l_alu + 3;
const l_tmp = cm.l_alu + 4;
const lt0 = cm.l_t;
const lt1 = cm.l_t + 1;
const lt2 = cm.l_t + 2;
const lt3 = cm.l_t + 3;
const lt4 = cm.l_t + 4;
const lt5 = cm.l_t + 5;

const mask_6flags: u64 = ~(state.CF | state.PF | state.AF | state.ZF | state.SF | state.OF);
const mask_5flags: u64 = ~(state.PF | state.AF | state.ZF | state.SF | state.OF);
const mask_4flags: u64 = ~(state.PF | state.AF | state.ZF | state.SF);

pub fn supported(o: Op) bool {
    return switch (o.h) {
        .nop, .mov_rr, .mov_ri, .movzx_rr, .movsx_rr, .alu_rr, .alu_ri, .test_rr, .test_ri, .shift_ri, .shift_rc, .imul_rr, .imul_ri, .mul_r, .neg_not_r, .inc_dec_r, .cmov_rr, .setcc_r, .bit_r, .shd_r, .bscan_r => true,
        else => false,
    };
}

pub fn usage(o: Op) Use {
    return switch (o.h) {
        .nop => .{},
        .mov_rr => .{ .read = cm.gprCodeBit(o.e), .write = cm.gprCodeBit(o.d) },
        .mov_ri => .{ .write = cm.gprCodeBit(o.d) },
        .movzx_rr, .movsx_rr => .{ .read = cm.gprCodeBit(o.e), .write = cm.gprCodeBit(o.d) },
        .alu_rr => blk: {
            const opk: u3 = @truncate(o.aux);
            const r_bits = cm.gprCodeBit(o.d) | cm.gprCodeBit(o.e);
            const w_bits: u16 = if (opk == 7) 0 else cm.gprCodeBit(o.d);
            const fr = opk == 2 or opk == 3;
            break :blk .{ .read = r_bits, .write = w_bits, .flags_read = fr, .flags_write = true };
        },
        .alu_ri => blk: {
            const opk: u3 = @truncate(o.aux);
            const w_bits: u16 = if (opk == 7) 0 else cm.gprCodeBit(o.d);
            const fr = opk == 2 or opk == 3;
            break :blk .{ .read = cm.gprCodeBit(o.d), .write = w_bits, .flags_read = fr, .flags_write = true };
        },
        .test_rr => .{ .read = cm.gprCodeBit(o.d) | cm.gprCodeBit(o.e), .flags_write = true },
        .test_ri => .{ .read = cm.gprCodeBit(o.d), .flags_write = true },
        .shift_ri => .{ .read = cm.gprCodeBit(o.d), .write = cm.gprCodeBit(o.d), .flags_read = o.aux >= 3, .flags_write = true },
        .shift_rc => .{ .read = cm.gprCodeBit(o.d) | cm.xbit(state.RCX), .write = cm.gprCodeBit(o.d), .flags_read = true, .flags_write = true },
        .imul_rr => .{ .read = cm.gprCodeBit(o.d) | cm.gprCodeBit(o.e), .write = cm.gprCodeBit(o.d), .flags_read = true, .flags_write = true },
        .imul_ri => .{ .read = cm.gprCodeBit(o.e), .write = cm.gprCodeBit(o.d), .flags_read = true, .flags_write = true },
        .mul_r => .{ .read = cm.xbit(state.RAX) | cm.xbit(o.e), .write = cm.xbit(state.RAX) | cm.xbit(state.RDX), .flags_read = true, .flags_write = true },
        .neg_not_r => if (o.aux == 0)
            .{ .read = cm.gprCodeBit(o.d), .write = cm.gprCodeBit(o.d) }
        else
            .{ .read = cm.gprCodeBit(o.d), .write = cm.gprCodeBit(o.d), .flags_read = true, .flags_write = true },
        .inc_dec_r => .{ .read = cm.gprCodeBit(o.d), .write = cm.gprCodeBit(o.d), .flags_read = true, .flags_write = true },
        .cmov_rr => .{ .read = cm.gprCodeBit(o.d) | cm.gprCodeBit(o.e), .write = cm.gprCodeBit(o.d), .flags_read = true },
        .setcc_r => .{ .read = cm.gprCodeBit(o.d), .write = cm.gprCodeBit(o.d), .flags_read = true },
        .bscan_r => .{ .read = cm.xbit(o.e) | cm.xbit(o.d & 15), .write = cm.xbit(o.d & 15), .flags_read = true, .flags_write = true },
        // CL 0 leaves the flags.
        .shd_r => .{ .read = cm.xbit(o.d) | cm.xbit(o.e) | (if (o.aux & 2 != 0) cm.xbit(state.RCX) else 0), .write = cm.xbit(o.d), .flags_read = true, .flags_write = true },
        .bit_r => blk: {
            const bk: ops.BitKind = @enumFromInt(o.aux);
            break :blk switch (bk) {
                .bswap => .{ .read = cm.gprCodeBit(o.d), .write = cm.gprCodeBit(o.d) },
                .popcnt, .lzcnt, .tzcnt, .blsi, .blsmsk, .blsr => .{
                    .read = cm.gprCodeBit(o.e),
                    .write = cm.gprCodeBit(o.d),
                    .flags_read = true,
                    .flags_write = true,
                },
                .mulx => .{
                    .read = cm.xbit(state.RDX) | cm.xbit(o.e & 0xf),
                    .write = cm.xbit(o.d) | cm.xbit(o.e >> 4),
                    // The product uses the lazy flags' locals.
                    .flags_read = true,
                },
                .andn, .bzhi, .bextr => .{
                    .read = cm.xbit(o.e >> 4) | cm.xbit(o.e & 0xf),
                    .write = cm.gprCodeBit(o.d),
                    .flags_read = true,
                    .flags_write = true,
                },
                .shlx, .shrx, .sarx, .pdep, .pext => .{
                    .read = cm.xbit(o.e >> 4) | cm.xbit(o.e & 0xf),
                    .write = cm.gprCodeBit(o.d),
                },
                .rorx => .{ .read = cm.gprCodeBit(o.e), .write = cm.gprCodeBit(o.d) },
            };
        },
        else => unreachable,
    };
}

pub fn beginMember(e: *Emit, o: []const Op) void {
    e.x.alu = .{};
    for (o) |x| {
        const u = jit.usage(x);
        if (u.flags_read) break;
        if (u.flags_write and writesAll6(x)) {
            e.x.alu.head_dead = true;
            break;
        }
        if (u.flags_write) break;
        const safe = switch (x.h) {
            .nop, .mov_rr, .mov_ri, .movzx_rr, .movsx_rr, .lea_m => true,
            .neg_not_r => x.aux == 0,
            .bit_r => switch (@as(ops.BitKind, @enumFromInt(x.aux))) {
                .bswap, .shlx, .shrx, .sarx, .rorx => true,
                else => false,
            },
            // A later generic op can change MXCSR before the next pass.
            // A vector guard before the overwrite still needs old flags.
            .vec_op => false,
            else => false,
        };
        if (!safe) break;
    }
}

fn writesAll6(o: Op) bool {
    return switch (o.h) {
        .alu_rr, .alu_ri => o.aux != 2 and o.aux != 3,
        .test_rr, .test_ri => true,
        .shift_ri => o.aux < 3,
        .neg_not_r => o.aux != 0,
        else => false,
    };
}

pub fn sync(e: *Emit) void {
    if (e.x.alu.kind == .exact) {
        if (e.x.flags.enabled) jit.flags.clear(e);
        return;
    }
    if (e.x.alu.kind == .dynamic) return jit.flags.materialise(e);
    emitFlagValue(e, e.x.alu.kind, e.x.alu.cf_kept, .{ cm.l_rflags, l_lhs, l_rhs, l_res });
    if (e.x.flags.enabled) jit.flags.clear(e);
}

pub fn emitFlagValue(e: *Emit, kind: FlagKind, cf_kept: bool, locals_: [4]u32) void {
    const k = kind;
    std.debug.assert(k != .dynamic);
    if (k == .exact) return;
    e.get(locals_[0]);
    // Narrow immediate shifts already hold CF and OF in rflags; only
    // parity, auxiliary carry, zero and sign remain deferred.
    e.k64(if (k == .shift8 or k == .shift16) mask_4flags else if (cf_kept) mask_5flags else mask_6flags);
    e.op(W.i64_and);

    if (!cf_kept) {
        switch (k) {
            .add8, .add16, .add32, .add64 => {
                e.get(locals_[3]);
                e.get(locals_[1]);
                e.op(W.i64_lt_u);
                e.op(W.i64_ext_u);
                e.op(W.i64_or);
            },
            .sub8, .sub16, .sub32, .sub64 => {
                e.get(locals_[1]);
                e.get(locals_[2]);
                e.op(W.i64_lt_u);
                e.op(W.i64_ext_u);
                e.op(W.i64_or);
            },
            .logic8, .logic16, .logic32, .logic64, .exact, .dynamic => {},
            .shift8, .shift16 => unreachable, // CF is always kept for these kinds
        }
    }

    e.get(locals_[3]);
    e.k64(0xff);
    e.op(W.i64_and);
    e.op(W.i64_popcnt);
    e.k64(1);
    e.op(W.i64_and);
    e.op(W.i64_eqz);
    e.op(W.i64_ext_u);
    e.k64(2);
    e.op(W.i64_shl);
    e.op(W.i64_or);

    switch (k) {
        .add8, .add16, .add32, .add64, .sub8, .sub16, .sub32, .sub64 => {
            e.get(locals_[1]);
            e.get(locals_[2]);
            e.op(W.i64_xor);
            e.get(locals_[3]);
            e.op(W.i64_xor);
            e.k64(0x10);
            e.op(W.i64_and);
            e.op(W.i64_or);
        },
        .logic8, .logic16, .logic32, .logic64, .shift8, .shift16, .exact, .dynamic => {},
    }

    e.get(locals_[3]);
    e.op(W.i64_eqz);
    e.op(W.i64_ext_u);
    e.k64(6);
    e.op(W.i64_shl);
    e.op(W.i64_or);

    const size = flagSize(k);
    e.get(locals_[3]);
    e.k64(size - 8);
    e.op(W.i64_shr_u);
    e.k64(0x80);
    e.op(W.i64_and);
    e.op(W.i64_or);

    switch (k) {
        .add8, .add16, .add32, .add64 => {
            e.get(locals_[1]);
            e.get(locals_[3]);
            e.op(W.i64_xor);
            e.get(locals_[2]);
            e.get(locals_[3]);
            e.op(W.i64_xor);
            e.op(W.i64_and);
            if (size == 8) {
                e.k64(4);
                e.op(W.i64_shl);
            } else {
                e.k64(size - 12);
                e.op(W.i64_shr_u);
            }
            e.k64(0x800);
            e.op(W.i64_and);
            e.op(W.i64_or);
        },
        .sub8, .sub16, .sub32, .sub64 => {
            e.get(locals_[1]);
            e.get(locals_[2]);
            e.op(W.i64_xor);
            e.get(locals_[1]);
            e.get(locals_[3]);
            e.op(W.i64_xor);
            e.op(W.i64_and);
            if (size == 8) {
                e.k64(4);
                e.op(W.i64_shl);
            } else {
                e.k64(size - 12);
                e.op(W.i64_shr_u);
            }
            e.k64(0x800);
            e.op(W.i64_and);
            e.op(W.i64_or);
        },
        .logic8, .logic16, .logic32, .logic64, .shift8, .shift16, .exact, .dynamic => {},
    }

    e.set(locals_[0]);
}

pub fn syncHead(e: *Emit) void {
    if (e.x.alu.head_dead) return;
    sync(e);
}

pub fn exactNow(e: *Emit) void {
    sync(e);
    e.x.alu.kind = .exact;
    e.x.alu.cf_kept = false;
}

/// CF as an i32, for an op that replaces the other arithmetic flags or
/// (static kinds only) for a condition.
fn pushCf(e: *Emit) void {
    const k = e.x.alu.kind;
    if (k == .dynamic) {
        jit.flags.carryOnly(e);
        e.get(cm.l_rflags);
        e.k64(1);
        e.op(W.i64_and);
        e.op(W.i32_wrap);
        return;
    }
    if (k == .exact or e.x.alu.cf_kept) {
        e.get(cm.l_rflags);
        e.k64(1);
        e.op(W.i64_and);
        e.op(W.i32_wrap);
        return;
    }
    switch (k) {
        .add8, .add16, .add32, .add64 => {
            e.get(l_res);
            e.get(l_lhs);
            e.op(W.i64_lt_u);
        },
        .sub8, .sub16, .sub32, .sub64 => {
            e.get(l_lhs);
            e.get(l_rhs);
            e.op(W.i64_lt_u);
        },
        .logic8, .logic16, .logic32, .logic64 => e.k32(0),
        .shift8, .shift16 => unreachable, // handled by cf_kept above
        .exact, .dynamic => unreachable,
    }
}

pub fn cond(e: *Emit, cc: u4) void {
    const k = e.x.alu.kind;
    const size = flagSize(k);
    const is_sub = k == .sub8 or k == .sub16 or k == .sub32 or k == .sub64;
    if (k == .dynamic) {
        // Materialised on the path that evaluates the condition: a later
        // consumer on it reads the exact flags without another helper call.
        exactNow(e);
        exactCond(e, cc);
        return;
    }
    if (k == .exact) {
        exactCond(e, cc);
        return;
    }
    const base = cc & 0xe;
    switch (base) {
        2 => pushCf(e),
        4 => {
            e.get(l_res);
            e.op(W.i64_eqz);
        },
        6 => {
            if (is_sub and !e.x.alu.cf_kept) {
                e.get(l_lhs);
                e.get(l_rhs);
                e.op(W.i64_le_u);
            } else {
                pushCf(e);
                e.get(l_res);
                e.op(W.i64_eqz);
                e.op(W.i32_or);
            }
        },
        8 => {
            e.get(l_res);
            e.k64(size - 1);
            e.op(W.i64_shr_u);
            e.op(W.i32_wrap);
            e.k32(1);
            e.op(W.i32_and);
        },
        10 => {
            e.get(l_res);
            e.k64(0xff);
            e.op(W.i64_and);
            e.op(W.i64_popcnt);
            e.op(W.i32_wrap);
            e.k32(1);
            e.op(W.i32_and);
            e.op(W.i32_eqz);
        },
        12 => {
            if (is_sub and !e.x.alu.cf_kept) {
                signedOperand(e, l_lhs, size);
                signedOperand(e, l_rhs, size);
                e.op(if (size == 32) 0x48 else W.i64_lt_s);
            } else {
                exactNow(e);
                exactCond(e, cc);
                return;
            }
        },
        14 => {
            if (is_sub and !e.x.alu.cf_kept) {
                signedOperand(e, l_lhs, size);
                signedOperand(e, l_rhs, size);
                e.op(if (size == 32) 0x4c else W.i64_le_s);
            } else {
                exactNow(e);
                exactCond(e, cc);
                return;
            }
        },
        else => {
            exactNow(e);
            exactCond(e, cc);
            return;
        },
    }
    if ((cc & 1) != 0) e.op(W.i32_eqz);
}

fn exactCond(e: *Emit, cc: u4) void {
    const bitTest = struct {
        fn f(em: *Emit, bit: u6) void {
            em.get(cm.l_rflags);
            em.k64(@as(u64, 1) << bit);
            em.op(W.i64_and);
            em.k64(0);
            em.op(W.i64_ne);
        }
    }.f;
    switch (cc & 0xe) {
        0 => bitTest(e, 11),
        2 => bitTest(e, 0),
        4 => bitTest(e, 6),
        6 => {
            e.get(cm.l_rflags);
            e.k64(state.CF | state.ZF);
            e.op(W.i64_and);
            e.k64(0);
            e.op(W.i64_ne);
        },
        8 => bitTest(e, 7),
        10 => bitTest(e, 2),
        12 => {
            e.get(cm.l_rflags);
            e.k64(7);
            e.op(W.i64_shr_u);
            e.get(cm.l_rflags);
            e.k64(11);
            e.op(W.i64_shr_u);
            e.op(W.i64_xor);
            e.k64(1);
            e.op(W.i64_and);
            e.op(W.i32_wrap);
        },
        14 => {
            bitTest(e, 6);
            e.get(cm.l_rflags);
            e.k64(7);
            e.op(W.i64_shr_u);
            e.get(cm.l_rflags);
            e.k64(11);
            e.op(W.i64_shr_u);
            e.op(W.i64_xor);
            e.k64(1);
            e.op(W.i64_and);
            e.op(W.i32_wrap);
            e.op(W.i32_or);
        },
        else => unreachable,
    }
    if ((cc & 1) != 0) e.op(W.i32_eqz);
}

pub const AluDest = union(enum) { gpr: u8, value: u32 };

fn getAluDest(e: *Emit, dst: AluDest, size: u8) void {
    switch (dst) {
        .gpr => |reg| getSized(e, reg, size),
        // Memory operands have already been loaded at their actual width.
        .value => |local| e.get(local),
    }
}

fn setAluDest(e: *Emit, dst: AluDest, size: u8) void {
    switch (dst) {
        .gpr => |reg| cm.setGprSized(e, reg, size),
        .value => |local| e.set(local),
    }
}

pub fn emitAluCore(e: *Emit, opk: u3, size: u8, dst_reg: u8, rhs_imm: ?u64, rhs_reg: u32) void {
    emitAluDest(e, opk, size, .{ .gpr = dst_reg }, rhs_imm, rhs_reg);
}

/// Update a loaded value and the same precise lazy flags as a register ALU.
/// The caller must finish all faulting access checks before calling this.
pub fn emitAluValue(e: *Emit, opk: u3, size: u8, value: u32, rhs_imm: ?u64, rhs_reg: u32) void {
    emitAluDest(e, opk, size, .{ .value = value }, rhs_imm, rhs_reg);
}

fn emitAluDest(e: *Emit, opk: u3, size: u8, dst: AluDest, rhs_imm: ?u64, rhs_reg: u32) void {
    const getRhs = struct {
        fn f(em: *Emit, imm: ?u64, local: u32, bits: u8) void {
            if (imm) |iv| em.k64(iv & widthMask(bits)) else {
                em.get(local);
                if (bits < 64) {
                    em.k64(widthMask(bits));
                    em.op(W.i64_and);
                }
            }
        }
    }.f;

    switch (opk) {
        0 => {
            getAluDest(e, dst, size);
            e.set(l_lhs);
            getRhs(e, rhs_imm, rhs_reg, size);
            e.set(l_rhs);
            e.get(l_lhs);
            e.get(l_rhs);
            e.op(W.i64_add);
            if (size < 64) {
                e.k64(widthMask(size));
                e.op(W.i64_and);
            }
            e.tee(l_res);
            setAluDest(e, dst, size);
            e.x.alu.kind = aluKind(.add, size);
            e.x.alu.cf_kept = false;
        },
        1, 4, 6 => {
            getAluDest(e, dst, size);
            getRhs(e, rhs_imm, rhs_reg, size);
            e.op(if (opk == 1) W.i64_or else if (opk == 4) W.i64_and else W.i64_xor);
            e.tee(l_res);
            setAluDest(e, dst, size);
            e.x.alu.kind = aluKind(.logic, size);
            e.x.alu.cf_kept = false;
        },
        5, 7 => {
            getAluDest(e, dst, size);
            e.set(l_lhs);
            getRhs(e, rhs_imm, rhs_reg, size);
            e.set(l_rhs);
            e.get(l_lhs);
            e.get(l_rhs);
            e.op(W.i64_sub);
            if (size < 64) {
                e.k64(widthMask(size));
                e.op(W.i64_and);
            }
            if (opk == 5) {
                e.tee(l_res);
                setAluDest(e, dst, size);
            } else {
                e.set(l_res);
            }
            e.x.alu.kind = aluKind(.sub, size);
            e.x.alu.cf_kept = false;
        },
        2 => {
            pushCf(e);
            e.op(W.i64_ext_u);
            e.set(l_cf);
            getAluDest(e, dst, size);
            e.set(l_lhs);
            getRhs(e, rhs_imm, rhs_reg, size);
            e.set(l_rhs);
            e.get(l_lhs);
            e.get(l_rhs);
            e.op(W.i64_add);
            e.tee(lt0);
            e.get(l_cf);
            e.op(W.i64_add);
            e.set(lt1);

            e.get(cm.l_rflags);
            e.k64(~@as(u64, state.CF));
            e.op(W.i64_and);
            if (size < 64) {
                e.get(lt1);
                e.k64(size);
                e.op(W.i64_shr_u);
                e.k64(0);
                e.op(W.i64_ne);
            } else {
                e.get(lt0);
                e.get(l_lhs);
                e.op(W.i64_lt_u);
                e.get(lt1);
                e.get(lt0);
                e.op(W.i64_lt_u);
                e.op(W.i32_or);
            }
            e.op(W.i64_ext_u);
            e.op(W.i64_or);
            e.set(cm.l_rflags);

            e.get(lt1);
            if (size < 64) {
                e.k64(widthMask(size));
                e.op(W.i64_and);
            }
            e.tee(l_res);
            setAluDest(e, dst, size);
            e.x.alu.kind = aluKind(.add, size);
            e.x.alu.cf_kept = true;
        },
        3 => {
            pushCf(e);
            e.op(W.i64_ext_u);
            e.set(l_cf);
            getAluDest(e, dst, size);
            e.set(l_lhs);
            getRhs(e, rhs_imm, rhs_reg, size);
            e.set(l_rhs);

            e.get(l_lhs);
            e.get(l_rhs);
            e.op(W.i64_sub);
            e.tee(lt0);
            e.get(l_cf);
            e.op(W.i64_sub);
            if (size < 64) {
                e.k64(widthMask(size));
                e.op(W.i64_and);
            }
            e.tee(l_res);
            setAluDest(e, dst, size);

            e.get(cm.l_rflags);
            e.k64(~@as(u64, state.CF));
            e.op(W.i64_and);
            e.get(l_lhs);
            e.get(l_rhs);
            e.op(W.i64_lt_u);
            e.get(l_lhs);
            e.get(l_rhs);
            e.op(W.i64_eq);
            e.get(l_cf);
            e.op(W.i32_wrap);
            e.op(W.i32_and);
            e.op(W.i32_or);
            e.op(W.i64_ext_u);
            e.op(W.i64_or);
            e.set(cm.l_rflags);

            e.x.alu.kind = aluKind(.sub, size);
            e.x.alu.cf_kept = true;
        },
    }
}

fn emitLogicPzs(e: *Emit, size: u8) void {
    e.get(l_res);
    e.k64(0xff);
    e.op(W.i64_and);
    e.op(W.i64_popcnt);
    e.k64(1);
    e.op(W.i64_and);
    e.op(W.i64_eqz);
    e.op(W.i64_ext_u);
    e.k64(2);
    e.op(W.i64_shl);
    e.op(W.i64_or);

    e.get(l_res);
    e.op(W.i64_eqz);
    e.op(W.i64_ext_u);
    e.k64(6);
    e.op(W.i64_shl);
    e.op(W.i64_or);

    e.get(l_res);
    e.k64(size - 8);
    e.op(W.i64_shr_u);
    e.k64(0x80);
    e.op(W.i64_and);
    e.op(W.i64_or);
}

fn narrowCount(e: *Emit, immediate: ?u64) void {
    if (immediate) |count| e.k64(count) else e.get(lt1);
}

fn narrowOverflow(e: *Emit, kind: u8, size: u8) void {
    e.get(if (kind == 1) lt0 else l_res);
    e.k64(size - 1);
    e.op(W.i64_shr_u);
    if (kind == 0 or kind == 3) {
        e.get(l_cf);
        e.op(W.i64_xor);
    } else if (kind == 4) {
        e.get(l_res);
        e.k64(size - 2);
        e.op(W.i64_shr_u);
        e.op(W.i64_xor);
    }
    e.k64(1);
    e.op(W.i64_and);
    e.k64(11);
    e.op(W.i64_shl);
}

fn emitNarrowShift(e: *Emit, dst: AluDest, kind: u8, size: u8, immediate: ?u64) void {
    std.debug.assert(size == 8 or size == 16);
    // Rotates retain SZAP. A variable zero count retains all flags, so
    // materialize the incoming state before either path can reuse locals.
    if (kind >= 3 or immediate == null) exactNow(e);
    if (immediate == null) {
        e.get(cm.localGpr(state.RCX));
        e.k64(31);
        e.op(W.i64_and);
        e.tee(lt1);
        e.op(W.i64_eqz);
        e.op(W.i32_eqz);
        e.open(W.@"if", W.void_t);
    }
    getAluDest(e, dst, size);
    if (kind == 2) {
        e.k64(64 - size);
        e.op(W.i64_shl);
        e.k64(64 - size);
        e.op(W.i64_shr_s);
    }
    e.set(lt0);
    if (kind >= 3) {
        narrowCount(e, immediate);
        e.k64(size - 1);
        e.op(W.i64_and);
        e.set(lt2);
        e.get(lt0);
        e.get(lt2);
        e.op(if (kind == 3) W.i64_shl else W.i64_shr_u);
        e.get(lt0);
        e.k64(size);
        e.get(lt2);
        e.op(W.i64_sub);
        e.op(if (kind == 3) W.i64_shr_u else W.i64_shl);
        e.op(W.i64_or);
    } else {
        e.get(lt0);
        narrowCount(e, immediate);
        e.op(if (kind == 0) W.i64_shl else if (kind == 1) W.i64_shr_u else W.i64_shr_s);
    }
    e.k64(widthMask(size));
    e.op(W.i64_and);
    e.tee(l_res);
    setAluDest(e, dst, size);

    if (kind >= 3) {
        e.get(l_res);
        if (kind == 4) {
            e.k64(size - 1);
            e.op(W.i64_shr_u);
        }
    } else if (kind == 0 and immediate != null and immediate.? > size) {
        e.k64(0);
    } else {
        e.get(lt0);
        if (kind == 0) {
            e.k64(size);
            narrowCount(e, immediate);
            e.op(W.i64_sub);
            // For counts above the width, Wasm wraps this negative shift
            // to [41,63]. An 8/16-bit input then contributes zero carry.
        } else {
            narrowCount(e, immediate);
            e.k64(1);
            e.op(W.i64_sub);
        }
        e.op(W.i64_shr_u);
    }
    e.k64(1);
    e.op(W.i64_and);
    e.set(l_cf);
    e.get(cm.l_rflags);
    e.k64(~@as(u64, state.CF | state.OF));
    e.op(W.i64_and);
    e.get(l_cf);
    e.op(W.i64_or);
    if (kind != 2 and immediate != null and immediate.? == 1) {
        narrowOverflow(e, kind, size);
        e.op(W.i64_or);
    }
    e.set(cm.l_rflags);
    if (kind != 2 and immediate == null) {
        e.get(lt1);
        e.k64(1);
        e.op(W.i64_eq);
        e.open(W.@"if", W.void_t);
        e.get(cm.l_rflags);
        narrowOverflow(e, kind, size);
        e.op(W.i64_or);
        e.set(cm.l_rflags);
        e.close();
    }
    if (kind < 3) {
        if (immediate != null) {
            e.x.alu.kind = if (size == 8) .shift8 else .shift16;
            e.x.alu.cf_kept = true;
        } else {
            e.get(cm.l_rflags);
            e.k64(mask_4flags);
            e.op(W.i64_and);
            emitLogicPzs(e, size);
            e.set(cm.l_rflags);
        }
    }
    if (immediate == null) e.close();
}

fn emitShiftCnt(e: *Emit, dst_reg: u8, kind: u8, size: u8, cnt_imm: ?u64) void {
    emitShiftDest(e, .{ .gpr = dst_reg }, kind, size, cnt_imm);
}

/// SHL (kind 0), SHR, SAR, ROL or ROR (4) of a loaded size-bit value in
/// local `value`, in place, as the register forms (a count of 1 to 31 or
/// 63, or CL).
pub fn emitShiftValue(e: *Emit, value: u32, kind: u8, size: u8, cnt_imm: ?u64) void {
    emitShiftDest(e, .{ .value = value }, kind, size, cnt_imm);
}

fn emitShiftDest(e: *Emit, dst: AluDest, kind: u8, size: u8, cnt_imm: ?u64) void {
    if (size < 32) return emitNarrowShift(e, dst, kind, size, cnt_imm);
    if (kind >= 3) return emitRotate(e, dst, kind == 4, size, cnt_imm);
    const is_32 = size == 32;
    const sh_mask: u64 = if (is_32) 31 else 63;

    if (cnt_imm) |cnt| {
        const sh: u64 = cnt & sh_mask;
        getAluDest(e, dst, size);
        e.set(lt0);

        switch (kind) {
            0 => {
                e.get(lt0);
                e.k64(size - sh);
                e.op(W.i64_shr_u);
                e.k64(1);
                e.op(W.i64_and);
                e.set(l_cf);
                e.get(lt0);
                e.k64(sh);
                e.op(W.i64_shl);
            },
            1 => {
                e.get(lt0);
                e.k64(sh - 1);
                e.op(W.i64_shr_u);
                e.k64(1);
                e.op(W.i64_and);
                e.set(l_cf);
                e.get(lt0);
                e.k64(sh);
                e.op(W.i64_shr_u);
            },
            else => {
                e.get(lt0);
                e.k64(sh - 1);
                e.op(W.i64_shr_u);
                e.k64(1);
                e.op(W.i64_and);
                e.set(l_cf);
                e.get(lt0);
                if (is_32) {
                    e.op(W.i32_wrap);
                    e.k32(@intCast(sh));
                    e.op(W.i32_shr_s);
                    e.op(W.i64_ext_u);
                } else {
                    e.k64(sh);
                    e.op(W.i64_shr_s);
                }
            },
        }
        if (is_32) {
            e.k64(0xffff_ffff);
            e.op(W.i64_and);
        }
        e.tee(l_res);
        setAluDest(e, dst, size);

        e.get(cm.l_rflags);
        e.k64(mask_6flags);
        e.op(W.i64_and);
        e.get(l_cf);
        e.op(W.i64_or);
        if (sh == 1) {
            switch (kind) {
                0 => {
                    e.get(l_res);
                    e.k64(if (is_32) 31 else 63);
                    e.op(W.i64_shr_u);
                    e.k64(1);
                    e.op(W.i64_and);
                    e.get(l_cf);
                    e.op(W.i64_xor);
                    e.k64(11);
                    e.op(W.i64_shl);
                    e.op(W.i64_or);
                },
                1 => {
                    e.get(lt0);
                    e.k64(if (is_32) 31 else 63);
                    e.op(W.i64_shr_u);
                    e.k64(1);
                    e.op(W.i64_and);
                    e.k64(11);
                    e.op(W.i64_shl);
                    e.op(W.i64_or);
                },
                else => {},
            }
            emitLogicPzs(e, size);
            e.set(cm.l_rflags);
            e.x.alu.kind = .exact;
            e.x.alu.cf_kept = false;
        } else {
            e.set(cm.l_rflags);
            e.x.alu.kind = if (is_32) .logic32 else .logic64;
            e.x.alu.cf_kept = true;
        }
        return;
    }

    exactNow(e);
    if (is_32 and dst == .gpr) {
        e.get(cm.localGpr(dst.gpr));
        e.k64(0xffff_ffff);
        e.op(W.i64_and);
        e.set(cm.localGpr(dst.gpr));
    }
    e.get(cm.localGpr(state.RCX));
    e.k64(sh_mask);
    e.op(W.i64_and);
    e.tee(lt1);
    e.k64(0);
    e.op(W.i64_ne);
    e.open(W.@"if", W.void_t);

    getAluDest(e, dst, size);
    e.set(lt0);

    switch (kind) {
        0 => {
            e.get(lt0);
            e.k64(size);
            e.get(lt1);
            e.op(W.i64_sub);
            e.op(W.i64_shr_u);
            e.k64(1);
            e.op(W.i64_and);
            e.set(l_cf);
            e.get(lt0);
            e.get(lt1);
            e.op(W.i64_shl);
        },
        1 => {
            e.get(lt0);
            e.get(lt1);
            e.k64(1);
            e.op(W.i64_sub);
            e.op(W.i64_shr_u);
            e.k64(1);
            e.op(W.i64_and);
            e.set(l_cf);
            e.get(lt0);
            e.get(lt1);
            e.op(W.i64_shr_u);
        },
        else => {
            e.get(lt0);
            e.get(lt1);
            e.k64(1);
            e.op(W.i64_sub);
            e.op(W.i64_shr_u);
            e.k64(1);
            e.op(W.i64_and);
            e.set(l_cf);
            e.get(lt0);
            if (is_32) {
                e.op(W.i32_wrap);
                e.get(lt1);
                e.op(W.i32_wrap);
                e.op(W.i32_shr_s);
                e.op(W.i64_ext_u);
            } else {
                e.get(lt1);
                e.op(W.i64_shr_s);
            }
        },
    }
    if (is_32) {
        e.k64(0xffff_ffff);
        e.op(W.i64_and);
    }
    e.tee(l_res);
    setAluDest(e, dst, size);

    e.get(cm.l_rflags);
    e.k64(mask_6flags);
    e.op(W.i64_and);
    e.get(l_cf);
    e.op(W.i64_or);

    if (kind == 0) {
        e.get(l_res);
        e.k64(if (is_32) 31 else 63);
        e.op(W.i64_shr_u);
        e.k64(1);
        e.op(W.i64_and);
        e.get(l_cf);
        e.op(W.i64_xor);
        e.k64(11);
        e.op(W.i64_shl);
        e.k64(0);
        e.get(lt1);
        e.k64(1);
        e.op(W.i64_eq);
        e.op(W.select);
        e.op(W.i64_or);
    } else if (kind == 1) {
        e.get(lt0);
        e.k64(if (is_32) 31 else 63);
        e.op(W.i64_shr_u);
        e.k64(1);
        e.op(W.i64_and);
        e.k64(11);
        e.op(W.i64_shl);
        e.k64(0);
        e.get(lt1);
        e.k64(1);
        e.op(W.i64_eq);
        e.op(W.select);
        e.op(W.i64_or);
    }

    emitLogicPzs(e, size);

    e.set(cm.l_rflags);
    e.close();
}

fn emitRotate(e: *Emit, dst: AluDest, right: bool, size: u8, immediate: ?u64) void {
    // A rotate changes only CF/OF. Materialize preceding lazy arithmetic
    // flags before reusing its temporaries or overwriting the destination.
    exactNow(e);
    const narrow = size == 32;
    if (immediate) |count| {
        e.k64(count);
    } else {
        e.get(cm.localGpr(state.RCX));
        e.k64(if (narrow) 31 else 63);
        e.op(W.i64_and);
    }
    e.set(lt1);
    switch (dst) {
        .gpr => |reg| e.get(cm.localGpr(reg)),
        .value => |local| e.get(local),
    }
    if (narrow) e.op(W.i32_wrap);
    e.get(lt1);
    if (narrow) e.op(W.i32_wrap);
    e.op(if (narrow) (if (right) W.i32_rotr else W.i32_rotl) else (if (right) W.i64_rotr else W.i64_rotl));
    if (narrow) e.op(W.i64_ext_u);
    e.tee(l_res);
    switch (dst) {
        .gpr => |reg| e.set(cm.localGpr(reg)),
        .value => |local| e.set(local),
    }

    // Even a zero-count 32-bit rotate zero-extends its destination; it
    // leaves every flag unchanged. The immediate decoder folds that case.
    if (immediate == null) {
        e.get(lt1);
        e.op(W.i64_eqz);
        e.op(W.i32_eqz);
        e.open(W.@"if", W.void_t);
    }
    e.get(l_res);
    if (right) {
        e.k64(size - 1);
        e.op(W.i64_shr_u);
    }
    e.k64(1);
    e.op(W.i64_and);
    e.set(l_cf);
    e.get(cm.l_rflags);
    e.k64(~@as(u64, state.CF | state.OF));
    e.op(W.i64_and);
    e.get(l_cf);
    e.op(W.i64_or);
    e.set(cm.l_rflags);

    if (immediate == null or immediate.? == 1) {
        if (immediate == null) {
            e.get(lt1);
            e.k64(1);
            e.op(W.i64_eq);
            e.open(W.@"if", W.void_t);
        }
        e.get(l_res);
        e.k64(size - 1);
        e.op(W.i64_shr_u);
        if (right) {
            e.get(l_res);
            e.k64(size - 2);
            e.op(W.i64_shr_u);
        } else {
            e.get(l_cf);
        }
        e.op(W.i64_xor);
        e.k64(1);
        e.op(W.i64_and);
        e.k64(11);
        e.op(W.i64_shl);
        e.get(cm.l_rflags);
        e.op(W.i64_or);
        e.set(cm.l_rflags);
        if (immediate == null) e.close();
    }
    if (immediate == null) e.close();
}

/// Before INC or DEC: the current CF into l_rflags, where the op keeps it.
pub fn keepCf(e: *Emit) void {
    if (e.x.alu.kind == .dynamic) return jit.flags.carryOnly(e);
    if (!e.x.alu.cf_kept and e.x.alu.kind != .exact) {
        pushCf(e);
        e.op(W.i64_ext_u);
        e.set(lt0);
        e.get(cm.l_rflags);
        e.k64(~@as(u64, state.CF));
        e.op(W.i64_and);
        e.get(lt0);
        e.op(W.i64_or);
        e.set(cm.l_rflags);
    }
}

/// The 128-bit product of lt0 and lt1 (unsigned, or signed): the low half
/// in l_res, the high half on the stack.
fn mulWide64(e: *Emit, signed: bool) void {
    e.get(lt0);
    e.get(lt1);
    e.op(W.i64_mul);
    e.set(l_res);

    e.get(lt0);
    e.k64(0xffff_ffff);
    e.op(W.i64_and);
    e.set(lt2);
    e.get(lt0);
    e.k64(32);
    e.op(W.i64_shr_u);
    e.set(lt3);
    e.get(lt1);
    e.k64(0xffff_ffff);
    e.op(W.i64_and);
    e.set(lt4);
    e.get(lt1);
    e.k64(32);
    e.op(W.i64_shr_u);
    e.set(lt5);

    e.get(lt2);
    e.get(lt4);
    e.op(W.i64_mul);
    e.k64(32);
    e.op(W.i64_shr_u);

    e.get(lt2);
    e.get(lt5);
    e.op(W.i64_mul);
    e.tee(l_tmp);
    e.k64(0xffff_ffff);
    e.op(W.i64_and);
    e.op(W.i64_add);

    e.get(lt3);
    e.get(lt4);
    e.op(W.i64_mul);
    e.tee(l_cf);
    e.k64(0xffff_ffff);
    e.op(W.i64_and);
    e.op(W.i64_add);
    e.k64(32);
    e.op(W.i64_shr_u);

    e.get(l_tmp);
    e.k64(32);
    e.op(W.i64_shr_u);
    e.op(W.i64_add);

    e.get(l_cf);
    e.k64(32);
    e.op(W.i64_shr_u);
    e.op(W.i64_add);

    e.get(lt3);
    e.get(lt5);
    e.op(W.i64_mul);
    e.op(W.i64_add);
    if (!signed) return;
    e.get(lt0);
    e.k64(63);
    e.op(W.i64_shr_s);
    e.get(lt1);
    e.op(W.i64_and);
    e.op(W.i64_sub);

    e.get(lt1);
    e.k64(63);
    e.op(W.i64_shr_s);
    e.get(lt0);
    e.op(W.i64_and);
    e.op(W.i64_sub);
}

/// MUL or IMUL with one operand (size 32 or 64): RDX:RAX = RAX * b_local;
/// CF and OF tell whether RDX holds more than the sign or zero extension.
/// BSF (d_rev bit 4 clear) or BSR into r(d_rev & 15) from local `src`
/// (opexec.zig execBitScan): only ZF changes.
pub fn emitBitScan(e: *Emit, d_rev: u8, src: u32, size: u8) void {
    const dst = cm.localGpr(d_rev & 15);
    exactNow(e);
    e.get(src);
    if (size == 32) {
        e.k64(0xffff_ffff);
        e.op(W.i64_and);
    }
    e.tee(lt0);
    e.op(W.i64_eqz);
    e.open(W.@"if", W.void_t);
    e.get(cm.l_rflags);
    e.k64(state.ZF);
    e.op(W.i64_or);
    e.set(cm.l_rflags);
    if (size == 32) {
        e.get(dst);
        e.k64(0xffff_ffff);
        e.op(W.i64_and);
        e.set(dst);
    }
    e.op(W.@"else");
    e.get(cm.l_rflags);
    e.k64(~state.ZF);
    e.op(W.i64_and);
    e.set(cm.l_rflags);
    if (d_rev & 16 != 0) {
        e.k64(63);
        e.get(lt0);
        e.op(W.i64_clz);
        e.op(W.i64_sub);
    } else {
        e.get(lt0);
        e.op(W.i64_ctz);
    }
    e.set(dst);
    e.close();
}

/// MULX: hi_reg, lo_reg = RDX * local b_local (hi written last), flags
/// kept (made exact first: the product uses their locals).
pub fn emitMulx(e: *Emit, hi_reg: u8, lo_reg: u8, b_local: u32, size: u8) void {
    exactNow(e);
    const m = widthMask(size);
    e.get(cm.localGpr(state.RDX));
    if (size == 32) {
        e.k64(m);
        e.op(W.i64_and);
        e.get(b_local);
        e.k64(m);
        e.op(W.i64_and);
        e.op(W.i64_mul);
        e.tee(lt0);
        e.k64(m);
        e.op(W.i64_and);
        e.set(cm.localGpr(lo_reg));
        e.get(lt0);
        e.k64(32);
        e.op(W.i64_shr_u);
        e.set(cm.localGpr(hi_reg));
        return;
    }
    e.set(lt0);
    e.get(b_local);
    e.set(lt1);
    mulWide64(e, false);
    e.set(cm.l_u + 4);
    e.get(l_res);
    e.set(cm.localGpr(lo_reg));
    e.get(cm.l_u + 4);
    e.set(cm.localGpr(hi_reg));
}

pub fn emitMulAcc(e: *Emit, signed: bool, size: u8, b_local: u32) void {
    exactNow(e);
    const rax = cm.localGpr(state.RAX);
    const rdx = cm.localGpr(state.RDX);
    if (size == 32) {
        for ([_]u32{ rax, b_local }) |l| {
            e.get(l);
            if (signed) {
                e.op(W.i32_wrap);
                e.op(W.i64_ext_s);
            } else {
                e.k64(0xffff_ffff);
                e.op(W.i64_and);
            }
        }
        e.op(W.i64_mul);
        e.tee(lt0);
        e.k64(0xffff_ffff);
        e.op(W.i64_and);
        e.set(rax);
        e.get(lt0);
        e.k64(32);
        e.op(W.i64_shr_u);
        e.set(rdx);
        e.get(lt0);
        if (signed) {
            e.get(lt0);
            e.op(W.i32_wrap);
            e.op(W.i64_ext_s);
            e.op(W.i64_ne);
        } else {
            e.k64(32);
            e.op(W.i64_shr_u);
            e.k64(0);
            e.op(W.i64_ne);
        }
    } else {
        e.get(rax);
        e.set(lt0);
        e.get(b_local);
        e.set(lt1);
        mulWide64(e, signed);
        e.tee(rdx);
        if (signed) {
            e.get(l_res);
            e.k64(63);
            e.op(W.i64_shr_s);
        } else e.k64(0);
        e.op(W.i64_ne);
        e.get(l_res);
        e.set(rax);
    }
    e.op(W.i64_ext_u);
    e.set(lt2);
    e.get(cm.l_rflags);
    e.k64(~(state.CF | state.OF));
    e.op(W.i64_and);
    e.get(lt2);
    e.op(W.i32_wrap);
    e.open(W.@"if", W.i64_t);
    e.k64(state.CF | state.OF);
    e.op(W.@"else");
    e.k64(0);
    e.close();
    e.op(W.i64_or);
    e.set(cm.l_rflags);
}

/// IMUL dst, a, b: b an immediate, a GPR or (b_local) a loaded operand.
pub fn emitImulSigned(e: *Emit, dst_reg: u8, a_reg: u8, b_imm: ?u64, b_reg: u8, size: u8) void {
    emitImulFrom(e, dst_reg, a_reg, b_imm, cm.localGpr(b_reg), size);
}

pub fn emitImulFrom(e: *Emit, dst_reg: u8, a_reg: u8, b_imm: ?u64, b_local: u32, size: u8) void {
    emitImulLocal(e, dst_reg, cm.localGpr(a_reg), b_imm, b_local, size);
}

/// IMUL of local `a_local` by b_imm or local `b_local` into dst_reg.
pub fn emitImulLocal(e: *Emit, dst_reg: u8, a_local: u32, b_imm: ?u64, b_local: u32, size: u8) void {
    exactNow(e);
    if (size == 32) {
        e.get(a_local);
        e.op(W.i32_wrap);
        e.op(W.i64_ext_s);
        if (b_imm) |iv| {
            const iv32: i32 = @truncate(@as(i64, @bitCast(iv)));
            e.k64(@bitCast(@as(i64, iv32)));
        } else {
            e.get(b_local);
            e.op(W.i32_wrap);
            e.op(W.i64_ext_s);
        }
        e.op(W.i64_mul);
        e.tee(lt0);
        e.k64(0xffff_ffff);
        e.op(W.i64_and);
        e.set(cm.localGpr(dst_reg));

        e.get(cm.l_rflags);
        e.k64(~(state.CF | state.OF));
        e.op(W.i64_and);
        e.get(lt0);
        e.get(lt0);
        e.op(W.i32_wrap);
        e.op(W.i64_ext_s);
        e.op(W.i64_ne);
        e.open(W.@"if", W.i64_t);
        e.k64(state.CF | state.OF);
        e.op(W.@"else");
        e.k64(0);
        e.close();
        e.op(W.i64_or);
        e.set(cm.l_rflags);
        return;
    }

    e.get(a_local);
    e.set(lt0);
    if (b_imm) |iv| e.k64(iv) else e.get(b_local);
    e.set(lt1);

    mulWide64(e, true);
    e.get(l_res);
    e.k64(63);
    e.op(W.i64_shr_s);
    e.op(W.i64_ne);
    e.op(W.i64_ext_u);
    e.set(lt2);

    e.get(l_res);
    e.set(cm.localGpr(dst_reg));

    e.get(cm.l_rflags);
    e.k64(~(state.CF | state.OF));
    e.op(W.i64_and);
    e.get(lt2);
    e.op(W.i32_wrap);
    e.open(W.@"if", W.i64_t);
    e.k64(state.CF | state.OF);
    e.op(W.@"else");
    e.k64(0);
    e.close();
    e.op(W.i64_or);
    e.set(cm.l_rflags);
}

pub fn emit(e: *Emit, o: Op, at: At) void {
    _ = at;
    switch (o.h) {
        .nop => {},
        .mov_rr => {
            cm.getGprCode(e, o.e);
            cm.setGprSized(e, o.d, o.sz);
        },
        .mov_ri => {
            e.k64(if (o.sz == 32) (o.imm & 0xffff_ffff) else o.imm);
            if (o.sz < 32) cm.setGprSized(e, o.d, o.sz) else e.set(cm.localGpr(o.d));
        },
        .movzx_rr => {
            cm.getGprCode(e, o.e);
            e.k64(if (o.aux == 8) 0xff else 0xffff);
            e.op(W.i64_and);
            e.set(cm.localGpr(o.d));
        },
        .movsx_rr => {
            cm.getGprCode(e, o.e);
            if (o.aux == 8) {
                e.op(W.i32_wrap);
                e.k32(24);
                e.op(W.i32_shl);
                e.k32(24);
                e.op(W.i32_shr_s);
                e.op(W.i64_ext_s);
            } else if (o.aux == 16) {
                e.op(W.i32_wrap);
                e.k32(16);
                e.op(W.i32_shl);
                e.k32(16);
                e.op(W.i32_shr_s);
                e.op(W.i64_ext_s);
            } else {
                e.op(W.i32_wrap);
                e.op(W.i64_ext_s);
            }
            cm.setGprSized(e, o.d, o.sz);
        },
        .alu_rr => {
            if (o.sz == 8 and o.e >= 16) {
                cm.getGprCode(e, o.e);
                e.set(lt5);
                emitAluCore(e, @truncate(o.aux), o.sz, o.d, null, lt5);
            } else emitAluCore(e, @truncate(o.aux), o.sz, o.d, null, cm.localGpr(o.e));
        },
        .alu_ri => emitAluCore(e, @truncate(o.aux), o.sz, o.d, o.imm, 0),
        .test_rr, .test_ri => {
            getSized(e, o.d, o.sz);
            if (o.h == .test_rr) getSized(e, o.e, o.sz) else e.k64(o.imm & widthMask(o.sz));
            e.op(W.i64_and);
            e.set(l_res);
            e.x.alu.kind = aluKind(.logic, o.sz);
            e.x.alu.cf_kept = false;
        },
        .shift_ri => emitShiftCnt(e, o.d, o.aux, o.sz, o.imm),
        .shift_rc => emitShiftCnt(e, o.d, o.aux, o.sz, null),
        .imul_rr => emitImulSigned(e, o.d, o.d, null, o.e, o.sz),
        .imul_ri => emitImulSigned(e, o.d, o.e, o.imm, 0, o.sz),
        .mul_r => emitMulAcc(e, o.d != 0, o.sz, cm.localGpr(o.e)),
        .neg_not_r, .inc_dec_r => if (o.sz < 32) {
            // 8- and 16-bit registers (an 8-bit register code in d): the
            // memory forms' sequence on the register's value.
            const kind: u2 = if (o.h == .neg_not_r) (if (o.aux == 0) 2 else 3) else @intCast(o.aux);
            cm.getGprCode(e, o.d);
            e.k64(widthMask(o.sz));
            e.op(W.i64_and);
            e.set(cm.l_u);
            jit.mem.unaryLocal(e, kind, o.sz, cm.l_u, cm.l_u + 2);
            e.get(cm.l_u);
            cm.setGprSized(e, o.d, o.sz);
        } else if (o.h == .neg_not_r) emitNegNot(e, o) else emitIncDec(e, o),
        .cmov_rr => {
            e.get(cm.localGpr(o.e));
            e.get(cm.localGpr(o.d));
            cond(e, @truncate(o.aux));
            e.op(W.select);
            cm.setGprSized(e, o.d, o.sz);
        },
        .setcc_r => {
            cond(e, @truncate(o.aux));
            e.op(W.i64_ext_u);
            cm.setGpr8Code(e, o.d, lt0);
        },
        .bit_r => emitBit(e, o),
        .shd_r => emitShd(e, o),
        .bscan_r => emitBitScan(e, o.d, cm.localGpr(o.e & 15), o.sz),
        else => unreachable,
    }
}

/// SHLD/SHRD between registers (opexec.zig execShd): the flags exact.
fn emitShd(e: *Emit, o: Op) void {
    const size: u8 = o.sz;
    const m = widthMask(size);
    const shrd = o.aux & 1 != 0;
    const cl = o.aux & 2 != 0;
    const cnt = lt2;
    exactNow(e);
    if (cl) {
        e.get(cm.localGpr(state.RCX));
        e.k64(if (size == 64) 63 else 31);
        e.op(W.i64_and);
        e.tee(cnt);
        e.op(W.i64_eqz);
        e.open(W.@"if", W.void_t);
        if (size == 32) {
            e.get(cm.localGpr(o.d));
            e.k64(m);
            e.op(W.i64_and);
            e.set(cm.localGpr(o.d));
        }
        e.op(W.@"else");
    } else {
        e.k64(o.imm);
        e.set(cnt);
    }
    e.get(cm.localGpr(o.d));
    if (size == 32) {
        e.k64(m);
        e.op(W.i64_and);
    }
    e.set(lt0);
    e.get(cm.localGpr(o.e));
    if (size == 32) {
        e.k64(m);
        e.op(W.i64_and);
    }
    e.set(lt1);
    // res = dst << cnt | src >> (size - cnt) (SHRD: the shifts swapped)
    e.get(lt0);
    e.get(cnt);
    e.op(if (shrd) W.i64_shr_u else W.i64_shl);
    e.get(lt1);
    e.k64(size);
    e.get(cnt);
    e.op(W.i64_sub);
    e.op(if (shrd) W.i64_shl else W.i64_shr_u);
    e.op(W.i64_or);
    if (size == 32) {
        e.k64(m);
        e.op(W.i64_and);
    }
    e.tee(l_res);
    e.set(cm.localGpr(o.d));
    // CF: the last bit shifted out of dst
    e.get(cm.l_rflags);
    e.k64(mask_6flags);
    e.op(W.i64_and);
    e.get(lt0);
    if (shrd) {
        e.get(cnt);
        e.k64(1);
        e.op(W.i64_sub);
    } else {
        e.k64(size);
        e.get(cnt);
        e.op(W.i64_sub);
    }
    e.op(W.i64_shr_u);
    e.k64(1);
    e.op(W.i64_and);
    e.op(W.i64_or);
    // ZF, SF, PF
    e.get(l_res);
    e.op(W.i64_eqz);
    e.op(W.i64_ext_u);
    e.k64(6);
    e.op(W.i64_shl);
    e.op(W.i64_or);
    e.get(l_res);
    e.k64(size - 1);
    e.op(W.i64_shr_u);
    e.k64(7);
    e.op(W.i64_shl);
    e.op(W.i64_or);
    e.get(l_res);
    e.k64(0xff);
    e.op(W.i64_and);
    e.op(W.i64_popcnt);
    e.k64(1);
    e.op(W.i64_and);
    e.op(W.i64_eqz);
    e.op(W.i64_ext_u);
    e.k64(2);
    e.op(W.i64_shl);
    e.op(W.i64_or);
    // OF: a count of 1 that changed the sign
    if (cl or o.imm == 1) {
        e.get(lt0);
        e.get(l_res);
        e.op(W.i64_xor);
        e.k64(size - 1);
        e.op(W.i64_shr_u);
        if (cl) {
            e.get(cnt);
            e.k64(1);
            e.op(W.i64_eq);
            e.op(W.i64_ext_u);
            e.op(W.i64_and);
        }
        e.k64(11);
        e.op(W.i64_shl);
        e.op(W.i64_or);
    }
    e.set(cm.l_rflags);
    if (cl) e.close();
}

fn emitNegNot(e: *Emit, o: Op) void {
    if (o.aux == 0) {
        e.get(cm.localGpr(o.d));
        e.k64(if (o.sz == 32) 0xffff_ffff else std.math.maxInt(u64));
        e.op(W.i64_xor);
        if (o.sz == 32) {
            e.k64(0xffff_ffff);
            e.op(W.i64_and);
        }
        e.set(cm.localGpr(o.d));
    } else {
        const is_32 = o.sz == 32;
        e.k64(0);
        e.set(l_lhs);
        e.get(cm.localGpr(o.d));
        if (is_32) {
            e.k64(0xffff_ffff);
            e.op(W.i64_and);
        }
        e.set(l_rhs);
        e.k64(0);
        e.get(l_rhs);
        e.op(W.i64_sub);
        if (is_32) {
            e.k64(0xffff_ffff);
            e.op(W.i64_and);
        }
        e.tee(l_res);
        e.set(cm.localGpr(o.d));
        e.x.alu.kind = if (is_32) .sub32 else .sub64;
        e.x.alu.cf_kept = false;
    }
}

fn emitIncDec(e: *Emit, o: Op) void {
    keepCf(e);
    const is_32 = o.sz == 32;
    const is_dec = o.aux != 0;
    e.get(cm.localGpr(o.d));
    if (is_32) {
        e.k64(0xffff_ffff);
        e.op(W.i64_and);
    }
    e.set(l_lhs);
    e.k64(1);
    e.set(l_rhs);
    e.get(l_lhs);
    e.k64(1);
    e.op(if (is_dec) W.i64_sub else W.i64_add);
    if (is_32) {
        e.k64(0xffff_ffff);
        e.op(W.i64_and);
    }
    e.tee(l_res);
    e.set(cm.localGpr(o.d));
    e.x.alu.kind = if (is_32) (if (is_dec) .sub32 else .add32) else (if (is_dec) .sub64 else .add64);
    e.x.alu.cf_kept = true;
}

/// BEXTR (opexec.zig execBitSrc): (src >> start) & ((1 << len) - 1), 0
/// when start >= the size; ZF from the result, CF and OF clear.
fn emitBextr(e: *Emit, o: Op, src: u32) void {
    exactNow(e);
    const size: u64 = o.sz;
    const m = widthMask(o.sz);
    // lt0 start, lt1 length, lt2 result (src read before any write)
    e.get(cm.localGpr(o.e >> 4));
    e.set(lt1);
    e.get(lt1);
    e.k64(0xff);
    e.op(W.i64_and);
    e.set(lt0);
    e.get(lt1);
    e.k64(8);
    e.op(W.i64_shr_u);
    e.k64(0xff);
    e.op(W.i64_and);
    e.set(lt1);
    e.get(src);
    e.k64(m);
    e.op(W.i64_and);
    e.get(lt0);
    e.op(W.i64_shr_u);
    e.k64(std.math.maxInt(u64));
    e.k64(1);
    e.get(lt1);
    e.op(W.i64_shl);
    e.k64(1);
    e.op(W.i64_sub);
    e.get(lt1);
    e.k64(64);
    e.op(W.i64_ge_u);
    e.op(W.select);
    e.op(W.i64_and);
    e.k64(0);
    e.get(lt0);
    e.k64(size);
    e.op(W.i64_lt_u);
    e.op(W.select);
    e.tee(lt2);
    e.set(cm.localGpr(o.d));

    e.get(cm.l_rflags);
    e.k64(~(state.CF | state.OF | state.ZF));
    e.op(W.i64_and);
    e.get(lt2);
    e.op(W.i64_eqz);
    e.op(W.i64_ext_u);
    e.k64(6);
    e.op(W.i64_shl);
    e.op(W.i64_or);
    e.set(cm.l_rflags);
}

/// PDEP / PEXT (opexec.zig execBitSrc): a loop over the mask's set bits.
fn emitDepExt(e: *Emit, o: Op, src: u32) void {
    const bk: ops.BitKind = @enumFromInt(o.aux);
    const m = widthMask(o.sz);
    // lt0 the source, lt1 the mask left, lt2 the moving bit, lt3 the result
    e.get(cm.localGpr(o.e >> 4));
    e.k64(m);
    e.op(W.i64_and);
    e.set(lt0);
    e.get(src);
    e.k64(m);
    e.op(W.i64_and);
    e.set(lt1);
    e.k64(1);
    e.set(lt2);
    e.k64(0);
    e.set(lt3);
    e.open(W.block, W.void_t);
    e.open(W.loop, W.void_t);
    e.get(lt1);
    e.op(W.i64_eqz);
    e.op(W.br_if);
    e.uleb(1);
    e.get(lt3);
    // PDEP: the mask's lowest bit if the source's moving bit is set;
    // PEXT: the moving bit if the source has the mask's lowest bit
    if (bk == .pdep) {
        e.get(lt1);
        e.k64(0);
        e.get(lt1);
        e.op(W.i64_sub);
        e.op(W.i64_and);
        e.k64(0);
        e.get(lt0);
        e.get(lt2);
    } else {
        e.get(lt2);
        e.k64(0);
        e.get(lt0);
        e.get(lt1);
        e.k64(0);
        e.get(lt1);
        e.op(W.i64_sub);
        e.op(W.i64_and);
    }
    e.op(W.i64_and);
    e.k64(0);
    e.op(W.i64_ne);
    e.op(W.select);
    e.op(W.i64_or);
    e.set(lt3);
    e.get(lt2);
    e.k64(1);
    e.op(W.i64_shl);
    e.set(lt2);
    e.get(lt1);
    e.get(lt1);
    e.k64(1);
    e.op(W.i64_sub);
    e.op(W.i64_and);
    e.set(lt1);
    e.op(W.br);
    e.uleb(0);
    e.close();
    e.close();
    e.get(lt3);
    e.set(cm.localGpr(o.d));
}

fn emitBit(e: *Emit, o: Op) void {
    emitBitSrc(e, o, cm.localGpr(o.e & 0xf));
}

/// bit_r `o` with its r/m source in local `src` (bit_m: the memory operand).
pub fn emitBitSrc(e: *Emit, o: Op, src: u32) void {
    const bk: ops.BitKind = @enumFromInt(o.aux);
    const is_32 = o.sz == 32;
    const s1_reg: u8 = o.e >> 4;
    switch (bk) {
        .bswap => {
            e.get(cm.localGpr(o.d));
            e.set(lt0);
            if (is_32) {
                e.k64(0);
                for (0..4) |i| {
                    e.get(lt0);
                    if (i > 0) {
                        e.k64(i * 8);
                        e.op(W.i64_shr_u);
                    }
                    e.k64(0xff);
                    e.op(W.i64_and);
                    if (3 - i > 0) {
                        e.k64((3 - i) * 8);
                        e.op(W.i64_shl);
                    }
                    e.op(W.i64_or);
                }
                e.set(cm.localGpr(o.d));
            } else {
                e.k64(0);
                for (0..8) |i| {
                    e.get(lt0);
                    if (i > 0) {
                        e.k64(i * 8);
                        e.op(W.i64_shr_u);
                    }
                    e.k64(0xff);
                    e.op(W.i64_and);
                    if (7 - i > 0) {
                        e.k64((7 - i) * 8);
                        e.op(W.i64_shl);
                    }
                    e.op(W.i64_or);
                }
                e.set(cm.localGpr(o.d));
            }
        },
        .popcnt => {
            exactNow(e);
            e.get(src);
            if (is_32) {
                e.op(W.i32_wrap);
                e.op(W.i32_popcnt);
                e.op(W.i64_ext_u);
            } else {
                e.op(W.i64_popcnt);
            }
            e.tee(lt0);
            e.set(cm.localGpr(o.d));

            e.get(cm.l_rflags);
            e.k64(mask_6flags);
            e.op(W.i64_and);
            e.get(lt0);
            e.op(W.i64_eqz);
            e.op(W.i64_ext_u);
            e.k64(6);
            e.op(W.i64_shl);
            e.op(W.i64_or);
            e.set(cm.l_rflags);
        },
        .lzcnt, .tzcnt => {
            exactNow(e);
            e.get(src);
            if (is_32) {
                e.k64(0xffff_ffff);
                e.op(W.i64_and);
            }
            e.tee(lt0);
            if (is_32) {
                e.op(W.i32_wrap);
                e.op(if (bk == .lzcnt) W.i32_clz else W.i32_ctz);
                e.op(W.i64_ext_u);
            } else {
                e.op(if (bk == .lzcnt) W.i64_clz else W.i64_ctz);
            }
            e.tee(lt1);
            e.set(cm.localGpr(o.d));

            e.get(cm.l_rflags);
            e.k64(~(state.CF | state.ZF));
            e.op(W.i64_and);
            e.get(lt0);
            e.op(W.i64_eqz);
            e.op(W.i64_ext_u);
            e.op(W.i64_or);
            e.get(lt1);
            e.op(W.i64_eqz);
            e.op(W.i64_ext_u);
            e.k64(6);
            e.op(W.i64_shl);
            e.op(W.i64_or);
            e.set(cm.l_rflags);
        },
        .andn => {
            exactNow(e);
            e.get(cm.localGpr(s1_reg));
            e.k64(std.math.maxInt(u64));
            e.op(W.i64_xor);
            e.get(src);
            e.op(W.i64_and);
            if (is_32) {
                e.k64(0xffff_ffff);
                e.op(W.i64_and);
            }
            e.tee(lt0);
            e.set(cm.localGpr(o.d));

            e.get(cm.l_rflags);
            e.k64(~(state.CF | state.OF | state.ZF | state.SF));
            e.op(W.i64_and);
            e.get(lt0);
            e.op(W.i64_eqz);
            e.op(W.i64_ext_u);
            e.k64(6);
            e.op(W.i64_shl);
            e.op(W.i64_or);
            e.get(lt0);
            e.k64(if (is_32) 24 else 56);
            e.op(W.i64_shr_u);
            e.k64(0x80);
            e.op(W.i64_and);
            e.op(W.i64_or);
            e.set(cm.l_rflags);
        },
        .mulx => emitMulx(e, o.d, o.e >> 4, src, o.sz),
        .bextr => emitBextr(e, o, src),
        .pdep, .pext => emitDepExt(e, o, src),
        .bzhi => {
            // res = src & (index < size ? (1 << index) - 1 : ~0), CF when
            // index >= size (opexec.zig execBit).
            exactNow(e);
            e.get(cm.localGpr(s1_reg));
            e.k64(0xff);
            e.op(W.i64_and);
            e.set(lt0);
            e.get(src);
            e.k64(1);
            e.get(lt0);
            e.op(W.i64_shl);
            e.k64(1);
            e.op(W.i64_sub);
            e.k64(std.math.maxInt(u64));
            e.get(lt0);
            e.k64(if (is_32) 32 else 64);
            e.op(W.i64_lt_u);
            e.op(W.select);
            e.op(W.i64_and);
            if (is_32) {
                e.k64(0xffff_ffff);
                e.op(W.i64_and);
            }
            e.tee(lt1);
            e.set(cm.localGpr(o.d));

            e.get(cm.l_rflags);
            e.k64(~(state.CF | state.OF | state.ZF | state.SF));
            e.op(W.i64_and);
            e.get(lt0);
            e.k64(if (is_32) 32 else 64);
            e.op(W.i64_ge_u);
            e.op(W.i64_ext_u);
            e.op(W.i64_or);
            e.get(lt1);
            e.op(W.i64_eqz);
            e.op(W.i64_ext_u);
            e.k64(6);
            e.op(W.i64_shl);
            e.op(W.i64_or);
            e.get(lt1);
            e.k64(if (is_32) 24 else 56);
            e.op(W.i64_shr_u);
            e.k64(0x80);
            e.op(W.i64_and);
            e.op(W.i64_or);
            e.set(cm.l_rflags);
        },
        .shlx, .shrx, .sarx => {
            e.get(src);
            if (is_32) {
                e.op(W.i32_wrap);
                e.get(cm.localGpr(s1_reg));
                e.op(W.i32_wrap);
                e.op(if (bk == .shlx) W.i32_shl else if (bk == .shrx) W.i32_shr_u else W.i32_shr_s);
                e.op(W.i64_ext_u);
            } else {
                e.get(cm.localGpr(s1_reg));
                e.op(if (bk == .shlx) W.i64_shl else if (bk == .shrx) W.i64_shr_u else W.i64_shr_s);
            }
            e.set(cm.localGpr(o.d));
        },
        .rorx => {
            e.get(src);
            if (is_32) {
                e.op(W.i32_wrap);
                e.k32(@intCast(o.imm & 31));
                e.op(W.i32_rotr);
                e.op(W.i64_ext_u);
            } else {
                e.k64(o.imm & 63);
                e.op(W.i64_rotr);
            }
            e.set(cm.localGpr(o.d));
        },
        .blsi, .blsmsk, .blsr => {
            exactNow(e);
            e.get(src);
            if (is_32) {
                e.k64(0xffff_ffff);
                e.op(W.i64_and);
            }
            e.tee(lt0);
            if (bk == .blsr) {
                e.get(lt0);
                e.k64(1);
                e.op(W.i64_sub);
                e.op(W.i64_and);
            } else if (bk == .blsmsk) {
                e.get(lt0);
                e.k64(1);
                e.op(W.i64_sub);
                e.op(W.i64_xor);
            } else {
                e.k64(0);
                e.get(lt0);
                e.op(W.i64_sub);
                e.op(W.i64_and);
            }
            if (is_32) {
                e.k64(0xffff_ffff);
                e.op(W.i64_and);
            }
            e.tee(lt1);
            e.set(cm.localGpr(o.d));

            e.get(cm.l_rflags);
            e.k64(~(state.CF | state.OF | state.ZF | state.SF));
            e.op(W.i64_and);
            e.get(lt0);
            e.op(if (bk == .blsi) W.i64_eqz else W.i64_eqz);
            if (bk == .blsi) e.op(W.i32_eqz);
            e.op(W.i64_ext_u);
            e.op(W.i64_or);
            e.get(lt1);
            e.op(W.i64_eqz);
            e.op(W.i64_ext_u);
            e.k64(6);
            e.op(W.i64_shl);
            e.op(W.i64_or);
            e.get(lt1);
            e.k64(if (is_32) 24 else 56);
            e.op(W.i64_shr_u);
            e.k64(0x80);
            e.op(W.i64_and);
            e.op(W.i64_or);
            e.set(cm.l_rflags);
        },
    }
}
