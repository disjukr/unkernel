// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Pooya Parsa
//
// x87 instructions in compiled code. They stay generic ops in the decoded
// tier (the reference executor runs them from their packed decode); compiled
// code recognises their forms from that packing (`form`) and runs them
// without the generic call's fetch, decode and dispatch:
//
// - Every non-control form first tests that all six x87 exceptions are
//   masked (none can then be pending: no #MF, no precise rollback, ES and B
//   stay clear); else it hands back, and the decoded tier runs the
//   reference. The test is made once per member until something may change
//   FCW (a generic op, FLDCW).
// - A memory operand's checks (segment, alignment, TLB) come next and hand
//   back before anything changes, as other memory ops'.
// - The operation itself is inline integer code on the x87 state in memory
//   for the hot forms (`fast`), with exact results for every value the fast
//   path accepts; anything else (special operands, stack faults, other
//   precision or rounding where the fast path needs them) and all other
//   forms call opexec.jitX87, which runs the reference's own code for the
//   form (x87.memData, x87.regOp) on the operand's host address.
// - Then FIP, FOP and FDP are written as the reference writes them.
//
// The control forms FNSTSW, FNSTCW, FLDCW and FNCLEX are inline in full. The
// environment, save, BCD and FNINIT forms stay generic.
const std = @import("std");
const ops = @import("../ops.zig");
const state = @import("../state.zig");
const x87 = @import("../x87.zig");
const opexec = @import("../opexec.zig");
const jc = @import("../../emu/jitcore.zig");
const jit = @import("emit.zig");
const cm = @import("common.zig");
const Op = ops.Op;
const Use = jit.Use;
const Emit = jit.Emit;
const At = jit.At;
const W = jc.W;

pub const Ext = struct {
    /// This member has tested FCW's exception masks on its main path, and
    /// nothing since may have changed them.
    masked: bool = false,
};

const R = state.Regs;
const cw_off: u64 = @offsetOf(R, "fpu_cw");
const sw_off: u64 = @offsetOf(R, "fpu_sw");
const tw_off: u64 = @offsetOf(R, "fpu_tw");
const fop_off: u64 = @offsetOf(R, "fpu_fop");
const fip_off: u64 = @offsetOf(R, "fpu_rip");
const fdp_off: u64 = @offsetOf(R, "fpu_rdp");
const st_off: u64 = @offsetOf(R, "st");

comptime {
    std.debug.assert(@sizeOf(state.StReg) == 16 and @offsetOf(state.StReg, "sig") == 0 and @offsetOf(state.StReg, "exp") == 8);
}

const l_host = cm.l_u;
const l_sw = cm.l_u + 1;
const l_cw = cm.l_u + 2;

pub const Kind = enum {
    /// a register form, through opexec.jitX87
    reg,
    /// a memory form of x87.isMemoryData, through opexec.jitX87
    mem,
    fnstsw_ax,
    fnstsw_m,
    fnstcw_m,
    fldcw_m,
    fnclex,
};

pub const Form = struct {
    kind: Kind,
    op: u8,
    modrm: u8,
    /// memory operand bytes
    size: u8 = 0,
    write: bool = false,
    /// FCOMI, FUCOMI and their popping forms write ZF, PF, CF, OF, SF, AF;
    /// FCMOVcc reads the flags.
    flags_write: bool = false,
    flags_read: bool = false,
};

fn memSize(op: u8, reg: u3) u8 {
    return switch (op) {
        0xd8, 0xda, 0xd9 => 4,
        0xdc => 8,
        0xde => 2,
        0xdb => if (reg <= 3) 4 else 10,
        0xdd => 8,
        0xdf => if (reg <= 3) 2 else 8,
        else => unreachable,
    };
}

fn memWrites(op: u8, reg: u3) bool {
    return switch (op) {
        0xd9 => reg == 2 or reg == 3,
        0xdb, 0xdf => reg == 1 or reg == 2 or reg == 3 or reg == 7,
        0xdd => reg >= 1 and reg <= 3,
        else => false,
    };
}

/// The instruction a generic op packs, if it is an x87 form compiled code
/// runs (its displacement and immediate read as zero).
fn packedInsn(o: Op) ?@import("../decode.zig").Insn {
    if (o.h != .generic) return null;
    const zero: [16]u8 = @splat(0);
    const insn = ops.unpackGeneric(o, &zero) orelse return null;
    if (insn.is_vex or insn.map != .one or insn.op < 0xd8 or insn.op > 0xdf or !insn.has_modrm or insn.p_lock) return null;
    return insn;
}

pub fn form(o: Op) ?Form {
    const insn = packedInsn(o) orelse return null;
    const op = insn.op;
    const modrm = insn.modrm;
    const reg: u3 = @truncate(modrm >> 3);
    if (insn.isReg()) {
        if (!x87.validRegister(op, modrm)) return null;
        if (op == 0xdf and modrm == 0xe0) return .{ .kind = .fnstsw_ax, .op = op, .modrm = modrm };
        if (op == 0xdb and modrm == 0xe2) return .{ .kind = .fnclex, .op = op, .modrm = modrm };
        if (x87.controlRegister(op, modrm)) return null;
        return .{
            .kind = .reg,
            .op = op,
            .modrm = modrm,
            .flags_write = (op == 0xdb or op == 0xdf) and (reg == 5 or reg == 6),
            .flags_read = (op == 0xda or op == 0xdb) and reg <= 3,
        };
    }
    // (FS and GS: FDP is not the operand's linear address)
    if (insn.addr_size == 16 or insn.seg == 5 or insn.seg == 6) return null;
    _ = ops.memOperand(insn, 0) orelse return null;
    if (x87.isMemoryData(op, reg)) return .{ .kind = .mem, .op = op, .modrm = modrm, .size = memSize(op, reg), .write = memWrites(op, reg) };
    if (op == 0xd9 and reg == 5) return .{ .kind = .fldcw_m, .op = op, .modrm = modrm, .size = 2 };
    if (op == 0xd9 and reg == 7) return .{ .kind = .fnstcw_m, .op = op, .modrm = modrm, .size = 2, .write = true };
    if (op == 0xdd and reg == 7) return .{ .kind = .fnstsw_m, .op = op, .modrm = modrm, .size = 2, .write = true };
    return null;
}

pub fn usage(o: Op) ?Use {
    const f = form(o) orelse return null;
    if (f.size != 0) {
        const insn = packedInsn(o).?;
        // A memory operand may hand back, and its alignment check reads AC.
        return jit.mem.memAddrUse(ops.memOperand(insn, 0).?).with(.{ .flags_read = true });
    }
    return switch (f.kind) {
        .fnstsw_ax => .{ .read = cm.xbit(state.RAX), .write = cm.xbit(state.RAX) },
        else => .{ .flags_read = f.flags_read or f.flags_write, .flags_write = f.flags_write },
    };
}

pub fn beginMember(e: *Emit) void {
    e.x.x87 = .{};
}

/// After a generic op, which may have changed FCW.
pub fn cwChanged(e: *Emit) void {
    e.x.x87.masked = false;
}

fn base(e: *Emit) void {
    e.get(jc.l_x);
    e.addr();
}

/// Hand back unless every x87 exception is masked.
fn guard(e: *Emit, at: At) void {
    if (e.x.x87.masked) return;
    base(e);
    e.mem(W.i64_load16_u, 1, cw_off);
    e.k64(0x3f);
    e.op(W.i64_and);
    e.k64(0x3f);
    e.op(W.i64_ne);
    e.open(W.@"if", W.void_t);
    e.handBack(at.k, at.pc);
    e.close();
    e.x.x87.masked = true;
}

/// l_sw: ES and B set exactly when an unmasked exception is pending under
/// the control word in `cw` (what `exec` does after a control form).
fn errorSummary(e: *Emit, cw: u32) void {
    e.get(l_sw);
    e.k64(0xffff & ~@as(u64, 0x8080));
    e.op(W.i64_and);
    e.get(l_sw);
    e.get(cw);
    e.k64(~@as(u64, 0));
    e.op(W.i64_xor);
    e.op(W.i64_and);
    e.k64(0x3f);
    e.op(W.i64_and);
    e.k64(0);
    e.op(W.i64_ne);
    e.op(W.i64_ext_u);
    e.k64(0x8080);
    e.op(W.i64_mul);
    e.op(W.i64_or);
    e.set(l_sw);
}

fn loadField(e: *Emit, off: u64, l: u32) void {
    base(e);
    e.mem(W.i64_load16_u, 1, off);
    e.set(l);
}

fn storeField(e: *Emit, off: u64, l: u32) void {
    base(e);
    e.get(l);
    e.mem(W.i64_store16, 1, off);
}

/// The operand's checks; its host address in l_host (l_va its linear
/// address, which FDP takes).
fn operand(e: *Emit, mo: Op, at: At, f: Form) void {
    const off = if (f.write) jit.mem.storeOperand(e, mo, at, f.size) else jit.mem.vecOperand(e, mo, at, f.size, 0);
    if (e.mem32) e.op(W.i64_ext_u);
    if (off != 0) {
        e.k64(off);
        e.op(W.i64_add);
    }
    e.set(l_host);
}

/// FIP, FOP and FDP, as `exec` writes them after a non-control form.
fn pointers(e: *Emit, at: At, f: Form) void {
    var fip = jit.branch.stripKey(at.pc);
    if (e.x.is_compat) fip &= 0xffff_ffff;
    base(e);
    e.k64(fip);
    e.mem(W.i64_store, 3, fip_off);
    base(e);
    e.k64((@as(u64, f.op & 7) << 8) | f.modrm);
    e.mem(W.i64_store16, 1, fop_off);
    if (f.size != 0) {
        base(e);
        e.get(cm.l_va);
        e.mem(W.i64_store, 3, fdp_off);
    }
}

/// opexec.jitX87 for form `f` (its operand's host address in l_host).
fn call(e: *Emit, at: At, f: Form) void {
    e.get(jc.l_x);
    e.get(jc.l_cpu);
    e.k64(@as(u64, f.op) | (@as(u64, f.modrm) << 8));
    if (f.size != 0) e.get(l_host) else e.k64(0);
    e.callTable(@intFromPtr(&opexec.jitX87));
    e.op(W.i64_eqz);
    e.op(W.i32_eqz);
    e.open(W.@"if", W.void_t);
    e.handBack(at.k, at.pc);
    e.close();
}

pub fn emit(e: *Emit, o: Op, at: At, f: Form, raw: [*]const u8) void {
    const insn = ops.unpackGeneric(o, raw).?;
    var next = jit.branch.stripKey(jit.nextPc(o, at.pc));
    if (e.x.is_compat) next &= 0xffff_ffff;
    const mo: Op = if (f.size != 0) ops.memOperand(insn, next).? else undefined;
    switch (f.kind) {
        .fnstsw_ax => {
            loadField(e, sw_off, l_sw);
            e.get(l_sw);
            cm.setGprSized(e, state.RAX, 16);
            loadField(e, cw_off, l_cw);
            errorSummary(e, l_cw);
            storeField(e, sw_off, l_sw);
        },
        .fnstsw_m, .fnstcw_m => {
            operand(e, mo, at, f);
            loadField(e, sw_off, l_sw);
            loadField(e, cw_off, l_cw);
            e.get(l_host);
            e.addr();
            e.get(if (f.kind == .fnstsw_m) l_sw else l_cw);
            e.mem(W.i64_store16, 0, 0);
            errorSummary(e, l_cw);
            storeField(e, sw_off, l_sw);
        },
        .fldcw_m => {
            guard(e, at);
            operand(e, mo, at, f);
            e.get(l_host);
            e.addr();
            e.mem(W.i64_load16_u, 0, 0);
            e.k64(0x1f3f);
            e.op(W.i64_and);
            e.k64(0x40);
            e.op(W.i64_or);
            e.set(l_cw);
            storeField(e, cw_off, l_cw);
            loadField(e, sw_off, l_sw);
            errorSummary(e, l_cw);
            storeField(e, sw_off, l_sw);
            e.x.x87.masked = false;
        },
        .fnclex => {
            loadField(e, sw_off, l_sw);
            e.get(l_sw);
            e.k64(0x7f00);
            e.op(W.i64_and);
            e.set(l_sw);
            storeField(e, sw_off, l_sw);
        },
        .reg, .mem => {
            guard(e, at);
            if (f.size != 0) operand(e, mo, at, f);
            if (f.flags_read or f.flags_write) {
                // The reference reads and writes RFLAGS in memory.
                jit.alu.exactNow(e);
                base(e);
                e.get(cm.l_rflags);
                e.mem(W.i64_store, 3, cm.rflags_off);
            }
            call(e, at, f);
            if (f.flags_write) {
                base(e);
                e.mem(W.i64_load, 3, cm.rflags_off);
                e.set(cm.l_rflags);
            }
            pointers(e, at, f);
        },
    }
    if (at.k + 1 == at.b.n) e.exit(jit.nextPc(o, at.pc), jc.code_done);
}
