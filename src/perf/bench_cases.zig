//! The cases of a Bench workload, as the host sees them.
//!
//! A workload's plan lists its cases, each a Roc value encoded with the
//! platform's binary codec (platform/Binary.roc): a number, or a record whose
//! fields are its parameters. This file reads the parameters out of that
//! encoding, names a case by them, and writes a new case by changing one
//! parameter of a declared case, so a case can be run at sizes the source
//! does not list (`--sizes`) without a rebuild. The sizes a workload's
//! `measure` reports use the same encoding.
//!
//! Encoding (version 1, after the prefix `RFZ 1 1`): a tag byte, then the
//! value. 0 Str (u64 length, bytes), 1 Bool (one byte), 2..11 integers U8, I8,
//! U16, I16, U32, I32, U64, I64, U128, I128 (little-endian), 12 F32, 13 F64,
//! 14 Dec, 15 the empty record, 20 list, 21 record (u64 count, then a Str
//! name and a value per field), 22 tuple, 23 tag (Str name, u64 count,
//! payloads), 24 dictionary. Every integer is little-endian.

const std = @import("std");

pub const prefix = [_]u8{ 82, 70, 90, 1, 1 };

/// A field named this is not a parameter: cases that differ only in it are
/// instances of one case.
pub const seed_name = "seed";

pub const Value = union(enum) {
    /// A whole number, with where its bytes are in the encoding. `[1024]`
    /// is a list of Dec where nothing says that it is one of integers, and
    /// its author wrote a whole number all the same.
    int: struct { value: i128, offset: usize, width: u8, signed: bool, written: Written = .integer },
    /// A number with a fraction, or one too large to be exact.
    float: f64,
    boolean: bool,
    text: []const u8,
    /// A tag without payloads: its name.
    tag: []const u8,
    /// A list, tuple, dictionary or tag with payloads: shown, not used.
    other: []const u8,

    pub fn number(v: Value) ?f64 {
        return switch (v) {
            .int => |i| @floatFromInt(i.value),
            .float => |f| f,
            else => null,
        };
    }
};

/// The type that a whole number is encoded in.
pub const Written = enum { integer, dec, f32, f64 };

const dec_one: i128 = 1_000_000_000_000_000_000;

/// The number `x` as a whole number, when it is one that doubles hold exactly.
fn wholeOf(x: f64) ?i128 {
    return if (@abs(x) <= 1 << 53 and @trunc(x) == x) @intFromFloat(x) else null;
}

pub const Param = struct {
    /// The field's name, `outer.inner` for a nested record, or "size" for a
    /// case that is a bare number.
    name: []const u8,
    value: Value,
};

pub const Error = error{ Malformed, OutOfMemory };

const Reader = struct {
    bytes: []const u8,
    at: usize,

    fn byte(r: *Reader) Error!u8 {
        if (r.at >= r.bytes.len) return error.Malformed;
        r.at += 1;
        return r.bytes[r.at - 1];
    }
    fn take(r: *Reader, n: usize) Error![]const u8 {
        if (n > r.bytes.len - r.at) return error.Malformed;
        r.at += n;
        return r.bytes[r.at - n .. r.at];
    }
    fn count(r: *Reader) Error!u64 {
        return std.mem.readInt(u64, (try r.take(8))[0..8], .little);
    }
    fn string(r: *Reader) Error![]const u8 {
        const n = try r.count();
        if (n > r.bytes.len) return error.Malformed;
        return r.take(@intCast(n));
    }
};

const Shape = struct { width: u8, signed: bool };

fn intShape(tag: u8) ?Shape {
    return switch (tag) {
        2 => .{ .width = 1, .signed = false },
        3 => .{ .width = 1, .signed = true },
        4 => .{ .width = 2, .signed = false },
        5 => .{ .width = 2, .signed = true },
        6 => .{ .width = 4, .signed = false },
        7 => .{ .width = 4, .signed = true },
        8 => .{ .width = 8, .signed = false },
        9 => .{ .width = 8, .signed = true },
        10 => .{ .width = 16, .signed = false },
        11 => .{ .width = 16, .signed = true },
        else => null,
    };
}

/// Skip one encoded value.
fn skip(r: *Reader, depth: usize) Error!void {
    if (depth > 64) return error.Malformed;
    const tag = try r.byte();
    if (intShape(tag)) |s| {
        _ = try r.take(s.width);
        return;
    }
    switch (tag) {
        0 => _ = try r.string(),
        1 => _ = try r.take(1),
        12 => _ = try r.take(4),
        13 => _ = try r.take(8),
        14 => _ = try r.take(16),
        15 => {},
        20, 21, 22, 23, 24 => {
            if (tag == 23) _ = try r.string();
            const n = try r.count();
            if (n > r.bytes.len) return error.Malformed;
            for (0..@intCast(n)) |_| {
                if (tag == 21) _ = try r.string();
                try skip(r, depth + 1);
                if (tag == 24) try skip(r, depth + 1);
            }
        },
        else => return error.Malformed,
    }
}

fn readValue(arena: std.mem.Allocator, r: *Reader, name: []const u8, out: *std.ArrayList(Param), depth: usize) Error!void {
    if (depth > 16) return error.Malformed;
    const start = r.at;
    const tag = try r.byte();
    if (intShape(tag)) |s| {
        const offset = r.at;
        const raw = try r.take(s.width);
        var buf: [16]u8 = @splat(0);
        @memcpy(buf[0..s.width], raw);
        if (s.signed and raw[s.width - 1] & 0x80 != 0) @memset(buf[s.width..], 0xff);
        const value = std.mem.readInt(i128, &buf, .little);
        try out.append(arena, .{ .name = name, .value = .{ .int = .{ .value = value, .offset = offset, .width = s.width, .signed = s.signed } } });
        return;
    }
    switch (tag) {
        0 => try out.append(arena, .{ .name = name, .value = .{ .text = try r.string() } }),
        1 => try out.append(arena, .{ .name = name, .value = .{ .boolean = (try r.byte()) != 0 } }),
        12 => {
            const offset = r.at;
            const x: f32 = @bitCast(std.mem.readInt(u32, (try r.take(4))[0..4], .little));
            // Past 2^24 a single holds only some of the whole numbers.
            const whole = if (@abs(x) <= 1 << 24) wholeOf(x) else null;
            try out.append(arena, .{ .name = name, .value = if (whole) |v| .{ .int = .{ .value = v, .offset = offset, .width = 4, .signed = true, .written = .f32 } } else .{ .float = x } });
        },
        13 => {
            const offset = r.at;
            const x: f64 = @bitCast(std.mem.readInt(u64, (try r.take(8))[0..8], .little));
            try out.append(arena, .{ .name = name, .value = if (wholeOf(x)) |v| .{ .int = .{ .value = v, .offset = offset, .width = 8, .signed = true, .written = .f64 } } else .{ .float = x } });
        },
        14 => {
            const offset = r.at;
            const attos = std.mem.readInt(i128, (try r.take(16))[0..16], .little);
            try out.append(arena, .{ .name = name, .value = if (@rem(attos, dec_one) == 0)
                .{ .int = .{ .value = @divExact(attos, dec_one), .offset = offset, .width = 16, .signed = true, .written = .dec } }
            else
                .{ .float = @as(f64, @floatFromInt(attos)) / 1e18 } });
        },
        15 => {},
        21 => {
            const n = try r.count();
            if (n > r.bytes.len) return error.Malformed;
            for (0..@intCast(n)) |_| {
                const field = try r.string();
                const full = if (name.len == 0) field else try std.fmt.allocPrint(arena, "{s}.{s}", .{ name, field });
                try readValue(arena, r, full, out, depth + 1);
            }
        },
        23 => {
            const tag_name = try r.string();
            const n = try r.count();
            if (n == 0) {
                try out.append(arena, .{ .name = name, .value = .{ .tag = tag_name } });
                return;
            }
            r.at = start;
            try skip(r, depth);
            try out.append(arena, .{ .name = name, .value = .{ .other = tag_name } });
        },
        20, 22, 24 => {
            r.at = start;
            try skip(r, depth);
            try out.append(arena, .{ .name = name, .value = .{ .other = switch (tag) {
                20 => "a list",
                22 => "a tuple",
                else => "a dictionary",
            } } });
        },
        else => return error.Malformed,
    }
}

/// The parameters of an encoded case or of encoded sizes: a bare number is
/// one parameter named `bare_name`; a record gives one per field.
pub fn decode(arena: std.mem.Allocator, bytes: []const u8, bare_name: []const u8) Error![]Param {
    if (bytes.len < prefix.len or !std.mem.eql(u8, bytes[0..prefix.len], &prefix)) return error.Malformed;
    var r: Reader = .{ .bytes = bytes, .at = prefix.len };
    var out: std.ArrayList(Param) = .empty;
    try readValue(arena, &r, "", &out, 0);
    if (r.at != bytes.len) return error.Malformed;
    for (out.items) |*p| if (p.name.len == 0) {
        p.name = bare_name;
    };
    return out.items;
}

pub fn find(params: []const Param, name: []const u8) ?Param {
    for (params) |p| if (std.mem.eql(u8, p.name, name)) return p;
    return null;
}

/// Whether a parameter is a size: a whole number that is not the seed.
pub fn isSize(p: Param) bool {
    return p.value == .int and !std.mem.eql(u8, p.name, seed_name);
}

/// The encoded case with whole parameter `name` set to `value`, or an
/// error when the case has no such parameter or the value does not fit.
pub fn withValue(arena: std.mem.Allocator, bytes: []const u8, params: []const Param, name: []const u8, value: u64) (Error || error{ NoSuchParameter, DoesNotFit })![]u8 {
    const p = find(params, name) orelse return error.NoSuchParameter;
    if (p.value != .int) return error.NoSuchParameter;
    const i = p.value.int;
    const out = try arena.dupe(u8, bytes);
    var buf: [16]u8 = @splat(0);
    switch (i.written) {
        .integer => {
            const bits: u16 = @as(u16, i.width) * 8 - @intFromBool(i.signed);
            if (bits < 64 and value >> @intCast(bits) != 0) return error.DoesNotFit;
            std.mem.writeInt(u64, buf[0..8], value, .little);
        },
        // The largest Dec is near 1.7e20, above every u64.
        .dec => std.mem.writeInt(i128, &buf, value * dec_one, .little),
        .f32 => {
            if (value > 1 << 24) return error.DoesNotFit;
            std.mem.writeInt(u32, buf[0..4], @bitCast(@as(f32, @floatFromInt(value))), .little);
        },
        .f64 => {
            if (value > 1 << 53) return error.DoesNotFit;
            std.mem.writeInt(u64, buf[0..8], @bitCast(@as(f64, @floatFromInt(value))), .little);
        },
    }
    @memcpy(out[i.offset .. i.offset + i.width], buf[0..i.width]);
    return out;
}

fn writeValue(arena: std.mem.Allocator, out: *std.ArrayList(u8), v: Value) Error!void {
    switch (v) {
        .int => |i| if (i.signed) try out.print(arena, "{d}", .{i.value}) else try out.print(arena, "{d}", .{@as(u128, @intCast(i.value))}),
        .float => |f| try out.print(arena, "{d}", .{f}),
        .boolean => |b| try out.appendSlice(arena, if (b) "true" else "false"),
        .text => |t| try out.print(arena, "\"{s}\"", .{t}),
        .tag => |t| try out.appendSlice(arena, t),
        .other => |t| try out.appendSlice(arena, t),
    }
}

/// A case's name from its parameters: "size 64" for a bare number, else
/// "nodes 100, density 2". With `with_seed` false the seed is left out:
/// the name of the case its instances share.
pub fn label(arena: std.mem.Allocator, params: []const Param, with_seed: bool) Error![]const u8 {
    return labelExcept(arena, params, if (with_seed) null else seed_name);
}

/// A case's name without the parameter `except`.
pub fn labelExcept(arena: std.mem.Allocator, params: []const Param, except: ?[]const u8) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    // The seed last: it names an instance of the case the rest name.
    for ([_]bool{ false, true }) |seeds| for (params) |p| {
        if (except) |name| if (std.mem.eql(u8, p.name, name)) continue;
        if (std.mem.eql(u8, p.name, seed_name) != seeds) continue;
        if (out.items.len > 0) try out.appendSlice(arena, ", ");
        try out.print(arena, "{s} ", .{p.name});
        try writeValue(arena, &out, p.value);
    };
    if (out.items.len == 0) return "case";
    return out.items;
}

/// The order of two cases by their parameters: numbers by their value, all
/// else by its text.
pub fn order(arena: std.mem.Allocator, a: []const Param, b: []const Param) std.math.Order {
    for (a, 0..) |x, i| {
        if (i >= b.len) return .gt;
        const y = b[i];
        const by_name = std.mem.order(u8, x.name, y.name);
        if (by_name != .eq) return by_name;
        const by_value = if (x.value == .int and y.value == .int)
            std.math.order(x.value.int.value, y.value.int.value)
        else if (x.value.number() != null and y.value.number() != null)
            std.math.order(x.value.number().?, y.value.number().?)
        else
            std.mem.order(u8, valueText(arena, x.value) catch "", valueText(arena, y.value) catch "");
        if (by_value != .eq) return by_value;
    }
    return if (a.len < b.len) .lt else .eq;
}

/// The value of a parameter as text, for listings and JSON.
pub fn valueText(arena: std.mem.Allocator, v: Value) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try writeValue(arena, &out, v);
    return out.items;
}

// ---------------------------------------------------------------------------

fn testEncodeU64(buf: *std.ArrayList(u8), a: std.mem.Allocator, v: u64) !void {
    try buf.append(a, 8);
    var b: [8]u8 = undefined;
    std.mem.writeInt(u64, &b, v, .little);
    try buf.appendSlice(a, &b);
}

fn testEncodeName(buf: *std.ArrayList(u8), a: std.mem.Allocator, name: []const u8) !void {
    var b: [8]u8 = undefined;
    std.mem.writeInt(u64, &b, name.len, .little);
    try buf.appendSlice(a, &b);
    try buf.appendSlice(a, name);
}

test "a bare number is a case named by its size" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(a, &prefix);
    try testEncodeU64(&buf, a, 4096);
    const params = try decode(a, buf.items, "size");
    try std.testing.expectEqual(@as(usize, 1), params.len);
    try std.testing.expectEqualStrings("size", params[0].name);
    try std.testing.expectEqual(@as(f64, 4096), params[0].value.number().?);
    try std.testing.expectEqualStrings("size 4096", try label(a, params, true));
    const bigger = try withValue(a, buf.items, params, "size", 8192);
    const again = try decode(a, bigger, "size");
    try std.testing.expectEqual(@as(f64, 8192), again[0].value.number().?);
}

test "a whole number is a size, whatever type Roc gave it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for ([_]Written{ .dec, .f64, .f32 }) |written| {
        const tag: u8, const width: usize = switch (written) {
            .dec => .{ 14, 16 },
            .f64 => .{ 13, 8 },
            else => .{ 12, 4 },
        };
        const encode = struct {
            fn of(gpa: std.mem.Allocator, w: Written, t: u8, n: usize, x: f64) ![]u8 {
                var b: [16]u8 = @splat(0);
                switch (w) {
                    .dec => std.mem.writeInt(i128, &b, @intFromFloat(x * 1e18), .little),
                    .f64 => std.mem.writeInt(u64, b[0..8], @bitCast(x), .little),
                    else => std.mem.writeInt(u32, b[0..4], @bitCast(@as(f32, @floatCast(x))), .little),
                }
                return std.mem.concat(gpa, u8, &.{ &prefix, &.{t}, b[0..n] });
            }
        }.of;
        const bytes = try encode(a, written, tag, width, 1024);
        const params = try decode(a, bytes, "size");
        try std.testing.expect(isSize(params[0]));
        try std.testing.expectEqual(@as(i128, 1024), params[0].value.int.value);
        try std.testing.expectEqualStrings("size 1024", try label(a, params, true));
        // The number set in its place is written as the program reads it.
        try std.testing.expectEqualSlices(u8, try encode(a, written, tag, width, 4096), try withValue(a, bytes, params, "size", 4096));
        const half = try decode(a, try encode(a, written, tag, width, 0.5), "size");
        try std.testing.expect(!isSize(half[0]));
        try std.testing.expectEqual(std.math.Order.lt, order(a, half, params));
        // Text would put 10 before 9.
        const nine = try decode(a, try encode(a, written, tag, width, 9.5), "size");
        const ten = try decode(a, try encode(a, written, tag, width, 10.5), "size");
        try std.testing.expectEqual(std.math.Order.lt, order(a, nine, ten));
    }
}

test "a record case gives a parameter per field, a seed and labels" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(a, &prefix);
    try buf.append(a, 21);
    var count: [8]u8 = undefined;
    std.mem.writeInt(u64, &count, 4, .little);
    try buf.appendSlice(a, &count);
    try testEncodeName(&buf, a, "nodes");
    try testEncodeU64(&buf, a, 100);
    try testEncodeName(&buf, a, "seed");
    try testEncodeU64(&buf, a, 3);
    try testEncodeName(&buf, a, "shape");
    try buf.append(a, 23);
    try testEncodeName(&buf, a, "Wide");
    std.mem.writeInt(u64, &count, 0, .little);
    try buf.appendSlice(a, &count);
    try testEncodeName(&buf, a, "small");
    try buf.appendSlice(a, &.{ 2, 7 });
    const params = try decode(a, buf.items, "size");
    try std.testing.expectEqual(@as(usize, 4), params.len);
    try std.testing.expectEqualStrings("nodes 100, shape Wide, small 7, seed 3", try label(a, params, true));
    try std.testing.expectEqualStrings("nodes 100, shape Wide, small 7", try label(a, params, false));
    try std.testing.expect(isSize(params[0]));
    try std.testing.expect(!isSize(params[1]));
    try std.testing.expect(!isSize(params[2]));
    try std.testing.expectError(error.DoesNotFit, withValue(a, buf.items, params, "small", 300));
    const changed = try withValue(a, buf.items, params, "small", 200);
    try std.testing.expectEqual(@as(f64, 200), (try decode(a, changed, "size"))[3].value.number().?);
    try std.testing.expectError(error.NoSuchParameter, withValue(a, buf.items, params, "shape", 1));
    try std.testing.expectError(error.Malformed, decode(a, buf.items[0 .. buf.items.len - 1], "size"));
}
