// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Jeremy Su
// Copyright (C) 2026 Gabriel Pérez
const std = @import("std");
const ops = @import("../ops.zig");
const state = @import("../state.zig");
const jc = @import("../../emu/jitcore.zig");
const jit = @import("emit.zig");
const cm = @import("common.zig");
const vec = @import("vec.zig");
const Op = ops.Op;
const H = ops.H;
const Use = jit.Use;
const Emit = jit.Emit;
const At = jit.At;
const W = jc.W;

pub const kinds = [_]H{
    .lea_m,
    .load_u,
    .load_s,
    .store_r,
    .store_i,
    .push_r,
    .pop_r,
    .load_v,
    .store_v,
    .alu_m,
    .alu_mem,
};

pub const Ext = struct {};

const lt0 = cm.l_mem;

pub fn supported(o: Op) bool {
    return switch (o.h) {
        .lea_m, .load_u, .load_s, .store_r, .store_i, .push_r, .pop_r, .alu_m, .alu_mem => true,
        .load_v, .store_v => true,
        else => false,
    };
}

pub fn memAddrUse(o: Op) Use {
    var rb: u16 = 0;
    const base_code: u8 = o.e & 0x1f;
    const idx_code: u8 = o.aux & 0x1f;
    if (base_code < 16) rb |= cm.xbit(base_code);
    if (idx_code < 16) rb |= cm.xbit(idx_code);
    return .{
        .read = rb,
        .fs_read = (o.aux & 0x20) != 0,
    };
}

/// Read a scalar operand without changing any architectural register or
/// flags. A failed check hands back before the instruction executes.
pub fn loadScalar(e: *Emit, o: Op, at: At, size: u64) void {
    emitVaRaw(e, o, cm.l_va);
    segmentCheck(e, at, memorySegment(o), size, false);
    alignmentCheck(e, at, size);
    e.tlbCheck(at.k, at.pc, jc.tlb_r_off, size);
    e.mem(switch (size) {
        1 => W.i64_load8_u,
        2 => W.i64_load16_u,
        4 => W.i64_load32_u,
        else => W.i64_load,
    }, 0, 0);
}

pub fn usage(o: Op) Use {
    return switch (o.h) {
        .lea_m => memAddrUse(o).with(.{ .write = cm.xbit(o.d) }),
        .load_u, .load_s => memAddrUse(o).with(.{ .write = cm.xbit(o.d), .flags_read = true }),
        .store_r => memAddrUse(o).with(.{ .read = cm.gprCodeBit(o.d), .flags_read = true }),
        .store_i => memAddrUse(o).with(.{ .flags_read = true }),
        .push_r => .{ .read = cm.xbit(o.d) | cm.xbit(state.RSP), .write = cm.xbit(state.RSP), .flags_read = true },
        .pop_r => .{ .read = cm.xbit(state.RSP), .write = cm.xbit(state.RSP) | cm.xbit(o.d), .flags_read = true },
        .load_v => memAddrUse(o).with(.{
            .vwrite = cm.vbit(o.d),
            .vread = if ((o.sz & 0x40) != 0) cm.vbit(o.d) else 0,
            .flags_read = (o.sz & 0x0f) == 4 or (o.sz & 0x0f) == 8,
        }),
        .store_v => memAddrUse(o).with(.{ .vread = cm.vbit(o.d), .flags_read = (o.sz & 0x3f) == 4 or (o.sz & 0x3f) == 8 }),
        .alu_m => memAddrUse(o).with(.{
            .read = cm.gprCodeBit(o.d & 31),
            .write = if (o.d >> 5 == 7) 0 else cm.gprCodeBit(o.d & 31),
            // A fault must expose the flags preceding the load, including
            // a preceding lazy producer even when this op overwrites them.
            .flags_read = true,
            .flags_write = true,
        }),
        .alu_mem => memAddrUse(o).with(.{
            .read = if (o.aux & 0x80 != 0) 0 else cm.gprCodeBit(o.d & 31),
            .flags_read = true,
            .flags_write = true,
        }),
        else => unreachable,
    };
}

pub fn beginMember(e: *Emit, o: []const Op) void {
    _ = .{ e, o };
}

pub fn sync(e: *Emit) void {
    _ = e;
}

fn memorySegment(o: Op) u8 {
    if (o.h == .lea_m) return 0;
    if ((o.aux & 0x20) != 0) return 5;
    const base = o.e & 0x1f;
    return if (base == 4 or base == 5 or base == 12 or base == 13) 3 else 4;
}

fn segmentField(e: *Emit, comptime field: []const u8, slot: u8) void {
    e.get(jc.l_x);
    e.addr();
    e.mem(W.i64_load32_u, 2, @offsetOf(state.Regs, field) + @as(u64, slot) * 4);
}

// Keep ordinary accesses compiled. Only an actual protection violation returns
// to the decoded executor, which constructs the precise architectural fault.
pub fn alignmentCheck(e: *Emit, at: At, size: u64) void {
    if (size <= 1) return;
    e.get(cm.l_rflags);
    e.k64(0x40000);
    e.op(W.i64_and);
    e.k64(0);
    e.op(W.i64_ne);
    e.get(cm.l_va);
    e.k64(size - 1);
    e.op(W.i64_and);
    e.k64(0);
    e.op(W.i64_ne);
    e.op(W.i32_and);
    e.open(W.@"if", W.void_t);
    e.handBack(at.k, at.pc);
    e.close();
}

pub fn segmentCheck(e: *Emit, at: At, segment: u8, size: u64, writing: bool) void {
    if (!e.x.is_compat or segment == 0) return;
    const attr = cm.l_mem + 1;
    const offset = cm.l_mem + 2;
    const limit = cm.l_mem + 3;
    segmentField(e, "seg_attr", segment - 1);
    e.set(attr);
    e.get(cm.l_va);
    if (segment <= 4) segmentField(e, "seg_base", segment - 1) else {
        e.get(jc.l_x);
        e.addr();
        e.mem(W.i64_load, 3, if (segment == 5) @offsetOf(state.Regs, "fs_base") else @offsetOf(state.Regs, "gs_base"));
    }
    e.op(W.i64_sub);
    e.k64(0xffff_ffff);
    e.op(W.i64_and);
    e.set(offset);
    segmentField(e, "seg_limit", segment - 1);
    e.set(limit);
    e.get(attr);
    e.k64(0x8000);
    e.op(W.i64_and);
    e.k64(0);
    e.op(W.i64_ne);
    e.get(attr);
    e.k64(0xa00);
    e.op(W.i64_and);
    e.k64(if (writing) 0x200 else 0x800);
    e.op(if (writing) W.i64_eq else W.i64_ne);
    e.op(W.i32_and);
    // Expand-down data descriptors require offset > limit. Ordinary segments
    // only require the final byte to remain within their limit.
    e.get(offset);
    e.get(limit);
    e.op(W.i64_gt_u);
    e.k32(1);
    e.get(attr);
    e.k64(0xc00);
    e.op(W.i64_and);
    e.k64(0x400);
    e.op(W.i64_eq);
    e.op(W.select);
    e.op(W.i32_and);
    e.get(offset);
    e.k64(size - 1);
    e.op(W.i64_add);
    e.k64(0xffff_ffff);
    e.k64(0xffff);
    e.get(attr);
    e.k64(0x400000);
    e.op(W.i64_and);
    e.k64(0);
    e.op(W.i64_ne);
    e.op(W.select);
    e.get(limit);
    e.get(attr);
    e.k64(0xc00);
    e.op(W.i64_and);
    e.k64(0x400);
    e.op(W.i64_eq);
    e.op(W.select);
    e.op(W.i64_le_u);
    e.op(W.i32_and);
    e.op(W.i32_eqz);
    e.open(W.@"if", W.void_t);
    e.handBack(at.k, at.pc);
    e.close();
}

pub fn emitStackVa(e: *Emit, delta: i64) void {
    e.get(cm.localGpr(state.RSP));
    if (delta != 0) {
        e.k64(@bitCast(delta));
        e.op(W.i64_add);
    }
    if (e.x.is_compat) {
        e.k64(0xffff_ffff);
        e.op(W.i64_and);
        segmentField(e, "seg_base", 2);
        e.op(W.i64_add);
        e.k64(0xffff_ffff);
        e.op(W.i64_and);
    }
    e.set(cm.l_va);
}

pub fn advanceStack(e: *Emit, delta: i64) void {
    e.get(cm.localGpr(state.RSP));
    e.k64(@bitCast(delta));
    e.op(W.i64_add);
    if (e.x.is_compat) {
        e.k64(0xffff_ffff);
        e.op(W.i64_and);
    }
    e.set(cm.localGpr(state.RSP));
}

pub fn emitVaRaw(e: *Emit, o: Op, dest_local: u32) void {
    const base_code: u8 = o.e & 0x1f;
    const scale: u6 = @truncate((o.e >> 5) & 3);
    const addr32 = (o.e & 0x80) != 0;
    const idx_code: u8 = o.aux & 0x1f;
    const fs_seg = (o.aux & 0x20) != 0;

    var has_term = false;
    if (base_code < 16) {
        e.get(cm.localGpr(base_code));
        if (addr32) {
            e.k64(0xffff_ffff);
            e.op(W.i64_and);
        }
        has_term = true;
    }
    if (idx_code < 16) {
        e.get(cm.localGpr(idx_code));
        if (addr32) {
            e.k64(0xffff_ffff);
            e.op(W.i64_and);
        }
        if (scale != 0) {
            e.k64(scale);
            e.op(W.i64_shl);
        }
        if (has_term) e.op(W.i64_add);
        has_term = true;
    }
    if (o.imm != 0 or !has_term) {
        e.k64(o.imm);
        if (has_term) e.op(W.i64_add);
        has_term = true;
    }
    if (addr32) {
        e.k64(0xffff_ffff);
        e.op(W.i64_and);
    }
    if (fs_seg) {
        e.get(cm.l_fsbase);
        e.op(W.i64_add);
    }
    if (e.x.is_compat) {
        const segment = memorySegment(o);
        if (segment != 0 and segment <= 4) {
            segmentField(e, "seg_base", segment - 1);
            e.op(W.i64_add);
        }
        e.k64(0xffff_ffff);
        e.op(W.i64_and);
    }
    e.set(dest_local);
}

pub fn emit(e: *Emit, o: Op, at: At) void {
    switch (o.h) {
        .lea_m => {
            var lea_o = o;
            lea_o.aux &= ~@as(u8, 0x20);
            emitVaRaw(e, lea_o, lt0);
            e.get(lt0);
            cm.setGprSized(e, o.d, o.sz);
        },
        .load_u, .load_s => {
            const wlog: u2 = @truncate(o.aux >> 6);
            const size_bytes: u64 = @as(u64, 1) << wlog;
            emitVaRaw(e, o, cm.l_va);
            segmentCheck(e, at, memorySegment(o), size_bytes, false);
            alignmentCheck(e, at, size_bytes);
            e.tlbCheck(at.k, at.pc, jc.tlb_r_off, size_bytes);
            if (o.h == .load_u) {
                switch (wlog) {
                    0 => e.mem(W.i64_load8_u, 0, 0),
                    1 => e.mem(W.i64_load16_u, 0, 0),
                    2 => e.mem(W.i64_load32_u, 0, 0),
                    3 => e.mem(W.i64_load, 0, 0),
                }
            } else {
                switch (wlog) {
                    0 => e.mem(W.i64_load8_s, 0, 0),
                    1 => e.mem(W.i64_load16_s, 0, 0),
                    2 => e.mem(W.i64_load32_s, 0, 0),
                    3 => e.mem(W.i64_load, 0, 0),
                }
            }
            cm.setGprSized(e, o.d, o.sz);
        },
        .alu_m => {
            const size: u64 = o.sz >> 3;
            loadScalar(e, o, at, size);
            e.set(lt0);
            jit.alu.emitAluCore(e, @truncate(o.d >> 5), o.sz, o.d & 31, null, lt0);
        },
        .alu_mem => {
            const size: u64 = o.sz >> 3;
            const kind: u3 = @truncate(o.d >> 5);
            const test_only = o.aux & 0x40 != 0;
            const write = !test_only and kind != 7;
            const address = ops.aluMemAddress(o, jit.branch.stripKey(at.pc) +% o.len, e.x.is_compat);
            const value = cm.l_u;
            const pointer = cm.l_u + 1;
            const rhs = cm.l_u + 2;
            // Read faults precede write protection and #AC checks, just as
            // in the reference executor. Keep the loaded value outside the
            // segment check's scratch locals; do not change flags yet.
            loadScalar(e, address, at, size);
            e.set(value);
            if (write) {
                segmentCheck(e, at, memorySegment(o), size, true);
                e.tlbCheck(at.k, at.pc, jc.tlb_w_off, size);
                if (e.mem32) e.op(W.i64_ext_u);
                e.set(pointer);
            }
            const immediate: ?u64 = if (o.aux & 0x80 != 0) ops.memoryImmediate(o) else null;
            if (immediate == null) {
                cm.getGprCode(e, o.d & 31);
                e.set(rhs);
            }
            jit.alu.emitAluValue(e, kind, o.sz, value, immediate, rhs);
            if (write) {
                e.get(pointer);
                e.addr();
                e.get(value);
                e.mem(switch (size) {
                    1 => W.i64_store8,
                    2 => W.i64_store16,
                    4 => W.i64_store32,
                    else => W.i64_store,
                }, 0, 0);
            }
        },
        .store_r => {
            const wlog: u2 = @truncate(o.aux >> 6);
            const size_bytes: u64 = @as(u64, 1) << wlog;
            emitVaRaw(e, o, cm.l_va);
            segmentCheck(e, at, memorySegment(o), size_bytes, true);
            alignmentCheck(e, at, size_bytes);
            e.tlbCheck(at.k, at.pc, jc.tlb_w_off, size_bytes);
            cm.getGprCode(e, o.d);
            switch (wlog) {
                0 => e.mem(W.i64_store8, 0, 0),
                1 => e.mem(W.i64_store16, 0, 0),
                2 => e.mem(W.i64_store32, 0, 0),
                3 => e.mem(W.i64_store, 0, 0),
            }
        },
        .store_i => {
            const size: u64 = o.sz >> 3;
            const address = ops.immediateMemAddress(o, jit.branch.stripKey(at.pc) +% o.len, e.x.is_compat);
            emitVaRaw(e, address, cm.l_va);
            segmentCheck(e, at, memorySegment(address), size, true);
            alignmentCheck(e, at, size);
            e.tlbCheck(at.k, at.pc, jc.tlb_w_off, size);
            e.k64(ops.memoryImmediate(o));
            e.mem(switch (size) {
                1 => W.i64_store8,
                2 => W.i64_store16,
                4 => W.i64_store32,
                else => W.i64_store,
            }, 0, 0);
        },
        .push_r => {
            const step: u64 = o.sz >> 3;
            emitStackVa(e, -@as(i64, @intCast(step)));
            segmentCheck(e, at, 3, step, true);
            alignmentCheck(e, at, step);
            e.tlbCheck(at.k, at.pc, jc.tlb_w_off, step);
            e.get(cm.localGpr(o.d));
            if (o.sz == 32) e.mem(W.i64_store32, 0, 0) else e.mem(W.i64_store, 0, 0);
            advanceStack(e, -@as(i64, @intCast(step)));
        },
        .pop_r => {
            const step: u64 = o.sz >> 3;
            emitStackVa(e, 0);
            segmentCheck(e, at, 3, step, false);
            alignmentCheck(e, at, step);
            e.tlbCheck(at.k, at.pc, jc.tlb_r_off, step);
            if (o.sz == 32) e.mem(W.i64_load32_u, 0, 0) else e.mem(W.i64_load, 0, 0);
            e.set(lt0);
            advanceStack(e, @intCast(step));
            e.get(lt0);
            cm.setGprSized(e, o.d, o.sz);
        },
        .load_v => {
            const is_vex = (o.sz & 0x80) != 0;
            const is_256 = (o.sz & 0x3f) == 32;
            const aligned = (o.aux & 0x80) != 0;
            const nsc: u64 = o.sz & 0x0f;
            if (nsc == 4 or nsc == 8) {
                // movss / movsd load: lane 0 from memory, the rest of the xmm register zero
                emitVaRaw(e, o, cm.l_va);
                segmentCheck(e, at, memorySegment(o), nsc, false);
                alignmentCheck(e, at, nsc);
                e.tlbCheck(at.k, at.pc, jc.tlb_r_off, nsc);
                if (e.mem32) e.op(W.i64_ext_u);
                e.set(lt0);
                if ((o.sz & 0x40) != 0) {
                    // addss xmm, m32 and the like (legacy forms only)
                    e.get(lt0);
                    e.addr();
                    if (nsc == 8) {
                        e.mem(W.i64_load, 0, 0);
                        e.set(vec.fp_lb64);
                    } else {
                        e.mem(W.i32_load, 0, 0);
                        e.set(vec.fp_lb32);
                    }
                    vec.fpArith(e, at, @truncate(o.aux >> 6), nsc == 8, o.d, o.d, false);
                    return;
                }
                cm.k128(e, 0, 0);
                e.get(lt0);
                e.addr();
                if (nsc == 4) {
                    e.mem(W.i32_load, 0, 0);
                    e.vlane(cm.S.i32x4_replace_lane, 0);
                } else {
                    e.mem(W.i64_load, 0, 0);
                    e.vlane(cm.S.i64x2_replace_lane, 0);
                }
                e.set(cm.vloLoc(o.d));
                if (is_vex) {
                    cm.k128(e, 0, 0);
                    e.set(cm.vhiLoc(o.d));
                }
                return;
            }
            const nbytes: u64 = if (is_256) 32 else 16;
            emitVaRaw(e, o, cm.l_va);
            segmentCheck(e, at, memorySegment(o), nbytes, o.h == .store_v);
            if (aligned) {
                e.get(cm.l_va);
                e.k64(nbytes - 1);
                e.op(W.i64_and);
                e.k64(0);
                e.op(W.i64_ne);
                e.open(W.@"if", W.void_t);
                e.handBack(at.k, at.pc);
                e.close();
            }
            e.tlbCheck(at.k, at.pc, jc.tlb_r_off, nbytes);
            if (e.mem32) e.op(W.i64_ext_u);
            e.set(lt0);
            e.get(lt0);
            e.addr();
            e.vop(cm.S.v128_load);
            e.uleb(0);
            e.uleb(0);
            e.set(cm.vloLoc(o.d));
            if (is_256) {
                e.get(lt0);
                e.addr();
                e.vop(cm.S.v128_load);
                e.uleb(0);
                e.uleb(16);
                e.set(cm.vhiLoc(o.d));
            } else if (is_vex) {
                cm.k128(e, 0, 0);
                e.set(cm.vhiLoc(o.d));
            }
        },
        .store_v => {
            const is_256 = (o.sz & 0x3f) == 32;
            const aligned = (o.aux & 0x80) != 0;
            const nsc: u64 = o.sz & 0x3f;
            if (nsc == 4 or nsc == 8) {
                // movss / movsd store: lane 0 only
                emitVaRaw(e, o, cm.l_va);
                segmentCheck(e, at, memorySegment(o), nsc, true);
                alignmentCheck(e, at, nsc);
                e.tlbCheck(at.k, at.pc, jc.tlb_w_off, nsc);
                if (e.mem32) e.op(W.i64_ext_u);
                e.set(lt0);
                e.get(lt0);
                e.addr();
                e.get(cm.vloLoc(o.d));
                if (nsc == 4) {
                    e.vlane(cm.S.i32x4_extract_lane, 0);
                    e.mem(W.i32_store, 0, 0);
                } else {
                    e.vlane(cm.S.i64x2_extract_lane, 0);
                    e.mem(W.i64_store, 0, 0);
                }
                return;
            }
            const nbytes: u64 = if (is_256) 32 else 16;
            emitVaRaw(e, o, cm.l_va);
            segmentCheck(e, at, memorySegment(o), nbytes, o.h == .store_v);
            if (aligned) {
                e.get(cm.l_va);
                e.k64(nbytes - 1);
                e.op(W.i64_and);
                e.k64(0);
                e.op(W.i64_ne);
                e.open(W.@"if", W.void_t);
                e.handBack(at.k, at.pc);
                e.close();
            }
            e.tlbCheck(at.k, at.pc, jc.tlb_w_off, nbytes);
            if (e.mem32) e.op(W.i64_ext_u);
            e.set(lt0);
            e.get(lt0);
            e.addr();
            e.get(cm.vloLoc(o.d));
            e.vop(cm.S.v128_store);
            e.uleb(0);
            e.uleb(0);
            if (is_256) {
                e.get(lt0);
                e.addr();
                e.get(cm.vhiLoc(o.d));
                e.vop(cm.S.v128_store);
                e.uleb(0);
                e.uleb(16);
            }
        },
        else => unreachable,
    }
}
