//! Frames of x86-64 functions that have no unwind records. Windows needs a
//! `.pdata` record to step over a function that moves the stack pointer, and
//! optimised Roc functions have none.
//!
//! `add` reads the whole code of such a function once, before any sample is
//! taken, and follows every path through it: each push, pop and constant
//! change of rsp. The result says, for every instruction, how far the return
//! address is from rsp and where the registers that belong to the caller are
//! saved. A function with an instruction this file does not know, with any
//! other use of rsp, or with two paths that disagree is refused, and a stack
//! that reaches it ends there. So a frame is stepped over exactly or not at
//! all: no caller is guessed.
//!
//! `step` runs while the sampled thread is paused. It allocates nothing and
//! reads no memory but these tables and the paused thread's stack.

const std = @import("std");

/// Registers in the order the processor numbers them, then rip: the layout of
/// `CONTEXT` from `Rax`.
pub const Regs = [17]usize;
const rsp = 4;
const rip = 16;

const max_saved = 10;

/// The stack between rsp and the return address.
const State = struct {
    /// Bytes from rsp to the return address.
    depth: u32 = 0,
    saved: u8 = 0,
    regs: [max_saved]u8 = @splat(0),
    /// Where each is, in bytes below the return address.
    at: [max_saved]u32 = @splat(0),

    fn eql(a: State, b: State) bool {
        return a.depth == b.depth and a.saved == b.saved and std.mem.eql(u8, a.regs[0..a.saved], b.regs[0..b.saved]) and std.mem.eql(u32, a.at[0..a.saved], b.at[0..b.saved]);
    }
};

/// `state` holds from the instruction at `offset` to the next point.
const Point = struct { offset: u32, state: ?State };

const Function = struct { start: usize, end: usize, points: []const Point };

const Kind = enum { plain, call, jump, branch, indirect_jump, ret, stop, push, pop, add_rsp, sub_rsp, sub_rsp_rax };

const Insn = struct {
    len: u8,
    kind: Kind = .plain,
    /// A push or pop.
    reg: u8 = 0,
    /// The distance of a direct jump or branch from the next instruction, or
    /// the bytes added to or taken from rsp.
    value: i64 = 0,
};

const Reader = struct {
    code: []const u8,
    at: usize = 0,

    fn byte(r: *Reader) ?u8 {
        if (r.at >= r.code.len) return null;
        defer r.at += 1;
        return r.code[r.at];
    }

    fn skip(r: *Reader, n: usize) ?void {
        if (n > r.code.len - r.at) return null;
        r.at += n;
    }

    fn signed(r: *Reader, comptime T: type) ?i64 {
        const n = @sizeOf(T);
        if (n > r.code.len - r.at) return null;
        defer r.at += n;
        return std.mem.readInt(T, r.code[r.at..][0..n], .little);
    }

    /// The memory operand that follows a ModRM byte.
    fn operand(r: *Reader, modrm: u8) ?void {
        const mod = modrm >> 6;
        if (mod == 3) return;
        var disp: usize = switch (mod) {
            1 => 1,
            2 => 4,
            else => 0,
        };
        if (modrm & 7 == 4) {
            const sib = r.byte() orelse return null;
            if (mod == 0 and sib & 7 == 5) disp = 4;
        } else if (mod == 0 and modrm & 7 == 5) disp = 4;
        return r.skip(disp);
    }
};

/// The instruction at the start of `code`, or null when it is not known, or
/// changes rsp in a way that is not followed here.
fn decode(code: []const u8) ?Insn {
    var r: Reader = .{ .code = code };
    var short = false;
    var op = r.byte() orelse return null;
    while (true) : (op = r.byte() orelse return null) switch (op) {
        0x66 => short = true,
        0x2E, 0x36, 0x3E, 0x26, 0x64, 0x65, 0xF0, 0xF2, 0xF3 => {},
        else => break,
    };
    var rex: u8 = 0;
    if (op & 0xF0 == 0x40) {
        rex = op;
        op = r.byte() orelse return null;
    }
    const high_rm: u8 = if (rex & 1 != 0) 8 else 0;
    const high_reg: u8 = if (rex & 4 != 0) 8 else 0;
    const imm: usize = if (short) 2 else 4;
    const plain = struct {
        fn f(reader: *const Reader, kind: Kind) Insn {
            return .{ .len = @intCast(reader.at), .kind = kind };
        }
    }.f;
    if (code.len > 15) r.code = code[0..15];

    switch (op) {
        0xC4, 0xC5, 0x62 => {
            // VEX and EVEX: vector instructions. None writes rsp.
            var map: u8 = 1;
            if (op == 0xC5) {
                _ = r.byte() orelse return null;
            } else {
                map = (r.byte() orelse return null) & 7;
                r.skip(if (op == 0x62) 2 else 1) orelse return null;
            }
            const vop = r.byte() orelse return null;
            if (map == 1 and vop == 0x77) return plain(&r, .plain);
            if (map == 0 or map > 3) return null;
            r.operand(r.byte() orelse return null) orelse return null;
            if (map == 3 or (map == 1 and switch (vop) {
                0x70...0x73, 0xC2, 0xC4, 0xC5, 0xC6 => true,
                else => false,
            })) r.skip(1) orelse return null;
            return plain(&r, .plain);
        },
        0x0F => {
            const second = r.byte() orelse return null;
            switch (second) {
                0x05, 0x31, 0x77, 0xA2, 0xC8...0xCB, 0xCD...0xCF => return plain(&r, .plain),
                0x0B => return plain(&r, .stop),
                0x80...0x8F => {
                    if (short) return null;
                    const to = r.signed(i32) orelse return null;
                    return .{ .len = @intCast(r.at), .kind = .branch, .value = to };
                },
                0x38, 0x3A => {
                    _ = r.byte() orelse return null;
                    r.operand(r.byte() orelse return null) orelse return null;
                    if (second == 0x3A) r.skip(1) orelse return null;
                    return plain(&r, .plain);
                },
                0x01, 0x0D, 0x10...0x1F, 0x28...0x2F, 0x40...0x76, 0x7C...0x7F, 0x90...0x9F, 0xA3...0xA5, 0xAB...0xB8, 0xBA...0xC7, 0xD0...0xFE => {
                    r.operand(r.byte() orelse return null) orelse return null;
                    switch (second) {
                        0x70...0x73, 0xA4, 0xAC, 0xBA, 0xC2, 0xC4, 0xC5, 0xC6 => r.skip(1) orelse return null,
                        else => {},
                    }
                    return plain(&r, .plain);
                },
                else => return null,
            }
        },
        0x50...0x57 => return .{ .len = @intCast(r.at), .kind = if (short) return null else .push, .reg = (op & 7) + high_rm },
        0x58...0x5F => return .{ .len = @intCast(r.at), .kind = if (short) return null else .pop, .reg = (op & 7) + high_rm },
        0x70...0x7F, 0xE0...0xE3 => {
            const to = r.signed(i8) orelse return null;
            return .{ .len = @intCast(r.at), .kind = .branch, .value = to };
        },
        0xE8, 0xE9 => {
            if (short) return null;
            const to = r.signed(i32) orelse return null;
            return .{ .len = @intCast(r.at), .kind = if (op == 0xE8) .call else .jump, .value = to };
        },
        0xEB => {
            const to = r.signed(i8) orelse return null;
            return .{ .len = @intCast(r.at), .kind = .jump, .value = to };
        },
        0xC3 => return plain(&r, .ret),
        0xCC => return plain(&r, .stop),
        0x90...0x93, 0x95...0x97, 0x94, 0xBC, 0xB8...0xBB, 0xBD...0xBF => {
            // `xchg rsp` and a constant for rsp.
            if (op & 7 == 4 and high_rm == 0) return null;
            if (op >= 0xB8) r.skip(if (rex & 8 != 0) 8 else imm) orelse return null;
            return plain(&r, .plain);
        },
        0x98, 0x99, 0x9B, 0x9E, 0x9F, 0xA4...0xA7, 0xAA...0xAF, 0xF5, 0xF8...0xFD => return plain(&r, .plain),
        0xA8 => {
            r.skip(1) orelse return null;
            return plain(&r, .plain);
        },
        0xA9 => {
            r.skip(imm) orelse return null;
            return plain(&r, .plain);
        },
        0xB0...0xB7 => {
            if (op == 0xB4 and rex != 0 and high_rm == 0) return null;
            r.skip(1) orelse return null;
            return plain(&r, .plain);
        },
        0x00...0x05, 0x08...0x0D, 0x10...0x15, 0x18...0x1D, 0x20...0x25, 0x28...0x2D, 0x30...0x35, 0x38...0x3D => switch (op & 7) {
            4 => {
                r.skip(1) orelse return null;
                return plain(&r, .plain);
            },
            5 => {
                r.skip(imm) orelse return null;
                return plain(&r, .plain);
            },
            else => {},
        },
        0x63, 0x69, 0x6B, 0x80, 0x81, 0x83, 0x84...0x8B, 0x8D, 0xC0, 0xC1, 0xC6, 0xC7, 0xD0...0xD3, 0xD8...0xDF, 0xF6, 0xF7, 0xFE, 0xFF => {},
        else => return null,
    }

    // One opcode byte and a ModRM byte.
    const modrm = r.byte() orelse return null;
    const field = (modrm >> 3) & 7;
    r.operand(modrm) orelse return null;
    const x87 = op >= 0xD8 and op <= 0xDF;
    const group = switch (op) {
        0x80, 0x81, 0x83, 0xC0, 0xC1, 0xC6, 0xC7, 0xD0...0xD3, 0xF6, 0xF7, 0xFE, 0xFF => true,
        else => x87,
    };
    var value: i64 = 0;
    switch (op) {
        0x69, 0x81, 0xC7 => value = if (short) r.signed(i16) orelse return null else r.signed(i32) orelse return null,
        0x6B, 0x80, 0x83, 0xC0, 0xC1, 0xC6 => value = r.signed(i8) orelse return null,
        0xF6 => if (field < 2) r.skip(1) orelse return null,
        0xF7 => if (field < 2) r.skip(imm) orelse return null,
        else => {},
    }
    const wide = rex & 8 != 0;
    const direct = modrm >> 6 == 3;
    // An eight-bit operand without REX names ah, not spl.
    const bytes = rex == 0 and switch (op) {
        0x80, 0x84, 0x86, 0x88, 0x8A, 0xC0, 0xC6, 0xD0, 0xD2, 0xF6, 0xFE => true,
        0x00...0x3F => op & 1 == 0,
        else => false,
    };
    const names_rsp = !x87 and !bytes;
    const rm_is_rsp = names_rsp and direct and modrm & 7 == 4 and high_rm == 0;
    const reg_is_rsp = names_rsp and !group and field == 4 and high_reg == 0;
    if (rm_is_rsp and wide and !short) switch (op) {
        0x81, 0x83 => switch (field) {
            0 => return .{ .len = @intCast(r.at), .kind = .add_rsp, .value = value },
            5 => return .{ .len = @intCast(r.at), .kind = .sub_rsp, .value = value },
            7 => return plain(&r, .plain),
            else => return null,
        },
        0x29 => if (field == 0 and high_reg == 0) return plain(&r, .sub_rsp_rax),
        else => {},
    };
    if (rm_is_rsp or reg_is_rsp) switch (op) {
        // rsp is read: a comparison, or a copy into another place.
        0x38...0x3B, 0x84, 0x85 => {},
        0x89 => if (rm_is_rsp) return null,
        0x8B => if (reg_is_rsp) return null,
        // rsp as the source of an addition to another register.
        0x01, 0x29 => if (rm_is_rsp) return null,
        0x03, 0x2B => if (reg_is_rsp) return null,
        else => return null,
    };
    if (op == 0xFF) return switch (field) {
        0, 1 => plain(&r, .plain),
        2 => plain(&r, .call),
        4 => plain(&r, .indirect_jump),
        else => null,
    };
    if (op == 0xFE and field > 1) return null;
    return plain(&r, .plain);
}

fn isNop(code: []const u8) bool {
    var at: usize = 0;
    while (at < code.len and (code[at] == 0x66 or code[at] == 0x2E)) at += 1;
    return at < code.len and (code[at] == 0x90 or (code[at] == 0x0F and at + 1 < code.len and code[at + 1] == 0x1F));
}

/// Whether `reg` belongs to the caller in the Windows convention.
fn preserved(reg: u8) bool {
    return switch (reg) {
        3, 5, 6, 7, 12...15 => true,
        else => false,
    };
}

/// The state after an instruction, or null when it breaks the frame.
fn after(insn: Insn, before: State, code: []const u8, at: usize) ?State {
    var s = before;
    switch (insn.kind) {
        .push => {
            s.depth += 8;
            // Another register is pushed only to make room.
            if (!preserved(insn.reg)) return s;
            if (s.saved == max_saved) return null;
            s.regs[s.saved] = insn.reg;
            s.at[s.saved] = s.depth;
            s.saved += 1;
        },
        .pop => {
            if (s.depth < 8) return null;
            const top = s.saved > 0 and s.at[s.saved - 1] == s.depth;
            if (top != preserved(insn.reg)) return null;
            if (top) {
                if (s.regs[s.saved - 1] != insn.reg) return null;
                s.saved -= 1;
            }
            s.depth -= 8;
        },
        .add_rsp, .sub_rsp => {
            const down = if (insn.kind == .sub_rsp) insn.value else -insn.value;
            const depth = @as(i64, s.depth) + down;
            if (@mod(down, 8) != 0 or depth < 0 or depth > std.math.maxInt(i32)) return null;
            s.depth = @intCast(depth);
            // No saved register may be left below rsp.
            if (s.saved > 0 and s.at[s.saved - 1] > s.depth) return null;
        },
        // `mov eax, SIZE; call __chkstk; sub rsp, rax`: a frame of a page or more.
        .sub_rsp_rax => {
            if (at < 10 or code[at - 5] != 0xE8 or code[at - 10] != 0xB8) return null;
            const size = std.mem.readInt(u32, code[at - 9 ..][0..4], .little);
            if (size % 8 != 0 or size > 1 << 30) return null;
            s.depth += size;
        },
        else => {},
    }
    return s;
}

/// Follow every path through `code`. Returns null when the frame is not known
/// at some reachable instruction. A direct jump that leaves the function with
/// a frame in place, or a branch into the middle of another, is put in `out`.
fn follow(gpa: std.mem.Allocator, start: usize, code: []const u8, leaves: *std.ArrayList(usize)) error{OutOfMemory}!?[]const Point {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var states: std.AutoHashMapUnmanaged(u32, State) = .empty;
    const Work = struct { at: u32, state: State };
    var work: std.ArrayList(Work) = .empty;
    // What follows a call, which may not return: looked at last.
    var later: std.ArrayList(Work) = .empty;
    var table_state: ?State = null;
    var swept: usize = 0;
    try work.append(arena, .{ .at = 0, .state = .{} });
    while (true) {
        const next: Work = work.pop() orelse weak: {
            while (later.pop()) |w| if (!states.contains(w.at)) break :weak w;
            // Code that only a jump table reaches has the frame of its jump.
            const state = table_state orelse break;
            while (swept < code.len) {
                if (states.contains(@intCast(swept))) {
                    swept += (decode(code[swept..]) orelse return null).len;
                    continue;
                }
                // Padding between blocks.
                const insn = decode(code[swept..]) orelse return null;
                if (insn.kind != .stop and !isNop(code[swept..])) break :weak .{ .at = @intCast(swept), .state = state };
                swept += insn.len;
            }
            break;
        };
        var at = next.at;
        var state = next.state;
        while (true) {
            // The end of the code, which only a call that does not return
            // may reach.
            if (at >= code.len) return null;
            const known = try states.getOrPut(arena, at);
            if (known.found_existing) {
                if (!known.value_ptr.eql(state)) return null;
                break;
            }
            known.value_ptr.* = state;
            const insn = decode(code[at..]) orelse return null;
            state = after(insn, state, code, at) orelse return null;
            const end: u32 = at + insn.len;
            switch (insn.kind) {
                .ret => {
                    if (state.depth != 0) return null;
                    break;
                },
                .stop => break,
                .call => {
                    if (end < code.len) try later.append(arena, .{ .at = end, .state = state });
                    break;
                },
                .indirect_jump => {
                    // Without a frame this can be a call in tail position.
                    if (table_state) |t| if (!t.eql(state)) return null;
                    table_state = state;
                    break;
                },
                .jump, .branch => {
                    const target = @as(i64, end) + insn.value;
                    if (target >= 0 and target < code.len) {
                        try work.append(arena, .{ .at = @intCast(target), .state = state });
                    } else {
                        // Leaving with a frame in place means that the target
                        // is the rest of this function.
                        const address: usize = @intCast(@as(i64, @intCast(start)) + target);
                        try leaves.append(gpa, if (state.depth == 0) address else address | (1 << 63));
                    }
                    if (insn.kind == .jump) break;
                },
                else => {},
            }
            at = end;
        }
    }

    // One point where the state changes, or is not known.
    const offsets = try arena.alloc(u32, states.count());
    var it = states.keyIterator();
    for (offsets) |*o| o.* = it.next().?.*;
    std.mem.sort(u32, offsets, {}, std.sort.asc(u32));
    var points: std.ArrayList(Point) = .empty;
    errdefer points.deinit(gpa);
    var end: u32 = 0;
    for (offsets) |offset| {
        const state = states.get(offset).?;
        if (offset > end) try points.append(gpa, .{ .offset = end, .state = null });
        const last: ?State = if (points.items.len > 0) points.items[points.items.len - 1].state else null;
        if (last == null or !last.?.eql(state)) try points.append(gpa, .{ .offset = offset, .state = state });
        end = @max(end, offset + decode(code[offset..]).?.len);
    }
    if (end < code.len) try points.append(gpa, .{ .offset = end, .state = null });
    return try points.toOwnedSlice(gpa);
}

pub const Table = struct {
    /// Sorted by address. A refused function has no points.
    functions: std.ArrayList(Function) = .empty,
    /// Addresses that a jump left a function for; the top bit marks one that
    /// kept its frame.
    leaves: std.ArrayList(usize) = .empty,
    /// The code whose functions without records are listed here.
    image: [2]usize = .{ 0, 0 },

    pub fn deinit(t: *Table, gpa: std.mem.Allocator) void {
        for (t.functions.items) |f| gpa.free(f.points);
        t.functions.deinit(gpa);
        t.leaves.deinit(gpa);
        t.* = .{};
    }

    /// Read the function at `start`, whose code is `code`, up to the next
    /// function. Call in address order, then `finish`.
    pub fn add(t: *Table, gpa: std.mem.Allocator, start: usize, code: []const u8) !void {
        const kept = t.leaves.items.len;
        const points = try follow(gpa, start, code, &t.leaves) orelse refused: {
            t.leaves.shrinkRetainingCapacity(kept);
            break :refused &.{};
        };
        try t.functions.append(gpa, .{ .start = start, .end = start + code.len, .points = points });
    }

    /// Refuse the functions that others jump into with a frame in place, or
    /// anywhere but at their start.
    pub fn finish(t: *Table, gpa: std.mem.Allocator) void {
        for (t.leaves.items) |leaf| {
            const address = leaf & ~(@as(usize, 1) << 63);
            const f = t.find(address) orelse continue;
            if (address == f.start and leaf == address) continue;
            gpa.free(f.points);
            f.points = &.{};
        }
        t.leaves.clearAndFree(gpa);
    }

    fn find(t: *const Table, address: usize) ?*Function {
        const list = t.functions.items;
        var lo: usize = 0;
        var hi: usize = list.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (list[mid].start <= address) lo = mid + 1 else hi = mid;
        }
        if (lo == 0 or address >= list[lo - 1].end) return null;
        return &list[lo - 1];
    }

    pub const Step = enum(c_int) { refused = 0, stepped = 1, other_module = 2 };

    /// Replace the registers of a function without records by its caller's.
    /// `interrupted` says that rip is the next instruction to run, and not a
    /// return address. No stack at or above `limit` is read.
    pub fn step(t: *const Table, regs: *Regs, interrupted: bool, limit: usize) Step {
        // A return address can be the start of the next function, after a
        // call that does not return: the call is what is in the caller.
        const address = if (interrupted) regs[rip] else regs[rip] -% 1;
        if (address < t.image[0] or address >= t.image[1]) return .other_module;
        const f = t.find(address) orelse return .refused;
        const offset = address - f.start;
        var state: ?State = null;
        var lo: usize = 0;
        var hi: usize = f.points.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (f.points[mid].offset <= offset) lo = mid + 1 else hi = mid;
        }
        if (lo > 0) state = f.points[lo - 1].state;
        const s = state orelse return .refused;
        const sp = regs[rsp];
        if (sp % 8 != 0 or sp >= limit or limit - sp < @as(usize, s.depth) + 8) return .refused;
        const back = sp + s.depth;
        for (s.regs[0..s.saved], s.at[0..s.saved]) |reg, at| regs[reg] = load(back - at);
        regs[rip] = load(back);
        regs[rsp] = back + 8;
        return .stepped;
    }

    fn load(address: usize) usize {
        return @as(*const usize, @ptrFromInt(address)).*;
    }
};

/// The step from offset `at` of a function whose stack holds 100, 101, ..
fn stepAt(code: []const u8, at: usize, interrupted: bool, room: usize) !?struct { ret: usize, moved: usize, rbx: usize } {
    const start = 0x10000;
    var table: Table = .{ .image = .{ start, start + 0x1000 } };
    defer table.deinit(std.testing.allocator);
    try table.add(std.testing.allocator, start, code);
    var stack: [16]usize = undefined;
    for (&stack, 0..) |*w, i| w.* = 100 + i;
    var regs: Regs = @splat(0);
    regs[rsp] = @intFromPtr(&stack);
    regs[rip] = start + at;
    if (table.step(&regs, interrupted, @intFromPtr(&stack) + room * 8) != .stepped) return null;
    return .{ .ret = regs[rip], .moved = (regs[rsp] - @intFromPtr(&stack)) / 8, .rbx = regs[3] };
}

test "a frame is known at each step of its prologue and epilogue" {
    // push rbx; sub rsp, 32; nop; call; add rsp, 32; pop rbx; ret
    const code = "\x53\x48\x83\xEC\x20\x90\xE8\x00\x01\x00\x00\x48\x83\xC4\x20\x5B\xC3";
    for ([_][3]usize{
        // Offset, words to the return address, and where rbx is (0: in rbx).
        .{ 0, 0, 0 }, .{ 1, 1, 100 }, .{ 5, 5, 104 }, .{ 6, 5, 104 }, .{ 11, 5, 104 }, .{ 15, 1, 100 }, .{ 16, 0, 0 },
    }) |case| {
        const step = (try stepAt(code, case[0], true, 16)).?;
        try std.testing.expectEqual(100 + case[1], step.ret);
        try std.testing.expectEqual(case[1] + 1, step.moved);
        try std.testing.expectEqual(case[2], step.rbx);
    }
    // The return address lies at the limit: not read.
    try std.testing.expectEqual(null, try stepAt(code, 6, true, 5));
    // Outside the function.
    try std.testing.expectEqual(null, try stepAt(code, code.len, true, 16));
}

test "a leaf returns to the word at rsp" {
    // lea eax, [rcx+rdx]; ret
    const step = (try stepAt("\x8D\x04\x11\xC3", 3, true, 16)).?;
    try std.testing.expectEqual(100, step.ret);
}

test "a call that does not return belongs to the function that made it" {
    // sub rsp, 40; call, and then the next function.
    const code = "\x48\x83\xEC\x28\xE8\x00\x01\x00\x00";
    try std.testing.expectEqual(105, (try stepAt(code, code.len, false, 16)).?.ret);
}

test "a frame that is not followed is refused" {
    for ([_][]const u8{
        // sub rsp, rcx; ret: an amount that is not known.
        "\x48\x29\xCC\xC3",
        // mov rsp, rbp; pop rbp; ret
        "\x55\x48\x89\xE5\x48\x89\xEC\x5D\xC3",
        // and rsp, -32; ret
        "\x48\x83\xE4\xE0\xC3",
        // lea rsp, [rsp+8]; ret
        "\x48\x8D\x64\x24\x08\xC3",
        // enter; leave; ret
        "\xC8\x20\x00\x00\xC9\xC3",
        // sub rsp, 32; ret: the frame is not removed.
        "\x48\x83\xEC\x20\xC3",
        // push rbx; pop rsi; ret: another register comes back.
        "\x53\x5E\xC3",
        // test cl, cl; je +4; sub rsp, 32; nop; add rsp, 32; ret: two frames
        // at the nop.
        "\x84\xC9\x74\x04\x48\x83\xEC\x20\x90\x48\x83\xC4\x20\xC3",
        // An instruction that is not known, before the ret.
        "\x0F\x04\xC3",
        // The code ends without a return.
        "\x48\x83\xEC\x28\x90",
    }) |code| for (0..code.len) |at| try std.testing.expectEqual(null, try stepAt(code, at, true, 16));
}

test "the rest of a function that lies elsewhere is refused" {
    const gpa = std.testing.allocator;
    var table: Table = .{ .image = .{ 0x1000, 0x2000 } };
    defer table.deinit(gpa);
    // sub rsp, 40; jmp to the other part, which alone looks like a leaf that
    // does not return.
    try table.add(gpa, 0x1000, "\x48\x83\xEC\x28\xE9\x07\x00\x00\x00\xCC\xCC\xCC\xCC\xCC\xCC\xCC");
    try table.add(gpa, 0x1010, "\xE8\x00\x01\x00\x00");
    var stack: [16]usize = @splat(0x1234);
    var regs: Regs = @splat(0);
    regs[rsp] = @intFromPtr(&stack);
    regs[rip] = 0x1010;
    var copy = regs;
    try std.testing.expectEqual(.stepped, table.step(&copy, true, @intFromPtr(&stack) + 128));
    table.finish(gpa);
    copy = regs;
    try std.testing.expectEqual(.refused, table.step(&copy, true, @intFromPtr(&stack) + 128));
    regs[rip] = 0x3000;
    try std.testing.expectEqual(.other_module, table.step(&regs, true, @intFromPtr(&stack) + 128));
}

const Record = extern struct { start: u32, end: u32, info: u32 };
// Only Windows has these: see `win32` in ../native.zig.
const win32 = if (@import("builtin").os.tag == .windows) struct {
    extern "ntdll" fn RtlVirtualUnwind(flags: u32, base: usize, pc: usize, record: *const Record, context: *std.os.windows.CONTEXT, data: *?*anyopaque, frame: *u64, pointers: ?*anyopaque) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn GetModuleHandleA(name: [*:0]const u8) callconv(.winapi) ?*anyopaque;
} else struct {};

/// Whether a record describes a whole function that moves rsp by constants
/// and saves registers by pushing them, as optimised Roc code does.
fn pushesOnly(info: [*]const u8) bool {
    // A chained record, or a frame register.
    if (info[0] >> 3 & 4 != 0 or info[3] & 15 != 0) return false;
    var i: usize = 0;
    while (i < info[2]) switch (info[4 + 2 * i + 1] & 15) {
        0, 2 => i += 1,
        1 => i += if (info[4 + 2 * i + 1] >> 4 == 0) 2 else 3,
        // xmm registers.
        8 => i += 2,
        9 => i += 3,
        else => return false,
    };
    return true;
}

// The functions of a system library are read here without their unwind
// records. At each instruction, prologues and epilogues included, a step must
// then give what Windows gives from the record, or be refused.
test "a step without a record agrees with Windows at every instruction" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const words = 1 << 17;
    const stack = try gpa.alloc(usize, words);
    defer gpa.free(stack);
    for (stack, 0..) |*w, i| w.* = 0x1000_0000 + i;
    var functions: usize = 0;
    var refused: usize = 0;
    var compared: usize = 0;
    for ([_][*:0]const u8{ "ntdll.dll", "kernelbase.dll" }) |name| {
        const base = @intFromPtr(win32.GetModuleHandleA(name) orelse return error.NoModule);
        const header = base + @as(usize, @as(*const u32, @ptrFromInt(base + 0x3C)).*);
        const directory: *align(4) const [2]u32 = @ptrFromInt(header + 24 + 112 + 3 * 8);
        const records = @as([*]const Record, @ptrFromInt(base + directory[0]))[0 .. directory[1] / @sizeOf(Record)];
        for (records) |*record| {
            const start = base + record.start;
            const code = @as([*]const u8, @ptrFromInt(start))[0 .. record.end - record.start];
            if (!pushesOnly(@ptrFromInt(base + record.info))) continue;
            var table: Table = .{ .image = .{ start, start + code.len } };
            defer table.deinit(gpa);
            try table.add(gpa, start, code);
            functions += 1;
            if (table.functions.items[0].points.len == 0) {
                refused += 1;
                continue;
            }
            var at: usize = 0;
            while (at < code.len) {
                var regs: Regs = undefined;
                for (&regs, 0..) |*r, i| r.* = 0x2000 + i;
                regs[rsp] = @intFromPtr(stack.ptr);
                regs[rip] = start + at;
                var context: std.os.windows.CONTEXT = std.mem.zeroes(std.os.windows.CONTEXT);
                const native: *Regs = @ptrCast(&context.Rax);
                native.* = regs;
                const length = (decode(code[at..]) orelse break).len;
                if (table.step(&regs, true, @intFromPtr(stack.ptr) + words * 8) == .stepped) {
                    var data: ?*anyopaque = null;
                    var frame: u64 = 0;
                    _ = win32.RtlVirtualUnwind(0, base, start + at, record, &context, &data, &frame, null);
                    errdefer std.debug.print("{s}+{x}, instruction at +{x}\n", .{ name, record.start, at });
                    try std.testing.expectEqual(native[rip], regs[rip]);
                    try std.testing.expectEqual(native[rsp], regs[rsp]);
                    for (0..16) |r| if (preserved(@intCast(r))) try std.testing.expectEqual(native[r], regs[r]);
                    compared += 1;
                }
                at += length;
            }
        }
    }
    try std.testing.expect(refused * 2 < functions and compared > 10_000);
}
