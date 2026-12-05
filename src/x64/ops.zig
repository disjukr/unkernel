// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Jeremy Su
// Copyright (C) 2026 Gabriel Pérez
const std = @import("std");
const c = @import("state.zig");
const d = @import("decode.zig");

pub const H = enum(u8) {
    nop = 0,
    mov_rr,
    mov_ri,
    movzx_rr,
    movsx_rr,
    alu_rr,
    alu_ri,
    test_rr,
    test_ri,
    shift_ri,
    shift_rc,
    imul_rr,
    imul_ri,
    neg_not_r,
    inc_dec_r,
    cmov_rr,
    setcc_r,
    bit_r,
    lea_m,
    load_u,
    load_s,
    store_r,
    push_r,
    pop_r,
    load_v,
    store_v,
    vec_op,
    jcc_exit,
    jcc_side,
    jmp_f,
    call_f,
    ret_op,
    jmp_r,
    call_r,
    generic,
    step_cross,
    trap_ill,
    goto,
    alu_m,
    jmp_m,
    call_m,
    alu_mem,
    store_i,
};

pub const BitKind = enum(u8) {
    bswap = 0,
    popcnt = 1,
    lzcnt = 2,
    tzcnt = 3,
    andn = 4,
    shlx = 5,
    shrx = 6,
    sarx = 7,
    rorx = 8,
    blsi = 9,
    blsmsk = 10,
    blsr = 11,
};

pub const VecKind = enum(u8) {
    vmov = 0,
    vzero = 1,
    vand = 2,
    vandn = 3,
    vor = 4,
    vxor = 5,
    // Byte/word add/sub aux: 0 wrapping, 1 unsigned saturation, 2 signed.
    paddb = 6,
    paddw = 7,
    paddd = 8,
    paddq = 9,
    psubb = 10,
    psubw = 11,
    psubd = 12,
    psubq = 13,
    pcmpeqb = 14,
    pcmpeqw = 15,
    pcmpeqd = 16,
    pcmpeqq = 17,
    pcmpgtb = 18,
    pcmpgtw = 19,
    pcmpgtd = 20,
    pcmpgtq = 21,
    pminub = 22,
    pmaxub = 23,
    pminsb = 24,
    pmaxsb = 25,
    pminsw = 26,
    pmaxsw = 27,
    pminud = 28,
    pmaxud = 29,
    pminsd = 30,
    pmaxsd = 31,
    pmovmskb = 32,
    pshufb = 33,
    pshufd = 34,
    psllw_i = 35,
    psrlw_i = 36,
    psraw_i = 37,
    pslld_i = 38,
    psrld_i = 39,
    psrad_i = 40,
    psllq_i = 41,
    psrlq_i = 42,
    vpbroadcastb = 43,
    vpbroadcastw = 44,
    vpbroadcastd = 45,
    vpbroadcastq = 46,
    mov_g2x = 47,
    mov_x2g = 48,
    aesenc = 49,
    aesenclast = 50,
    aesdec = 51,
    aesdeclast = 52,
    aesimc = 53,
    sha256rnds2 = 54,
    sha256msg1 = 55,
    sha256msg2 = 56,
    pmulld = 57,
    /// scalar SSE float, lane 0 only. aux: bits 0-1 add/sub/mul/div, bit 2 f64, bit 3 move lane 0 instead.
    fp_s = 58,
    unpack = 59,
    movq = 60,
    pshufw = 61,
    palignr = 62,
    /// aux 0: PMULUDQ; aux 1: PMADDWD. Both widen integer products.
    pmul_wide = 63,
};

pub const Op = extern struct {
    h: H,
    d: u8 = 0,
    e: u8 = 0,
    sz: u8 = 0,
    len: u8 = 0,
    aux: u8 = 0,
    off: u16 = 0,
    imm: u64 = 0,
};

comptime {
    std.debug.assert(@sizeOf(Op) == 16);
    for (@typeInfo(VecKind).@"enum".fields) |f| std.debug.assert(f.value < 64);
}

pub const Dec = struct {
    op: Op,
    ends: bool,
    target: u64 = 0,
};

inline fn sextVal(v: u64, bits: u8) u64 {
    return switch (bits) {
        8 => @bitCast(@as(i64, @as(i8, @bitCast(@as(u8, @truncate(v)))))),
        16 => @bitCast(@as(i64, @as(i16, @bitCast(@as(u16, @truncate(v)))))),
        32 => @bitCast(@as(i64, @as(i32, @bitCast(@as(u32, @truncate(v)))))),
        else => v,
    };
}

inline fn gpr8Code(reg: u4, has_rex: bool) u8 {
    if (!has_rex and reg >= 4 and reg < 8) return 16 + (@as(u8, reg) - 4);
    return reg;
}

inline fn hasFeat(isa: u64, f: c.Feature) bool {
    return (c.implemented & c.featureBit(f) != 0) and (isa & c.featureBit(f) != 0);
}

const MemEnc = struct {
    e: u8,
    idx_seg: u8,
    disp: u64,
};

fn encodeMem(insn: d.Insn, next_raw: u64, is_lea: bool) ?MemEnc {
    if (!insn.has_modrm or insn.isReg() or insn.addr_size == 16 or insn.p_lock) return null;
    var fs_seg = false;
    if (!is_lea and insn.seg != 0) {
        if (!insn.is_compat and insn.seg == 5) {
            fs_seg = true;
        } else {
            return null;
        }
    }
    const m = insn.mod();
    const rm = insn.modrm & 7;
    var base: u8 = 16;
    var idx: u8 = 16;
    var scale: u8 = 0;
    var disp: u64 = @bitCast(insn.disp);
    if (insn.has_sib) {
        scale = @truncate(insn.sib >> 6);
        const idx_raw: u4 = (@as(u4, insn.rexX()) << 3) | @as(u4, @truncate((insn.sib >> 3) & 7));
        const base_raw: u4 = (@as(u4, insn.rexB()) << 3) | @as(u4, @truncate(insn.sib & 7));
        base = if ((insn.sib & 7) == 5 and m == 0) 16 else base_raw;
        idx = if (idx_raw == 4) 16 else idx_raw;
    } else if (m == 0 and rm == 5) {
        base = 17;
        disp = if (insn.is_compat) @as(u32, @truncate(disp)) else (next_raw +% disp);
    } else {
        base = insn.rmField();
    }
    const addr32: u8 = @intFromBool(insn.addr_size == 32);
    return .{
        .e = (addr32 << 7) | (scale << 5) | base,
        .idx_seg = (@as(u8, @intFromBool(fs_seg)) << 5) | idx,
        .disp = disp,
    };
}

// Memory-destination ALU/TEST packs the register code and ALU kind into d.
// aux keeps the normal index/FS fields, bit 6 selects TEST, and bit 7 an
// immediate. Immediate forms pack raw disp32 and imm32 into the one slot;
// resolve RIP/EIP-relative displacement only when constructing the address.
fn aluMemEnc(insn: d.Insn, me: MemEnc, size: u8, kind: u8, reg: u8, immediate: ?u64, test_only: bool, off: u16) Dec {
    const payload = if (immediate) |iv|
        @as(u64, @as(u32, @truncate(@as(u64, @bitCast(insn.disp))))) | (@as(u64, @as(u32, @truncate(iv))) << 32)
    else
        me.disp;
    return .{
        .op = .{
            .h = .alu_mem,
            .d = reg | (kind << 5),
            .e = me.e,
            .sz = size,
            .len = insn.len,
            .aux = me.idx_seg | (if (test_only) @as(u8, 0x40) else 0) | (if (immediate != null) @as(u8, 0x80) else 0),
            .off = off,
            .imm = payload,
        },
        .ends = false,
    };
}

pub fn aluMemAddress(o: Op, next_pc: u64, compat: bool) Op {
    return if ((o.aux & 0x80) != 0) immediateMemAddress(o, next_pc, compat) else o;
}

/// Memory forms with an immediate pack raw disp32 below imm32. Preserve
/// absolute i386 addressing and resolve RIP/EIP-relative addresses at use.
pub fn immediateMemAddress(o: Op, next_pc: u64, compat: bool) Op {
    var address = o;
    address.imm = sextVal(@as(u32, @truncate(o.imm)), 32);
    if (o.e & 0x1f == 17 and !compat) address.imm +%= next_pc;
    return address;
}

pub fn memoryImmediate(o: Op) u64 {
    return sextVal(o.imm >> 32, 32);
}

/// add/sub/mul/div of opcode 58/5c/59/5e
fn fpScalarKind(op: u8) u64 {
    return switch (op) {
        0x58 => 0,
        0x5c => 1,
        0x59 => 2,
        else => 3,
    };
}

/// An fp_s add/sub/mul/div between registers (pp 2 is ss, 3 is sd). With an exception unmasked in MXCSR the
/// decoded tier runs it through the reference executor, which raises #XM exactly.
fn fpScalarEnc(d_reg: u4, s1: u4, s2: u4, is_vex: bool, op: u8, pp: u2, len: u8, off: u16) Dec {
    return vecOpEnc(d_reg, s1, s2, is_vex, 0, .fp_s, fpScalarKind(op) | (@as(u64, @intFromBool(pp == 3)) << 2), len, off);
}

fn packedSaturation(opcode: u8) u64 {
    return switch (opcode) {
        0xd8, 0xd9, 0xdc, 0xdd => 1,
        0xe8, 0xe9, 0xec, 0xed => 2,
        else => 0,
    };
}

fn vecOpEnc(d_reg: u4, s1: u4, s2: u4, is_vex: bool, l: u1, kind: VecKind, imm: u64, len: u8, off: u16) Dec {
    const sz: u8 = (@as(u8, @intFromBool(is_vex)) << 7) | (@as(u8, l) << 6) | @intFromEnum(kind);
    return .{
        .op = .{
            .h = .vec_op,
            .d = d_reg,
            .e = (@as(u8, s1) << 4) | @as(u8, s2),
            .sz = sz,
            .len = len,
            .aux = @truncate(imm),
            .off = off,
            .imm = imm,
        },
        .ends = false,
    };
}

fn vecMoveMemEnc(insn: d.Insn, next_pc: u64, bytes: u8, store: bool, off: u16) ?Dec {
    const me = encodeMem(insn, next_pc, false) orelse return null;
    return .{
        .op = .{ .h = if (store) .store_v else .load_v, .d = insn.regField(), .e = me.e, .sz = bytes | (if (insn.is_vex) @as(u8, 0x80) else 0), .len = insn.len, .aux = me.idx_seg, .off = off, .imm = me.disp },
        .ends = false,
    };
}

fn unpackControl(op: u8) u8 {
    return switch (op) {
        0x60...0x62 => op - 0x60,
        0x68...0x6a => 4 | (op - 0x68),
        0x6c => 3,
        else => 7,
    };
}

/// Byte indexes for a 128-bit interleave. AVX2 applies the same permutation
/// independently to each 128-bit lane. Bit 2 selects the high source half.
pub fn unpackMask(control: u8) [16]u8 {
    const log: u3 = @truncate(control & 3);
    const bytes = @as(u8, 1) << log;
    const first: u8 = if (control & 4 != 0) 8 else 0;
    var mask: [16]u8 = undefined;
    for (&mask, 0..) |*value, i| {
        const at: u8 = @intCast(i);
        value.* = first + ((at >> (log + 1)) << log) + (at & (bytes - 1)) + (((at >> log) & 1) << 4);
    }
    return mask;
}

pub fn decode(insn: d.Insn, pc: u64, off: u16, raw_off: u16, isa: u64) Dec {
    if (!d.validEncoding(insn)) return .{
        .op = .{ .h = .generic, .sz = if (insn.is_compat) 1 else 0, .len = insn.len, .off = off, .imm = raw_off },
        .ends = true,
    };
    const next_raw = if (insn.is_compat) (pc +% insn.len) & 0xffff_ffff else (pc +% insn.len);

    if (!insn.is_vex and insn.map == .one) {
        switch (insn.op) {
            0x90 => {
                if (insn.opReg() == 0) {
                    return .{ .op = .{ .h = .nop, .len = insn.len, .off = off }, .ends = false };
                }
            },
            0x40...0x4f => if (insn.is_compat and insn.op_size == 32) {
                return .{
                    .op = .{
                        .h = .inc_dec_r,
                        .d = @truncate(insn.op & 7),
                        .sz = 32,
                        .len = insn.len,
                        .aux = @intFromBool(insn.op >= 0x48),
                        .off = off,
                    },
                    .ends = false,
                };
            },
            0x50...0x57 => if (insn.op_size != 16) {
                return .{ .op = .{ .h = .push_r, .d = insn.opReg(), .sz = insn.op_size, .len = insn.len, .off = off }, .ends = false };
            },
            0x58...0x5f => if (insn.op_size != 16) {
                return .{ .op = .{ .h = .pop_r, .d = insn.opReg(), .sz = insn.op_size, .len = insn.len, .off = off }, .ends = false };
            },
            0x63 => if (!insn.is_compat and (insn.op_size == 32 or insn.op_size == 64)) {
                if (insn.isReg()) {
                    return .{
                        .op = .{
                            .h = if (insn.op_size == 64) .movsx_rr else .mov_rr,
                            .d = insn.regField(),
                            .e = insn.rmField(),
                            .sz = insn.op_size,
                            .len = insn.len,
                            .aux = 32,
                            .off = off,
                        },
                        .ends = false,
                    };
                } else if (insn.op_size == 64) {
                    if (encodeMem(insn, next_raw, false)) |me| {
                        return .{
                            .op = .{
                                .h = .load_s,
                                .d = insn.regField(),
                                .e = me.e,
                                .sz = 64,
                                .len = insn.len,
                                .aux = (2 << 6) | me.idx_seg,
                                .off = off,
                                .imm = me.disp,
                            },
                            .ends = false,
                        };
                    }
                }
            },
            0x69, 0x6b => if (insn.isReg() and (insn.op_size == 32 or insn.op_size == 64)) {
                const iv = if (insn.op == 0x6b) sextVal(insn.imm, 8) else sextVal(insn.imm, 32);
                return .{
                    .op = .{
                        .h = .imul_ri,
                        .d = insn.regField(),
                        .e = insn.rmField(),
                        .sz = insn.op_size,
                        .len = insn.len,
                        .off = off,
                        .imm = iv,
                    },
                    .ends = false,
                };
            },
            0x70...0x7f => {
                const rel = sextVal(insn.imm, 8);
                const tgt = if (insn.is_compat) (next_raw +% rel) & 0xffff_ffff else (next_raw +% rel);
                return .{
                    .op = .{ .h = .jcc_exit, .d = @truncate(insn.op & 0xf), .len = insn.len, .off = off, .imm = tgt },
                    .ends = true,
                    .target = tgt,
                };
            },
            0xe9, 0xeb => if (!insn.p_66 or !insn.is_compat) {
                const rel = if (insn.op == 0xeb) sextVal(insn.imm, 8) else sextVal(insn.imm, 32);
                const tgt = if (insn.is_compat) (next_raw +% rel) & 0xffff_ffff else (next_raw +% rel);
                return .{
                    .op = .{ .h = .jmp_f, .len = insn.len, .off = off, .imm = tgt },
                    .ends = true,
                    .target = tgt,
                };
            },
            0xe8 => if (!insn.p_66 or !insn.is_compat) {
                const rel = sextVal(insn.imm, 32);
                const tgt = if (insn.is_compat) (next_raw +% rel) & 0xffff_ffff else (next_raw +% rel);
                return .{
                    .op = .{ .h = .call_f, .sz = if (insn.is_compat) 32 else 64, .len = insn.len, .off = off, .imm = tgt },
                    .ends = true,
                    .target = tgt,
                };
            },
            0xc3 => if (!insn.p_66) {
                return .{
                    .op = .{ .h = .ret_op, .sz = if (insn.is_compat) 32 else 64, .len = insn.len, .off = off },
                    .ends = true,
                };
            },
            0x84, 0x85 => {
                const size: u8 = if (insn.op == 0x84) 8 else insn.op_size;
                if (insn.isReg()) return .{
                    .op = .{ .h = .test_rr, .d = if (size == 8) gpr8Code(insn.rmField(), insn.has_rex) else insn.rmField(), .e = if (size == 8) gpr8Code(insn.regField(), insn.has_rex) else insn.regField(), .sz = size, .len = insn.len, .off = off },
                    .ends = false,
                };
                if (encodeMem(insn, next_raw, false)) |me|
                    return aluMemEnc(insn, me, size, 4, if (size == 8) gpr8Code(insn.regField(), insn.has_rex) else insn.regField(), null, true, off);
            },
            0x88...0x8b => {
                const size: u8 = if (insn.op & 1 == 0) 8 else insn.op_size;
                const store = insn.op & 2 == 0;
                const reg: u8 = if (size == 8) gpr8Code(insn.regField(), insn.has_rex) else insn.regField();
                if (insn.isReg()) {
                    const rm: u8 = if (size == 8) gpr8Code(insn.rmField(), insn.has_rex) else insn.rmField();
                    return .{
                        .op = .{ .h = .mov_rr, .d = if (store) rm else reg, .e = if (store) reg else rm, .sz = size, .len = insn.len, .off = off },
                        .ends = false,
                    };
                } else if (encodeMem(insn, next_raw, false)) |me| {
                    const wbits: u8 = switch (size) {
                        8 => 0,
                        16 => 1,
                        32 => 2,
                        else => 3,
                    };
                    return .{
                        .op = .{
                            .h = if (store) .store_r else .load_u,
                            .d = reg,
                            .e = me.e,
                            .sz = size,
                            .len = insn.len,
                            .aux = (wbits << 6) | me.idx_seg,
                            .off = off,
                            .imm = me.disp,
                        },
                        .ends = false,
                    };
                }
            },
            0x8d => if (!insn.isReg() and (insn.op_size == 32 or insn.op_size == 64)) {
                if (encodeMem(insn, next_raw, true)) |me| {
                    return .{
                        .op = .{
                            .h = .lea_m,
                            .d = insn.regField(),
                            .e = me.e,
                            .sz = insn.op_size,
                            .len = insn.len,
                            .aux = me.idx_seg,
                            .off = off,
                            .imm = me.disp,
                        },
                        .ends = false,
                    };
                }
            },
            0xa8, 0xa9 => {
                const size: u8 = if (insn.op == 0xa8) 8 else insn.op_size;
                return .{
                    .op = .{ .h = .test_ri, .d = c.RAX, .sz = size, .len = insn.len, .off = off, .imm = if (size == 64) sextVal(insn.imm, 32) else insn.imm },
                    .ends = false,
                };
            },
            0xb0...0xbf => {
                const size: u8 = if (insn.op < 0xb8) 8 else insn.op_size;
                return .{
                    .op = .{ .h = .mov_ri, .d = if (size == 8) gpr8Code(insn.opReg(), insn.has_rex) else insn.opReg(), .sz = size, .len = insn.len, .off = off, .imm = insn.imm },
                    .ends = false,
                };
            },
            0xc6, 0xc7 => if (((insn.modrm >> 3) & 7) == 0) {
                const size: u8 = if (insn.op == 0xc6) 8 else insn.op_size;
                if (insn.isReg()) return .{
                    .op = .{ .h = .mov_ri, .d = if (size == 8) gpr8Code(insn.rmField(), insn.has_rex) else insn.rmField(), .sz = size, .len = insn.len, .off = off, .imm = if (size == 64) sextVal(insn.imm, 32) else insn.imm },
                    .ends = false,
                };
                if (encodeMem(insn, next_raw, false)) |me| return .{
                    .op = .{ .h = .store_i, .e = me.e, .sz = size, .len = insn.len, .aux = me.idx_seg, .off = off, .imm = @as(u64, @as(u32, @truncate(@as(u64, @bitCast(insn.disp))))) | (@as(u64, @as(u32, @truncate(insn.imm))) << 32) },
                    .ends = false,
                };
            },
            0xc0, 0xc1, 0xd0, 0xd1, 0xd2, 0xd3 => if (insn.isReg()) {
                const size: u8 = if (insn.op & 1 == 0) 8 else insn.op_size;
                const dst = if (size == 8) gpr8Code(insn.rmField(), insn.has_rex) else @as(u8, insn.rmField());
                const sub: u3 = @truncate((insn.modrm >> 3) & 7);
                if (sub <= 1 or sub >= 4) {
                    // 0/1/2: SHL/SHR/SAR; 3/4: ROL/ROR. Rotates preserve
                    // SZAP, unlike shifts; both mask the count to 5/6 bits.
                    const kind: u8 = if (sub <= 1) 3 + @as(u8, sub) else if (sub == 5) 1 else if (sub == 7) 2 else 0;
                    if (insn.op == 0xd2 or insn.op == 0xd3) {
                        return .{
                            .op = .{ .h = .shift_rc, .d = dst, .sz = size, .len = insn.len, .aux = kind, .off = off },
                            .ends = false,
                        };
                    }
                    const raw_cnt: u8 = if (insn.op == 0xd0 or insn.op == 0xd1) 1 else @truncate(insn.imm);
                    const cnt = raw_cnt & (if (size == 64) @as(u8, 63) else @as(u8, 31));
                    if (cnt == 0) {
                        return .{ .op = if (size == 32)
                            .{ .h = .mov_rr, .d = insn.rmField(), .e = insn.rmField(), .sz = 32, .len = insn.len, .off = off }
                        else
                            .{ .h = .nop, .len = insn.len, .off = off }, .ends = false };
                    }
                    return .{
                        .op = .{ .h = .shift_ri, .d = dst, .sz = size, .len = insn.len, .aux = kind, .off = off, .imm = cnt },
                        .ends = false,
                    };
                }
            },
            0xf6, 0xf7 => {
                const sub: u3 = @truncate((insn.modrm >> 3) & 7);
                const size: u8 = if (insn.op == 0xf6) 8 else insn.op_size;
                if (sub <= 1) {
                    if (insn.isReg()) return .{
                        .op = .{ .h = .test_ri, .d = if (size == 8) gpr8Code(insn.rmField(), insn.has_rex) else insn.rmField(), .sz = size, .len = insn.len, .off = off, .imm = if (size == 64) sextVal(insn.imm, 32) else insn.imm },
                        .ends = false,
                    };
                    if (encodeMem(insn, next_raw, false)) |me|
                        return aluMemEnc(insn, me, size, 4, 0, insn.imm, true, off);
                } else if (insn.isReg() and (sub == 2 or sub == 3) and (size == 32 or size == 64)) {
                    return .{
                        .op = .{ .h = .neg_not_r, .d = insn.rmField(), .sz = insn.op_size, .len = insn.len, .aux = @intFromBool(sub == 3), .off = off },
                        .ends = false,
                    };
                }
            },
            0xff => if (insn.isReg()) {
                const sub: u3 = @truncate((insn.modrm >> 3) & 7);
                if (sub <= 1 and (insn.op_size == 32 or insn.op_size == 64)) {
                    return .{
                        .op = .{ .h = .inc_dec_r, .d = insn.rmField(), .sz = insn.op_size, .len = insn.len, .aux = sub, .off = off },
                        .ends = false,
                    };
                } else if (sub == 2 and (!insn.p_66 or !insn.is_compat)) {
                    return .{
                        .op = .{ .h = .call_r, .d = insn.rmField(), .sz = if (insn.is_compat) 32 else 64, .len = insn.len, .off = off },
                        .ends = true,
                    };
                } else if (sub == 4 and (!insn.p_66 or !insn.is_compat)) {
                    return .{
                        .op = .{ .h = .jmp_r, .d = insn.rmField(), .sz = if (insn.is_compat) 32 else 64, .len = insn.len, .off = off },
                        .ends = true,
                    };
                }
            } else if (!insn.p_66 or !insn.is_compat) {
                const sub: u3 = @truncate((insn.modrm >> 3) & 7);
                if (sub == 2 or sub == 4) {
                    if (encodeMem(insn, next_raw, false)) |me| return .{
                        .op = .{ .h = if (sub == 2) .call_m else .jmp_m, .e = me.e, .sz = if (insn.is_compat) 32 else 64, .len = insn.len, .aux = me.idx_seg, .off = off, .imm = me.disp },
                        .ends = true,
                    };
                }
            },
            0x00,
            0x01,
            0x02,
            0x03,
            0x08,
            0x09,
            0x0a,
            0x0b,
            0x10,
            0x11,
            0x12,
            0x13,
            0x18,
            0x19,
            0x1a,
            0x1b,
            0x20,
            0x21,
            0x22,
            0x23,
            0x28,
            0x29,
            0x2a,
            0x2b,
            0x30,
            0x31,
            0x32,
            0x33,
            0x38,
            0x39,
            0x3a,
            0x3b,
            => if (!insn.p_lock) {
                const size: u8 = if (insn.op & 1 == 0) 8 else insn.op_size;
                const opk: u8 = @truncate((insn.op >> 3) & 7);
                const to_reg = (insn.op & 2) != 0;
                if (insn.isReg()) {
                    const dst_r = if (to_reg) insn.regField() else insn.rmField();
                    const src_r = if (to_reg) insn.rmField() else insn.regField();
                    return .{
                        .op = .{ .h = .alu_rr, .d = if (size == 8) gpr8Code(dst_r, insn.has_rex) else dst_r, .e = if (size == 8) gpr8Code(src_r, insn.has_rex) else src_r, .sz = size, .len = insn.len, .aux = opk, .off = off },
                        .ends = false,
                    };
                } else if (encodeMem(insn, next_raw, false)) |me| {
                    const reg = if (size == 8) gpr8Code(insn.regField(), insn.has_rex) else @as(u8, insn.regField());
                    if (!to_reg) return aluMemEnc(insn, me, size, opk, reg, null, false, off);
                    return .{
                        .op = .{ .h = .alu_m, .d = reg | (opk << 5), .e = me.e, .sz = size, .len = insn.len, .aux = me.idx_seg, .off = off, .imm = me.disp },
                        .ends = false,
                    };
                }
            },
            0x04, 0x05, 0x0c, 0x0d, 0x14, 0x15, 0x1c, 0x1d, 0x24, 0x25, 0x2c, 0x2d, 0x34, 0x35, 0x3c, 0x3d => {
                const size: u8 = if (insn.op & 1 == 0) 8 else insn.op_size;
                const opk: u8 = @truncate((insn.op >> 3) & 7);
                return .{
                    .op = .{ .h = .alu_ri, .d = c.RAX, .sz = size, .len = insn.len, .aux = opk, .off = off, .imm = if (size == 64) sextVal(insn.imm, 32) else insn.imm },
                    .ends = false,
                };
            },
            0x80, 0x81, 0x82, 0x83 => {
                const size: u8 = if (insn.op == 0x80 or insn.op == 0x82) 8 else insn.op_size;
                const opk: u8 = @truncate((insn.modrm >> 3) & 7);
                const iv: u64 = if (insn.op == 0x83) sextVal(insn.imm, 8) else sextVal(insn.imm, 32);
                if (insn.isReg()) return .{
                    .op = .{ .h = .alu_ri, .d = if (size == 8) gpr8Code(insn.rmField(), insn.has_rex) else insn.rmField(), .sz = size, .len = insn.len, .aux = opk, .off = off, .imm = iv },
                    .ends = false,
                };
                if (encodeMem(insn, next_raw, false)) |me|
                    return aluMemEnc(insn, me, size, opk, 0, iv, false, off);
            },
            else => {},
        }
    } else if (!insn.is_vex and insn.map == .of) {
        const pp: u2 = if (insn.p_f2) 3 else if (insn.p_f3) 2 else if (insn.p_66) 1 else 0;
        switch (insn.op) {
            0x0d, 0x18, 0x1c...0x1f => {
                return .{ .op = .{ .h = .nop, .len = insn.len, .off = off }, .ends = false };
            },
            0x40...0x4f => if (insn.isReg() and (insn.op_size == 32 or insn.op_size == 64)) {
                return .{
                    .op = .{ .h = .cmov_rr, .d = insn.regField(), .e = insn.rmField(), .sz = insn.op_size, .len = insn.len, .aux = @truncate(insn.op & 0xf), .off = off },
                    .ends = false,
                };
            },
            0x80...0x8f => if (!insn.p_66 or !insn.is_compat) {
                const rel = sextVal(insn.imm, 32);
                const tgt = if (insn.is_compat) (next_raw +% rel) & 0xffff_ffff else (next_raw +% rel);
                return .{
                    .op = .{ .h = .jcc_exit, .d = @truncate(insn.op & 0xf), .len = insn.len, .off = off, .imm = tgt },
                    .ends = true,
                    .target = tgt,
                };
            },
            0x90...0x9f => if (insn.isReg()) {
                return .{
                    .op = .{ .h = .setcc_r, .d = gpr8Code(insn.rmField(), insn.has_rex), .len = insn.len, .aux = @truncate(insn.op & 0xf), .off = off },
                    .ends = false,
                };
            },
            0xaf => if (insn.isReg() and (insn.op_size == 32 or insn.op_size == 64)) {
                return .{
                    .op = .{ .h = .imul_rr, .d = insn.regField(), .e = insn.rmField(), .sz = insn.op_size, .len = insn.len, .off = off },
                    .ends = false,
                };
            },
            0xb6, 0xb7 => if (insn.op_size == 32 or insn.op_size == 64) {
                const src_bits: u8 = if (insn.op == 0xb6) 8 else 16;
                if (insn.isReg()) {
                    const e_reg = if (src_bits == 8) gpr8Code(insn.rmField(), insn.has_rex) else insn.rmField();
                    return .{
                        .op = .{ .h = .movzx_rr, .d = insn.regField(), .e = e_reg, .sz = insn.op_size, .len = insn.len, .aux = src_bits, .off = off },
                        .ends = false,
                    };
                } else if (encodeMem(insn, next_raw, false)) |me| {
                    const wbits: u8 = if (src_bits == 8) 0 else 1;
                    return .{
                        .op = .{ .h = .load_u, .d = insn.regField(), .e = me.e, .sz = insn.op_size, .len = insn.len, .aux = (wbits << 6) | me.idx_seg, .off = off, .imm = me.disp },
                        .ends = false,
                    };
                }
            },
            0xbe, 0xbf => if (insn.op_size == 32 or insn.op_size == 64) {
                const src_bits: u8 = if (insn.op == 0xbe) 8 else 16;
                if (insn.isReg()) {
                    const e_reg = if (src_bits == 8) gpr8Code(insn.rmField(), insn.has_rex) else insn.rmField();
                    return .{
                        .op = .{ .h = .movsx_rr, .d = insn.regField(), .e = e_reg, .sz = insn.op_size, .len = insn.len, .aux = src_bits, .off = off },
                        .ends = false,
                    };
                } else if (encodeMem(insn, next_raw, false)) |me| {
                    const wbits: u8 = if (src_bits == 8) 0 else 1;
                    return .{
                        .op = .{ .h = .load_s, .d = insn.regField(), .e = me.e, .sz = insn.op_size, .len = insn.len, .aux = (wbits << 6) | me.idx_seg, .off = off, .imm = me.disp },
                        .ends = false,
                    };
                }
            },
            0xb8 => if (insn.p_f3 and insn.isReg() and (insn.op_size == 32 or insn.op_size == 64) and hasFeat(isa, .popcnt)) {
                return .{
                    .op = .{ .h = .bit_r, .d = insn.regField(), .e = insn.rmField(), .sz = insn.op_size, .len = insn.len, .aux = @intFromEnum(BitKind.popcnt), .off = off },
                    .ends = false,
                };
            },
            0xbc => if (insn.p_f3 and insn.isReg() and (insn.op_size == 32 or insn.op_size == 64) and hasFeat(isa, .bmi1)) {
                return .{
                    .op = .{ .h = .bit_r, .d = insn.regField(), .e = insn.rmField(), .sz = insn.op_size, .len = insn.len, .aux = @intFromEnum(BitKind.tzcnt), .off = off },
                    .ends = false,
                };
            },
            0xbd => if (insn.p_f3 and insn.isReg() and (insn.op_size == 32 or insn.op_size == 64) and hasFeat(isa, .lzcnt)) {
                return .{
                    .op = .{ .h = .bit_r, .d = insn.regField(), .e = insn.rmField(), .sz = insn.op_size, .len = insn.len, .aux = @intFromEnum(BitKind.lzcnt), .off = off },
                    .ends = false,
                };
            },
            0xc8...0xcf => if (insn.op_size == 32 or insn.op_size == 64) {
                return .{
                    .op = .{ .h = .bit_r, .d = insn.opReg(), .e = insn.opReg(), .sz = insn.op_size, .len = insn.len, .aux = @intFromEnum(BitKind.bswap), .off = off },
                    .ends = false,
                };
            },
            0x10, 0x11, 0x28, 0x29, 0x6f, 0x7f => {
                const is_store = insn.op == 0x11 or insn.op == 0x29 or insn.op == 0x7f;
                const aligned = insn.op == 0x28 or insn.op == 0x29 or ((insn.op == 0x6f or insn.op == 0x7f) and pp == 1);
                const valid_pp = if (insn.op == 0x6f or insn.op == 0x7f) (pp == 1 or pp == 2) else (pp <= 1);
                if (insn.op <= 0x11 and pp >= 2) {
                    // movss / movsd: a register form merges lane 0; a load zeroes the rest of the xmm register.
                    const f64b: u8 = @intFromBool(pp == 3);
                    if (insn.isReg()) {
                        const d_reg = if (is_store) insn.rmField() else insn.regField();
                        const s_reg = if (is_store) insn.regField() else insn.rmField();
                        return vecOpEnc(d_reg, d_reg, s_reg, false, 0, .fp_s, 8 | (f64b << 2), insn.len, off);
                    } else if (encodeMem(insn, next_raw, false)) |me| {
                        return .{
                            .op = .{
                                .h = if (is_store) .store_v else .load_v,
                                .d = insn.regField(),
                                .e = me.e,
                                .sz = if (f64b != 0) 8 else 4,
                                .len = insn.len,
                                .aux = me.idx_seg,
                                .off = off,
                                .imm = me.disp,
                            },
                            .ends = false,
                        };
                    }
                } else if (valid_pp) {
                    if (insn.isReg()) {
                        const d_reg = if (is_store) insn.rmField() else insn.regField();
                        const s_reg = if (is_store) insn.regField() else insn.rmField();
                        return vecOpEnc(d_reg, d_reg, s_reg, false, 0, .vmov, 0, insn.len, off);
                    } else if (encodeMem(insn, next_raw, false)) |me| {
                        return .{
                            .op = .{
                                .h = if (is_store) .store_v else .load_v,
                                .d = insn.regField(),
                                .e = me.e,
                                .sz = 16,
                                .len = insn.len,
                                .aux = (@as(u8, @intFromBool(aligned)) << 7) | me.idx_seg,
                                .off = off,
                                .imm = me.disp,
                            },
                            .ends = false,
                        };
                    }
                }
            },
            0x58, 0x59, 0x5c, 0x5e => if (pp >= 2) {
                if (insn.isReg()) {
                    return fpScalarEnc(insn.regField(), insn.regField(), insn.rmField(), false, insn.op, pp, insn.len, off);
                } else if (encodeMem(insn, next_raw, false)) |me| {
                    // addss xmm, m32 and the like: a scalar load_v with sz bit 6 set, the operation in aux bits 6-7
                    return .{
                        .op = .{
                            .h = .load_v,
                            .d = insn.regField(),
                            .e = me.e,
                            .sz = 0x40 | @as(u8, if (pp == 3) 8 else 4),
                            .len = insn.len,
                            .aux = (@as(u8, @truncate(fpScalarKind(insn.op))) << 6) | me.idx_seg,
                            .off = off,
                            .imm = me.disp,
                        },
                        .ends = false,
                    };
                }
            },
            0x54, 0x55, 0x56, 0x57, 0xdb, 0xdf, 0xeb, 0xef => if (insn.isReg()) {
                if (insn.op >= 0xdb and pp != 1) {} else {
                    const vk: VecKind = switch (insn.op) {
                        0x54, 0xdb => .vand,
                        0x55, 0xdf => .vandn,
                        0x56, 0xeb => .vor,
                        else => .vxor,
                    };
                    return vecOpEnc(insn.regField(), insn.regField(), insn.rmField(), false, 0, vk, 0, insn.len, off);
                }
            },
            0xd7 => if (pp == 1 and insn.isReg()) {
                return vecOpEnc(insn.regField(), 0, insn.rmField(), false, 0, .pmovmskb, 0, insn.len, off);
            },
            0x6e => if (pp == 1) {
                if (insn.isReg()) return vecOpEnc(insn.regField(), 0, insn.rmField(), false, 0, .mov_g2x, if (insn.rexW()) 64 else 32, insn.len, off);
                if (vecMoveMemEnc(insn, next_raw, if (insn.rexW()) 8 else 4, false, off)) |op| return op;
            },
            0x7e => if (pp == 1 or pp == 2) {
                if (insn.isReg()) {
                    if (pp == 2) return vecOpEnc(insn.regField(), 0, insn.rmField(), false, 0, .movq, 0, insn.len, off);
                    return vecOpEnc(insn.rmField(), 0, insn.regField(), false, 0, .mov_x2g, if (insn.rexW()) 64 else 32, insn.len, off);
                }
                if (vecMoveMemEnc(insn, next_raw, if (pp == 2 or insn.rexW()) 8 else 4, pp == 1, off)) |op| return op;
            },
            0xd6 => if (pp == 1) {
                if (insn.isReg()) return vecOpEnc(insn.rmField(), 0, insn.regField(), false, 0, .movq, 0, insn.len, off);
                if (vecMoveMemEnc(insn, next_raw, 8, true, off)) |op| return op;
            },
            0x60...0x62, 0x68...0x6a, 0x6c, 0x6d => if (pp == 1 and insn.isReg()) {
                return vecOpEnc(insn.regField(), insn.regField(), insn.rmField(), false, 0, .unpack, unpackControl(insn.op), insn.len, off);
            },
            0xf4, 0xf5 => if (pp == 1 and insn.isReg()) {
                return vecOpEnc(insn.regField(), insn.regField(), insn.rmField(), false, 0, .pmul_wide, insn.op & 1, insn.len, off);
            },
            0x70 => if (pp != 0 and insn.isReg()) {
                const kind: VecKind = if (pp == 1) .pshufd else .pshufw;
                const control = (insn.imm & 0xff) | (@as(u64, @intFromBool(pp == 2)) << 8);
                return vecOpEnc(insn.regField(), 0, insn.rmField(), false, 0, kind, control, insn.len, off);
            },
            0x71, 0x72, 0x73 => if (pp == 1 and insn.isReg()) {
                const sub: u3 = @truncate((insn.modrm >> 3) & 7);
                const vk: ?VecKind = if (insn.op == 0x71) switch (sub) {
                    2 => .psrlw_i,
                    4 => .psraw_i,
                    6 => .psllw_i,
                    else => null,
                } else if (insn.op == 0x72) switch (sub) {
                    2 => .psrld_i,
                    4 => .psrad_i,
                    6 => .pslld_i,
                    else => null,
                } else switch (sub) {
                    2 => .psrlq_i,
                    6 => .psllq_i,
                    else => null,
                };
                if (vk) |k| return vecOpEnc(insn.rmField(), insn.rmField(), insn.rmField(), false, 0, k, insn.imm & 0xff, insn.len, off);
            },
            0x64...0x66, 0x74...0x76, 0xd4, 0xd8...0xda, 0xdc...0xde, 0xe8...0xea, 0xec...0xee, 0xf8...0xfe => if (pp == 1 and insn.isReg()) {
                const vk: ?VecKind = switch (insn.op) {
                    0xdc, 0xec, 0xfc => .paddb,
                    0xdd, 0xed, 0xfd => .paddw,
                    0xfe => .paddd,
                    0xd4 => .paddq,
                    0xd8, 0xe8, 0xf8 => .psubb,
                    0xd9, 0xe9, 0xf9 => .psubw,
                    0xfa => .psubd,
                    0xfb => .psubq,
                    0x74 => .pcmpeqb,
                    0x75 => .pcmpeqw,
                    0x76 => .pcmpeqd,
                    0x64 => .pcmpgtb,
                    0x65 => .pcmpgtw,
                    0x66 => .pcmpgtd,
                    0xda => .pminub,
                    0xde => .pmaxub,
                    0xea => .pminsw,
                    0xee => .pmaxsw,
                    else => null,
                };
                if (vk) |k| return vecOpEnc(insn.regField(), insn.regField(), insn.rmField(), false, 0, k, packedSaturation(insn.op), insn.len, off);
            },
            else => {},
        }
    } else if (!insn.is_vex and insn.map == .of38) {
        if (insn.p_66 and insn.isReg()) {
            const dst = insn.regField();
            const rm = insn.rmField();
            switch (insn.op) {
                0x00 => if (hasFeat(isa, .ssse3)) return vecOpEnc(dst, dst, rm, false, 0, .pshufb, 0, insn.len, off),
                0x29 => if (hasFeat(isa, .sse4_1)) return vecOpEnc(dst, dst, rm, false, 0, .pcmpeqq, 0, insn.len, off),
                0x37 => if (hasFeat(isa, .sse4_2)) return vecOpEnc(dst, dst, rm, false, 0, .pcmpgtq, 0, insn.len, off),
                0x38 => if (hasFeat(isa, .sse4_1)) return vecOpEnc(dst, dst, rm, false, 0, .pminsb, 0, insn.len, off),
                0x39 => if (hasFeat(isa, .sse4_1)) return vecOpEnc(dst, dst, rm, false, 0, .pminsd, 0, insn.len, off),
                0x3b => if (hasFeat(isa, .sse4_1)) return vecOpEnc(dst, dst, rm, false, 0, .pminud, 0, insn.len, off),
                0x3c => if (hasFeat(isa, .sse4_1)) return vecOpEnc(dst, dst, rm, false, 0, .pmaxsb, 0, insn.len, off),
                0x3d => if (hasFeat(isa, .sse4_1)) return vecOpEnc(dst, dst, rm, false, 0, .pmaxsd, 0, insn.len, off),
                0x3f => if (hasFeat(isa, .sse4_1)) return vecOpEnc(dst, dst, rm, false, 0, .pmaxud, 0, insn.len, off),
                0x40 => if (hasFeat(isa, .sse4_1)) return vecOpEnc(dst, dst, rm, false, 0, .pmulld, 0, insn.len, off),
                0xdb => if (hasFeat(isa, .aes)) return vecOpEnc(dst, dst, rm, false, 0, .aesimc, 0, insn.len, off),
                0xdc => if (hasFeat(isa, .aes)) return vecOpEnc(dst, dst, rm, false, 0, .aesenc, 0, insn.len, off),
                0xdd => if (hasFeat(isa, .aes)) return vecOpEnc(dst, dst, rm, false, 0, .aesenclast, 0, insn.len, off),
                0xde => if (hasFeat(isa, .aes)) return vecOpEnc(dst, dst, rm, false, 0, .aesdec, 0, insn.len, off),
                0xdf => if (hasFeat(isa, .aes)) return vecOpEnc(dst, dst, rm, false, 0, .aesdeclast, 0, insn.len, off),
                else => {},
            }
        } else if (!insn.p_66 and !insn.p_f2 and !insn.p_f3 and insn.isReg() and hasFeat(isa, .sha)) {
            const dst = insn.regField();
            const rm = insn.rmField();
            switch (insn.op) {
                0xcb => return vecOpEnc(dst, dst, rm, false, 0, .sha256rnds2, 0, insn.len, off),
                0xcc => return vecOpEnc(dst, dst, rm, false, 0, .sha256msg1, 0, insn.len, off),
                0xcd => return vecOpEnc(dst, dst, rm, false, 0, .sha256msg2, 0, insn.len, off),
                else => {},
            }
        }
    } else if (!insn.is_vex and insn.map == .of3a and insn.op == 0x0f) {
        if (insn.p_66 and !insn.p_f2 and !insn.p_f3 and insn.isReg() and hasFeat(isa, .ssse3)) {
            return vecOpEnc(insn.regField(), insn.regField(), insn.rmField(), false, 0, .palignr, insn.imm & 0xff, insn.len, off);
        }
    } else if (insn.is_vex) {
        if (insn.map == .of38 and insn.isReg()) {
            const sz: u8 = if (insn.rexW()) 64 else 32;
            switch (insn.op) {
                0xf2 => if (insn.vex_pp == 0 and hasFeat(isa, .bmi1)) {
                    return .{ .op = .{ .h = .bit_r, .d = insn.regField(), .e = (@as(u8, insn.vex_vvvv) << 4) | insn.rmField(), .sz = sz, .len = insn.len, .aux = @intFromEnum(BitKind.andn), .off = off }, .ends = false };
                },
                0xf3 => if (insn.vex_pp == 0 and hasFeat(isa, .bmi1)) {
                    const sub: u3 = @truncate((insn.modrm >> 3) & 7);
                    const bk: ?BitKind = switch (sub) {
                        1 => .blsr,
                        2 => .blsmsk,
                        3 => .blsi,
                        else => null,
                    };
                    if (bk) |k| {
                        return .{ .op = .{ .h = .bit_r, .d = insn.vex_vvvv, .e = insn.rmField(), .sz = sz, .len = insn.len, .aux = @intFromEnum(k), .off = off }, .ends = false };
                    }
                },
                0xf7 => if (insn.vex_pp >= 1 and insn.vex_pp <= 3 and hasFeat(isa, .bmi2)) {
                    const bk: BitKind = switch (insn.vex_pp) {
                        1 => .shlx,
                        2 => .sarx,
                        else => .shrx,
                    };
                    return .{ .op = .{ .h = .bit_r, .d = insn.regField(), .e = (@as(u8, insn.vex_vvvv) << 4) | insn.rmField(), .sz = sz, .len = insn.len, .aux = @intFromEnum(bk), .off = off }, .ends = false };
                },
                else => {},
            }
        } else if (insn.map == .of3a and insn.op == 0xf0 and insn.vex_pp == 3 and insn.isReg() and hasFeat(isa, .bmi2)) {
            const sz: u8 = if (insn.rexW()) 64 else 32;
            return .{ .op = .{ .h = .bit_r, .d = insn.regField(), .e = insn.rmField(), .sz = sz, .len = insn.len, .aux = @intFromEnum(BitKind.rorx), .off = off, .imm = insn.imm & (sz - 1) }, .ends = false };
        }
        if (hasFeat(isa, .avx)) {
            const is_256 = insn.vex_l == 1;
            const allow_256_int = !is_256 or hasFeat(isa, .avx2);
            const pp = insn.vex_pp;
            if (insn.map == .of) {
                switch (insn.op) {
                    0x77 => {
                        return vecOpEnc(0, 0, 0, true, insn.vex_l, .vzero, insn.vex_l, insn.len, off);
                    },
                    0x10, 0x11, 0x28, 0x29, 0x6f, 0x7f => {
                        const is_store = insn.op == 0x11 or insn.op == 0x29 or insn.op == 0x7f;
                        const aligned = insn.op == 0x28 or insn.op == 0x29 or ((insn.op == 0x6f or insn.op == 0x7f) and pp == 1);
                        const valid_pp = if (insn.op == 0x6f or insn.op == 0x7f) (pp == 1 or pp == 2) else (pp <= 1);
                        if (insn.op <= 0x11 and pp >= 2) {
                            // vmovss / vmovsd: register forms take the upper lanes from vvvv; a load zeroes to bit 255.
                            const f64b: u8 = @intFromBool(pp == 3);
                            if (insn.isReg()) {
                                const d_reg = if (is_store) insn.rmField() else insn.regField();
                                const s_reg = if (is_store) insn.regField() else insn.rmField();
                                return vecOpEnc(d_reg, insn.vex_vvvv, s_reg, true, 0, .fp_s, 8 | (f64b << 2), insn.len, off);
                            } else if (insn.vex_vvvv == 0) {
                                if (encodeMem(insn, next_raw, false)) |me| {
                                    return .{
                                        .op = .{
                                            .h = if (is_store) .store_v else .load_v,
                                            .d = insn.regField(),
                                            .e = me.e,
                                            .sz = (@as(u8, 1) << 7) | (if (f64b != 0) @as(u8, 8) else 4),
                                            .len = insn.len,
                                            .aux = me.idx_seg,
                                            .off = off,
                                            .imm = me.disp,
                                        },
                                        .ends = false,
                                    };
                                }
                            }
                        } else if (valid_pp) {
                            if (insn.isReg()) {
                                const d_reg = if (is_store) insn.rmField() else insn.regField();
                                const s_reg = if (is_store) insn.regField() else insn.rmField();
                                return vecOpEnc(d_reg, d_reg, s_reg, true, insn.vex_l, .vmov, 0, insn.len, off);
                            } else if (encodeMem(insn, next_raw, false)) |me| {
                                return .{
                                    .op = .{
                                        .h = if (is_store) .store_v else .load_v,
                                        .d = insn.regField(),
                                        .e = me.e,
                                        .sz = (@as(u8, 1) << 7) | (if (is_256) @as(u8, 32) else @as(u8, 16)),
                                        .len = insn.len,
                                        .aux = (@as(u8, @intFromBool(aligned)) << 7) | me.idx_seg,
                                        .off = off,
                                        .imm = me.disp,
                                    },
                                    .ends = false,
                                };
                            }
                        }
                    },
                    0x58, 0x59, 0x5c, 0x5e => if (pp >= 2 and insn.isReg()) {
                        return fpScalarEnc(insn.regField(), insn.vex_vvvv, insn.rmField(), true, insn.op, pp, insn.len, off);
                    },
                    0x54, 0x55, 0x56, 0x57, 0xdb, 0xdf, 0xeb, 0xef => if (insn.isReg()) {
                        const is_int = insn.op >= 0xdb;
                        if (!(is_int and pp != 1) and (!is_int or allow_256_int)) {
                            const vk: VecKind = switch (insn.op) {
                                0x54, 0xdb => .vand,
                                0x55, 0xdf => .vandn,
                                0x56, 0xeb => .vor,
                                else => .vxor,
                            };
                            return vecOpEnc(insn.regField(), insn.vex_vvvv, insn.rmField(), true, insn.vex_l, vk, 0, insn.len, off);
                        }
                    },
                    0xd7 => if (pp == 1 and insn.isReg() and allow_256_int) {
                        return vecOpEnc(insn.regField(), 0, insn.rmField(), true, insn.vex_l, .pmovmskb, 0, insn.len, off);
                    },
                    0x6e => if (pp == 1 and insn.vex_l == 0) {
                        if (insn.isReg()) return vecOpEnc(insn.regField(), 0, insn.rmField(), true, 0, .mov_g2x, if (insn.rexW()) 64 else 32, insn.len, off);
                        if (vecMoveMemEnc(insn, next_raw, if (insn.rexW()) 8 else 4, false, off)) |op| return op;
                    },
                    0x7e => if ((pp == 1 or pp == 2) and insn.vex_l == 0) {
                        if (insn.isReg()) {
                            if (pp == 2) return vecOpEnc(insn.regField(), 0, insn.rmField(), true, 0, .movq, 0, insn.len, off);
                            return vecOpEnc(insn.rmField(), 0, insn.regField(), true, 0, .mov_x2g, if (insn.rexW()) 64 else 32, insn.len, off);
                        }
                        if (vecMoveMemEnc(insn, next_raw, if (pp == 2 or insn.rexW()) 8 else 4, pp == 1, off)) |op| return op;
                    },
                    0xd6 => if (pp == 1 and insn.vex_l == 0) {
                        if (insn.isReg()) return vecOpEnc(insn.rmField(), 0, insn.regField(), true, 0, .movq, 0, insn.len, off);
                        if (vecMoveMemEnc(insn, next_raw, 8, true, off)) |op| return op;
                    },
                    0x60...0x62, 0x68...0x6a, 0x6c, 0x6d => if (pp == 1 and insn.isReg() and allow_256_int) {
                        return vecOpEnc(insn.regField(), insn.vex_vvvv, insn.rmField(), true, insn.vex_l, .unpack, unpackControl(insn.op), insn.len, off);
                    },
                    0xf4, 0xf5 => if (pp == 1 and insn.isReg() and allow_256_int) {
                        return vecOpEnc(insn.regField(), insn.vex_vvvv, insn.rmField(), true, insn.vex_l, .pmul_wide, insn.op & 1, insn.len, off);
                    },
                    0x70 => if (pp != 0 and insn.isReg() and allow_256_int) {
                        const kind: VecKind = if (pp == 1) .pshufd else .pshufw;
                        const control = (insn.imm & 0xff) | (@as(u64, @intFromBool(pp == 2)) << 8);
                        return vecOpEnc(insn.regField(), 0, insn.rmField(), true, insn.vex_l, kind, control, insn.len, off);
                    },
                    0x71, 0x72, 0x73 => if (pp == 1 and insn.isReg() and allow_256_int) {
                        const sub: u3 = @truncate((insn.modrm >> 3) & 7);
                        const vk: ?VecKind = if (insn.op == 0x71) switch (sub) {
                            2 => .psrlw_i,
                            4 => .psraw_i,
                            6 => .psllw_i,
                            else => null,
                        } else if (insn.op == 0x72) switch (sub) {
                            2 => .psrld_i,
                            4 => .psrad_i,
                            6 => .pslld_i,
                            else => null,
                        } else switch (sub) {
                            2 => .psrlq_i,
                            6 => .psllq_i,
                            else => null,
                        };
                        if (vk) |k| return vecOpEnc(insn.vex_vvvv, insn.rmField(), insn.rmField(), true, insn.vex_l, k, insn.imm & 0xff, insn.len, off);
                    },
                    0x64...0x66, 0x74...0x76, 0xd4, 0xd8...0xda, 0xdc...0xde, 0xe8...0xea, 0xec...0xee, 0xf8...0xfe => if (pp == 1 and insn.isReg() and allow_256_int) {
                        const vk: ?VecKind = switch (insn.op) {
                            0xdc, 0xec, 0xfc => .paddb,
                            0xdd, 0xed, 0xfd => .paddw,
                            0xfe => .paddd,
                            0xd4 => .paddq,
                            0xd8, 0xe8, 0xf8 => .psubb,
                            0xd9, 0xe9, 0xf9 => .psubw,
                            0xfa => .psubd,
                            0xfb => .psubq,
                            0x74 => .pcmpeqb,
                            0x75 => .pcmpeqw,
                            0x76 => .pcmpeqd,
                            0x64 => .pcmpgtb,
                            0x65 => .pcmpgtw,
                            0x66 => .pcmpgtd,
                            0xda => .pminub,
                            0xde => .pmaxub,
                            0xea => .pminsw,
                            0xee => .pmaxsw,
                            else => null,
                        };
                        if (vk) |k| return vecOpEnc(insn.regField(), insn.vex_vvvv, insn.rmField(), true, insn.vex_l, k, packedSaturation(insn.op), insn.len, off);
                    },
                    else => {},
                }
            } else if (insn.map == .of38 and insn.isReg() and pp == 1 and allow_256_int) {
                const dst = insn.regField();
                const rm = insn.rmField();
                switch (insn.op) {
                    0x00 => return vecOpEnc(dst, insn.vex_vvvv, rm, true, insn.vex_l, .pshufb, 0, insn.len, off),
                    0x18, 0x58 => return vecOpEnc(dst, 0, rm, true, insn.vex_l, .vpbroadcastd, 0, insn.len, off),
                    0x19, 0x59 => return vecOpEnc(dst, 0, rm, true, insn.vex_l, .vpbroadcastq, 0, insn.len, off),
                    0x78 => if (hasFeat(isa, .avx2)) return vecOpEnc(dst, 0, rm, true, insn.vex_l, .vpbroadcastb, 0, insn.len, off),
                    0x79 => if (hasFeat(isa, .avx2)) return vecOpEnc(dst, 0, rm, true, insn.vex_l, .vpbroadcastw, 0, insn.len, off),
                    0x29 => return vecOpEnc(dst, insn.vex_vvvv, rm, true, insn.vex_l, .pcmpeqq, 0, insn.len, off),
                    0x37 => return vecOpEnc(dst, insn.vex_vvvv, rm, true, insn.vex_l, .pcmpgtq, 0, insn.len, off),
                    0x38 => return vecOpEnc(dst, insn.vex_vvvv, rm, true, insn.vex_l, .pminsb, 0, insn.len, off),
                    0x39 => return vecOpEnc(dst, insn.vex_vvvv, rm, true, insn.vex_l, .pminsd, 0, insn.len, off),
                    0x3b => return vecOpEnc(dst, insn.vex_vvvv, rm, true, insn.vex_l, .pminud, 0, insn.len, off),
                    0x3c => return vecOpEnc(dst, insn.vex_vvvv, rm, true, insn.vex_l, .pmaxsb, 0, insn.len, off),
                    0x3d => return vecOpEnc(dst, insn.vex_vvvv, rm, true, insn.vex_l, .pmaxsd, 0, insn.len, off),
                    0x3f => return vecOpEnc(dst, insn.vex_vvvv, rm, true, insn.vex_l, .pmaxud, 0, insn.len, off),
                    0x40 => return vecOpEnc(dst, insn.vex_vvvv, rm, true, insn.vex_l, .pmulld, 0, insn.len, off),
                    0xdb => if (hasFeat(isa, .aes) and insn.vex_l == 0) return vecOpEnc(dst, 0, rm, true, 0, .aesimc, 0, insn.len, off),
                    0xdc => if (hasFeat(isa, .aes) and insn.vex_l == 0) return vecOpEnc(dst, insn.vex_vvvv, rm, true, 0, .aesenc, 0, insn.len, off),
                    0xdd => if (hasFeat(isa, .aes) and insn.vex_l == 0) return vecOpEnc(dst, insn.vex_vvvv, rm, true, 0, .aesenclast, 0, insn.len, off),
                    0xde => if (hasFeat(isa, .aes) and insn.vex_l == 0) return vecOpEnc(dst, insn.vex_vvvv, rm, true, 0, .aesdec, 0, insn.len, off),
                    0xdf => if (hasFeat(isa, .aes) and insn.vex_l == 0) return vecOpEnc(dst, insn.vex_vvvv, rm, true, 0, .aesdeclast, 0, insn.len, off),
                    else => {},
                }
            } else if (insn.map == .of3a and insn.op == 0x0f and pp == 1 and insn.isReg() and allow_256_int) {
                return vecOpEnc(insn.regField(), insn.vex_vvvv, insn.rmField(), true, insn.vex_l, .palignr, insn.imm & 0xff, insn.len, off);
            }
        }
    }

    const ends = isEndingInsn(insn);
    return .{
        .op = .{
            .h = .generic,
            .sz = if (insn.is_compat) 1 else 0,
            .len = insn.len,
            .off = off,
            .imm = raw_off,
        },
        .ends = ends,
    };
}

fn isEndingInsn(insn: d.Insn) bool {
    if (insn.is_vex) return false;
    return switch (insn.map) {
        .one => switch (insn.op) {
            0x70...0x7f, 0xc2, 0xc3, 0xca, 0xcb, 0xcc, 0xcd, 0xce, 0xcf, 0xe0...0xe3, 0xe8, 0xe9, 0xeb, 0xf4 => true,
            0xff => blk: {
                const sub = (insn.modrm >> 3) & 7;
                break :blk sub >= 2 and sub <= 5;
            },
            else => false,
        },
        .of => switch (insn.op) {
            0x05, 0x0b, 0x34, 0x80...0x8f, 0xb9, 0xff => true,
            else => false,
        },
        else => false,
    };
}
