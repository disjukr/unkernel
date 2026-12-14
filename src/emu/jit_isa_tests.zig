// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Jeremy Su
//! Cross-front-end invariants of the shared block and JIT region caches.
const std = @import("std");
const t = std.testing;
const mach = @import("../a64/machine.zig");
const kwemu = @import("kwemu.zig");
const jc = @import("jitcore.zig");
const xrun = @import("../x64/run.zig");
const XRegs = @import("../x64/state.zig").Regs;

fn x86Block(cpu: *kwemu.Cpu, index: usize) bool {
    return kwemu.blockSetFor(true, cpu.priv.blocks[index].pc) == (index & ~@as(usize, kwemu.block_ways - 1));
}

fn expectRegionIsas(cpu: *kwemu.Cpu) !void {
    if (jc.enabled) {
        for (cpu.priv.jit.owner, 0..) |owner, slot| {
            if (owner == 0) continue;
            // The original owner or a guest can have been evicted. A live
            // home establishes the module's ISA; stale op numbers are not
            // executable copies of the entry that now occupies that slot.
            var x86: ?bool = null;
            for (cpu.priv.jit.members[slot]) |member| {
                if (member != 0 and jc.slotOf(&cpu.priv.blocks[member - 1]) == slot + 1) {
                    x86 = x86Block(cpu, member - 1);
                    break;
                }
            }
            try t.expect(x86 != null);
            for (cpu.priv.jit.members[slot], cpu.priv.jit.member_op[slot]) |member, op| {
                if (member == 0 or @as(u16, @truncate(cpu.priv.blocks[member - 1].op)) != op) continue;
                if (x86Block(cpu, member - 1) != x86.?) {
                    std.debug.print("mixed ISA region slot={} owner={} member={} owner_pc={x} member_pc={x}\n", .{
                        slot, owner - 1, member - 1, cpu.priv.blocks[owner - 1].pc, cpu.priv.blocks[member - 1].pc,
                    });
                    return error.TestUnexpectedResult;
                }
            }
        }
    }
}

test "a64 jit: shared regions retain ISA identity within one code page" {
    for ([_]bool{ false, true }) |x86_first| {
        var ms: [2]mach.Machine = .{ try mach.Machine.init(t.allocator), try mach.Machine.init(t.allocator) };
        defer for (&ms) |*m| m.deinit();
        for (&ms) |*m| {
            // ADD X0,X0,#1; SVC, and an x86 PXOR/INT3 elsewhere in the page.
            // Neither block is a self-loop, so its region can accept members.
            var words: [64]u32 = @splat(0xd503201f);
            words[0] = 0x91000400;
            words[1] = mach.svc0;
            m.code(0x10000, &words);
            @memcpy(m.at(0x10080)[0..5], &[_]u8{ 0x66, 0x0f, 0xef, 0xc0, 0xcc });
        }
        var xr: [2]XRegs = .{ .{}, .{} };
        for (&xr) |*r| {
            r.rip = 0x10080;
            r.ymm[0] = @splat(0xffff_ffff_ffff_ffff);
        }
        for (0..2) |stage| {
            if ((stage == 0) == x86_first) {
                for (&ms) |*m| m.cpu.budget = 100;
                const xe = xrun.run(ms[0].cpu, &xr[0]);
                const xref = xrun.runRef(ms[1].cpu, &xr[1]);
                try t.expectEqual(xref, xe);
                try t.expectEqualDeep(xr[1], xr[0]);
            } else {
                const ae = ms[0].run(100);
                const aref = ms[1].runRef(100);
                try t.expectEqual(aref, ae);
                try t.expectEqualDeep(ms[1].regs, ms[0].regs);
            }
            try expectRegionIsas(ms[0].cpu);
        }
        try t.expectEqual(ms[1].cpu.icount, ms[0].cpu.icount);
        try expectRegionIsas(ms[0].cpu);
        if (jc.enabled) {
            try t.expect(ms[0].cpu.priv.jit.compiles >= 2);
            try t.expectEqual(@as(u64, 0), ms[0].cpu.priv.jit.fails);
        }
    }
}

fn branch(from: u64, to: u64) u32 {
    return 0x14000000 | (@as(u32, @truncate((to -% from) >> 2)) & 0x03ffffff);
}

test "a64 jit: a foreign block replacing a region guest is excluded on rebuild" {
    if (!jc.enabled) return error.SkipZigTest;
    var ms: [2]mach.Machine = .{ try mach.Machine.init(t.allocator), try mach.Machine.init(t.allocator) };
    defer for (&ms) |*m| m.deinit();
    for (&ms) |*m| {
        var words: [64]u32 = @splat(0xd503201f);
        words[0] = 0x91000400;
        words[1] = branch(0x10004, 0x20000);
        words[16] = 0x91000442;
        words[17] = mach.svc0;
        m.code(0x10000, &words);
        words[0] = 0x91000421;
        words[1] = branch(0x20004, 0x10000);
        m.code(0x20000, &words);
        m.regs.pc = 0x10000;
        m.cpu.priv.jit.grow_threshold = 0;
    }
    try t.expectEqual(ms[1].runRef(100), ms[0].run(100));
    try t.expectEqualDeep(ms[1].regs, ms[0].regs);
    try t.expect(ms[0].cpu.priv.jit.exit_grows != 0);

    const cpu = ms[0].cpu;
    var source: ?usize = null;
    var guest: u32 = 0;
    for (cpu.priv.jit.owner, 0..) |owner, slot| {
        if (owner == 0) continue;
        for (cpu.priv.jit.members[slot]) |member| {
            if (member != 0 and jc.slotOf(&cpu.priv.blocks[member - 1]) != slot + 1) {
                source = slot;
                guest = member - 1;
                break;
            }
        }
        if (source != null) break;
    }
    try t.expect(source != null);
    const owner_pc = cpu.priv.blocks[cpu.priv.jit.owner[source.?] - 1].pc;
    const resume_pc = (owner_pc & ~@as(u64, 4095)) + 0x40;
    const set = @as(usize, guest) & ~@as(usize, kwemu.block_ways - 1);
    var pcs: [kwemu.block_ways + 1]u64 = undefined;
    var n: usize = 0;
    var pc: u64 = 0x30000;
    while (n < pcs.len and pc < 0x300000) : (pc += 4) {
        if (kwemu.blockSetFor(true, pc) != set or pc & 4095 > 4091) continue;
        if (n != 0 and pc >> 12 == pcs[n - 1] >> 12) continue;
        pcs[n] = pc;
        n += 1;
    }
    try t.expectEqual(pcs.len, n);
    for (&ms) |*m| for (pcs) |at| {
        m.code(at & ~@as(u64, 4095), &.{0xd503201f});
        @memcpy(m.at(at)[0..5], &[_]u8{ 0x66, 0x0f, 0xef, 0xc0, 0xcc });
    };
    // Keep every way hot, so the normal cache replacement policy really
    // reuses the guest's entry rather than repeatedly evicting a cold way.
    for (pcs) |at| {
        var xr: [2]XRegs = .{ .{}, .{} };
        for (&xr) |*r| r.rip = at;
        for (&ms) |*m| m.cpu.budget = 100;
        try t.expectEqual(xrun.runRef(ms[1].cpu, &xr[1]), xrun.run(cpu, &xr[0]));
        try t.expectEqualDeep(xr[1], xr[0]);
        if (x86Block(cpu, guest)) break;
    }
    try t.expect(x86Block(cpu, guest));
    try t.expect(cpu.priv.jit.owner[source.?] != 0);
    for (&ms) |*m| m.regs.pc = resume_pc;
    try t.expectEqual(ms[1].runRef(100), ms[0].run(100));
    try t.expectEqualDeep(ms[1].regs, ms[0].regs);
    try t.expectEqual(ms[1].cpu.icount, cpu.icount);
    try expectRegionIsas(cpu);
    try t.expectEqual(@as(u64, 0), cpu.priv.jit.fails);
}
