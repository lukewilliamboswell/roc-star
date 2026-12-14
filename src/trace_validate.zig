//! `TARGET validate DATABASE.sqlite... --query-file=FILE.sql`: check
//! recordings that another program's host wrote to SQLite databases against
//! the selected target.
//!
//! The command reads the databases, never the target. It runs the user's one
//! query on each and writes a recording as a CBOR sequence: a header that
//! holds the database's own account of the recording, then one map for each
//! result row. It gives those bytes to a supervised worker exactly as
//! `replay` gives it a file. The bytes are saved first, so
//! `TARGET replay SAVED_FILE` repeats a verdict after the database has gone,
//! and `TARGET validate --rows=SAVED_FILE` shows them as text.
//!
//! Extraction is all or nothing for each database: a result over a limit
//! leaves that database unread, so no verdict is ever given on part of a
//! result. Every database is read before any recording is checked.
//! One that could not be read is named, the recordings of the others are
//! still checked, and the command ends with exit code 2: codes 0 and 1 say
//! that everything asked for was checked.
//!
//! An accepted recording is told which of the target's goals it reached, and
//! the run which goals no recording reached. A recording that was not
//! accepted reaches no goal.

const std = @import("std");
const native = @import("native.zig");
const report_db = @import("report_db.zig");
const quality = @import("quality_runner.zig");
const agent = @import("perf/agent.zig");
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const report_format = "roc-star-validate/1";
/// The result column that names a recording and is left out of its rows.
pub const split_column = "trace";

pub const Limits = struct {
    /// One recording: the most a worker reads.
    max_recording_bytes: usize = quality.max_recording_len,
    /// Every recording of one run together, whichever database it came from:
    /// what the run leaves on disk.
    max_total_bytes: u64 = 1024 * 1024 * 1024,
    /// Each recording is one supervised process.
    max_recordings: usize = 4096,
    /// The result's columns are the keys of every row's map.
    max_columns: usize = 256,
    /// A database gives at least one recording, so more could not be checked.
    max_databases: usize = 4096,
};

/// What `extract` is told about the database its rows come from.
pub const Origin = struct {
    /// The name of the one recording of a query without a `trace` column.
    label: []const u8,
    /// Write `LABEL:` before each `trace` value, because another database of
    /// the run may hold the same value.
    qualify: bool = false,
    /// The item every recording of this database begins with; see `appendHeader`.
    header: []const u8 = "",
    /// What the databases read before this one gave. The run's limits count
    /// them, and a saved file's index goes on from them.
    recordings: usize = 0,
    bytes: u64 = 0,
};

/// The key of a recording's header, which no result column may have.
pub const header_key = "recording";
pub const header_version = 1;
/// The header holds the database's `trace_meta`, which is a few short rows.
const max_header_bytes = 1024 * 1024;

/// What a database says about its own recording: the one row of
/// `trace_integrity`, or of the `--integrity` query.
pub const Integrity = struct {
    /// The records the recording holds. Null when an `--integrity` query
    /// did not select it.
    records: ?u64,
    /// The records the recorder dropped.
    lost: u64,
    /// 1 when the run wrote its last record, and 0 when it did not.
    ended: u64,

    pub fn complete(self: Integrity) bool {
        return self.lost == 0 and self.ended != 0;
    }

    /// Why the recording is not whole, in the words `Model.trace_target`
    /// uses after `recording incomplete:`. Empty for a whole recording.
    pub fn fault(self: Integrity, buffer: *[160]u8) []const u8 {
        var n: usize = 0;
        if (self.lost != 0) {
            const text = if (self.records) |records|
                std.fmt.bufPrint(buffer, "lost {d} of {d} records", .{ self.lost, records +| self.lost })
            else
                std.fmt.bufPrint(buffer, "lost {d} records", .{self.lost});
            n = (text catch unreachable).len;
        }
        if (self.ended == 0) {
            const text = std.fmt.bufPrint(buffer[n..], "{s}the run did not end", .{if (n == 0) "" else ", and "}) catch unreachable;
            n += text.len;
        }
        return buffer[0..n];
    }
};

/// One row of `trace_meta`.
pub const MetaEntry = struct { key: []const u8, value: []const u8 };

/// The SQL text, and the query's whole run including the integrity check.
const max_sql_bytes = 1024 * 1024;
const default_query_timeout_ms = 60_000;
const default_timeout_ms = 10_000;
/// SQLite's heap in this process. A value is at most one recording, and a
/// sort spills to a temporary file, so sixteen recordings is ample.
const sqlite_heap_bytes = 16 * quality.max_recording_len;

pub const Recording = struct {
    /// The `trace` value, or the database's label; `LABEL:VALUE` when the
    /// run reads several databases with a `trace` column.
    name: []const u8,
    rows: u64 = 0,
    bytes: u64 = 0,
    sha256: [Sha256.digest_length]u8 = @splat(0),
};

/// Where and why extraction stopped, for the message.
pub const Problem = struct {
    buffer: [1024]u8 = undefined,
    len: usize = 0,

    fn set(self: *Problem, comptime fmt: []const u8, args: anytype) void {
        const text = std.fmt.bufPrint(&self.buffer, fmt, args) catch blk: {
            const cut = "...";
            @memcpy(self.buffer[self.buffer.len - cut.len ..], cut);
            break :blk self.buffer[0..];
        };
        self.len = text.len;
    }

    pub fn message(self: *const Problem) []const u8 {
        return self.buffer[0..self.len];
    }
};

pub const ExtractError = report_db.Error || Allocator.Error || error{
    InvalidUtf8,
    NoRows,
    TooManyColumns,
    DuplicateColumn,
    InvalidColumnName,
    ReservedColumn,
    NoIntegrity,
    InvalidIntegrity,
    InvalidMeta,
    HeaderTooLarge,
    RecordingTooLarge,
    TotalTooLarge,
    TooManyRecordings,
    SplitRecording,
    CannotWriteRecording,
};

// ---------------------------------------------------------------------------
// The bytes of a recording
//
// A recording is a CBOR sequence (RFC 8742): one map that is its header, then
// one map for each row. The format is private to this command and to
// `Model.trace_target`, whose reader is strict, so every item is written in
// preferred serialization (RFC 8949, section 4.2.1): definite lengths, each
// head in its shortest form, and each float in the shortest of 16, 32 and 64
// bits that holds its value. `cbor` is the only code that writes the format,
// and `cbor.show` the only code here that reads it, for `--rows`.

pub const cbor = struct {
    pub const Major = enum(u3) { unsigned, negative, bytes, text, array, map, tag, simple };

    /// The start of an item: its major type and its argument, in the fewest
    /// bytes that hold the argument.
    pub fn head(out: *std.ArrayList(u8), allocator: Allocator, major: Major, argument: u64) Allocator.Error!void {
        const top = @as(u8, @backingInt(major)) << 5;
        var buffer: [9]u8 = undefined;
        var n: usize = 1;
        if (argument < 24) {
            buffer[0] = top | @as(u8, @intCast(argument));
        } else if (argument <= std.math.maxInt(u8)) {
            buffer[0] = top | 24;
            buffer[1] = @intCast(argument);
            n = 2;
        } else if (argument <= std.math.maxInt(u16)) {
            buffer[0] = top | 25;
            std.mem.writeInt(u16, buffer[1..3], @intCast(argument), .big);
            n = 3;
        } else if (argument <= std.math.maxInt(u32)) {
            buffer[0] = top | 26;
            std.mem.writeInt(u32, buffer[1..5], @intCast(argument), .big);
            n = 5;
        } else {
            buffer[0] = top | 27;
            std.mem.writeInt(u64, buffer[1..9], argument, .big);
            n = 9;
        }
        try out.appendSlice(allocator, buffer[0..n]);
    }

    pub fn unsigned(out: *std.ArrayList(u8), allocator: Allocator, value: u64) Allocator.Error!void {
        try head(out, allocator, .unsigned, value);
    }

    pub fn integer(out: *std.ArrayList(u8), allocator: Allocator, value: i64) Allocator.Error!void {
        // The argument of a negative number is -1 - value: its complement.
        if (value < 0) return head(out, allocator, .negative, @bitCast(~value));
        try head(out, allocator, .unsigned, @intCast(value));
    }

    /// The shortest float that holds `value` exactly. Every NaN is the one
    /// NaN of 16 bits; an infinity and a signed zero fit 16 bits as they are.
    pub fn float(out: *std.ArrayList(u8), allocator: Allocator, value: f64) Allocator.Error!void {
        const half: f16 = @floatCast(value);
        const single: f32 = @floatCast(value);
        var buffer: [9]u8 = undefined;
        var n: usize = 3;
        if (std.math.isNan(value)) {
            buffer[0..3].* = .{ 0xf9, 0x7e, 0x00 };
        } else if (@as(f64, half) == value) {
            buffer[0] = 0xf9;
            std.mem.writeInt(u16, buffer[1..3], @bitCast(half), .big);
        } else if (@as(f64, single) == value) {
            buffer[0] = 0xfa;
            std.mem.writeInt(u32, buffer[1..5], @bitCast(single), .big);
            n = 5;
        } else {
            buffer[0] = 0xfb;
            std.mem.writeInt(u64, buffer[1..9], @bitCast(value), .big);
            n = 9;
        }
        try out.appendSlice(allocator, buffer[0..n]);
    }

    /// A text string. The caller gives UTF-8; `appendValue` writes any other
    /// text as bytes.
    pub fn text(out: *std.ArrayList(u8), allocator: Allocator, value: []const u8) Allocator.Error!void {
        try head(out, allocator, .text, value.len);
        try out.appendSlice(allocator, value);
    }

    pub fn bytes(out: *std.ArrayList(u8), allocator: Allocator, value: []const u8) Allocator.Error!void {
        try head(out, allocator, .bytes, value.len);
        try out.appendSlice(allocator, value);
    }

    pub fn nil(out: *std.ArrayList(u8), allocator: Allocator) Allocator.Error!void {
        try out.append(allocator, 0xf6);
    }

    /// The start of a map; `pairs` keys, each followed by its value, come next.
    pub fn map(out: *std.ArrayList(u8), allocator: Allocator, pairs: usize) Allocator.Error!void {
        try head(out, allocator, .map, pairs);
    }

    pub const ShowError = error{ EndOfBytes, IndefiniteLength, InvalidUtf8, TooDeep };
    /// A row is a map of values and the header a map of maps.
    const max_depth = 8;

    /// Append the item that starts at `source[at.*]` as text, in CBOR's
    /// diagnostic notation (RFC 8949, section 8), and move `at` past it:
    /// `{"seq": 3, "name": "job.requested", "id": null, "raw": h'00ff'}`.
    /// It shows what the bytes hold and does not check that they are in
    /// preferred serialization.
    pub fn show(out: *std.ArrayList(u8), allocator: Allocator, source: []const u8, at: *usize, depth: usize) (Allocator.Error || ShowError)!void {
        if (depth > max_depth) return error.TooDeep;
        if (at.* >= source.len) return error.EndOfBytes;
        const initial = source[at.*];
        at.* += 1;
        const major: Major = @fromBackingInt(@intCast(initial >> 5));
        const info: u5 = @truncate(initial);
        const width: usize = switch (info) {
            0...23 => 0,
            24 => 1,
            25 => 2,
            26 => 4,
            27 => 8,
            else => return error.IndefiniteLength,
        };
        if (source.len - at.* < width) return error.EndOfBytes;
        var argument: u64 = info;
        if (width != 0) {
            argument = 0;
            for (source[at.*..][0..width]) |byte| argument = argument << 8 | byte;
            at.* += width;
        }
        switch (major) {
            .unsigned => try out.print(allocator, "{d}", .{argument}),
            .negative => try out.print(allocator, "-{d}", .{@as(u128, argument) + 1}),
            .bytes, .text => {
                if (source.len - at.* < argument) return error.EndOfBytes;
                const held = source[at.*..][0..@intCast(argument)];
                at.* += held.len;
                if (major == .text) {
                    if (!std.unicode.utf8ValidateSlice(held)) return error.InvalidUtf8;
                    try appendQuoted(out, allocator, held);
                } else {
                    try out.appendSlice(allocator, "h'");
                    for (held) |byte| try out.appendSlice(allocator, &std.fmt.bytesToHex([1]u8{byte}, .lower));
                    try out.append(allocator, '\'');
                }
            },
            .array, .map => {
                const pairs = major == .map;
                try out.append(allocator, if (pairs) '{' else '[');
                var index: u64 = 0;
                while (index < argument) : (index += 1) {
                    if (index != 0) try out.appendSlice(allocator, ", ");
                    try show(out, allocator, source, at, depth + 1);
                    if (!pairs) continue;
                    try out.appendSlice(allocator, ": ");
                    try show(out, allocator, source, at, depth + 1);
                }
                try out.append(allocator, if (pairs) '}' else ']');
            },
            .tag => {
                try out.print(allocator, "{d}(", .{argument});
                try show(out, allocator, source, at, depth + 1);
                try out.append(allocator, ')');
            },
            .simple => switch (info) {
                20 => try out.appendSlice(allocator, "false"),
                21 => try out.appendSlice(allocator, "true"),
                22 => try out.appendSlice(allocator, "null"),
                23 => try out.appendSlice(allocator, "undefined"),
                25, 26, 27 => {
                    const value: f64 = switch (info) {
                        25 => @as(f16, @bitCast(@as(u16, @intCast(argument)))),
                        26 => @as(f32, @bitCast(@as(u32, @intCast(argument)))),
                        else => @bitCast(argument),
                    };
                    var buffer: [32]u8 = undefined;
                    try out.appendSlice(allocator, realText(&buffer, value));
                },
                else => try out.print(allocator, "simple({d})", .{argument}),
            },
        }
    }
};

/// `value` as Python's `repr(float)` writes it: the shortest digits that read
/// back as the same double, in positional notation when the decimal point
/// falls within sixteen digits and exponent notation otherwise. Null for an
/// infinity or a NaN.
pub fn formatReal(buffer: *[32]u8, value: f64) ?[]const u8 {
    if (!std.math.isFinite(value)) return null;
    var scratch: [std.fmt.float.min_buffer_size]u8 = undefined;
    // `[-]D[.DDD]e[-]X`, with the shortest round-trip digits.
    var shortest = std.fmt.float.render(&scratch, value, .{ .mode = .scientific }) catch unreachable;
    var at: usize = 0;
    if (shortest[0] == '-') {
        buffer[0] = '-';
        at = 1;
        shortest = shortest[1..];
    }
    const e = std.mem.indexOfScalar(u8, shortest, 'e').?;
    const exponent = std.fmt.parseInt(i32, shortest[e + 1 ..], 10) catch unreachable;
    var digit_buffer: [20]u8 = undefined;
    var count: usize = 0;
    for (shortest[0..e]) |c| if (c != '.') {
        digit_buffer[count] = c;
        count += 1;
    };
    const digits = digit_buffer[0..count];
    // The value is 0.DIGITS * 10^point.
    const point = exponent + 1;
    const out = buffer[at..];
    var n: usize = 0;
    if (point > -4 and point <= 16) {
        if (point <= 0) {
            out[0] = '0';
            out[1] = '.';
            n = 2;
            const zeros: usize = @intCast(-point);
            @memset(out[n..][0..zeros], '0');
            n += zeros;
            @memcpy(out[n..][0..count], digits);
            n += count;
        } else if (@as(usize, @intCast(point)) >= count) {
            @memcpy(out[0..count], digits);
            n = count;
            const zeros = @as(usize, @intCast(point)) - count;
            @memset(out[n..][0..zeros], '0');
            n += zeros;
            out[n] = '.';
            out[n + 1] = '0';
            n += 2;
        } else {
            const whole: usize = @intCast(point);
            @memcpy(out[0..whole], digits[0..whole]);
            out[whole] = '.';
            @memcpy(out[whole + 1 ..][0 .. count - whole], digits[whole..]);
            n = count + 1;
        }
    } else {
        out[0] = digits[0];
        n = 1;
        if (count > 1) {
            out[1] = '.';
            @memcpy(out[2..][0 .. count - 1], digits[1..]);
            n = count + 1;
        }
        const shown = point - 1;
        const tail = std.fmt.bufPrint(out[n..], "e{c}{d:0>2}", .{ @as(u8, if (shown < 0) '-' else '+'), @abs(shown) }) catch unreachable;
        n += tail.len;
    }
    return buffer[0 .. at + n];
}

/// A REAL for a person: `formatReal`, or the name of a value it does not write.
fn realText(buffer: *[32]u8, value: f64) []const u8 {
    return formatReal(buffer, value) orelse if (std.math.isNan(value)) "NaN" else if (value > 0) "Infinity" else "-Infinity";
}

/// `text`, which is UTF-8, between double quotes with JSON's escapes. Bytes
/// outside ASCII are written as they are.
fn appendQuoted(out: *std.ArrayList(u8), allocator: Allocator, text: []const u8) Allocator.Error!void {
    try out.ensureUnusedCapacity(allocator, text.len + 2);
    out.appendAssumeCapacity('"');
    var plain: usize = 0;
    for (text, 0..) |byte, index| {
        const escape: []const u8 = switch (byte) {
            '"' => "\\\"",
            '\\' => "\\\\",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            0x08 => "\\b",
            0x0c => "\\f",
            else => if (byte < 0x20) "" else continue,
        };
        try out.appendSlice(allocator, text[plain..index]);
        plain = index + 1;
        if (escape.len != 0) {
            try out.appendSlice(allocator, escape);
        } else {
            try out.print(allocator, "\\u{x:0>4}", .{byte});
        }
    }
    try out.appendSlice(allocator, text[plain..]);
    try out.append(allocator, '"');
}

/// One SQLite value: an INTEGER as an integer, a REAL as a float, TEXT as a
/// text string, a BLOB as a byte string and NULL as `null`. TEXT that is not
/// UTF-8 is a byte string too, because a text string must be UTF-8: a field
/// that expects text then fails by its type, and one that expects bytes
/// reads what the database holds.
pub fn appendValue(out: *std.ArrayList(u8), allocator: Allocator, value: report_db.Value) Allocator.Error!void {
    switch (value) {
        .null_value => try cbor.nil(out, allocator),
        .integer => |number| try cbor.integer(out, allocator, number),
        .real => |number| try cbor.float(out, allocator, number),
        .text => |text| if (std.unicode.utf8ValidateSlice(text)) try cbor.text(out, allocator, text) else try cbor.bytes(out, allocator, text),
        .blob => |bytes| try cbor.bytes(out, allocator, bytes),
    }
}

/// How every recording begins: a map of one pair whose key is `recording`.
const header_start = "\xa1\x69" ++ header_key;

/// A saved recording as text, for `--rows`: its header, then its rows, one
/// item to a line as `cbor.show` writes them. At the first byte that is not
/// part of an item this command writes, what came before stays in `out` and
/// `problem` says where it stopped.
pub fn appendRows(out: *std.ArrayList(u8), allocator: Allocator, recording: []const u8, problem: *Problem) (Allocator.Error || error{NotARecording})!void {
    if (!std.mem.startsWith(u8, recording, header_start)) {
        problem.set("it does not begin with a recording's header, so it is not a file validate saved", .{});
        return error.NotARecording;
    }
    var at: usize = 0;
    while (at < recording.len) {
        const start = at;
        const kept = out.items.len;
        cbor.show(out, allocator, recording, &at, 0) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                out.shrinkRetainingCapacity(kept);
                problem.set("the item at byte {d} {s}", .{ start, switch (err) {
                    error.EndOfBytes => "is cut short: the file ends inside it",
                    error.IndefiniteLength => "has a head that validate does not write",
                    error.InvalidUtf8 => "holds a text string that is not UTF-8",
                    error.TooDeep => "is nested more deeply than a row is",
                    error.OutOfMemory => unreachable,
                } });
                return error.NotARecording;
            },
        };
        try out.append(allocator, '\n');
    }
}

/// A `trace` value as the recording's name: text as it is, a number as
/// `--rows` would show it, NULL as `null`, a BLOB as hexadecimal digits.
fn recordingName(allocator: Allocator, value: report_db.Value) (Allocator.Error || error{InvalidUtf8})![]const u8 {
    switch (value) {
        .null_value => return "null",
        .integer => |number| return std.fmt.allocPrint(allocator, "{d}", .{number}),
        .real => |number| {
            var buffer: [32]u8 = undefined;
            return allocator.dupe(u8, realText(&buffer, number));
        },
        .text => |text| {
            if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
            return allocator.dupe(u8, text);
        },
        .blob => |bytes| {
            const digits = try allocator.alloc(u8, bytes.len * 2);
            for (bytes, 0..) |byte, index| digits[index * 2 ..][0..2].* = std.fmt.bytesToHex([1]u8{byte}, .lower);
            return digits;
        },
    }
}

/// The identity of a `trace` value: its type, then its bytes. `1` and `'1'`
/// are two recordings, as SQLite's `GROUP BY` would have them.
fn appendKey(out: *std.ArrayList(u8), allocator: Allocator, value: report_db.Value) Allocator.Error!void {
    switch (value) {
        .null_value => try out.append(allocator, 'n'),
        .integer => |number| {
            try out.append(allocator, 'i');
            try out.appendSlice(allocator, std.mem.asBytes(&number));
        },
        .real => |number| {
            try out.append(allocator, 'r');
            try out.appendSlice(allocator, std.mem.asBytes(&number));
        },
        .text => |text| {
            try out.append(allocator, 't');
            try out.appendSlice(allocator, text);
        },
        .blob => |bytes| {
            try out.append(allocator, 'b');
            try out.appendSlice(allocator, bytes);
        },
    }
}

/// A name for people and logs: one line, of bounded length.
fn displayName(allocator: Allocator, name: []const u8) []const u8 {
    const shown = agent.cut(name, 120);
    const out = allocator.alloc(u8, shown.len) catch return "?";
    for (shown, out) |byte, *slot| slot.* = if (byte < 0x20 or byte == 0x7f) ' ' else byte;
    if (shown.len == name.len) return out;
    return std.fmt.allocPrint(allocator, "{s}...", .{out}) catch out;
}

/// The part of a saved file's name that comes from the recording's name:
/// letters, digits, `.`, `_` and `-` are kept and every other character
/// becomes one `_`. The caller's index keeps two names apart, and keeps the
/// file from being a device name such as `NUL`.
pub fn fileStem(buffer: *[80]u8, name: []const u8) []const u8 {
    var n: usize = 0;
    for (name) |byte| {
        if (n == buffer.len) break;
        // One `_` for a whole UTF-8 sequence.
        if (byte & 0xC0 == 0x80) continue;
        buffer[n] = if (std.ascii.isAlphanumeric(byte) or byte == '.' or byte == '_' or byte == '-') byte else '_';
        n += 1;
    }
    if (n == 0) return "recording";
    return buffer[0..n];
}

/// The saved file of the recording at `index` of the run: `NNNN-STEM.recording`,
/// counted from one.
pub fn fileName(buffer: *[100]u8, index: usize, name: []const u8) []const u8 {
    var stem: [80]u8 = undefined;
    return std.fmt.bufPrint(buffer, "{d:0>4}-{s}.recording", .{ index + 1, fileStem(&stem, name) }) catch unreachable;
}

// ---------------------------------------------------------------------------
// What a database says about its own recording
//
// A recording that lost records, or was cut short, can satisfy every rule,
// because the record that would have broken one is the record that is
// missing. So the command reads what the database says about itself before
// it reads a row, and tells the target in the header of every recording.
// The contract is docs/platform-observability.adoc, "The trace table".

const stated_integrity_sql = "SELECT records, lost, ended FROM trace_integrity";
const meta_sql = "SELECT key, value FROM trace_meta";

/// Whether the database has a table or view of this name.
fn hasRelation(database: report_db.Database, name: []const u8) report_db.Error!bool {
    const stmt = try database.prepare("SELECT 1 FROM sqlite_schema WHERE type IN ('table','view') AND name = ?1 COLLATE NOCASE");
    defer stmt.finalize();
    try stmt.bindText(1, name);
    return try stmt.step() == .row;
}

/// The database's integrity: the row of its `trace_integrity`, or of `sql`
/// when the user supplied the facts with `--integrity`. There is no reading a
/// database that states neither. `sql` runs under the authorizer and limits
/// of the query itself.
pub fn readIntegrity(allocator: Allocator, database: report_db.Database, sql: ?[:0]const u8, allowed: report_db.Database.Extraction, problem: *Problem) ExtractError!Integrity {
    const what: []const u8 = if (sql == null) "trace_integrity" else "the --integrity query";
    if (sql == null and !try hasRelation(database, "trace_integrity")) {
        problem.set("it has no trace_integrity, so nothing says whether its recording is whole. validate first reads a one-row table or view named trace_integrity with the integer columns records, lost (the records the recorder dropped) and ended (1 when the run wrote its last record). For a database that keeps those facts elsewhere, supply them with --integrity=SQL or --integrity-file=FILE.sql: one SELECT that returns one row with the columns lost and ended, and optionally records", .{});
        return error.NoIntegrity;
    }
    const stmt = database.prepareExtraction(sql orelse stated_integrity_sql, allowed) catch |err| switch (err) {
        error.InvalidQuery, error.Sql => {
            const said = sqlError(database);
            if (sql == null) {
                problem.set("trace_integrity cannot be read{s}{s}; it must have the integer columns records, lost and ended", .{ if (said != null) ": " else "", said orelse "" });
            } else {
                problem.set("the --integrity query must be one read-only statement that returns rows and has no ? parameter{s}{s}", .{ if (said != null) ": " else "", said orelse "" });
            }
            return error.InvalidIntegrity;
        },
        else => return err,
    };
    defer stmt.finalize();

    var records_at: ?usize = null;
    var lost_at: ?usize = null;
    var ended_at: ?usize = null;
    for (0..stmt.columns()) |column| {
        const name = stmt.columnName(column);
        const slot = if (std.mem.eql(u8, name, "records")) &records_at else if (std.mem.eql(u8, name, "lost")) &lost_at else if (std.mem.eql(u8, name, "ended")) &ended_at else {
            problem.set("{s} returns a column named {s}; its columns are lost, ended and, optionally, records", .{ what, displayName(allocator, name) });
            return error.InvalidIntegrity;
        };
        if (slot.* != null) {
            problem.set("{s} returns two columns named {s}", .{ what, name });
            return error.InvalidIntegrity;
        }
        slot.* = column;
    }
    if (lost_at == null or ended_at == null) {
        problem.set("{s} returns no column named {s}; its columns are lost, ended and, optionally, records", .{ what, if (lost_at == null) "lost" else "ended" });
        return error.InvalidIntegrity;
    }

    if (try stmt.step() != .row) {
        problem.set("{s} returned no row; it must return exactly one", .{what});
        return error.InvalidIntegrity;
    }
    const integrity = Integrity{
        .records = if (records_at) |at| try integrityCount(stmt, at, "records", what, problem) else null,
        .lost = try integrityCount(stmt, lost_at.?, "lost", what, problem),
        .ended = try integrityCount(stmt, ended_at.?, "ended", what, problem),
    };
    if (integrity.ended > 1) {
        problem.set("{s} gives ended the value {d}; it is 1 when the run wrote its last record and 0 when it did not", .{ what, integrity.ended });
        return error.InvalidIntegrity;
    }
    if (try stmt.step() != .done) {
        problem.set("{s} returned more than one row; it must return exactly one, for the whole database", .{what});
        return error.InvalidIntegrity;
    }
    return integrity;
}

fn integrityCount(stmt: report_db.Statement, at: usize, name: []const u8, what: []const u8, problem: *Problem) ExtractError!u64 {
    const value = stmt.column(at);
    if (value == .integer and value.integer >= 0) return @intCast(value.integer);
    problem.set("{s} gives {s} a value that is not an INTEGER of zero or more ({s})", .{ what, name, switch (value) {
        .null_value => "NULL",
        .integer => "a negative INTEGER",
        .real => "a REAL",
        .text => "TEXT",
        .blob => "a BLOB",
    } });
    return error.InvalidIntegrity;
}

/// Every row of the database's `trace_meta`, in the order of the keys' bytes.
/// A database without the table has no entries. A number is written as
/// `--rows` would show it; a key or value that is NULL or a BLOB is an error, as
/// are two rows with one key.
pub fn readMeta(allocator: Allocator, database: report_db.Database, allowed: report_db.Database.Extraction, problem: *Problem) ExtractError![]const MetaEntry {
    if (!try hasRelation(database, "trace_meta")) return &.{};
    const stmt = database.prepareExtraction(meta_sql, allowed) catch |err| switch (err) {
        error.InvalidQuery, error.Sql => {
            const said = sqlError(database);
            problem.set("trace_meta cannot be read{s}{s}; it must have the columns key and value", .{ if (said != null) ": " else "", said orelse "" });
            return error.InvalidMeta;
        },
        else => return err,
    };
    defer stmt.finalize();

    var entries: std.ArrayList(MetaEntry) = .empty;
    var bytes: usize = 0;
    var row: u64 = 0;
    while (try stmt.step() == .row) {
        row += 1;
        var entry: MetaEntry = undefined;
        inline for (.{ "key", "value" }, 0..) |field, column| {
            @field(entry, field) = metaText(allocator, stmt.column(column)) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    problem.set("trace_meta row {d}: the {s} is {s}; keys and values are TEXT", .{ row, field, if (err == error.InvalidUtf8) "text that is not UTF-8" else "NULL, a BLOB or an infinity" });
                    return error.InvalidMeta;
                },
            };
        }
        bytes += entry.key.len + entry.value.len;
        if (bytes > max_header_bytes) {
            problem.set("trace_meta holds more than {d} bytes, the most a recording's header may carry", .{max_header_bytes});
            return error.HeaderTooLarge;
        }
        try entries.append(allocator, entry);
    }
    std.mem.sort(MetaEntry, entries.items, {}, struct {
        fn before(_: void, a: MetaEntry, b: MetaEntry) bool {
            return std.mem.order(u8, a.key, b.key) == .lt;
        }
    }.before);
    for (entries.items[0..entries.items.len -| 1], entries.items[@min(1, entries.items.len)..]) |a, b| {
        if (!std.mem.eql(u8, a.key, b.key)) continue;
        problem.set("trace_meta has two rows with the key {s}", .{displayName(allocator, a.key)});
        return error.InvalidMeta;
    }
    return entries.toOwnedSlice(allocator);
}

fn metaText(allocator: Allocator, value: report_db.Value) (Allocator.Error || error{ InvalidUtf8, NotText })![]const u8 {
    switch (value) {
        .text => |text| {
            if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
            return allocator.dupe(u8, text);
        },
        .integer => |number| return std.fmt.allocPrint(allocator, "{d}", .{number}),
        .real => |number| {
            var buffer: [32]u8 = undefined;
            return allocator.dupe(u8, formatReal(&buffer, number) orelse return error.NotText);
        },
        .null_value, .blob => return error.NotText,
    }
}

/// The item every recording begins with, before its rows: the map
///
///     {"recording": {"version": 1, "records": 676, "lost": 0, "ended": 1, "meta": {"detail": "debug"}}}
///
/// with `records` as `null` when an `--integrity` query did not give it. It
/// is the database's own account of the recording, so the target can refuse
/// one that is not whole (`recording incomplete:`) and a saved file gives the
/// same verdict under `replay`. With a `trace` column every recording of the
/// database carries the same header: the integrity is the database's. No row
/// can be mistaken for it, because `extract` refuses a result column named
/// `recording`. The keys and values of `meta` are UTF-8, as `readMeta` gives
/// them.
pub fn appendHeader(out: *std.ArrayList(u8), allocator: Allocator, integrity: Integrity, meta: []const MetaEntry) Allocator.Error!void {
    try cbor.map(out, allocator, 1);
    try cbor.text(out, allocator, header_key);
    try cbor.map(out, allocator, 5);
    try cbor.text(out, allocator, "version");
    try cbor.unsigned(out, allocator, header_version);
    try cbor.text(out, allocator, "records");
    if (integrity.records) |records| try cbor.unsigned(out, allocator, records) else try cbor.nil(out, allocator);
    try cbor.text(out, allocator, "lost");
    try cbor.unsigned(out, allocator, integrity.lost);
    try cbor.text(out, allocator, "ended");
    try cbor.unsigned(out, allocator, integrity.ended);
    try cbor.text(out, allocator, "meta");
    try cbor.map(out, allocator, meta.len);
    for (meta) |entry| {
        try cbor.text(out, allocator, entry.key);
        try cbor.text(out, allocator, entry.value);
    }
}

// ---------------------------------------------------------------------------
// From rows to recordings

/// Step `stmt` to its end, writing each row to `sink` as one map from the
/// names of its columns, in their order, to its values.
///
/// Without a `trace` column every row belongs to one recording named
/// `origin.label`. With one, consecutive rows that share its value form a
/// recording named by that value, and the column is left out of the row. A
/// value that comes back after another recording began is an error: its rows
/// were split by the query's order, and checking the two halves would give
/// two verdicts on one run.
///
/// Every recording begins with `origin.header`, which counts towards its
/// bytes and its digest and not towards its rows.
///
/// `sink` has `open(index, name)`, `write(bytes)` and `close()`, each failing
/// only with `error.CannotWriteRecording`. `index` counts the recordings of
/// the whole run, so it goes on from `origin.recordings`.
pub fn extract(allocator: Allocator, stmt: report_db.Statement, origin: Origin, limits: Limits, sink: anytype, problem: *Problem) ExtractError![]Recording {
    const column_count = stmt.columns();
    if (column_count > limits.max_columns) {
        problem.set("the query returns {d} columns; the limit is {d}", .{ column_count, limits.max_columns });
        return error.TooManyColumns;
    }
    var split: ?usize = null;
    const keys = try allocator.alloc([]const u8, column_count);
    const names = try allocator.alloc([]const u8, column_count);
    for (keys, names, 0..) |*key, *name, index| {
        name.* = try allocator.dupe(u8, stmt.columnName(index));
        for (names[0..index]) |earlier| if (std.mem.eql(u8, earlier, name.*)) {
            problem.set("the query returns two columns named {s}; name each column once with AS", .{displayName(allocator, name.*)});
            return error.DuplicateColumn;
        };
        if (std.mem.eql(u8, name.*, header_key)) {
            problem.set("the query returns a column named " ++ header_key ++ ", which is the key of the header validate writes before a recording's rows; give the column another name with AS", .{});
            return error.ReservedColumn;
        }
        if (std.mem.eql(u8, name.*, split_column)) split = index;
        // A key is a text string, which is UTF-8.
        if (!std.unicode.utf8ValidateSlice(name.*)) {
            problem.set("column {d} has a name that is not UTF-8", .{index + 1});
            return error.InvalidColumnName;
        }
        var encoded: std.ArrayList(u8) = .empty;
        try cbor.text(&encoded, allocator, name.*);
        key.* = try encoded.toOwnedSlice(allocator);
    }

    var recordings: std.ArrayList(Recording) = .empty;
    var seen: std.AutoHashMapUnmanaged([Sha256.digest_length]u8, void) = .empty;
    var line: std.ArrayList(u8) = .empty;
    var key: std.ArrayList(u8) = .empty;
    var current_key: std.ArrayList(u8) = .empty;
    var current: ?Recording = null;
    var hasher = Sha256.init(.{});
    var total: u64 = origin.bytes;
    var row: u64 = 0;

    while (try stmt.step() == .row) {
        row += 1;
        var begin: ?[]const u8 = null;
        if (split) |index| {
            const value = stmt.column(index);
            key.clearRetainingCapacity();
            try appendKey(&key, allocator, value);
            if (current == null or !std.mem.eql(u8, key.items, current_key.items)) {
                const value_name = recordingName(allocator, value) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.InvalidUtf8 => {
                        problem.set("row {d}: the trace column holds text that is not UTF-8, which cannot name a recording", .{row});
                        return err;
                    },
                };
                begin = if (origin.qualify) try std.fmt.allocPrint(allocator, "{s}:{s}", .{ origin.label, value_name }) else value_name;
                var digest: [Sha256.digest_length]u8 = undefined;
                Sha256.hash(key.items, &digest, .{});
                if (seen.contains(digest)) {
                    problem.set("row {d}: trace {s} comes back after another recording began; order the query by the trace column first, so each recording's rows are together", .{ row, displayName(allocator, begin.?) });
                    return error.SplitRecording;
                }
                try seen.put(allocator, digest, {});
                current_key.clearRetainingCapacity();
                try current_key.appendSlice(allocator, key.items);
            }
        } else if (current == null) begin = origin.label;

        if (begin) |name| {
            if (current) |finished| {
                try sink.close();
                try recordings.append(allocator, finish(finished, &hasher));
            }
            const index = origin.recordings + recordings.items.len;
            if (index >= limits.max_recordings) {
                problem.set("row {d} begins recording {d}; the limit is {d} recordings in one run", .{ row, index + 1, limits.max_recordings });
                return error.TooManyRecordings;
            }
            if (origin.header.len > limits.max_recording_bytes or total + origin.header.len > limits.max_total_bytes) {
                problem.set("row {d}: the header of recording {d} is {d} bytes, which passes what one recording or one run may hold", .{ row, index + 1, origin.header.len });
                return error.HeaderTooLarge;
            }
            current = .{ .name = name, .bytes = origin.header.len };
            hasher = Sha256.init(.{});
            try sink.open(index, name);
            try sink.write(origin.header);
            hasher.update(origin.header);
            total += origin.header.len;
        }

        line.clearRetainingCapacity();
        try cbor.map(&line, allocator, column_count - @intFromBool(split != null));
        for (keys, 0..) |column_key, index| {
            if (index == split) continue;
            try line.appendSlice(allocator, column_key);
            try appendValue(&line, allocator, stmt.column(index));
        }

        const recording = &current.?;
        if (recording.bytes + line.items.len > limits.max_recording_bytes) {
            problem.set("row {d}: recording {s} passes {d} bytes, the most one recording may hold", .{ row, displayName(allocator, recording.name), limits.max_recording_bytes });
            return error.RecordingTooLarge;
        }
        if (total + line.items.len > limits.max_total_bytes) {
            problem.set("row {d}: the result passes {d} bytes, the most one run may extract", .{ row, limits.max_total_bytes });
            return error.TotalTooLarge;
        }
        try sink.write(line.items);
        hasher.update(line.items);
        recording.bytes += line.items.len;
        recording.rows += 1;
        total += line.items.len;
    }
    if (current) |finished| {
        try sink.close();
        try recordings.append(allocator, finish(finished, &hasher));
    }
    if (recordings.items.len == 0) {
        problem.set("the query returned no rows, so there is nothing to check", .{});
        return error.NoRows;
    }
    return recordings.toOwnedSlice(allocator);
}

fn finish(recording: Recording, hasher: *Sha256) Recording {
    var done = recording;
    hasher.final(&done.sha256);
    return done;
}

/// Recordings as files `NNNN-NAME.recording` in one directory. `NNNN` counts the
/// recordings of the whole run, so two databases never write one file.
const FileSink = struct {
    allocator: Allocator,
    directory: []const u8,
    paths: std.ArrayList([]const u8) = .empty,
    file: ?*std.c.FILE = null,

    const Error = error{CannotWriteRecording};

    pub fn open(self: *FileSink, index: usize, name: []const u8) Error!void {
        var file_name: [100]u8 = undefined;
        const path = std.fmt.allocPrintSentinel(self.allocator, "{s}/{s}", .{ self.directory, fileName(&file_name, index, name) }, 0) catch return error.CannotWriteRecording;
        self.paths.append(self.allocator, path) catch return error.CannotWriteRecording;
        self.file = native.fopen(path.ptr, "wb") orelse return error.CannotWriteRecording;
    }

    pub fn write(self: *FileSink, bytes: []const u8) Error!void {
        if (std.c.fwrite(bytes.ptr, 1, bytes.len, self.file.?) != bytes.len) return error.CannotWriteRecording;
    }

    pub fn close(self: *FileSink) Error!void {
        const file = self.file.?;
        self.file = null;
        if (std.c.fclose(file) != 0) return error.CannotWriteRecording;
    }

    /// Drop the files written since there were `kept` of them: those of a
    /// database that could not be read to its end.
    fn forget(self: *FileSink, kept: usize) void {
        if (self.file) |file| _ = std.c.fclose(file);
        self.file = null;
        for (self.paths.items[kept..]) |path| std.Io.Dir.cwd().deleteFile(io(), path) catch {};
        self.paths.shrinkRetainingCapacity(kept);
    }
};

// ---------------------------------------------------------------------------
// The command

fn io() std.Io {
    std.Io.Threaded.global_single_threaded.allocator = std.heap.c_allocator;
    return std.Io.Threaded.global_single_threaded.io();
}

fn writeFd(fd: c_int, bytes: []const u8) void {
    var left = bytes;
    while (left.len > 0) {
        const n = native.write(fd, left.ptr, left.len);
        if (n <= 0) return;
        left = left[@intCast(n)..];
    }
}

/// An error of the command itself: exit code 2, on standard error.
fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    var buffer: [4096]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, "roc-star: validate: " ++ fmt ++ "\n", args) catch "roc-star: validate: failed\n";
    writeFd(2, text);
    std.c._exit(2);
}

const usage =
    \\usage: TARGET validate DATABASE.sqlite [DATABASE.sqlite...] --query-file=FILE.sql [OPTION...]
    \\       TARGET validate --rows=SAVED.recording
    \\  --query-file=FILE   the file holding the one SELECT that returns a recording's rows, in order
    \\  --query=SQL         the same statement on the command line, in place of --query-file
    \\  --integrity-file=FILE  for a database without trace_integrity: the file holding one SELECT
    \\                      that returns one row with the columns lost and ended, and optionally records
    \\  --integrity=SQL     the same statement on the command line, in place of --integrity-file
    \\  --timeout=SECONDS   deadline for the target on each recording (default: 10)
    \\  --query-timeout=SECONDS  deadline for reading each database (default: 60)
    \\  --report-dir=DIR    absent or empty directory for the saved recordings, run.log and report.json
    \\                      (default: a new directory under .roc-star/reports/ in the current directory)
    \\  --detailed          also list under each recording the goals it did not reach, and cut no list short
    \\  --rows=FILE         check nothing: print a saved recording as text, its header and then
    \\                      its rows, one to a line
    \\  --no-detect-leaks   disable the invocation leak check
    \\  --target=NAME       select one property from a suite
    \\  --agent             print one compact Markdown report on stdout
;

const Options = struct {
    sources: []const [:0]const u8 = &.{},
    query_file: ?[]const u8 = null,
    query: ?[]const u8 = null,
    integrity_file: ?[]const u8 = null,
    integrity: ?[]const u8 = null,
    timeout_ms: u64 = default_timeout_ms,
    query_timeout_ms: u64 = default_query_timeout_ms,
    report_dir: ?[]const u8 = null,
    detect_leaks: bool = true,
    detailed: bool = false,
    /// A saved recording to print, in place of everything else.
    rows: ?[]const u8 = null,
};

fn valueAfter(arg: []const u8, prefix: []const u8) ?[]const u8 {
    return if (std.mem.startsWith(u8, arg, prefix)) arg[prefix.len..] else null;
}

fn seconds(option: []const u8, value: []const u8) u64 {
    const parsed = std.fmt.parseUnsigned(u64, value, 10) catch 0;
    if (parsed == 0 or parsed > 24 * 60 * 60) fail("{s} needs a number of seconds from 1 to 86400", .{option});
    return parsed * 1000;
}

fn parseOptions(allocator: Allocator, argc: usize, argv: [*][*:0]u8) Options {
    var sources: std.ArrayList([:0]const u8) = .empty;
    var options = Options{};
    for (2..argc) |index| {
        const arg = std.mem.span(argv[index]);
        if (valueAfter(arg, "--query-file=")) |value| {
            if (options.query_file != null or value.len == 0) fail("give one --query-file=FILE", .{});
            options.query_file = value;
        } else if (valueAfter(arg, "--query=")) |value| {
            if (options.query != null or value.len == 0) fail("give one --query=SQL", .{});
            options.query = value;
        } else if (valueAfter(arg, "--integrity-file=")) |value| {
            if (options.integrity_file != null or value.len == 0) fail("give one --integrity-file=FILE", .{});
            options.integrity_file = value;
        } else if (valueAfter(arg, "--integrity=")) |value| {
            if (options.integrity != null or value.len == 0) fail("give one --integrity=SQL", .{});
            options.integrity = value;
        } else if (valueAfter(arg, "--rows=")) |value| {
            if (options.rows != null or value.len == 0) fail("give one --rows=FILE", .{});
            options.rows = value;
        } else if (valueAfter(arg, "--timeout=")) |value| {
            options.timeout_ms = seconds("--timeout", value);
        } else if (valueAfter(arg, "--query-timeout=")) |value| {
            options.query_timeout_ms = seconds("--query-timeout", value);
        } else if (valueAfter(arg, "--report-dir=")) |value| {
            if (options.report_dir != null or value.len == 0) fail("give one --report-dir=DIR", .{});
            options.report_dir = value;
        } else if (std.mem.eql(u8, arg, "--no-detect-leaks")) {
            options.detect_leaks = false;
        } else if (std.mem.eql(u8, arg, "--detailed")) {
            options.detailed = true;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            fail("unknown option {s}\n{s}", .{ arg, usage });
        } else {
            // One file twice would be two verdicts on one run.
            for (sources.items) |earlier| if (std.mem.eql(u8, earlier, arg)) fail("{s} is given twice; name each database once", .{arg});
            if (sources.items.len == (Limits{}).max_databases) fail("more than {d} databases; check them in several runs", .{(Limits{}).max_databases});
            sources.append(allocator, arg) catch fail("out of memory", .{});
        }
    }
    if (options.rows != null) {
        if (sources.items.len != 0 or options.query_file != null or options.query != null or options.integrity_file != null or options.integrity != null)
            fail("--rows=FILE prints one saved recording; give it without a database or a query", .{});
        return options;
    }
    if (sources.items.len == 0) fail("no database given\n{s}", .{usage});
    options.sources = sources.items;
    if (options.query_file == null and options.query == null) fail("no query given\n{s}", .{usage});
    if (options.query_file != null and options.query != null) fail("give the query once: with --query-file=FILE or with --query=SQL", .{});
    if (options.integrity_file != null and options.integrity != null) fail("give the integrity query once: with --integrity-file=FILE or with --integrity=SQL", .{});
    return options;
}

/// One statement, from the command line or from a file. `what` names it in a message.
fn readSql(allocator: Allocator, comptime what: []const u8, inline_sql: ?[]const u8, file: ?[]const u8) [:0]const u8 {
    var text: []const u8 = inline_sql orelse "";
    if (file) |path| {
        text = std.Io.Dir.cwd().readFileAlloc(io(), path, allocator, .limited(max_sql_bytes + 1)) catch |err|
            fail("cannot read the " ++ what ++ " file {s}: {s}", .{ path, @errorName(err) });
        // Editors on Windows put a byte-order mark before the first keyword.
        if (std.mem.startsWith(u8, text, "\xEF\xBB\xBF")) text = text[3..];
    }
    if (text.len > max_sql_bytes) fail("the " ++ what ++ " is longer than {d} bytes", .{max_sql_bytes});
    if (std.mem.indexOfScalar(u8, text, 0) != null) fail("the " ++ what ++ " holds a NUL byte", .{});
    return allocator.dupeSentinel(u8, text, 0) catch fail("out of memory", .{});
}

/// What the recordings of each database are named after: the file's name
/// without its extension, or the path as it was given when two databases of
/// the run share that name.
pub fn sourceLabels(allocator: Allocator, paths: []const [:0]const u8) Allocator.Error![]const []const u8 {
    const labels = try allocator.alloc([]const u8, paths.len);
    for (labels, paths, 0..) |*label, path, index| {
        const stem = std.fs.path.stem(path);
        const shared = for (paths, 0..) |other, at| {
            if (at != index and std.mem.eql(u8, std.fs.path.stem(other), stem)) break true;
        } else false;
        label.* = if (shared or stem.len == 0) path else stem;
    }
    return labels;
}

/// How `Model.trace_target` (platform/Model.roc) reports a recording it does
/// not accept: it crashes, and the first line of the message is its verdict,
/// beginning with one of these. A target built another way has no such line,
/// and whatever ends its worker is a rejection.
const unreadable_prefix = "recording unreadable:";
const rejected_prefix = "recording rejected:";
/// The recording's header says it lost records or was cut short.
const incomplete_prefix = "recording incomplete:";
const crash_marker = "[roc crashed] ";

/// The target's verdict line inside a failure message, when it is one.
pub fn verdictLine(message: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, message, crash_marker)) return null;
    const line = message[crash_marker.len..];
    for ([_][]const u8{ unreadable_prefix, rejected_prefix, incomplete_prefix }) |prefix| {
        if (std.mem.startsWith(u8, line, prefix)) return line;
    }
    return null;
}

const Checked = struct {
    recording: Recording,
    path: []const u8,
    /// Which database of the run it came from.
    source: usize = 0,
    /// What that database says about its recording: the header of `path`.
    integrity: Integrity,
    run: quality.SavedInputRun,

    /// `accepted`; `incomplete` when the recording lost records or was cut
    /// short; `unreadable` when the target could not decode the rows;
    /// `rejected`; or `error` when the worker itself failed.
    fn verdict(self: Checked) []const u8 {
        // Never `accepted` for a recording that is not whole, whatever the
        // target made of it.
        if (self.run.passed()) return if (self.integrity.complete()) "accepted" else "incomplete";
        if (self.infrastructure()) return "error";
        if (self.told()) |line| {
            if (std.mem.startsWith(u8, line, incomplete_prefix)) return "incomplete";
            if (std.mem.startsWith(u8, line, unreadable_prefix)) return "unreadable";
        }
        return "rejected";
    }

    fn accepted(self: Checked) bool {
        return self.run.passed() and self.integrity.complete();
    }

    /// The target passed a recording whose header says it is not whole: one
    /// built before recordings had a header, or by hand without reading it.
    fn unguarded(self: Checked) bool {
        return self.run.passed() and !self.integrity.complete();
    }

    /// The goals it reached. A recording that was not accepted reaches none.
    fn goalsReached(self: Checked) []const []const u8 {
        return if (self.accepted()) self.run.goals_reached else &.{};
    }

    /// The target's own verdict line, when it gave one.
    fn told(self: Checked) ?[]const u8 {
        if (self.run.passed() or self.run.messages.len == 0) return null;
        return verdictLine(self.run.messages[0]);
    }

    /// The last column of the console line: that the target gave the
    /// verdict, or the kind of failure that stood in for one.
    fn note(self: Checked) []const u8 {
        if (self.unguarded()) return "the target did not check the header";
        return if (self.told() != null) "target verdict" else self.kind();
    }

    fn infrastructure(self: Checked) bool {
        const finding = self.run.finding_kind orelse return false;
        return std.mem.eql(u8, finding, "infrastructure_error");
    }

    /// What ended it, in one word, when it was not accepted.
    fn kind(self: Checked) []const u8 {
        return self.run.finding_kind orelse self.run.outcome;
    }
};

/// The reasons a recording was not accepted, first written first. A worker
/// that said nothing still gets a line.
fn reasons(allocator: Allocator, checked: Checked, timeout_ms: u64, log_path: []const u8) []const []const u8 {
    var fault_buffer: [160]u8 = undefined;
    const fault = checked.integrity.fault(&fault_buffer);
    var out: std.ArrayList([]const u8) = .empty;
    if (checked.unguarded()) {
        out.append(allocator, std.fmt.allocPrint(allocator, incomplete_prefix ++ " {s}", .{fault}) catch incomplete_prefix) catch {};
        out.append(allocator, "the target passed these rows without checking the recording's header, which says so; a target built with Model.trace_target refuses such a recording itself. Replaying the saved file with this target does not repeat this verdict") catch {};
        return out.items;
    }
    for (checked.run.messages) |message| out.append(allocator, shorten(allocator, verdictLine(message) orelse message, log_path)) catch {};
    if (out.items.len == 0) {
        out.append(allocator, if (checked.run.timed_out)
            std.fmt.allocPrint(allocator, "the target did not finish within {d} s; --timeout=SECONDS raises the deadline", .{timeout_ms / 1000}) catch "timeout"
        else if (std.mem.eql(u8, checked.run.outcome, "rejected"))
            std.fmt.allocPrint(allocator, "the target refused the bytes as an input outside its domain ({s})", .{@tagName(checked.run.reject_reason)}) catch "rejected"
        else if (checked.run.signal) |signal|
            std.fmt.allocPrint(allocator, "the worker ended abnormally (code {d}) without a message", .{signal}) catch "crash"
        else
            std.fmt.allocPrint(allocator, "the worker ended with outcome {s} and no message", .{checked.run.outcome}) catch "failed") catch {};
    }
    // A target that gave some other verdict on a recording that is not whole
    // is told what the header says: it is the first cause to rule out.
    if (fault.len != 0 and !std.mem.eql(u8, checked.verdict(), "incomplete")) {
        out.append(allocator, std.fmt.allocPrint(allocator, "the recording's header says it is not whole: {s}", .{fault}) catch "the recording is not whole") catch {};
    }
    return out.items;
}

/// A long message keeps its start, which names the rule, and its end, which
/// is where a printed trace stops. The log keeps all of it.
fn shorten(allocator: Allocator, message: []const u8, log_path: []const u8) []const u8 {
    const head = 1200;
    const tail = 600;
    if (message.len <= head + tail + 80) return message;
    const first = agent.cut(message, head);
    var from = message.len - tail;
    while (from < message.len and message[from] & 0xC0 == 0x80) from += 1;
    return std.fmt.allocPrint(allocator, "{s} ... ({d} bytes left out; the whole message is in {s}) ... {s}", .{ first, from - first.len, log_path, message[from..] }) catch first;
}

// ---------------------------------------------------------------------------
// Goals
//
// A goal is a `sometimes` rule of the target's machine. A recording that was
// accepted reached some of them; the run is told, for each goal, how many
// recordings reached it, because a goal no recording reached is a part of
// the machine that the recordings did not exercise. A recording that was not
// accepted (rejected, incomplete, unreadable or not checked) reaches no goal:
// it is counted among the recordings and adds to no goal's number.

/// One goal of the target across the recordings of a run.
pub const GoalCount = struct {
    name: []const u8,
    reached: bool = false,
    /// The accepted recordings that reached it.
    recordings: usize = 0,
    /// The first of them, in the order they were checked.
    first_recording: ?[]const u8 = null,
};

/// The `goals` object of report.json. `status`, `declared`, `reached`,
/// `unreached` and `inventory` have the meaning they have in a campaign's
/// report (docs/observations.adoc).
pub const GoalSummary = struct {
    /// `none_declared`, `reached` when every goal was, or `unreached`.
    status: []const u8 = "none_declared",
    declared: usize = 0,
    reached: usize = 0,
    /// The goals no recording reached, in declaration order.
    unreached: []const []const u8 = &.{},
    /// Every recording that was checked, and those of them that were accepted.
    recordings: usize = 0,
    accepted: usize = 0,
    inventory: []const GoalCount = &.{},
};

pub const GoalTally = struct {
    goals: []GoalCount,
    recordings: usize = 0,
    accepted: usize = 0,

    /// `names` is the target's inventory, in declaration order.
    pub fn init(allocator: Allocator, names: []const []const u8) Allocator.Error!GoalTally {
        const goals = try allocator.alloc(GoalCount, names.len);
        for (goals, names) |*goal, name| goal.* = .{ .name = name };
        return .{ .goals = goals };
    }

    /// Count one checked recording. `reached` is null for one that was not
    /// accepted. A name that is not in the inventory is not counted.
    pub fn add(self: *GoalTally, recording: []const u8, reached: ?[]const []const u8) void {
        self.recordings += 1;
        const names = reached orelse return;
        self.accepted += 1;
        for (self.goals) |*goal| {
            if (!contains(names, goal.name)) continue;
            goal.reached = true;
            goal.recordings += 1;
            if (goal.first_recording == null) goal.first_recording = recording;
        }
    }

    pub fn summary(self: GoalTally, allocator: Allocator) Allocator.Error!GoalSummary {
        var unreached: std.ArrayList([]const u8) = .empty;
        for (self.goals) |goal| if (!goal.reached) try unreached.append(allocator, goal.name);
        return .{
            .status = if (self.goals.len == 0) "none_declared" else if (unreached.items.len == 0) "reached" else "unreached",
            .declared = self.goals.len,
            .reached = self.goals.len - unreached.items.len,
            .unreached = try unreached.toOwnedSlice(allocator),
            .recordings = self.recordings,
            .accepted = self.accepted,
            .inventory = try allocator.dupe(GoalCount, self.goals),
        };
    }
};

fn contains(names: []const []const u8, name: []const u8) bool {
    for (names) |one| if (std.mem.eql(u8, one, name)) return true;
    return false;
}

/// The goals of `inventory` that are not in `reached`, in declaration order.
pub fn unreachedOf(allocator: Allocator, inventory: []const []const u8, reached: []const []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (inventory) |name| if (!contains(reached, name)) try out.append(allocator, name);
    return out.toOwnedSlice(allocator);
}

/// How many names one console line holds, and how many lines one console
/// list, before the rest is left to report.json. `--detailed` lifts both.
const line_goal_limit = 8;
const list_goal_limit = 24;

/// `a; b; c` on one line. Past `limit` names, how many more there are.
pub fn appendNames(out: *std.ArrayList(u8), allocator: Allocator, names: []const []const u8, limit: usize) void {
    for (names, 0..) |name, index| {
        if (index == limit) {
            out.print(allocator, "; and {d} more, listed in report.json", .{names.len - index}) catch {};
            return;
        }
        if (index != 0) out.appendSlice(allocator, "; ") catch {};
        for (name) |byte| out.append(allocator, if (byte < 0x20 or byte == 0x7f) ' ' else byte) catch {};
    }
}

/// The lines under an accepted recording: the goals it reached and, when
/// `detailed`, those it did not. Without `detailed` the second list is left
/// to the run's summary and report.json, so that a run of many recordings
/// stays one or two lines for each.
pub fn appendRecordingGoals(out: *std.ArrayList(u8), allocator: Allocator, inventory: []const []const u8, reached: []const []const u8, detailed: bool) void {
    const limit: usize = if (detailed) std.math.maxInt(usize) else line_goal_limit;
    if (reached.len != 0) {
        out.appendSlice(allocator, "  reached: ") catch {};
        appendNames(out, allocator, reached, limit);
        out.append(allocator, '\n') catch {};
    }
    if (!detailed) return;
    const missed = unreachedOf(allocator, inventory, reached) catch return;
    if (missed.len == 0) return;
    out.appendSlice(allocator, "  not reached: ") catch {};
    appendNames(out, allocator, missed, limit);
    out.append(allocator, '\n') catch {};
}

/// The goals of the run, after its last recording: for each goal that was
/// reached, the number of recordings that reached it, then the goals that no
/// recording reached. A run of one recording has no numbers to give, so it
/// is told only what was never reached. A run that accepted nothing graded
/// no goal, and the last line of the console says so in place of a list.
pub fn appendGoalSummary(out: *std.ArrayList(u8), allocator: Allocator, summary: GoalSummary, detailed: bool) void {
    if (summary.declared == 0 or summary.accepted == 0) return;
    const limit: usize = if (detailed) std.math.maxInt(usize) else list_goal_limit;
    if (summary.recordings > 1 and summary.reached != 0) {
        out.print(allocator, "Goals reached, with the number of recordings that reached each, out of {d}", .{summary.recordings}) catch {};
        const others = summary.recordings - summary.accepted;
        if (others != 0) out.print(allocator, " (the {d} not accepted {s} none)", .{ others, if (others == 1) "reaches" else "reach" }) catch {};
        out.appendSlice(allocator, ":\n") catch {};
        var width: usize = 1;
        for (summary.inventory) |goal| width = @max(width, std.fmt.count("{d}", .{goal.recordings}));
        var listed: usize = 0;
        for (summary.inventory) |goal| {
            if (!goal.reached) continue;
            if (listed == limit) {
                out.print(allocator, "  and {d} more, listed in report.json\n", .{summary.reached - listed}) catch {};
                break;
            }
            listed += 1;
            out.appendSlice(allocator, "  ") catch {};
            out.appendNTimes(allocator, ' ', width - std.fmt.count("{d}", .{goal.recordings})) catch {};
            out.print(allocator, "{d}  ", .{goal.recordings}) catch {};
            appendNames(out, allocator, &.{goal.name}, 1);
            out.append(allocator, '\n') catch {};
        }
    }
    if (summary.unreached.len == 0) return;
    out.print(allocator, "Never reached ({d}):\n", .{summary.unreached.len}) catch {};
    for (summary.unreached, 0..) |name, index| {
        if (index == limit) {
            out.print(allocator, "  and {d} more, listed in report.json\n", .{summary.unreached.len - index}) catch {};
            break;
        }
        out.appendSlice(allocator, "  ") catch {};
        appendNames(out, allocator, &.{name}, 1);
        out.append(allocator, '\n') catch {};
    }
}

// ---------------------------------------------------------------------------
// Reading the databases

/// One database of the call, and what reading it gave.
const Source = struct {
    path: [:0]const u8,
    label: []const u8,
    split_by_trace_column: bool = false,
    integrity: ?Integrity = null,
    meta: []const MetaEntry = &.{},
    /// Its recordings among those of the run.
    first: usize = 0,
    count: usize = 0,
    /// Why none of it was checked. Names the database.
    problem: ?[]const u8 = null,
};

/// The report directory, made when the first database has passed every check
/// that needs no directory, so that a mistyped path leaves nothing behind.
const Output = struct {
    allocator: Allocator,
    override: ?[]const u8,
    report_dir: []const u8 = "",
    recordings_dir: []const u8 = "",

    fn ensure(self: *Output, sink: *FileSink) void {
        if (self.report_dir.len != 0) return;
        self.report_dir = quality.createReportDirectory(self.allocator, self.override) catch |err| switch (err) {
            error.ReportDirectoryNotEmpty => fail("the report directory {s} is not empty, and validate does not write over an earlier run: give --report-dir a directory that is absent or empty, or leave the option out to get a new directory under .roc-star/reports/", .{self.override orelse ""}),
            else => fail("cannot use the report directory {s}: {s}", .{ self.override orelse ".roc-star/reports", @errorName(err) }),
        };
        self.recordings_dir = std.fmt.allocPrint(self.allocator, "{s}/recordings", .{self.report_dir}) catch fail("out of memory", .{});
        std.Io.Dir.createDirPath(.cwd(), io(), self.recordings_dir) catch |err| fail("cannot create {s}: {s}", .{ self.recordings_dir, @errorName(err) });
        sink.directory = self.recordings_dir;
    }

    /// Nothing was checked: leave nothing to be mistaken for a run.
    fn discard(self: *Output) void {
        if (self.report_dir.len == 0) return;
        std.Io.Dir.cwd().deleteTree(io(), if (self.override == null) self.report_dir else self.recordings_dir) catch {};
    }
};

const Unread = error{Unread};

/// Record why `source` was not read. `names_database` says the message
/// already holds its path.
fn refuse(allocator: Allocator, source: *Source, names_database: bool, comptime fmt: []const u8, args: anytype) Unread {
    const text = std.fmt.allocPrint(allocator, fmt, args) catch "out of memory";
    source.problem = if (names_database) text else std.fmt.allocPrint(allocator, "{s}: {s}", .{ source.path, text }) catch text;
    return error.Unread;
}

/// What stopped the reading of a database, when `problem` does not say.
fn explain(allocator: Allocator, err: ExtractError, problem: *const Problem, database: report_db.Database, options: Options, limits: Limits) []const u8 {
    if (problem.len != 0) return allocator.dupe(u8, problem.message()) catch "out of memory";
    return (switch (err) {
        error.QueryTimeout => std.fmt.allocPrint(allocator, "reading it did not finish within {d} s; --query-timeout=SECONDS raises the deadline", .{options.query_timeout_ms / 1000}),
        error.DatabaseCorrupt => std.fmt.allocPrint(allocator, "the database is damaged: {s}", .{database.message()}),
        error.ResultTooLarge => std.fmt.allocPrint(allocator, "a value or row passes {d} bytes, the most one recording may hold", .{limits.max_recording_bytes}),
        error.OutOfMemory => std.fmt.allocPrint(allocator, "out of memory while reading the database; SQLite may use {d} MiB here", .{sqlite_heap_bytes / (1024 * 1024)}),
        error.InvalidQuery => std.fmt.allocPrint(allocator, "the query was refused while it ran: {s}; it may only read the database, and a PRAGMA cannot be read as a table", .{database.message()}),
        else => std.fmt.allocPrint(allocator, "the query failed: {s} ({s})", .{ database.message(), @errorName(err) }),
    }) catch "out of memory";
}

/// Read one database to its end: its integrity, its `trace_meta`, then the
/// rows of the query, saved as recordings through `sink`. On failure the
/// database is left out whole: `source.problem` says why and none of its
/// recordings stays on disk.
fn readSource(allocator: Allocator, source: *Source, sql: [:0]const u8, integrity_sql: ?[:0]const u8, options: Options, limits: Limits, from: Origin, output: *Output, sink: *FileSink) Unread![]Recording {
    const path = source.path;
    const stat = std.Io.Dir.cwd().statFile(io(), path, .{}) catch |err| return refuse(allocator, source, true, "cannot open the database {s}: {s}", .{ path, @errorName(err) });
    if (stat.kind != .file) return refuse(allocator, source, true, "cannot open the database {s}: it is not a file", .{path});

    const database = report_db.Database.openForeign(path) catch |err| return switch (err) {
        error.DatabaseCorrupt => refuse(allocator, source, true, "{s} is not a SQLite database, or its schema is damaged", .{path}),
        error.DatabaseBusy => refuse(allocator, source, true, "{s} is locked by another program", .{path}),
        // The file exists. A database in write-ahead-log mode is read
        // through a `-shm` file that SQLite must be able to create beside it.
        error.DatabaseOpen => refuse(allocator, source, true, "SQLite cannot open {s}; if it is in a read-only directory, copy it, with its -wal file if it has one, and check the copy", .{path}),
        else => refuse(allocator, source, true, "cannot open the database {s}: {s}", .{ path, @errorName(err) }),
    };
    defer database.close();
    // One deadline for everything read from this database.
    const deadline = monotonicMs() + options.query_timeout_ms;
    const damage = database.quickCheck(allocator, @intCast(options.query_timeout_ms)) catch |err| return switch (err) {
        error.QueryTimeout => refuse(allocator, source, true, "checking {s} for damage did not finish within {d} s; --query-timeout=SECONDS raises the deadline", .{ path, options.query_timeout_ms / 1000 }),
        else => refuse(allocator, source, true, "{s} is damaged: {s} ({s})", .{ path, database.message(), @errorName(err) }),
    };
    if (damage) |found| return refuse(allocator, source, true, "{s} is damaged: {s}", .{ path, found });

    var problem: Problem = .{};
    const integrity = readIntegrity(allocator, database, integrity_sql, allowance(deadline, limits), &problem) catch |err|
        return refuse(allocator, source, false, "{s}", .{explain(allocator, err, &problem, database, options, limits)});
    const meta = readMeta(allocator, database, allowance(deadline, limits), &problem) catch |err|
        return refuse(allocator, source, false, "{s}", .{explain(allocator, err, &problem, database, options, limits)});
    source.integrity = integrity;
    source.meta = meta;
    var header: std.ArrayList(u8) = .empty;
    appendHeader(&header, allocator, integrity, meta) catch fail("out of memory", .{});

    const stmt = database.prepareExtraction(sql, allowance(deadline, limits)) catch |err| return switch (err) {
        error.InvalidQuery => refuse(allocator, source, false, "the query must be one read-only statement that returns rows and has no ? parameter{s}{s}", .{ if (sqlError(database)) |_| ": " else "", sqlError(database) orelse "" }),
        error.QueryTimeout => refuse(allocator, source, false, "the query did not finish within {d} s; --query-timeout=SECONDS raises the deadline", .{options.query_timeout_ms / 1000}),
        else => refuse(allocator, source, false, "the query failed: {s} ({s})", .{ database.message(), @errorName(err) }),
    };
    defer stmt.finalize();
    for (0..stmt.columns()) |index| {
        if (std.mem.eql(u8, stmt.columnName(index), split_column)) source.split_by_trace_column = true;
    }

    output.ensure(sink);
    const kept = sink.paths.items.len;
    var origin = from;
    origin.header = header.items;
    return extract(allocator, stmt, origin, limits, sink, &problem) catch |err| {
        // Nothing half-written is left to be mistaken for a recording.
        sink.forget(kept);
        // A disk that cannot be written fails every database after this one.
        if (err == error.CannotWriteRecording) fail("cannot write a recording under {s}", .{output.recordings_dir});
        return refuse(allocator, source, false, "{s}", .{explain(allocator, err, &problem, database, options, limits)});
    };
}

/// What one statement on a database may use of the deadline and the limits.
fn allowance(deadline: u64, limits: Limits) report_db.Database.Extraction {
    return .{
        .deadline_ms = @intCast(deadline -| monotonicMs()),
        .max_value_bytes = limits.max_recording_bytes,
        .max_sql_bytes = max_sql_bytes,
    };
}

// ---------------------------------------------------------------------------
// The report

const ReportRecording = struct {
    name: []const u8,
    /// The path of its database, as `databases` has it.
    database: []const u8,
    verdict: []const u8,
    rows: u64,
    bytes: u64,
    sha256: []const u8,
    path: []const u8,
    outcome: []const u8,
    finding_kind: ?[]const u8,
    messages: []const []const u8,
    exit_code: ?u8,
    signal: ?u32,
    timed_out: bool,
    duration_ms: u64,
    /// The header of the saved file: what the database says of itself.
    integrity: Integrity,
    goals_declared: u64,
    /// Empty for a recording that was not accepted.
    goals_reached: []const []const u8,
    goals_unreached: []const []const u8,
    log: struct { path: []const u8 = "run.log", offset: u64, length: u64 },
};

const ReportDatabase = struct {
    path: []const u8,
    label: []const u8,
    /// Zero when it was not read; `error` then says why.
    recordings: usize,
    @"error": ?[]const u8,
    split_by_trace_column: bool,
    integrity: ?Integrity,
    meta: std.json.ArrayHashMap([]const u8),
};

const Report = struct {
    format: []const u8 = report_format,
    target: []const u8,
    command: []const u8 = "validate",
    outcome: []const u8,
    exit_code: u8,
    /// The first database given. `databases` has every one.
    database: []const u8,
    databases: []const ReportDatabase,
    databases_unread: usize,
    query_file: ?[]const u8,
    query_sha256: []const u8,
    /// Null when each database's own `trace_integrity` was read.
    integrity_query_sha256: ?[]const u8,
    split_by_trace_column: bool,
    accepted: usize,
    rejected: usize,
    incomplete: usize,
    unreadable: usize,
    errors: usize,
    goals: GoalSummary,
    recordings: []const ReportRecording,
    configuration: struct { timeout_ms: u64, query_timeout_ms: u64, leak_detection: bool },
    limits: Limits,
};

fn hex(allocator: Allocator, digest: [Sha256.digest_length]u8) []const u8 {
    return allocator.dupe(u8, &std.fmt.bytesToHex(digest, .lower)) catch "";
}

fn plural(count: usize, comptime one: []const u8, comptime many: []const u8) []const u8 {
    return if (count == 1) one else many;
}

/// `TARGET validate --rows=FILE`: a saved recording as text, without the
/// target's decoder, so the author of a query or of a decoder can see what
/// the target is given.
fn printRows(allocator: Allocator, path: []const u8) noreturn {
    const recording = std.Io.Dir.cwd().readFileAlloc(io(), path, allocator, .limited(quality.max_recording_len + 1)) catch |err|
        fail("cannot read the recording {s}: {s}", .{ path, @errorName(err) });
    var out: std.ArrayList(u8) = .empty;
    var problem: Problem = .{};
    const result = appendRows(&out, allocator, recording, &problem);
    writeFd(1, out.items);
    result catch |err| switch (err) {
        error.OutOfMemory => fail("out of memory", .{}),
        error.NotARecording => fail("{s}: {s}", .{ path, problem.message() }),
    };
    std.c._exit(0);
}

fn rowsCommand(allocator: Allocator, target_name: []const u8, path: []const u8) []const u8 {
    return quality.agentCommand(allocator, target_name, &.{ "validate", std.fmt.allocPrint(allocator, "--rows={s}", .{path}) catch path });
}

/// Run the command and exit: 0 when every recording of every database was
/// accepted, 1 when one was rejected, incomplete or unreadable, 2 when the
/// command could not do all of its work, which includes a database it could
/// not read.
pub fn run(argc: usize, argv: [*][*:0]u8, target_name: []const u8) noreturn {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    const allocator = arena.allocator();
    const options = parseOptions(allocator, argc, argv);
    if (options.rows) |path| printRows(allocator, path);
    const sql = readSql(allocator, "query", options.query, options.query_file);
    const integrity_sql: ?[:0]const u8 = if (options.integrity != null or options.integrity_file != null) readSql(allocator, "integrity query", options.integrity, options.integrity_file) else null;
    const executable = std.process.executablePathAlloc(io(), allocator) catch |err| fail("cannot find this executable: {s}", .{@errorName(err)});

    report_db.limitHeap(sqlite_heap_bytes);
    const limits = Limits{};
    const labels = sourceLabels(allocator, options.sources) catch fail("out of memory", .{});
    const sources = allocator.alloc(Source, options.sources.len) catch fail("out of memory", .{});
    var output = Output{ .allocator = allocator, .override = options.report_dir };
    var sink = FileSink{ .allocator = allocator, .directory = "" };
    var recordings: std.ArrayList(Recording) = .empty;
    var owners: std.ArrayList(usize) = .empty;
    var bytes: u64 = 0;
    var unread: usize = 0;
    for (sources, labels, 0..) |*source, label, index| {
        source.* = .{ .path = options.sources[index], .label = label };
        const origin = Origin{ .label = label, .qualify = sources.len > 1, .recordings = recordings.items.len, .bytes = bytes };
        const read = readSource(allocator, source, sql, integrity_sql, options, limits, origin, &output, &sink) catch {
            unread += 1;
            // An agent's report names it among the findings.
            if (!agent.enabled) writeProblem(source.problem.?);
            continue;
        };
        source.first = recordings.items.len;
        source.count = read.len;
        for (read) |recording| {
            recordings.append(allocator, recording) catch fail("out of memory", .{});
            owners.append(allocator, index) catch fail("out of memory", .{});
            bytes += recording.bytes;
        }
    }
    if (recordings.items.len == 0) {
        // No verdict can be given, so the command itself has failed.
        output.discard();
        if (agent.enabled) for (sources) |source| writeProblem(source.problem.?);
        std.c._exit(2);
    }

    const report_dir = output.report_dir;
    const log_path = std.fmt.allocPrint(allocator, "{s}/run.log", .{report_dir}) catch fail("out of memory", .{});
    const result_path = std.fmt.allocPrint(allocator, "{s}/worker-result.json", .{report_dir}) catch fail("out of memory", .{});
    const inventory = quality.declaredGoals(allocator, executable, result_path, log_path, options.timeout_ms) catch |err|
        fail("cannot read the goals of {s} ({s}); what the target wrote is in {s}", .{ target_name, @errorName(err), log_path });
    var tally = GoalTally.init(allocator, inventory) catch fail("out of memory", .{});

    const checked = allocator.alloc(Checked, recordings.items.len) catch fail("out of memory", .{});
    var accepted: usize = 0;
    var incomplete: usize = 0;
    var unreadable: usize = 0;
    var errors: usize = 0;
    for (recordings.items, checked, 0..) |recording, *slot, index| {
        const path = sink.paths.items[index];
        const worker_run = quality.runSavedInput(allocator, executable, path, result_path, log_path, options.timeout_ms, options.detect_leaks) catch |err|
            fail("cannot run the target on {s}: {s}", .{ path, @errorName(err) });
        slot.* = .{ .recording = recording, .path = path, .source = owners.items[index], .integrity = sources[owners.items[index]].integrity.?, .run = worker_run };
        const verdict = slot.verdict();
        if (slot.accepted()) accepted += 1;
        if (std.mem.eql(u8, verdict, "error")) errors += 1;
        if (std.mem.eql(u8, verdict, "incomplete")) incomplete += 1;
        if (std.mem.eql(u8, verdict, "unreadable")) unreadable += 1;
        tally.add(recording.name, if (slot.accepted()) slot.goalsReached() else null);
        if (!agent.enabled) printVerdict(allocator, slot.*, target_name, inventory, log_path, options);
    }
    const total = recordings.items.len;
    const rejected = total - accepted - errors - incomplete - unreadable;
    const refused = rejected + incomplete + unreadable;
    const exit_code: u8 = if (errors != 0 or unread != 0) 2 else if (refused != 0) 1 else 0;
    const outcome: []const u8 = if (exit_code == 2) "infrastructure_error" else if (exit_code == 1) "finding" else "passed";
    const goals = tally.summary(allocator) catch fail("out of memory", .{});

    const report_recordings = allocator.alloc(ReportRecording, checked.len) catch fail("out of memory", .{});
    for (checked, report_recordings) |one, *entry| entry.* = .{
        .name = one.recording.name,
        .database = sources[one.source].path,
        .verdict = one.verdict(),
        .rows = one.recording.rows,
        .bytes = one.recording.bytes,
        .sha256 = hex(allocator, one.recording.sha256),
        .path = one.path,
        .outcome = one.run.outcome,
        .finding_kind = one.run.finding_kind,
        .messages = if (one.accepted()) &.{} else reasons(allocator, one, options.timeout_ms, log_path),
        .exit_code = one.run.exit_code,
        .signal = one.run.signal,
        .timed_out = one.run.timed_out,
        .duration_ms = one.run.duration_ms,
        .integrity = one.integrity,
        .goals_declared = inventory.len,
        .goals_reached = one.goalsReached(),
        .goals_unreached = unreachedOf(allocator, inventory, one.goalsReached()) catch fail("out of memory", .{}),
        .log = .{ .offset = one.run.log_offset, .length = one.run.log_length },
    };
    const report_databases = allocator.alloc(ReportDatabase, sources.len) catch fail("out of memory", .{});
    var split_by_trace_column = true;
    for (sources, report_databases) |source, *entry| {
        var meta: std.json.ArrayHashMap([]const u8) = .{};
        for (source.meta) |pair| meta.map.put(allocator, pair.key, pair.value) catch fail("out of memory", .{});
        entry.* = .{
            .path = source.path,
            .label = source.label,
            .recordings = source.count,
            .@"error" = source.problem,
            .split_by_trace_column = source.split_by_trace_column,
            .integrity = source.integrity,
            .meta = meta,
        };
        if (source.problem == null and !source.split_by_trace_column) split_by_trace_column = false;
    }
    var query_digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(sql, &query_digest, .{});
    var integrity_digest: [Sha256.digest_length]u8 = undefined;
    if (integrity_sql) |text| Sha256.hash(text, &integrity_digest, .{});
    const report = Report{
        .target = target_name,
        .outcome = outcome,
        .exit_code = exit_code,
        .database = sources[0].path,
        .databases = report_databases,
        .databases_unread = unread,
        .query_file = options.query_file,
        .query_sha256 = hex(allocator, query_digest),
        .integrity_query_sha256 = if (integrity_sql != null) hex(allocator, integrity_digest) else null,
        .split_by_trace_column = split_by_trace_column,
        .accepted = accepted,
        .rejected = rejected,
        .incomplete = incomplete,
        .unreadable = unreadable,
        .errors = errors,
        .goals = goals,
        .recordings = report_recordings,
        .configuration = .{ .timeout_ms = options.timeout_ms, .query_timeout_ms = options.query_timeout_ms, .leak_detection = options.detect_leaks },
        .limits = limits,
    };
    const report_path = std.fmt.allocPrint(allocator, "{s}/report.json", .{report_dir}) catch fail("out of memory", .{});
    var encoded: std.ArrayList(u8) = .empty;
    encoded.appendSlice(allocator, std.json.Stringify.valueAlloc(allocator, report, .{}) catch fail("out of memory", .{})) catch fail("out of memory", .{});
    // A text file ends with a line break.
    encoded.append(allocator, '\n') catch fail("out of memory", .{});
    quality.atomicWrite(allocator, report_path, encoded.items) catch |err| fail("cannot write {s}: {s}", .{ report_path, @errorName(err) });

    if (agent.enabled) {
        printAgent(allocator, report, checked, sources, target_name, argc, argv, log_path, report_path, options);
    } else {
        var summary: std.ArrayList(u8) = .empty;
        appendGoalSummary(&summary, allocator, goals, options.detailed);
        appendRunSummary(&summary, allocator, report, sources, report_path);
        writeFd(1, summary.items);
    }
    std.c._exit(exit_code);
}

fn writeProblem(problem: []const u8) void {
    writeFd(2, "roc-star: validate: ");
    writeFd(2, problem);
    writeFd(2, "\n");
}

/// The last lines of the console: the databases that were not read, one line
/// that counts every verdict, and where the report is.
fn appendRunSummary(out: *std.ArrayList(u8), allocator: Allocator, report: Report, sources: []const Source, report_path: []const u8) void {
    if (report.databases_unread != 0) {
        out.print(allocator, "Not read ({d}):\n", .{report.databases_unread}) catch {};
        for (sources) |source| if (source.problem) |problem| out.print(allocator, "  {s}\n", .{problem}) catch {};
    }
    const total = report.recordings.len;
    out.print(allocator, "validate: {d} {s} from ", .{ total, plural(total, "recording", "recordings") }) catch {};
    if (sources.len == 1) {
        out.appendSlice(allocator, sources[0].path) catch {};
    } else if (report.databases_unread != 0) {
        out.print(allocator, "{d} of {d} databases", .{ sources.len - report.databases_unread, sources.len }) catch {};
    } else out.print(allocator, "{d} databases", .{sources.len}) catch {};
    out.print(allocator, ": {d} accepted, {d} rejected, {d} incomplete, {d} unreadable", .{ report.accepted, report.rejected, report.incomplete, report.unreadable }) catch {};
    if (report.errors != 0) out.print(allocator, ", {d} not checked", .{report.errors}) catch {};
    if (report.databases_unread != 0) out.print(allocator, "; {d} {s} not read", .{ report.databases_unread, plural(report.databases_unread, "database", "databases") }) catch {};
    if (report.goals.declared != 0) out.print(allocator, "; reached {d} of {d} goals{s}", .{ report.goals.reached, report.goals.declared, if (report.goals.accepted == 0) " (only an accepted recording reaches one)" else "" }) catch {};
    out.print(allocator, "\nReport: {s}\n", .{report_path}) catch {};
}

/// SQLite's message for the last failure, when it has one.
fn sqlError(database: report_db.Database) ?[]const u8 {
    const text = database.message();
    return if (std.mem.eql(u8, text, "not an error")) null else text;
}

fn monotonicMs() u64 {
    if (native.windows) return native.nowNs() / std.time.ns_per_ms;
    var now: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &now) != 0) return 0;
    return @as(u64, @intCast(now.sec)) * 1000 + @as(u64, @intCast(now.nsec)) / 1_000_000;
}

fn replayCommand(allocator: Allocator, target_name: []const u8, path: []const u8, for_agent: bool) []const u8 {
    const parts: []const []const u8 = if (for_agent) &.{ "replay", path, agent.flag } else &.{ "replay", path };
    return quality.agentCommand(allocator, target_name, parts);
}

/// One line for each recording, as soon as it is known:
/// `VERDICT<TAB>NAME<TAB>N rows<TAB>N bytes<TAB>SAVED FILE<TAB>NOTE`. Under
/// an accepted recording, the goals it reached; under any other, the
/// target's failure message and the command that repeats it. All indented.
fn printVerdict(allocator: Allocator, checked: Checked, target_name: []const u8, inventory: []const []const u8, log_path: []const u8, options: Options) void {
    var out: std.ArrayList(u8) = .empty;
    appendVerdict(&out, allocator, checked, inventory, options.detailed, reasons(allocator, checked, options.timeout_ms, log_path), replayCommand(allocator, target_name, checked.path, false));
    // The rows are what the decoder that refused them was given.
    if (std.mem.eql(u8, checked.verdict(), "unreadable")) out.print(allocator, "  see its rows: {s}\n", .{rowsCommand(allocator, target_name, checked.path)}) catch {};
    writeFd(1, out.items);
}

fn appendVerdict(out: *std.ArrayList(u8), allocator: Allocator, checked: Checked, inventory: []const []const u8, detailed: bool, why: []const []const u8, replay: []const u8) void {
    out.print(allocator, "{s}\t{s}\t{d} rows\t{d} bytes\t{s}\t", .{ checked.verdict(), displayName(allocator, checked.recording.name), checked.recording.rows, checked.recording.bytes, checked.path }) catch {};
    if (checked.accepted()) {
        if (inventory.len != 0) {
            out.print(allocator, "reached {d} of {d} goals\n", .{ checked.goalsReached().len, inventory.len }) catch {};
            appendRecordingGoals(out, allocator, inventory, checked.goalsReached(), detailed);
        } else out.appendSlice(allocator, "no goals declared\n") catch {};
        return;
    }
    out.print(allocator, "{s}\n", .{checked.note()}) catch {};
    for (why) |message| out.print(allocator, "  {s}\n", .{message}) catch {};
    // A target that ignores the header passes the saved file too.
    if (!checked.unguarded()) out.print(allocator, "  repeat without the database: {s}\n", .{replay}) catch {};
}

fn printAgent(allocator: Allocator, report: Report, checked: []const Checked, sources: []const Source, target_name: []const u8, argc: usize, argv: [*][*:0]u8, log_path: []const u8, report_path: []const u8, options: Options) void {
    var doc = agent.Doc.init(allocator);
    doc.p("# roc-star validate: {s}\n", .{target_name});
    doc.p("verdict: {s} (exit {d}): ", .{ report.outcome, report.exit_code });
    const total = checked.len;
    const refused = total - report.accepted;
    if (refused == 0) {
        doc.p("{d} of {d} {s} accepted", .{ report.accepted, total, plural(total, "recording", "recordings") });
    } else {
        const first = for (checked) |one| {
            if (!one.accepted()) break one;
        } else checked[0];
        doc.p("{d} of {d} {s} not accepted ({d} rejected, {d} incomplete, {d} unreadable), first {s} ({s})", .{ refused, total, plural(total, "recording", "recordings"), report.rejected, report.incomplete, report.unreadable, agent.shellWord(allocator, displayName(allocator, first.recording.name)), first.note() });
    }
    if (report.databases_unread != 0) doc.p("; {d} of {d} databases not read", .{ report.databases_unread, sources.len });
    if (report.goals.declared != 0) doc.p("; {d} of {d} goals reached", .{ report.goals.reached, report.goals.declared });
    doc.raw("\n");

    doc.section("Findings");
    const shown_limit = 10;
    var shown: usize = 0;
    // A database that was not read comes first: nothing is known about it.
    var unread_shown: usize = 0;
    for (sources) |source| {
        const problem = source.problem orelse continue;
        unread_shown += 1;
        if (unread_shown > shown_limit) continue;
        shown += 1;
        doc.p("{d}. database `{s}` was not read, so none of its recordings was checked\n", .{ shown, source.path });
        doc.p("- message: {s}\n", .{problem});
    }
    if (unread_shown > shown_limit) doc.p("- and {d} more databases not read, listed in `{s}`\n", .{ unread_shown - shown_limit, report_path });
    var refused_shown: usize = 0;
    for (checked) |one| {
        if (one.accepted()) continue;
        refused_shown += 1;
        if (refused_shown > shown_limit) continue;
        shown += 1;
        doc.p("{d}. recording {s} {s} ({s})\n", .{ shown, agent.shellWord(allocator, displayName(allocator, one.recording.name)), one.verdict(), one.note() });
        for (reasons(allocator, one, options.timeout_ms, log_path)) |message| doc.p("- message: {s}\n", .{message});
        doc.p("- saved recording: `{s}` ({d} rows, {d} bytes)\n", .{ one.path, one.recording.rows, one.recording.bytes });
        if (!one.unguarded()) doc.command("reproduce without the database", replayCommand(allocator, target_name, one.path, true));
        if (std.mem.eql(u8, one.verdict(), "unreadable")) doc.command("see its rows as text", rowsCommand(allocator, target_name, one.path));
    }
    if (refused_shown > shown_limit) doc.p("- and {d} more recordings not accepted, listed in `{s}`\n", .{ refused_shown - shown_limit, report_path });
    if (shown == 0) doc.raw("- none\n");

    doc.section("Limits");
    doc.raw("- A verdict covers the rows the query returned. The header of each saved recording is what its database says of itself (`records`, `lost`, `ended`), and a recording that lost records or did not end is `incomplete`; a database whose own account is wrong is not caught.\n");
    // Goals left unreached are what the recordings did not exercise of the
    // machine, which is a limit of these verdicts and not a finding.
    const goals = report.goals;
    if (goals.declared != 0) {
        doc.p("- goals: {d} of {d} reached by the {d} accepted of {d} {s}; a recording that was not accepted reaches none.\n", .{ goals.reached, goals.declared, goals.accepted, goals.recordings, plural(goals.recordings, "recording", "recordings") });
        if (goals.unreached.len != 0) {
            var names: std.ArrayList(u8) = .empty;
            appendNames(&names, allocator, goals.unreached, 20);
            doc.p("- never reached ({d}): {s}\n", .{ goals.unreached.len, names.items });
        }
        if (goals.recordings > 1 and goals.reached != 0) {
            var counts: std.ArrayList(u8) = .empty;
            var listed: usize = 0;
            for (goals.inventory) |goal| {
                if (!goal.reached) continue;
                if (listed == 20) {
                    counts.print(allocator, "; and {d} more, listed in report.json", .{goals.reached - listed}) catch {};
                    break;
                }
                if (listed != 0) counts.appendSlice(allocator, "; ") catch {};
                listed += 1;
                appendNames(&counts, allocator, &.{goal.name}, 1);
                counts.print(allocator, " ({d})", .{goal.recordings}) catch {};
            }
            doc.p("- reached, with the number of recordings: {s}\n", .{counts.items});
        }
        var listed: usize = 0;
        for (checked) |one| {
            if (!one.accepted() or one.goalsReached().len == goals.declared or checked.len == 1) continue;
            listed += 1;
            if (listed > shown_limit) continue;
            var names: std.ArrayList(u8) = .empty;
            appendNames(&names, allocator, one.goalsReached(), line_goal_limit);
            doc.p("- {s} was accepted and reached {d} of {d} goals{s}{s}; it did not exercise the others.\n", .{ agent.shellWord(allocator, displayName(allocator, one.recording.name)), one.goalsReached().len, goals.declared, if (names.items.len != 0) ": " else "", names.items });
        }
        if (listed > shown_limit) doc.p("- and {d} more accepted recordings left goals unreached; `{s}` lists what each reached.\n", .{ listed - shown_limit, report_path });
    }
    doc.raw("- Only recorded runs were checked; a sequence nobody ran needs a search of the machine (`Model.check`).\n");

    doc.section("Next commands");
    var again: std.ArrayList([]const u8) = .empty;
    for (1..argc) |index| {
        const arg = std.mem.span(argv[index]);
        if (!std.mem.startsWith(u8, arg, "--report-dir=")) again.append(allocator, arg) catch {};
    }
    again.append(allocator, agent.flag) catch {};
    doc.command("re-run", quality.agentCommand(allocator, target_name, again.items));
    doc.p("- report: `{s}` (JSON, format `{s}`); worker output: `{s}`\n", .{ report_path, report_format, log_path });
    doc.emit();
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;
const sqlite = @import("sqlite/bindings.zig");

/// What a database says of a recording that lost nothing and ended.
const whole_recording = Integrity{ .records = 9, .lost = 0, .ended = 1 };

fn expectReal(expected: []const u8, value: f64) !void {
    var buffer: [32]u8 = undefined;
    try testing.expectEqualStrings(expected, formatReal(&buffer, value).?);
}

test "a REAL is shown as Python's repr writes it" {
    try expectReal("0.0", 0.0);
    try expectReal("-0.0", -0.0);
    try expectReal("1.0", 1.0);
    try expectReal("-1.5", -1.5);
    try expectReal("0.1", 0.1);
    try expectReal("0.30000000000000004", @as(f64, 0.1) + @as(f64, 0.2));
    try expectReal("123456.789", 123456.789);
    try expectReal("0.0001", 0.0001);
    try expectReal("1e-05", 0.00001);
    try expectReal("1.5e-07", 1.5e-7);
    try expectReal("1000000000000000.0", 1e15);
    try expectReal("1e+16", 1e16);
    try expectReal("1.2345678901234568e+16", 12345678901234567.0);
    try expectReal("9007199254740992.0", 9007199254740992.0);
    try expectReal("1e+100", 1e100);
    try expectReal("1.7976931348623157e+308", std.math.floatMax(f64));
    try expectReal("2.2250738585072014e-308", std.math.floatMin(f64));
    try expectReal("5e-324", std.math.floatTrueMin(f64));
    var buffer: [32]u8 = undefined;
    try testing.expectEqual(null, formatReal(&buffer, std.math.inf(f64)));
    try testing.expectEqual(null, formatReal(&buffer, -std.math.inf(f64)));
    try testing.expectEqual(null, formatReal(&buffer, std.math.nan(f64)));
}

fn expectHex(expected: []const u8, actual: []const u8) !void {
    var digits: std.ArrayList(u8) = .empty;
    defer digits.deinit(testing.allocator);
    for (actual) |byte| try digits.appendSlice(testing.allocator, &std.fmt.bytesToHex([1]u8{byte}, .lower));
    try testing.expectEqualStrings(expected, digits.items);
}

fn bytesOf(allocator: Allocator, digits: []const u8) ![]const u8 {
    const out = try allocator.alloc(u8, digits.len / 2);
    return std.fmt.hexToBytes(out, digits);
}

/// Each item of `sequence` on its own line, as `--rows` shows it.
fn asText(allocator: Allocator, sequence: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    while (at < sequence.len) {
        try cbor.show(&out, allocator, sequence, &at, 0);
        try out.append(allocator, '\n');
    }
    return out.items;
}

test "integers, floats and strings are written as RFC 8949 Appendix A writes them" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    const allocator = testing.allocator;

    // An integer takes the shortest head that holds it.
    const unsigned = [_]struct { u64, []const u8 }{
        .{ 0, "00" },                             .{ 1, "01" },                                    .{ 10, "0a" },
        .{ 23, "17" },                            .{ 24, "1818" },                                 .{ 25, "1819" },
        .{ 100, "1864" },                         .{ 255, "18ff" },                                .{ 256, "190100" },
        .{ 1000, "1903e8" },                      .{ 65535, "19ffff" },                            .{ 65536, "1a00010000" },
        .{ 1000000, "1a000f4240" },               .{ 4294967295, "1affffffff" },                   .{ 4294967296, "1b0000000100000000" },
        .{ 1000000000000, "1b000000e8d4a51000" }, .{ 18446744073709551615, "1bffffffffffffffff" },
    };
    for (unsigned) |case| {
        out.clearRetainingCapacity();
        try cbor.unsigned(&out, allocator, case[0]);
        try expectHex(case[1], out.items);
        if (case[0] > std.math.maxInt(i64)) continue;
        out.clearRetainingCapacity();
        try cbor.integer(&out, allocator, @intCast(case[0]));
        try expectHex(case[1], out.items);
    }
    const signed = [_]struct { i64, []const u8 }{
        .{ -1, "20" },                          .{ -10, "29" },                                  .{ -24, "37" },
        .{ -25, "3818" },                       .{ -100, "3863" },                               .{ -256, "38ff" },
        .{ -257, "390100" },                    .{ -1000, "3903e7" },                            .{ -65537, "3a00010000" },
        .{ -4294967297, "3b0000000100000000" }, .{ std.math.maxInt(i64), "1b7fffffffffffffff" }, .{ std.math.minInt(i64), "3b7fffffffffffffff" },
    };
    for (signed) |case| {
        out.clearRetainingCapacity();
        try cbor.integer(&out, allocator, case[0]);
        try expectHex(case[1], out.items);
    }

    // A float takes the shortest of 16, 32 and 64 bits that holds it exactly.
    const floats = [_]struct { f64, []const u8 }{
        .{ 0.0, "f90000" },                                              .{ -0.0, "f98000" },                                     .{ 1.0, "f93c00" },
        .{ 1.1, "fb3ff199999999999a" },                                  .{ 1.5, "f93e00" },                                      .{ 65504.0, "f97bff" },
        .{ 100000.0, "fa47c35000" },                                     .{ 3.4028234663852886e+38, "fa7f7fffff" },               .{ 1.0e+300, "fb7e37e43c8800759c" },
        .{ 5.960464477539063e-8, "f90001" },                             .{ 0.00006103515625, "f90400" },                         .{ -4.0, "f9c400" },
        .{ -4.1, "fbc010666666666666" },                                 .{ std.math.inf(f64), "f97c00" },                        .{ std.math.nan(f64), "f97e00" },
        .{ -std.math.inf(f64), "f9fc00" },
        // Beyond the appendix: the first value past each width, and a NaN with another payload.
                                      .{ 65536.0, "fa47800000" },                              .{ 2.5, "f94100" },
        .{ 16777217.0, "fb4170000010000000" },                           .{ 3.4028234663852886e+38 * 2.0, "fb47ffffffe0000000" }, .{ std.math.floatTrueMin(f64), "fb0000000000000001" },
        .{ @as(f64, @bitCast(@as(u64, 0xfff8000000000123))), "f97e00" },
    };
    for (floats) |case| {
        out.clearRetainingCapacity();
        try cbor.float(&out, allocator, case[0]);
        try expectHex(case[1], out.items);
    }

    const texts = [_]struct { []const u8, []const u8 }{
        .{ "", "60" },                         .{ "a", "6161" },          .{ "IETF", "6449455446" },
        .{ "\"\\", "62225c" },                 .{ "\xc3\xbc", "62c3bc" }, .{ "\xe6\xb0\xb4", "63e6b0b4" },
        .{ "\xf0\x90\x85\x91", "64f0908591" },
    };
    for (texts) |case| {
        out.clearRetainingCapacity();
        try cbor.text(&out, allocator, case[0]);
        try expectHex(case[1], out.items);
    }
    out.clearRetainingCapacity();
    try cbor.bytes(&out, allocator, "");
    try cbor.bytes(&out, allocator, "\x01\x02\x03\x04");
    try cbor.nil(&out, allocator);
    try expectHex("40" ++ "4401020304" ++ "f6", out.items);

    // The length of a string and the count of a map are heads like any other.
    const long: [256]u8 = @splat('x');
    for ([_]usize{ 23, 24, 255, 256 }, [_][]const u8{ "77", "7818", "78ff", "790100" }) |length, start| {
        out.clearRetainingCapacity();
        try cbor.text(&out, allocator, long[0..length]);
        try testing.expectEqual(start.len / 2 + length, out.items.len);
        try expectHex(start, out.items[0 .. start.len / 2]);
    }
    // {"a": "A", "b": "B", "c": "C", "d": "D", "e": "E"}
    out.clearRetainingCapacity();
    try cbor.map(&out, allocator, 5);
    for ("abcde") |letter| {
        try cbor.text(&out, allocator, &.{letter});
        try cbor.text(&out, allocator, &.{std.ascii.toUpper(letter)});
    }
    try expectHex("a56161614161626142616361436164614461656145", out.items);
    out.clearRetainingCapacity();
    try cbor.map(&out, allocator, 256);
    try expectHex("b90100", out.items);
}

test "each SQLite type has one form in a recording" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    const cases = [_]struct { report_db.Value, []const u8 }{
        .{ .null_value, "f6" },
        .{ .{ .integer = 0 }, "00" },
        .{ .{ .integer = -1 }, "20" },
        // Past what a double holds exactly: an integer stays an integer.
        .{ .{ .integer = 9007199254740993 }, "1b0020000000000001" },
        .{ .{ .integer = std.math.minInt(i64) }, "3b7fffffffffffffff" },
        // A REAL is a float even when it is a whole number.
        .{ .{ .real = 2.0 }, "f94000" },
        .{ .{ .real = 0.1 }, "fb3fb999999999999a" },
        .{ .{ .real = std.math.inf(f64) }, "f97c00" },
        .{ .{ .real = -std.math.inf(f64) }, "f9fc00" },
        .{ .{ .text = "" }, "60" },
        .{ .{ .text = "job.requested" }, "6d6a6f622e726571756573746564" },
        // Text is written as it is: nothing is escaped.
        .{ .{ .text = "a\"b\\c\n\x00" }, "67612262" ++ "5c630a00" },
        .{ .{ .text = "caf\xc3\xa9 \xf0\x9f\x9a\x80" }, "6a636166c3a920f09f9a80" },
        // Text that is not UTF-8 is the bytes the database holds.
        .{ .{ .text = "bad \xff" }, "4562616420ff" },
        .{ .{ .text = "cut \xe2\x80" }, "4663757420e280" },
        .{ .{ .text = "\xed\xa0\x80" }, "43eda080" },
        .{ .{ .blob = "" }, "40" },
        .{ .{ .blob = "\x00\xff\x10\xab" }, "4400ff10ab" },
        // A BLOB is bytes even when it would read as text.
        .{ .{ .blob = "text" }, "4474657874" },
    };
    for (cases) |case| {
        out.clearRetainingCapacity();
        try appendValue(&out, testing.allocator, case[0]);
        try expectHex(case[1], out.items);
    }
}

test "an item is shown as text the way RFC 8949 writes its examples" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // Bytes and their diagnostic notation from Appendix A, read by a decoder
    // that shares nothing with the writer.
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "00", "0" },                                     .{ "17", "23" },                                                                                                             .{ "1818", "24" },
        .{ "1903e8", "1000" },                              .{ "1a000f4240", "1000000" },                                                                                                .{ "1b000000e8d4a51000", "1000000000000" },
        .{ "1bffffffffffffffff", "18446744073709551615" },  .{ "3bffffffffffffffff", "-18446744073709551616" },                                                                          .{ "20", "-1" },
        .{ "3903e7", "-1000" },                             .{ "f90000", "0.0" },                                                                                                        .{ "f98000", "-0.0" },
        .{ "f93c00", "1.0" },                               .{ "fb3ff199999999999a", "1.1" },                                                                                            .{ "f93e00", "1.5" },
        .{ "f97bff", "65504.0" },                           .{ "fa47c35000", "100000.0" },                                                                                               .{ "fa7f7fffff", "3.4028234663852886e+38" },
        .{ "fb7e37e43c8800759c", "1e+300" },                .{ "f90001", "5.960464477539063e-08" },                                                                                      .{ "f90400", "6.103515625e-05" },
        .{ "f9c400", "-4.0" },                              .{ "fbc010666666666666", "-4.1" },                                                                                           .{ "f97c00", "Infinity" },
        .{ "f97e00", "NaN" },                               .{ "f9fc00", "-Infinity" },                                                                                                  .{ "fa7f800000", "Infinity" },
        .{ "fb7ff8000000000000", "NaN" },                   .{ "f4", "false" },                                                                                                          .{ "f5", "true" },
        .{ "f6", "null" },                                  .{ "f7", "undefined" },                                                                                                      .{ "f0", "simple(16)" },
        .{ "f8ff", "simple(255)" },                         .{ "c11a514b67b0", "1(1363896240)" },                                                                                        .{ "40", "h''" },
        .{ "4401020304", "h'01020304'" },                   .{ "60", "\"\"" },                                                                                                           .{ "6161", "\"a\"" },
        .{ "6449455446", "\"IETF\"" },                      .{ "62225c", "\"\\\"\\\\\"" },                                                                                               .{ "62c3bc", "\"\xc3\xbc\"" },
        .{ "80", "[]" },                                    .{ "83010203", "[1, 2, 3]" },                                                                                                .{ "8301820203820405", "[1, [2, 3], [4, 5]]" },
        .{ "a0", "{}" },                                    .{ "a201020304", "{1: 2, 3: 4}" },                                                                                           .{ "a26161016162820203", "{\"a\": 1, \"b\": [2, 3]}" },
        .{ "826161a161626163", "[\"a\", {\"b\": \"c\"}]" }, .{ "a56161614161626142616361436164614461656145", "{\"a\": \"A\", \"b\": \"B\", \"c\": \"C\", \"d\": \"D\", \"e\": \"E\"}" },
    };
    inline for (cases) |case| {
        const text = try asText(allocator, try bytesOf(allocator, case[0]));
        try testing.expectEqualStrings(case[1] ++ "\n", text);
    }

    // What the writer wrote reads back as the value it was given.
    var out: std.ArrayList(u8) = .empty;
    try cbor.map(&out, allocator, 6);
    const row = [_]struct { []const u8, report_db.Value }{
        .{ "seq", .{ .integer = -7 } },     .{ "cost", .{ .real = 0.1 } },       .{ "far", .{ .real = -std.math.inf(f64) } },
        .{ "note", .{ .text = "a\"b\n" } }, .{ "raw", .{ .text = "bad \xff" } }, .{ "gone", .null_value },
    };
    for (row) |field| {
        try cbor.text(&out, allocator, field[0]);
        try appendValue(&out, allocator, field[1]);
    }
    try testing.expectEqualStrings("{\"seq\": -7, \"cost\": 0.1, \"far\": -Infinity, \"note\": \"a\\\"b\\n\", \"raw\": h'62616420ff', \"gone\": null}\n", try asText(allocator, out.items));

    // Bytes that are not an item this command writes are an error, not a panic.
    const broken = [_]struct { []const u8, cbor.ShowError }{
        .{ "", error.EndOfBytes },                          .{ "18", error.EndOfBytes },                 .{ "1b00000000", error.EndOfBytes },
        .{ "6261", error.EndOfBytes },                      .{ "5bffffffffffffffff", error.EndOfBytes }, .{ "a16161", error.EndOfBytes },
        .{ "9bffffffffffffffff01", error.EndOfBytes },      .{ "5f4101ff", error.IndefiniteLength },     .{ "9f01ff", error.IndefiniteLength },
        .{ "1c", error.IndefiniteLength },                  .{ "ff", error.IndefiniteLength },           .{ "61ff", error.InvalidUtf8 },
        .{ "81818181818181818181" ++ "00", error.TooDeep },
    };
    inline for (broken) |case| {
        var text: std.ArrayList(u8) = .empty;
        var at: usize = 0;
        try testing.expectError(case[1], cbor.show(&text, allocator, try bytesOf(allocator, case[0]), &at, 0));
    }
}

test "a saved recording is shown with its header first, and a file that is not one is refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var problem: Problem = .{};

    var recording: std.ArrayList(u8) = .empty;
    try appendHeader(&recording, allocator, .{ .records = 12, .lost = 0, .ended = 1 }, &.{.{ .key = "detail", .value = "debug" }});
    for ([_]i64{ 3, 4 }, [_]report_db.Value{ .{ .text = "job.requested" }, .null_value }) |seq, name| {
        try cbor.map(&recording, allocator, 2);
        try cbor.text(&recording, allocator, "seq");
        try cbor.integer(&recording, allocator, seq);
        try cbor.text(&recording, allocator, "name");
        try appendValue(&recording, allocator, name);
    }
    var out: std.ArrayList(u8) = .empty;
    try appendRows(&out, allocator, recording.items, &problem);
    try testing.expectEqualStrings(
        \\{"recording": {"version": 1, "records": 12, "lost": 0, "ended": 1, "meta": {"detail": "debug"}}}
        \\{"seq": 3, "name": "job.requested"}
        \\{"seq": 4, "name": null}
        \\
    , out.items);

    // A file cut short keeps the items before the cut and names the place.
    out.clearRetainingCapacity();
    const cut = recording.items[0 .. recording.items.len - 3];
    try testing.expectError(error.NotARecording, appendRows(&out, allocator, cut, &problem));
    try testing.expect(std.mem.endsWith(u8, out.items, "{\"seq\": 3, \"name\": \"job.requested\"}\n"));
    try testing.expectEqualStrings(try std.fmt.allocPrint(allocator, "the item at byte {d} is cut short: the file ends inside it", .{recording.items.len - 12}), problem.message());

    // Rows without a header, a recording of JSON lines, and an empty file.
    for ([_][]const u8{ "\xa1\x63seq\x01", "{\"seq\":1,\"name\":\"job.requested\"}\n", "" }) |other| {
        out.clearRetainingCapacity();
        try testing.expectError(error.NotARecording, appendRows(&out, allocator, other, &problem));
        try testing.expectEqualStrings("it does not begin with a recording's header, so it is not a file validate saved", problem.message());
        try testing.expectEqual(@as(usize, 0), out.items.len);
    }
}

test "a trace target's first line is its verdict, and a decode failure is told apart" {
    const recording = Recording{ .name = "run", .rows = 1, .bytes = 2, .sha256 = @splat(0) };
    const verdictOf = struct {
        fn of(one: Recording, outcome: []const u8, finding: ?[]const u8, messages: []const []const u8) []const u8 {
            return (Checked{ .recording = one, .path = "", .integrity = whole_recording, .run = .{ .outcome = outcome, .finding_kind = finding, .messages = messages } }).verdict();
        }
    }.of;
    try testing.expectEqualStrings("accepted", verdictOf(recording, "passed", null, &.{}));
    try testing.expectEqualStrings("rejected", verdictOf(recording, "failed", "roc_crash", &.{"[roc crashed] recording rejected: Unfinished after 2 events; state: 2"}));
    try testing.expectEqualStrings("unreadable", verdictOf(recording, "failed", "roc_crash", &.{"[roc crashed] recording unreadable: line 3: Missing field: seq"}));
    // A target that reports some other way, and a worker that only timed out.
    try testing.expectEqualStrings("rejected", verdictOf(recording, "failed", "roc_crash", &.{"[roc crashed] Violated({ rule: \"x\" })"}));
    try testing.expectEqualStrings("rejected", verdictOf(recording, "timeout", "timeout", &.{}));
    try testing.expectEqualStrings("error", verdictOf(recording, "failed", "infrastructure_error", &.{"roc-star: FileNotFound"}));

    try testing.expectEqualStrings("recording rejected: Refused({ at: 2 })", verdictLine("[roc crashed] recording rejected: Refused({ at: 2 })").?);
    // Only the first line of a crash is the verdict; the words later in a
    // message, or without the crash marker, are not.
    try testing.expectEqual(null, verdictLine("[roc crashed] decode: recording unreadable: x"));
    try testing.expectEqual(null, verdictLine("recording rejected: said by something else"));
}

test "a saved file's name keeps what is safe in the recording's name" {
    var buffer: [80]u8 = undefined;
    try testing.expectEqualStrings("run-2026.12_a", fileStem(&buffer, "run-2026.12_a"));
    try testing.expectEqualStrings("a_b_c__d", fileStem(&buffer, "a b/c\\:d"));
    try testing.expectEqualStrings("caf_", fileStem(&buffer, "caf\xc3\xa9"));
    try testing.expectEqualStrings("recording", fileStem(&buffer, ""));
    const long: [200]u8 = @splat('x');
    try testing.expectEqual(@as(usize, 80), fileStem(&buffer, &long).len);
}

/// Recordings kept in memory, for the tests.
const MemorySink = struct {
    allocator: Allocator,
    names: std.ArrayList([]const u8) = .empty,
    bodies: std.ArrayList(std.ArrayList(u8)) = .empty,
    open_count: usize = 0,
    close_count: usize = 0,

    const Error = error{CannotWriteRecording};

    fn open(self: *MemorySink, index: usize, name: []const u8) Error!void {
        if (index != self.names.items.len or self.open_count != self.close_count) return error.CannotWriteRecording;
        self.names.append(self.allocator, name) catch return error.CannotWriteRecording;
        self.bodies.append(self.allocator, .empty) catch return error.CannotWriteRecording;
        self.open_count += 1;
    }

    fn write(self: *MemorySink, bytes: []const u8) Error!void {
        self.bodies.items[self.bodies.items.len - 1].appendSlice(self.allocator, bytes) catch return error.CannotWriteRecording;
    }

    fn close(self: *MemorySink) Error!void {
        self.close_count += 1;
    }
};

const TestDatabase = struct {
    arena: std.heap.ArenaAllocator,
    directory: std.testing.TmpDir,
    path: [:0]const u8,
    database: report_db.Database,

    /// A database another program might have written: no roc-star table.
    fn init(schema: [:0]const u8) !TestDatabase {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        errdefer arena.deinit();
        var directory = testing.tmpDir(.{});
        errdefer directory.cleanup();
        const root = try directory.dir.realPathFileAlloc(testing.io, ".", arena.allocator());
        const path = try std.fs.path.joinZ(arena.allocator(), &.{ root, "capture.sqlite" });
        {
            var writer: ?*sqlite.Db = null;
            defer if (writer) |handle| {
                _ = sqlite.sqlite3_close_v2(handle);
            };
            try testing.expectEqual(sqlite.ok, sqlite.sqlite3_open_v2(path, &writer, sqlite.open_readwrite | sqlite.open_create, null));
            try testing.expectEqual(sqlite.ok, sqlite.sqlite3_exec(writer.?, schema, null, null, null));
        }
        return .{ .arena = arena, .directory = directory, .path = path, .database = try report_db.Database.openForeign(path) };
    }

    fn deinit(self: *TestDatabase) void {
        self.database.close();
        self.directory.cleanup();
        self.arena.deinit();
    }

    fn extractAll(self: *TestDatabase, sql: [:0]const u8, limits: Limits, sink: *MemorySink, problem: *Problem) ExtractError![]Recording {
        return self.extractFrom(sql, .{ .label = "capture" }, limits, sink, problem);
    }

    fn extractFrom(self: *TestDatabase, sql: [:0]const u8, origin: Origin, limits: Limits, sink: anytype, problem: *Problem) ExtractError![]Recording {
        const stmt = try self.database.prepareExtraction(sql, .{ .deadline_ms = 10_000, .max_value_bytes = limits.max_recording_bytes });
        defer stmt.finalize();
        return extract(self.arena.allocator(), stmt, origin, limits, sink, problem);
    }
};

const job_schema =
    \\CREATE TABLE events(seq INTEGER PRIMARY KEY, run TEXT NOT NULL, scope TEXT NOT NULL, name TEXT NOT NULL, payload TEXT);
    \\INSERT INTO events VALUES
    \\  (1,'a','host','job.requested','{"id":7}'),
    \\  (2,'a','host','job.completed','{"id":7,"outcome":"ok"}'),
    \\  (3,'a','app','note',NULL),
    \\  (4,'b','host','job.requested','{"id":9007199254740993}'),
    \\  (5,'b','host','run.end','{"ending":"exit"}');
    \\CREATE VIEW trace AS SELECT seq, run, scope, name, payload FROM events;
;

test "without a trace column every row is one recording named after the database" {
    var db = try TestDatabase.init(job_schema);
    defer db.deinit();
    var sink = MemorySink{ .allocator = db.arena.allocator() };
    var problem: Problem = .{};
    // A view of the foreign schema, the JSON operators and a window function.
    const recordings = try db.extractAll(
        \\SELECT row_number() OVER (ORDER BY seq) AS seq, name, payload ->> 'id' AS id,
        \\       coalesce(payload ->> 'outcome', '') AS outcome, payload -> 'ending' AS ending
        \\FROM trace WHERE scope = 'host' ORDER BY seq; -- the host's records
    , .{}, &sink, &problem);
    try testing.expectEqual(@as(usize, 1), recordings.len);
    try testing.expectEqualStrings("capture", recordings[0].name);
    try testing.expectEqual(@as(u64, 4), recordings[0].rows);
    const body = sink.bodies.items[0].items;
    try testing.expectEqualStrings(
        \\{"seq": 1, "name": "job.requested", "id": 7, "outcome": "", "ending": null}
        \\{"seq": 2, "name": "job.completed", "id": 7, "outcome": "ok", "ending": null}
        \\{"seq": 3, "name": "job.requested", "id": 9007199254740993, "outcome": "", "ending": null}
        \\{"seq": 4, "name": "run.end", "id": null, "outcome": "", "ending": "\"exit\""}
        \\
    , try asText(db.arena.allocator(), body));
    // The first row's bytes: a map of five pairs, each key a text string.
    try testing.expect(std.mem.startsWith(u8, body, "\xa5\x63seq\x01\x64name\x6djob.requested\x62id\x07\x67outcome\x60\x66ending\xf6"));
    try testing.expectEqual(@as(u64, body.len), recordings[0].bytes);
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(body, &digest, .{});
    try testing.expectEqualSlices(u8, &digest, &recordings[0].sha256);
}

test "consecutive rows with one trace value form a recording and the column is left out" {
    var db = try TestDatabase.init(job_schema);
    defer db.deinit();
    var sink = MemorySink{ .allocator = db.arena.allocator() };
    var problem: Problem = .{};
    const recordings = try db.extractAll("SELECT run AS trace, seq, name FROM trace ORDER BY run, seq", .{}, &sink, &problem);
    try testing.expectEqual(@as(usize, 2), recordings.len);
    try testing.expectEqualStrings("a", recordings[0].name);
    try testing.expectEqualStrings("b", recordings[1].name);
    try testing.expectEqual(@as(u64, 3), recordings[0].rows);
    try testing.expectEqual(@as(u64, 2), recordings[1].rows);
    try testing.expectEqualStrings(
        \\{"seq": 1, "name": "job.requested"}
        \\{"seq": 2, "name": "job.completed"}
        \\{"seq": 3, "name": "note"}
        \\
    , try asText(db.arena.allocator(), sink.bodies.items[0].items));
    try testing.expectEqualStrings(
        \\{"seq": 4, "name": "job.requested"}
        \\{"seq": 5, "name": "run.end"}
        \\
    , try asText(db.arena.allocator(), sink.bodies.items[1].items));
    try testing.expectEqual(sink.open_count, sink.close_count);

    // Values of different types are different recordings, named as `--rows` shows them.
    var typed = MemorySink{ .allocator = db.arena.allocator() };
    const by_type = try db.extractAll("WITH t(trace, v) AS (VALUES (1,'x'),(1,'y'),('1','z'),(NULL,'n'),(x'0aff','b'),(2.5,'r')) SELECT trace, v FROM t", .{}, &typed, &problem);
    try testing.expectEqual(@as(usize, 5), by_type.len);
    for ([_][]const u8{ "1", "1", "null", "0aff", "2.5" }, by_type) |name, recording| try testing.expectEqualStrings(name, recording.name);
    try testing.expectEqualStrings("\xa1\x61v\x61x" ++ "\xa1\x61v\x61y", typed.bodies.items[0].items);
}

test "a trace value that comes back, no rows, and repeated column names are errors" {
    var db = try TestDatabase.init(job_schema);
    defer db.deinit();
    const allocator = db.arena.allocator();
    var problem: Problem = .{};

    var split = MemorySink{ .allocator = allocator };
    try testing.expectError(error.SplitRecording, db.extractAll("SELECT run AS trace, seq FROM trace ORDER BY scope DESC, seq", .{}, &split, &problem));
    try testing.expect(std.mem.indexOf(u8, problem.message(), "row 5: trace a comes back") != null);

    var none = MemorySink{ .allocator = allocator };
    try testing.expectError(error.NoRows, db.extractAll("SELECT seq FROM trace WHERE scope = 'nobody'", .{}, &none, &problem));
    try testing.expectEqual(@as(usize, 0), none.open_count);

    var twice = MemorySink{ .allocator = allocator };
    try testing.expectError(error.DuplicateColumn, db.extractAll("SELECT seq, name, seq FROM trace", .{}, &twice, &problem));
    try testing.expectError(error.DuplicateColumn, db.extractAll("SELECT run AS trace, seq AS trace FROM trace", .{}, &twice, &problem));
}

test "text that is not UTF-8 is written as bytes, and an infinity as a float" {
    var db = try TestDatabase.init(
        \\CREATE TABLE t(seq INTEGER PRIMARY KEY, note TEXT, cost REAL);
        \\INSERT INTO t VALUES (1, 'fine', 1.5), (2, CAST(x'66ff' AS TEXT), 2.5), (3, 'far', 9e999), (4, NULL, -9e999);
    );
    defer db.deinit();
    const allocator = db.arena.allocator();
    var problem: Problem = .{};

    var sink = MemorySink{ .allocator = allocator };
    const recordings = try db.extractAll("SELECT seq, note, cost, CAST(note AS BLOB) AS raw FROM t ORDER BY seq", .{}, &sink, &problem);
    try testing.expectEqual(@as(u64, 4), recordings[0].rows);
    try testing.expectEqualStrings(
        \\{"seq": 1, "note": "fine", "cost": 1.5, "raw": h'66696e65'}
        \\{"seq": 2, "note": h'66ff', "cost": 2.5, "raw": h'66ff'}
        \\{"seq": 3, "note": "far", "cost": Infinity, "raw": h'666172'}
        \\{"seq": 4, "note": null, "cost": -Infinity, "raw": null}
        \\
    , try asText(allocator, sink.bodies.items[0].items));

    // A recording cannot be named by text that is not UTF-8, and a key cannot be it.
    var named = MemorySink{ .allocator = allocator };
    try testing.expectError(error.InvalidUtf8, db.extractAll("SELECT note AS trace, seq FROM t WHERE seq = 2", .{}, &named, &problem));
    try testing.expectEqualStrings("row 1: the trace column holds text that is not UTF-8, which cannot name a recording", problem.message());
    try testing.expectEqual(@as(usize, 0), named.open_count);
    var far = MemorySink{ .allocator = allocator };
    const by_cost = try db.extractAll("SELECT cost AS trace, seq FROM t WHERE seq >= 3 ORDER BY seq", .{}, &far, &problem);
    try testing.expectEqualStrings("Infinity", by_cost[0].name);
    try testing.expectEqualStrings("-Infinity", by_cost[1].name);
}

test "recording, total, count and column limits stop extraction" {
    var db = try TestDatabase.init(job_schema);
    defer db.deinit();
    const allocator = db.arena.allocator();
    var problem: Problem = .{};
    // Each row is the map `{"seq": N}`: six bytes.
    const rows = "WITH RECURSIVE n(seq) AS (VALUES(1) UNION ALL SELECT seq+1 FROM n WHERE seq<9) SELECT seq FROM n";

    var fits = MemorySink{ .allocator = allocator };
    const whole = try db.extractAll(rows, .{ .max_recording_bytes = 54, .max_total_bytes = 54 }, &fits, &problem);
    try testing.expectEqual(@as(u64, 54), whole[0].bytes);

    var long = MemorySink{ .allocator = allocator };
    try testing.expectError(error.RecordingTooLarge, db.extractAll(rows, .{ .max_recording_bytes = 53 }, &long, &problem));
    try testing.expect(std.mem.startsWith(u8, problem.message(), "row 9: recording capture passes 53 bytes"));

    var large = MemorySink{ .allocator = allocator };
    try testing.expectError(error.TotalTooLarge, db.extractAll("SELECT seq % 3 AS trace, seq FROM (" ++ rows ++ ") ORDER BY 1", .{ .max_total_bytes = 50 }, &large, &problem));

    var many = MemorySink{ .allocator = allocator };
    try testing.expectError(error.TooManyRecordings, db.extractAll("SELECT seq AS trace, seq AS n FROM (" ++ rows ++ ")", .{ .max_recordings = 8 }, &many, &problem));
    try testing.expectEqual(@as(usize, 8), many.names.items.len);

    var wide = MemorySink{ .allocator = allocator };
    try testing.expectError(error.TooManyColumns, db.extractAll("SELECT 1 AS a, 2 AS b, 3 AS c", .{ .max_columns = 2 }, &wide, &problem));

    // SQLite refuses to build a value longer than a recording may be.
    var value = MemorySink{ .allocator = allocator };
    try testing.expectError(error.ResultTooLarge, db.extractAll("SELECT hex(zeroblob(600)) AS big", .{ .max_recording_bytes = 1000 }, &value, &problem));
}

test "a recording begins with its database's account of it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var out: std.ArrayList(u8) = .empty;

    try appendHeader(&out, allocator, .{ .records = 676, .lost = 0, .ended = 1 }, &.{ .{ .key = "detail", .value = "debug" }, .{ .key = "payloads", .value = "full" } });
    try testing.expectEqualStrings("\xa1\x69recording\xa5\x67version\x01\x67records\x19\x02\xa4\x64lost\x00\x65ended\x01\x64meta\xa2\x66detail\x65debug\x68payloads\x64full", out.items);
    try testing.expectEqualStrings("{\"recording\": {\"version\": 1, \"records\": 676, \"lost\": 0, \"ended\": 1, \"meta\": {\"detail\": \"debug\", \"payloads\": \"full\"}}}\n", try asText(allocator, out.items));
    try testing.expect(std.mem.startsWith(u8, out.items, header_start));

    // An `--integrity` query that gave no `records`, and a database without
    // `trace_meta`.
    out.clearRetainingCapacity();
    try appendHeader(&out, allocator, .{ .records = null, .lost = 3, .ended = 0 }, &.{});
    try testing.expectEqualStrings("\xa1\x69recording\xa5\x67version\x01\x67records\xf6\x64lost\x03\x65ended\x00\x64meta\xa0", out.items);
    // Counts past each width of head, and text that JSON would escape.
    out.clearRetainingCapacity();
    try appendHeader(&out, allocator, .{ .records = 4294967296, .lost = 70000, .ended = 1 }, &.{.{ .key = "a\"b", .value = "caf\xc3\xa9\n" }});
    try testing.expectEqualStrings("\xa1\x69recording\xa5\x67version\x01\x67records\x1b\x00\x00\x00\x01\x00\x00\x00\x00\x64lost\x1a\x00\x01\x11\x70\x65ended\x01\x64meta\xa1\x63a\"b\x66caf\xc3\xa9\n", out.items);
}

test "what a recording lacks is said in the words a trace target uses" {
    var buffer: [160]u8 = undefined;
    try testing.expect(whole_recording.complete());
    try testing.expectEqualStrings("", whole_recording.fault(&buffer));

    const lost = Integrity{ .records = 676, .lost = 3, .ended = 1 };
    try testing.expect(!lost.complete());
    try testing.expectEqualStrings("lost 3 of 679 records", lost.fault(&buffer));
    try testing.expectEqualStrings("lost 3 records", (Integrity{ .records = null, .lost = 3, .ended = 1 }).fault(&buffer));

    const cut = Integrity{ .records = 10, .lost = 0, .ended = 0 };
    try testing.expect(!cut.complete());
    try testing.expectEqualStrings("the run did not end", cut.fault(&buffer));
    try testing.expectEqualStrings("lost 1 of 11 records, and the run did not end", (Integrity{ .records = 10, .lost = 1, .ended = 0 }).fault(&buffer));
}

const integrity_schema = job_schema ++ "\n" ++
    \\CREATE VIEW trace_integrity AS
    \\  SELECT count(*) AS records, coalesce(max(seq), 0) - count(*) AS lost, coalesce(max(name = 'run.end'), 0) AS ended FROM events;
    \\CREATE TABLE trace_meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
    \\INSERT INTO trace_meta VALUES ('payloads', 'full'), ('detail', 'debug'), ('trace_version', 1), ('Zone', 'x');
;

const test_allowance: report_db.Database.Extraction = .{ .deadline_ms = 10_000, .max_value_bytes = 1024 * 1024 };

test "a database states its integrity or the user supplies it, and nothing else will do" {
    var db = try TestDatabase.init(integrity_schema);
    defer db.deinit();
    const allocator = db.arena.allocator();
    var problem: Problem = .{};

    try testing.expectEqual(Integrity{ .records = 5, .lost = 0, .ended = 1 }, try readIntegrity(allocator, db.database, null, test_allowance, &problem));
    // The user's own statement stands in for the view, with or without `records`.
    try testing.expectEqual(Integrity{ .records = null, .lost = 2, .ended = 0 }, try readIntegrity(allocator, db.database, "SELECT 2 AS lost, 0 AS ended", test_allowance, &problem));
    try testing.expectEqual(Integrity{ .records = 4, .lost = 1, .ended = 1 }, try readIntegrity(allocator, db.database, "SELECT max(seq) - 1 AS records, 1 AS lost, count(*) > 0 AS ended FROM events -- as kept elsewhere", test_allowance, &problem));

    // Anything but exactly one row of whole numbers under those names.
    const refused = [_]struct { sql: [:0]const u8, says: []const u8 }{
        .{ .sql = "SELECT 0 AS lost", .says = "the --integrity query returns no column named ended" },
        .{ .sql = "SELECT 1 AS ended, 5 AS records", .says = "the --integrity query returns no column named lost" },
        .{ .sql = "SELECT 0 AS lost, 1 AS ended, 2 AS extra", .says = "the --integrity query returns a column named extra" },
        .{ .sql = "SELECT 0 AS lost, 0 AS lost, 1 AS ended", .says = "the --integrity query returns two columns named lost" },
        .{ .sql = "SELECT 0 AS lost, 1 AS ended WHERE 0", .says = "the --integrity query returned no row; it must return exactly one" },
        .{ .sql = "SELECT 0 AS lost, 1 AS ended UNION ALL SELECT 1, 1", .says = "the --integrity query returned more than one row" },
        .{ .sql = "SELECT NULL AS lost, 1 AS ended", .says = "gives lost a value that is not an INTEGER of zero or more (NULL)" },
        .{ .sql = "SELECT -1 AS lost, 1 AS ended", .says = "gives lost a value that is not an INTEGER of zero or more (a negative INTEGER)" },
        .{ .sql = "SELECT 0 AS lost, '1' AS ended", .says = "gives ended a value that is not an INTEGER of zero or more (TEXT)" },
        .{ .sql = "SELECT 0 AS lost, 2 AS ended", .says = "the --integrity query gives ended the value 2; it is 1 when the run wrote its last record and 0 when it did not" },
        .{ .sql = "SELECT 0 AS lost, 1 AS ended, 5.0 AS records", .says = "gives records a value that is not an INTEGER of zero or more (a REAL)" },
        .{ .sql = "SELECT 0 AS lost, 1 AS ended FROM nowhere", .says = "no such table: nowhere" },
        .{ .sql = "SELECT 0 AS lost, 1 AS ended; SELECT 1", .says = "must be one read-only statement" },
        .{ .sql = "DELETE FROM events", .says = "must be one read-only statement" },
        .{ .sql = "SELECT 0 AS lost, ? AS ended", .says = "has no ? parameter" },
    };
    for (refused) |case| {
        problem = .{};
        try testing.expectError(error.InvalidIntegrity, readIntegrity(allocator, db.database, case.sql, test_allowance, &problem));
        testing.expect(std.mem.indexOf(u8, problem.message(), case.says) != null) catch |err| {
            std.debug.print("{s}\n  gave: {s}\n", .{ case.sql, problem.message() });
            return err;
        };
    }
    // The database was only read.
    try testing.expectEqual(Integrity{ .records = 5, .lost = 0, .ended = 1 }, try readIntegrity(allocator, db.database, null, test_allowance, &problem));

    // No `trace_integrity` and no statement: there is no reading it, and the
    // message says what is missing and what supplies it.
    var bare = try TestDatabase.init(job_schema);
    defer bare.deinit();
    problem = .{};
    try testing.expectError(error.NoIntegrity, readIntegrity(allocator, bare.database, null, test_allowance, &problem));
    try testing.expect(std.mem.startsWith(u8, problem.message(), "it has no trace_integrity, so nothing says whether its recording is whole."));
    try testing.expect(std.mem.indexOf(u8, problem.message(), "integer columns records, lost") != null);
    try testing.expect(std.mem.indexOf(u8, problem.message(), "--integrity=SQL or --integrity-file=FILE.sql") != null);
    try testing.expectEqual(Integrity{ .records = null, .lost = 0, .ended = 1 }, try readIntegrity(allocator, bare.database, "SELECT 0 AS lost, 1 AS ended", test_allowance, &problem));

    // A `trace_integrity` that is not the contract's.
    var short = try TestDatabase.init(job_schema ++ "\nCREATE VIEW Trace_Integrity AS SELECT 0 AS lost, 1 AS ended;");
    defer short.deinit();
    problem = .{};
    try testing.expectError(error.InvalidIntegrity, readIntegrity(allocator, short.database, null, test_allowance, &problem));
    try testing.expectEqualStrings("trace_integrity cannot be read: no such column: records; it must have the integer columns records, lost and ended", problem.message());
}

test "trace_meta is read whole, in key order, and a row that is not text is refused" {
    var db = try TestDatabase.init(integrity_schema);
    defer db.deinit();
    const allocator = db.arena.allocator();
    var problem: Problem = .{};

    // The order of the keys' bytes, whatever order the table gives. A number is its text.
    const meta = try readMeta(allocator, db.database, test_allowance, &problem);
    try testing.expectEqual(@as(usize, 4), meta.len);
    for ([_][2][]const u8{ .{ "Zone", "x" }, .{ "detail", "debug" }, .{ "payloads", "full" }, .{ "trace_version", "1" } }, meta) |expected, entry| {
        try testing.expectEqualStrings(expected[0], entry.key);
        try testing.expectEqualStrings(expected[1], entry.value);
    }

    var bare = try TestDatabase.init(job_schema);
    defer bare.deinit();
    try testing.expectEqual(@as(usize, 0), (try readMeta(allocator, bare.database, test_allowance, &problem)).len);

    const refused = [_]struct { schema: [:0]const u8, says: []const u8 }{
        .{ .schema = "CREATE TABLE trace_meta(key, value); INSERT INTO trace_meta VALUES ('a', 'x'), ('b', NULL);", .says = "trace_meta row 2: the value is NULL, a BLOB or an infinity; keys and values are TEXT" },
        .{ .schema = "CREATE TABLE trace_meta(key, value); INSERT INTO trace_meta VALUES (x'00ff', 'x');", .says = "trace_meta row 1: the key is NULL, a BLOB or an infinity" },
        .{ .schema = "CREATE TABLE trace_meta(key, value); INSERT INTO trace_meta VALUES ('a', CAST(x'66ff' AS TEXT));", .says = "trace_meta row 1: the value is text that is not UTF-8" },
        .{ .schema = "CREATE VIEW trace_meta AS SELECT 'a' AS key, '1' AS value UNION ALL SELECT 'a', '2';", .says = "trace_meta has two rows with the key a" },
        .{ .schema = "CREATE TABLE trace_meta(k, v);", .says = "trace_meta cannot be read: no such column: key; it must have the columns key and value" },
    };
    for (refused) |case| {
        var bad = try TestDatabase.init(case.schema);
        defer bad.deinit();
        problem = .{};
        try testing.expectError(error.InvalidMeta, readMeta(allocator, bad.database, test_allowance, &problem));
        testing.expect(std.mem.indexOf(u8, problem.message(), case.says) != null) catch |err| {
            std.debug.print("{s}\n  gave: {s}\n", .{ case.schema, problem.message() });
            return err;
        };
    }
}

test "every recording begins with the header, counted in its bytes and not in its rows" {
    var db = try TestDatabase.init(job_schema);
    defer db.deinit();
    const allocator = db.arena.allocator();
    var problem: Problem = .{};
    var header_bytes: std.ArrayList(u8) = .empty;
    try appendHeader(&header_bytes, allocator, .{ .records = 5, .lost = 0, .ended = 1 }, &.{});
    const header = header_bytes.items;

    var sink = MemorySink{ .allocator = allocator };
    const recordings = try db.extractFrom("SELECT run AS trace, seq FROM trace ORDER BY run, seq", .{ .label = "capture", .header = header }, .{}, &sink, &problem);
    try testing.expectEqual(@as(usize, 2), recordings.len);
    const rows = [_][]const u8{ "{\"seq\": 1}\n{\"seq\": 2}\n{\"seq\": 3}\n", "{\"seq\": 4}\n{\"seq\": 5}\n" };
    for (rows, recordings, sink.bodies.items, [_]u64{ 3, 2 }) |expected, recording, body, count| {
        try testing.expect(std.mem.startsWith(u8, body.items, header));
        try testing.expectEqualStrings(expected, try asText(allocator, body.items[header.len..]));
        try testing.expectEqual(count, recording.rows);
        try testing.expectEqual(@as(u64, body.items.len), recording.bytes);
        var digest: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(body.items, &digest, .{});
        try testing.expectEqualSlices(u8, &digest, &recording.sha256);
    }

    // No row can be taken for the header.
    var reserved = MemorySink{ .allocator = allocator };
    try testing.expectError(error.ReservedColumn, db.extractAll("SELECT seq, name AS recording FROM trace ORDER BY seq", .{}, &reserved, &problem));
    try testing.expect(std.mem.startsWith(u8, problem.message(), "the query returns a column named recording"));
    try testing.expectEqual(@as(usize, 0), reserved.open_count);

    // The header is part of what a recording and a run may hold.
    var long = MemorySink{ .allocator = allocator };
    try testing.expectError(error.HeaderTooLarge, db.extractFrom("SELECT seq FROM trace", .{ .label = "capture", .header = header }, .{ .max_recording_bytes = header.len - 1 }, &long, &problem));
    var fits = MemorySink{ .allocator = allocator };
    try testing.expectError(error.RecordingTooLarge, db.extractFrom("SELECT seq FROM trace", .{ .label = "capture", .header = header }, .{ .max_recording_bytes = header.len + 5 }, &fits, &problem));
}

/// The index each recording was opened at, for the tests.
const IndexSink = struct {
    allocator: Allocator,
    indexes: std.ArrayList(usize) = .empty,

    const Error = error{CannotWriteRecording};

    fn open(self: *IndexSink, index: usize, _: []const u8) Error!void {
        self.indexes.append(self.allocator, index) catch return error.CannotWriteRecording;
    }

    fn write(_: *IndexSink, _: []const u8) Error!void {}

    fn close(_: *IndexSink) Error!void {}
};

test "the databases of one run are told apart by label, and their recordings by index" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // A file's name without its extension, or its path where that is shared.
    const apart = try sourceLabels(allocator, &.{ "db/accepted.sqlite", "db/refused.sqlite", "run.7.db" });
    for ([_][]const u8{ "accepted", "refused", "run.7" }, apart) |expected, label| try testing.expectEqualStrings(expected, label);
    const shared = try sourceLabels(allocator, &.{ "a/capture.sqlite", "b/capture.sqlite", "c/other.sqlite", "d/capture.db" });
    for ([_][]const u8{ "a/capture.sqlite", "b/capture.sqlite", "other", "d/capture.db" }, shared) |expected, label| try testing.expectEqualStrings(expected, label);

    var one = try TestDatabase.init(job_schema);
    defer one.deinit();
    var two = try TestDatabase.init(job_schema);
    defer two.deinit();
    var problem: Problem = .{};
    const by_run = "SELECT run AS trace, seq FROM trace ORDER BY run, seq";

    // Both hold the runs `a` and `b`. The second database's recordings go on
    // from the first's in one sink, which refuses an index out of turn.
    var sink = MemorySink{ .allocator = allocator };
    const first = try one.extractFrom(by_run, .{ .label = "one", .qualify = true }, .{}, &sink, &problem);
    const second = try two.extractFrom(by_run, .{ .label = "two", .qualify = true, .recordings = first.len, .bytes = first[0].bytes + first[1].bytes }, .{}, &sink, &problem);
    for ([_][]const u8{ "one:a", "one:b", "two:a", "two:b" }, sink.names.items) |expected, name| try testing.expectEqualStrings(expected, name);
    try testing.expectEqualStrings("two:a", second[0].name);
    try testing.expectEqual(@as(usize, 4), sink.close_count);

    // Without a `trace` column a recording is named by the label alone.
    var plain = MemorySink{ .allocator = allocator };
    const whole_database = try one.extractFrom("SELECT seq FROM trace", .{ .label = "one", .qualify = true }, .{}, &plain, &problem);
    try testing.expectEqualStrings("one", whole_database[0].name);

    // One saved file for each index, whatever the names.
    var a: [100]u8 = undefined;
    var b: [100]u8 = undefined;
    try testing.expectEqualStrings("0001-one_a.recording", fileName(&a, 0, "one:a"));
    try testing.expectEqualStrings("0003-two_a.recording", fileName(&b, 2, "two:a"));
    try testing.expect(!std.mem.eql(u8, fileName(&a, 0, "capture"), fileName(&b, 1, "capture")));
    try testing.expectEqualStrings("4096-a_capture.sqlite.recording", fileName(&a, 4095, "a/capture.sqlite"));

    // The run's limits count what earlier databases gave.
    var counted = IndexSink{ .allocator = allocator };
    try testing.expectError(error.TooManyRecordings, two.extractFrom(by_run, .{ .label = "two", .recordings = 2 }, .{ .max_recordings = 3 }, &counted, &problem));
    try testing.expectEqualStrings("row 4 begins recording 4; the limit is 3 recordings in one run", problem.message());
    try testing.expectEqualSlices(usize, &.{2}, counted.indexes.items);
    var full = IndexSink{ .allocator = allocator };
    try testing.expectError(error.TooManyRecordings, two.extractFrom(by_run, .{ .label = "two", .recordings = 3 }, .{ .max_recordings = 3 }, &full, &problem));
    try testing.expectEqual(@as(usize, 0), full.indexes.items.len);

    // Each row is the map `{"seq": N}` in six bytes: thirty for the database.
    var room = IndexSink{ .allocator = allocator };
    _ = try two.extractFrom(by_run, .{ .label = "two", .bytes = 970 }, .{ .max_total_bytes = 1000 }, &room, &problem);
    var crowded = IndexSink{ .allocator = allocator };
    try testing.expectError(error.TotalTooLarge, two.extractFrom(by_run, .{ .label = "two", .bytes = 971 }, .{ .max_total_bytes = 1000 }, &crowded, &problem));
    try testing.expectEqualStrings("row 5: the result passes 1000 bytes, the most one run may extract", problem.message());
}

test "a recording that is not whole is never accepted, whatever the target makes of it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const recording = Recording{ .name = "run", .rows = 9, .bytes = 575 };
    const lost = Integrity{ .records = 676, .lost = 3, .ended = 1 };
    const cut = Integrity{ .records = 10, .lost = 0, .ended = 0 };
    const reached: []const []const u8 = &.{ "a", "b" };
    const inventory: []const []const u8 = &.{ "a", "b", "c" };

    // A whole recording the target passed: accepted, with its goals.
    const sound = Checked{ .recording = recording, .path = "r/0001-run.recording", .integrity = whole_recording, .run = .{ .outcome = "passed", .goals_declared = 3, .goals_reached = reached } };
    try testing.expectEqualStrings("accepted", sound.verdict());
    try testing.expect(sound.accepted() and !sound.unguarded());
    try testing.expectEqual(@as(usize, 2), sound.goalsReached().len);

    // `Model.trace_target` reads the header and says so itself.
    const told = Checked{ .recording = recording, .path = "r/0001-run.recording", .integrity = lost, .run = .{ .outcome = "failed", .finding_kind = "roc_crash", .messages = &.{"[roc crashed] recording incomplete: lost 3 of 679 records"} } };
    try testing.expectEqualStrings("incomplete", told.verdict());
    try testing.expectEqualStrings("target verdict", told.note());
    try testing.expect(!told.accepted() and !told.unguarded());
    const told_why = reasons(allocator, told, 10_000, "run.log");
    try testing.expectEqual(@as(usize, 1), told_why.len);
    try testing.expectEqualStrings("recording incomplete: lost 3 of 679 records", told_why[0]);
    try testing.expectEqualStrings("recording incomplete: the run did not end", verdictLine("[roc crashed] recording incomplete: the run did not end").?);

    // A target that ignores the header passes the rows. The verdict is
    // still `incomplete`, it reaches no goal, and nothing claims that
    // replaying the file repeats it.
    for ([_]Integrity{ lost, cut, .{ .records = null, .lost = 1, .ended = 0 } }, [_][]const u8{ "lost 3 of 679 records", "the run did not end", "lost 1 records, and the run did not end" }) |integrity, fault| {
        const passed = Checked{ .recording = recording, .path = "r/0001-run.recording", .integrity = integrity, .run = .{ .outcome = "passed", .goals_declared = 3, .goals_reached = reached } };
        try testing.expectEqualStrings("incomplete", passed.verdict());
        try testing.expect(!passed.accepted() and passed.unguarded());
        try testing.expectEqual(@as(usize, 0), passed.goalsReached().len);
        try testing.expectEqualStrings("the target did not check the header", passed.note());
        const why = reasons(allocator, passed, 10_000, "run.log");
        try testing.expectEqual(@as(usize, 2), why.len);
        try testing.expectEqualStrings(try std.fmt.allocPrint(allocator, "recording incomplete: {s}", .{fault}), why[0]);
        try testing.expect(std.mem.startsWith(u8, why[1], "the target passed these rows without checking the recording's header"));

        var out: std.ArrayList(u8) = .empty;
        appendVerdict(&out, allocator, passed, inventory, false, why, "jobs replay r/0001-run.recording");
        try testing.expect(std.mem.startsWith(u8, out.items, "incomplete\trun\t9 rows\t575 bytes\tr/0001-run.recording\tthe target did not check the header\n  recording incomplete: "));
        try testing.expect(std.mem.indexOf(u8, out.items, "accepted") == null);
        try testing.expect(std.mem.indexOf(u8, out.items, "reached") == null);
        try testing.expect(std.mem.indexOf(u8, out.items, "repeat without the database") == null);
    }

    // Another verdict on such a recording stands, and is told what the header says.
    const refused = Checked{ .recording = recording, .path = "r/0001-run.recording", .integrity = cut, .run = .{ .outcome = "failed", .finding_kind = "roc_crash", .messages = &.{"[roc crashed] recording rejected: Unfinished after 7 events; state: 2"} } };
    try testing.expectEqualStrings("rejected", refused.verdict());
    const refused_why = reasons(allocator, refused, 10_000, "run.log");
    try testing.expectEqual(@as(usize, 2), refused_why.len);
    try testing.expectEqualStrings("the recording's header says it is not whole: the run did not end", refused_why[1]);
    var out: std.ArrayList(u8) = .empty;
    appendVerdict(&out, allocator, refused, inventory, false, refused_why, "jobs replay r/0001-run.recording");
    try testing.expectEqualStrings(
        "rejected\trun\t9 rows\t575 bytes\tr/0001-run.recording\ttarget verdict\n" ++
            "  recording rejected: Unfinished after 7 events; state: 2\n" ++
            "  the recording's header says it is not whole: the run did not end\n" ++
            "  repeat without the database: jobs replay r/0001-run.recording\n",
        out.items,
    );
    // A worker that failed on its own account is still an error.
    const broken = Checked{ .recording = recording, .path = "", .integrity = lost, .run = .{ .outcome = "failed", .finding_kind = "infrastructure_error", .messages = &.{"roc-star: FileNotFound"} } };
    try testing.expectEqualStrings("error", broken.verdict());
}

test "an accepted recording names the goals it reached, and the rest when asked" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const inventory: []const []const u8 = &.{ "a job fails", "two jobs run at once", "the run ends", "a job is retried" };
    const reached: []const []const u8 = &.{ "a job fails", "the run ends" };

    const missed = try unreachedOf(allocator, inventory, reached);
    try testing.expectEqual(@as(usize, 2), missed.len);
    try testing.expectEqualStrings("two jobs run at once", missed[0]);
    try testing.expectEqualStrings("a job is retried", missed[1]);

    var out: std.ArrayList(u8) = .empty;
    appendRecordingGoals(&out, allocator, inventory, reached, false);
    try testing.expectEqualStrings("  reached: a job fails; the run ends\n", out.items);
    out.clearRetainingCapacity();
    appendRecordingGoals(&out, allocator, inventory, reached, true);
    try testing.expectEqualStrings("  reached: a job fails; the run ends\n  not reached: two jobs run at once; a job is retried\n", out.items);

    // Nothing reached is said by the count on the verdict line; every goal reached has no second list.
    out.clearRetainingCapacity();
    appendRecordingGoals(&out, allocator, inventory, &.{}, false);
    try testing.expectEqualStrings("", out.items);
    appendRecordingGoals(&out, allocator, inventory, &.{}, true);
    try testing.expectEqualStrings("  not reached: a job fails; two jobs run at once; the run ends; a job is retried\n", out.items);
    out.clearRetainingCapacity();
    appendRecordingGoals(&out, allocator, inventory, inventory, true);
    try testing.expectEqualStrings("  reached: a job fails; two jobs run at once; the run ends; a job is retried\n", out.items);

    // A line holds eight names unless every one was asked for, and stays one line.
    const many: []const []const u8 = &.{ "g1", "g2", "g3", "g4", "g5", "g6", "g7", "g8", "g9", "line\nbreak" };
    out.clearRetainingCapacity();
    appendRecordingGoals(&out, allocator, many, many, false);
    try testing.expectEqualStrings("  reached: g1; g2; g3; g4; g5; g6; g7; g8; and 2 more, listed in report.json\n", out.items);
    out.clearRetainingCapacity();
    appendRecordingGoals(&out, allocator, many, many, true);
    try testing.expectEqualStrings("  reached: g1; g2; g3; g4; g5; g6; g7; g8; g9; line break\n", out.items);

    // The whole of what an accepted recording prints.
    const recording = Recording{ .name = "capture", .rows = 9, .bytes = 575 };
    const accepted = Checked{ .recording = recording, .path = "r/0001-capture.recording", .integrity = whole_recording, .run = .{ .outcome = "passed", .goals_declared = 4, .goals_reached = reached } };
    out.clearRetainingCapacity();
    appendVerdict(&out, allocator, accepted, inventory, false, &.{}, "");
    try testing.expectEqualStrings("accepted\tcapture\t9 rows\t575 bytes\tr/0001-capture.recording\treached 2 of 4 goals\n  reached: a job fails; the run ends\n", out.items);
    out.clearRetainingCapacity();
    appendVerdict(&out, allocator, accepted, &.{}, true, &.{}, "");
    try testing.expectEqualStrings("accepted\tcapture\t9 rows\t575 bytes\tr/0001-capture.recording\tno goals declared\n", out.items);
}

test "goals are counted over accepted recordings, and a goal no recording reached is called out" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const inventory: []const []const u8 = &.{ "a", "b", "c", "d" };

    var tally = try GoalTally.init(allocator, inventory);
    tally.add("one", &.{ "a", "b" });
    // Rejected, incomplete, unreadable or not checked: counted, reaching nothing.
    tally.add("two", null);
    // A name outside the inventory is not a goal of this target.
    tally.add("three", &.{ "b", "elsewhere" });
    const summary = try tally.summary(allocator);
    try testing.expectEqualStrings("unreached", summary.status);
    try testing.expectEqual(@as(usize, 4), summary.declared);
    try testing.expectEqual(@as(usize, 2), summary.reached);
    try testing.expectEqual(@as(usize, 3), summary.recordings);
    try testing.expectEqual(@as(usize, 2), summary.accepted);
    try testing.expectEqual(@as(usize, 2), summary.unreached.len);
    try testing.expectEqualStrings("c", summary.unreached[0]);
    try testing.expectEqualStrings("d", summary.unreached[1]);
    try testing.expectEqual(@as(usize, 1), summary.inventory[0].recordings);
    try testing.expectEqual(@as(usize, 2), summary.inventory[1].recordings);
    try testing.expectEqualStrings("one", summary.inventory[1].first_recording.?);
    try testing.expect(!summary.inventory[2].reached and summary.inventory[2].recordings == 0 and summary.inventory[2].first_recording == null);

    var out: std.ArrayList(u8) = .empty;
    appendGoalSummary(&out, allocator, summary, false);
    try testing.expectEqualStrings(
        "Goals reached, with the number of recordings that reached each, out of 3 (the 1 not accepted reaches none):\n" ++
            "  1  a\n" ++
            "  2  b\n" ++
            "Never reached (2):\n" ++
            "  c\n" ++
            "  d\n",
        out.items,
    );
    // The report has the same numbers under the names a campaign's report uses.
    const encoded = try std.json.Stringify.valueAlloc(allocator, summary, .{});
    try testing.expectEqualStrings(
        "{\"status\":\"unreached\",\"declared\":4,\"reached\":2,\"unreached\":[\"c\",\"d\"],\"recordings\":3,\"accepted\":2,\"inventory\":[" ++
            "{\"name\":\"a\",\"reached\":true,\"recordings\":1,\"first_recording\":\"one\"}," ++
            "{\"name\":\"b\",\"reached\":true,\"recordings\":2,\"first_recording\":\"one\"}," ++
            "{\"name\":\"c\",\"reached\":false,\"recordings\":0,\"first_recording\":null}," ++
            "{\"name\":\"d\",\"reached\":false,\"recordings\":0,\"first_recording\":null}]}",
        encoded,
    );

    // One recording has no numbers to give: only what it never reached.
    var single = try GoalTally.init(allocator, inventory);
    single.add("only", &.{ "a", "b", "d" });
    out.clearRetainingCapacity();
    appendGoalSummary(&out, allocator, try single.summary(allocator), false);
    try testing.expectEqualStrings("Never reached (1):\n  c\n", out.items);

    // Every goal reached, by twelve recordings and by two: the numbers line up.
    var every = try GoalTally.init(allocator, &.{ "a", "b" });
    for (0..12) |index| every.add("r", if (index < 2) &.{ "a", "b" } else &.{"a"});
    const all = try every.summary(allocator);
    try testing.expectEqualStrings("reached", all.status);
    out.clearRetainingCapacity();
    appendGoalSummary(&out, allocator, all, false);
    try testing.expectEqualStrings("Goals reached, with the number of recordings that reached each, out of 12:\n  12  a\n   2  b\n", out.items);

    // Nothing accepted graded no goal, and a target without goals has none to list.
    var none = try GoalTally.init(allocator, inventory);
    none.add("one", null);
    none.add("two", null);
    const nothing = try none.summary(allocator);
    try testing.expectEqual(@as(usize, 0), nothing.reached);
    try testing.expectEqual(@as(usize, 4), nothing.unreached.len);
    out.clearRetainingCapacity();
    appendGoalSummary(&out, allocator, nothing, false);
    try testing.expectEqualStrings("", out.items);
    var undeclared = try GoalTally.init(allocator, &.{});
    undeclared.add("one", &.{});
    const empty = try undeclared.summary(allocator);
    try testing.expectEqualStrings("none_declared", empty.status);
    appendGoalSummary(&out, allocator, empty, false);
    try testing.expectEqualStrings("", out.items);

    // A long list is cut on the console and whole when every name was asked for.
    const names = try allocator.alloc([]const u8, 30);
    for (names, 0..) |*name, index| name.* = try std.fmt.allocPrint(allocator, "goal {d}", .{index + 1});
    var long = try GoalTally.init(allocator, names);
    long.add("one", &.{});
    const unreached = try long.summary(allocator);
    out.clearRetainingCapacity();
    appendGoalSummary(&out, allocator, unreached, false);
    try testing.expect(std.mem.startsWith(u8, out.items, "Never reached (30):\n  goal 1\n"));
    try testing.expect(std.mem.endsWith(u8, out.items, "  goal 24\n  and 6 more, listed in report.json\n"));
    out.clearRetainingCapacity();
    appendGoalSummary(&out, allocator, unreached, true);
    try testing.expect(std.mem.endsWith(u8, out.items, "  goal 29\n  goal 30\n"));
}

fn testReport(recordings: []const ReportRecording, counts: [5]usize, databases_unread: usize, goals: GoalSummary) Report {
    return .{
        .target = "t",
        .outcome = "finding",
        .exit_code = 1,
        .database = "",
        .databases = &.{},
        .databases_unread = databases_unread,
        .query_file = null,
        .query_sha256 = "",
        .integrity_query_sha256 = null,
        .split_by_trace_column = false,
        .accepted = counts[0],
        .rejected = counts[1],
        .incomplete = counts[2],
        .unreadable = counts[3],
        .errors = counts[4],
        .goals = goals,
        .recordings = recordings,
        .configuration = .{ .timeout_ms = 0, .query_timeout_ms = 0, .leak_detection = true },
        .limits = .{},
    };
}

test "the last lines count every verdict and name each database that was not read" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const recordings: [7]ReportRecording = undefined;
    var out: std.ArrayList(u8) = .empty;

    const one = [_]Source{.{ .path = "capture.sqlite", .label = "capture", .count = 1 }};
    appendRunSummary(&out, allocator, testReport(recordings[0..1], .{ 1, 0, 0, 0, 0 }, 0, .{ .declared = 3, .reached = 2, .accepted = 1, .recordings = 1 }), &one, "out/report.json");
    try testing.expectEqualStrings("validate: 1 recording from capture.sqlite: 1 accepted, 0 rejected, 0 incomplete, 0 unreadable; reached 2 of 3 goals\nReport: out/report.json\n", out.items);

    const several = [_]Source{
        .{ .path = "a.sqlite", .label = "a", .count = 4 },
        .{ .path = "bad.sqlite", .label = "bad", .problem = "bad.sqlite is not a SQLite database, or its schema is damaged" },
        .{ .path = "c.sqlite", .label = "c", .first = 4, .count = 3 },
    };
    out.clearRetainingCapacity();
    appendRunSummary(&out, allocator, testReport(&recordings, .{ 3, 1, 1, 1, 1 }, 1, .{ .declared = 4, .reached = 2, .accepted = 3, .recordings = 7 }), &several, "out/report.json");
    try testing.expectEqualStrings(
        "Not read (1):\n" ++
            "  bad.sqlite is not a SQLite database, or its schema is damaged\n" ++
            "validate: 7 recordings from 2 of 3 databases: 3 accepted, 1 rejected, 1 incomplete, 1 unreadable, 1 not checked; 1 database not read; reached 2 of 4 goals\n" ++
            "Report: out/report.json\n",
        out.items,
    );

    // Every database read, nothing accepted, and a target without goals.
    out.clearRetainingCapacity();
    appendRunSummary(&out, allocator, testReport(recordings[0..2], .{ 0, 1, 1, 0, 0 }, 0, .{ .declared = 3, .recordings = 2 }), several[0..1] ++ several[2..3], "r.json");
    try testing.expectEqualStrings("validate: 2 recordings from 2 databases: 0 accepted, 1 rejected, 1 incomplete, 0 unreadable; reached 0 of 3 goals (only an accepted recording reaches one)\nReport: r.json\n", out.items);
    out.clearRetainingCapacity();
    appendRunSummary(&out, allocator, testReport(recordings[0..1], .{ 1, 0, 0, 0, 0 }, 0, .{}), &one, "r.json");
    try testing.expectEqualStrings("validate: 1 recording from capture.sqlite: 1 accepted, 0 rejected, 0 incomplete, 0 unreadable\nReport: r.json\n", out.items);
}
