//! `TARGET validate DATABASE.sqlite... --query-file=FILE.sql`: check
//! recordings that another program's host wrote to SQLite databases against
//! the selected target.
//!
//! The command reads the databases, never the target. It runs the user's one
//! query on each and writes a recording as JSON lines: a header that holds
//! the database's own account of the recording and the number of its rows,
//! then one object for each result row. It gives those bytes to a supervised
//! worker exactly as
//! `replay` gives it a file. The bytes are saved first, so
//! `TARGET replay SAVED_FILE` repeats a verdict after the database has gone.
//!
//! Extraction is all or nothing for each database: a row that cannot be
//! written (an infinite REAL) or a result over a limit leaves that database
//! unread, so no verdict is ever given on part of a result. Every database
//! is read before any recording is checked. A query that does not fix the
//! order of its rows leaves it unread too; see query_order.zig.
//! One that could not be read is named, the recordings of the others are
//! still checked, and the command ends with exit code 2: codes 0 and 1 say
//! that everything asked for was checked.
//!
//! An accepted recording is told which of the target's goals it reached, and
//! the run which goals no recording reached. A recording that was not
//! accepted reaches no goal. When the target declares goals and no accepted
//! recording reached one, the run is inconclusive, as a campaign is: the
//! recordings, or the rows the query read, did not exercise the machine.

const std = @import("std");
const native = @import("native.zig");
const report_db = @import("report_db.zig");
const quality = @import("quality_runner.zig");
const verdicts = @import("verdict.zig");
const agent = @import("perf/agent.zig");
const query_order = @import("query_order.zig");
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
    /// The result's columns are the keys of every row's object.
    max_columns: usize = 256,
    /// A database gives at least one recording, so more could not be checked.
    max_databases: usize = 4096,
};

/// A database's own account of its recording, and its `trace_meta`.
pub const Header = struct { integrity: Integrity, meta: []const MetaEntry = &.{} };

/// What `extract` is told about the database its rows come from.
pub const Origin = struct {
    /// The name of the one recording of a query without a `trace` column.
    label: []const u8,
    /// Write `LABEL:` before each `trace` value, because another database of
    /// the run may hold the same value.
    qualify: bool = false,
    /// What the first line of every recording of this database says of the
    /// database; see `appendHeader`. Null writes the rows alone.
    header: ?Header = null,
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

pub const EncodeError = Allocator.Error || error{NonFiniteReal};
pub const ExtractError = report_db.Error || EncodeError || error{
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
// The lines of a recording
//
// A recording is JSON lines: its header, then one object for each row. The
// wire is JSON lines because a Roc compiler bug currently affects the CBOR
// reader on the Roc side. CBOR carries SQL's types exactly (bytes, exact
// integers, non-finite floats), and commit 2727c30 holds a tested writer for
// it. `appendValue` is the one place that says how a value is written.

/// `value` as Python's `repr(float)` writes it: the shortest digits that read
/// back as the same double, in positional notation when the decimal point
/// falls within sixteen digits and exponent notation otherwise. Null for an
/// infinity or a NaN, which JSON cannot hold.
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

/// `bytes` as a JSON array of the integers 0 to 255, which a row field of
/// type `List(U8)` reads.
fn appendBytes(out: *std.ArrayList(u8), allocator: Allocator, bytes: []const u8) Allocator.Error!void {
    try out.ensureUnusedCapacity(allocator, bytes.len * 4 + 2);
    out.appendAssumeCapacity('[');
    for (bytes, 0..) |byte, index| {
        if (index != 0) out.appendAssumeCapacity(',');
        var digits: [3]u8 = undefined;
        out.appendSliceAssumeCapacity(std.fmt.bufPrint(&digits, "{d}", .{byte}) catch unreachable);
    }
    out.appendAssumeCapacity(']');
}

/// One SQLite value as JSON: an INTEGER as an integer with every digit, a
/// REAL as a number, TEXT as a string, NULL as `null`, and a BLOB as an
/// array of its bytes. TEXT that is not UTF-8 is an array of its bytes too,
/// because a JSON string must be UTF-8: a field that expects text then fails
/// by its type, and one that expects bytes reads what the database holds. An
/// infinite REAL has no JSON form and is an error.
pub fn appendValue(out: *std.ArrayList(u8), allocator: Allocator, value: report_db.Value) EncodeError!void {
    switch (value) {
        .null_value => try out.appendSlice(allocator, "null"),
        .integer => |number| try out.print(allocator, "{d}", .{number}),
        .real => |number| {
            var buffer: [32]u8 = undefined;
            try out.appendSlice(allocator, formatReal(&buffer, number) orelse return error.NonFiniteReal);
        },
        .text => |text| if (std.unicode.utf8ValidateSlice(text)) try appendQuoted(out, allocator, text) else try appendBytes(out, allocator, text),
        .blob => |bytes| try appendBytes(out, allocator, bytes),
    }
}

/// A `trace` value as the recording's name: text as it is, a number as
/// its row would show it, NULL as `null`, a BLOB as hexadecimal digits.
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
/// its row would show it; a key or value that is NULL or a BLOB is an error, as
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

/// The line every recording begins with, before its rows:
///
///     {"recording":{"version":1,"records":676,"lost":0,"ended":1,"rows":55,"meta":{"detail":"debug"}}}
///
/// with `records` as `null` when an `--integrity` query did not give it. It
/// is the database's own account of the recording, so the target can refuse
/// one that is not whole (`recording incomplete:`) and a saved file gives the
/// same verdict under `replay`. With a `trace` column every recording of the
/// database carries the same account: the integrity is the database's.
/// `rows` is the recording's own: the number of row lines that follow, so a
/// saved file that has lost lines since is not taken for a whole one. No row
/// can be mistaken for the header, because `extract` refuses a result column
/// named `recording`. The keys and values of `meta` are UTF-8, as `readMeta`
/// gives them.
pub fn appendHeader(out: *std.ArrayList(u8), allocator: Allocator, integrity: Integrity, rows: u64, meta: []const MetaEntry) Allocator.Error!void {
    try appendHeaderStart(out, allocator, integrity);
    try out.print(allocator, "{d}", .{rows});
    try appendHeaderEnd(out, allocator, meta);
}

/// The header up to the count of the recording's rows.
fn appendHeaderStart(out: *std.ArrayList(u8), allocator: Allocator, integrity: Integrity) Allocator.Error!void {
    try out.print(allocator, "{{\"" ++ header_key ++ "\":{{\"version\":{d},\"records\":", .{header_version});
    if (integrity.records) |records| try out.print(allocator, "{d}", .{records}) else try out.appendSlice(allocator, "null");
    try out.print(allocator, ",\"lost\":{d},\"ended\":{d},\"rows\":", .{ integrity.lost, integrity.ended });
}

/// The header after the count of the recording's rows.
fn appendHeaderEnd(out: *std.ArrayList(u8), allocator: Allocator, meta: []const MetaEntry) Allocator.Error!void {
    try out.appendSlice(allocator, ",\"meta\":{");
    for (meta, 0..) |entry, index| {
        if (index != 0) try out.append(allocator, ',');
        try appendQuoted(out, allocator, entry.key);
        try out.append(allocator, ':');
        try appendQuoted(out, allocator, entry.value);
    }
    try out.appendSlice(allocator, "}}}\n");
}

/// The bytes of a header whose two parts hold `fixed` bytes and whose count
/// is `rows`. Nothing when there is no header.
fn headerSize(fixed: usize, rows: u64) usize {
    if (fixed == 0) return 0;
    var digits: usize = 1;
    var rest = rows / 10;
    while (rest != 0) : (rest /= 10) digits += 1;
    return fixed + digits;
}

// ---------------------------------------------------------------------------
// From rows to recordings

/// Step `stmt` to its end, writing each row to `sink` as one JSON object on
/// its own line, from the names of its columns, in their order, to its values.
///
/// Without a `trace` column every row belongs to one recording named
/// `origin.label`. With one, consecutive rows that share its value form a
/// recording named by that value, and the column is left out of the row. A
/// value that comes back after another recording began is an error: its rows
/// were split by the query's order, and checking the two halves would give
/// two verdicts on one run.
///
/// Every recording begins with its header, which counts towards its bytes
/// and its digest and not towards its rows. The header states how many rows
/// follow, so a recording's rows are held until it ends and `sink` is given
/// only whole recordings.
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
        // A key is a JSON string, which is UTF-8.
        if (!std.unicode.utf8ValidateSlice(name.*)) {
            problem.set("column {d} has a name that is not UTF-8", .{index + 1});
            return error.InvalidColumnName;
        }
        var encoded: std.ArrayList(u8) = .empty;
        try appendQuoted(&encoded, allocator, name.*);
        try encoded.append(allocator, ':');
        key.* = try encoded.toOwnedSlice(allocator);
    }

    var recordings: std.ArrayList(Recording) = .empty;
    var seen: std.AutoHashMapUnmanaged([Sha256.digest_length]u8, void) = .empty;
    var line: std.ArrayList(u8) = .empty;
    var key: std.ArrayList(u8) = .empty;
    var current_key: std.ArrayList(u8) = .empty;
    var current: ?Recording = null;
    // The rows of `current`, and the header's parts on either side of their count.
    var body: std.ArrayList(u8) = .empty;
    var before: std.ArrayList(u8) = .empty;
    var after: std.ArrayList(u8) = .empty;
    if (origin.header) |header| {
        try appendHeaderStart(&before, allocator, header.integrity);
        try appendHeaderEnd(&after, allocator, header.meta);
    }
    const fixed = before.items.len + after.items.len;
    // The bytes of the recordings that are whole.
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
                const done = try writeRecording(finished, origin.recordings + recordings.items.len, before.items, after.items, body.items, sink);
                total += done.bytes;
                try recordings.append(allocator, done);
            }
            const index = origin.recordings + recordings.items.len;
            if (index >= limits.max_recordings) {
                problem.set("row {d} begins recording {d}; the limit is {d} recordings in one run", .{ row, index + 1, limits.max_recordings });
                return error.TooManyRecordings;
            }
            // A recording has a row, so the count in its header has a digit.
            const least = headerSize(fixed, 1);
            if (least > limits.max_recording_bytes or total + least > limits.max_total_bytes) {
                problem.set("row {d}: the header of recording {d} is {d} bytes, which passes what one recording or one run may hold", .{ row, index + 1, least });
                return error.HeaderTooLarge;
            }
            current = .{ .name = name };
            body.clearRetainingCapacity();
        }

        line.clearRetainingCapacity();
        try line.append(allocator, '{');
        var first = true;
        for (keys, 0..) |column_key, index| {
            if (index == split) continue;
            if (!first) try line.append(allocator, ',');
            first = false;
            try line.appendSlice(allocator, column_key);
            appendValue(&line, allocator, stmt.column(index)) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NonFiniteReal => {
                    problem.set("row {d}, column {s}: the REAL value is an infinity, which JSON cannot hold; select a value that is finite or NULL", .{ row, displayName(allocator, names[index]) });
                    return err;
                },
            };
        }
        try line.appendSlice(allocator, "}\n");

        const recording = &current.?;
        // The header grows with the digits of the count it states.
        const size = headerSize(fixed, recording.rows + 1) + body.items.len + line.items.len;
        if (size > limits.max_recording_bytes) {
            problem.set("row {d}: recording {s} passes {d} bytes, the most one recording may hold", .{ row, displayName(allocator, recording.name), limits.max_recording_bytes });
            return error.RecordingTooLarge;
        }
        if (total + size > limits.max_total_bytes) {
            problem.set("row {d}: the result passes {d} bytes, the most one run may extract", .{ row, limits.max_total_bytes });
            return error.TotalTooLarge;
        }
        try body.appendSlice(allocator, line.items);
        recording.rows += 1;
    }
    if (current) |finished| try recordings.append(allocator, try writeRecording(finished, origin.recordings + recordings.items.len, before.items, after.items, body.items, sink));
    if (recordings.items.len == 0) {
        problem.set("the query returned no rows, so there is nothing to check", .{});
        return error.NoRows;
    }
    return recordings.toOwnedSlice(allocator);
}

/// Give `sink` one whole recording: its header, which is `before`, the
/// number of its rows and `after`, then the rows.
fn writeRecording(recording: Recording, index: usize, before: []const u8, after: []const u8, body: []const u8, sink: anytype) error{CannotWriteRecording}!Recording {
    var done = recording;
    var digits: [20]u8 = undefined;
    const count: []const u8 = if (before.len == 0) "" else std.fmt.bufPrint(&digits, "{d}", .{recording.rows}) catch unreachable;
    var hasher = Sha256.init(.{});
    try sink.open(index, recording.name);
    for ([_][]const u8{ before, count, after, body }) |part| {
        try sink.write(part);
        hasher.update(part);
        done.bytes += part.len;
    }
    try sink.close();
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
    \\usage: TARGET validate SOURCE [SOURCE...] [OPTION...]
    \\  --format=auto|sqlite|itf  source format (default: auto; *.itf.json selects itf)
    \\  --query-file=FILE   SQLite only: the file holding the one SELECT returning rows in order
    \\  --query=SQL         SQLite only: the same statement on the command line
    \\  --integrity-file=FILE  SQLite only: SELECT returning lost, ended, and optionally records
    \\  --integrity=SQL     SQLite only: the same statement on the command line
    \\  --timeout=SECONDS   processor time for each recording (default: 10)
    \\  --query-timeout=SECONDS  deadline for reading each database (default: 60)
    \\  --report-dir=DIR    absent or empty directory for the saved recordings, run.log and report.json
    \\                      (default: a new directory under .roc-star/reports/ in the current directory)
    \\  --detailed          also list under each recording the goals it did not reach, and cut no list short
    \\  --no-detect-leaks   disable the invocation leak check
    \\  --target=NAME       select one property from a suite
    \\  --agent             print one compact Markdown report on stdout
;

pub const SourceFormat = enum { auto, sqlite, itf };

const Options = struct {
    sources: []const [:0]const u8 = &.{},
    format: SourceFormat = .auto,
    resolved_format: SourceFormat = .sqlite,
    query_file: ?[]const u8 = null,
    query: ?[]const u8 = null,
    integrity_file: ?[]const u8 = null,
    integrity: ?[]const u8 = null,
    timeout_ms: u64 = default_timeout_ms,
    query_timeout_ms: u64 = default_query_timeout_ms,
    report_dir: ?[]const u8 = null,
    detect_leaks: bool = true,
    detailed: bool = false,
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
        if (valueAfter(arg, "--format=")) |value| {
            if (std.mem.eql(u8, value, "auto")) {
                options.format = .auto;
            } else if (std.mem.eql(u8, value, "sqlite")) {
                options.format = .sqlite;
            } else if (std.mem.eql(u8, value, "itf")) {
                options.format = .itf;
            } else {
                fail("invalid --format={s}; expected auto, sqlite, or itf", .{value});
            }
        } else if (valueAfter(arg, "--query-file=")) |value| {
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
    if (sources.items.len == 0) fail("no source file given\n{s}", .{usage});
    options.sources = sources.items;
    var has_itf = false;
    var has_sqlite = false;
    for (sources.items) |path| {
        if (std.mem.endsWith(u8, path, ".itf.json")) {
            has_itf = true;
        } else {
            has_sqlite = true;
        }
    }
    if (options.format == .auto) {
        if (has_itf and has_sqlite) fail("cannot mix .itf.json trace files and SQLite databases in one invocation", .{});
        options.resolved_format = if (has_itf) .itf else .sqlite;
    } else {
        options.resolved_format = options.format;
    }
    const has_sql_flags = options.query_file != null or options.query != null or options.integrity_file != null or options.integrity != null;
    if (options.resolved_format == .itf) {
        if (has_sql_flags) fail("SQL flags (--query, --query-file, --integrity, --integrity-file) cannot be used in ITF mode", .{});
    } else {
        if (options.query_file == null and options.query == null) fail("no query given\n{s}", .{usage});
        if (options.query_file != null and options.query != null) fail("give the query once: with --query-file=FILE or with --query=SQL", .{});
        if (options.integrity_file != null and options.integrity != null) fail("give the integrity query once: with --integrity-file=FILE or with --integrity=SQL", .{});
    }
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

    /// `accepted`; `inconclusive` when the search for hidden steps reached a
    /// limit; `incomplete` when the recording lost records or was cut
    /// short; `unreadable` when the target could not decode the rows;
    /// `rejected`; or `error` when the worker itself failed.
    fn verdict(self: Checked) []const u8 {
        // Never `accepted` for a recording that is not whole, whatever the
        // target made of it.
        if (self.run.passed()) return if (self.integrity.complete()) "accepted" else "incomplete";
        if (self.infrastructure()) return "error";
        if (self.undecided() != null) return "inconclusive";
        if (self.told()) |line| {
            if (std.mem.startsWith(u8, line, incomplete_prefix)) return "incomplete";
            if (std.mem.startsWith(u8, line, unreadable_prefix)) return "unreadable";
        }
        return "rejected";
    }

    fn accepted(self: Checked) bool {
        return self.run.passed() and self.integrity.complete();
    }

    fn undecided(self: Checked) ?[]const u8 {
        return (self.run.trace orelse return null).undecided;
    }

    /// The hidden steps an accepted recording needed. Zero when it is
    /// accepted as it was recorded.
    fn hiddenSteps(self: Checked) u64 {
        return if (self.accepted()) (self.run.trace orelse return 0).hidden_steps orelse 0 else 0;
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
        if (self.undecided()) |why| return why;
        if (self.run.passed() or self.run.messages.len == 0) return null;
        return verdictLine(self.run.messages[0]);
    }

    /// The last column of the console line: that the target gave the
    /// verdict, or the kind of failure that stood in for one.
    fn note(self: Checked) []const u8 {
        if (self.unguarded()) return "the target did not check the header";
        return if (self.told() != null) "target verdict" else self.kind();
    }

    /// The worker gave no verdict. One stopped at its deadline did not
    /// either: a long recording can need more time than it had.
    fn infrastructure(self: Checked) bool {
        if (self.run.timed_out) return true;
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
    if (checked.undecided()) |why| {
        out.append(allocator, why) catch {};
    } else if (!checked.run.timed_out) for (checked.run.messages) |message| out.append(allocator, shorten(allocator, verdictLine(message) orelse message, log_path)) catch {};
    if (out.items.len == 0) {
        out.append(allocator, if (checked.run.timed_out)
            std.fmt.allocPrint(allocator, "the target used more than {d} s of processor time; --timeout=SECONDS allows it more", .{timeout_ms / 1000}) catch "timeout"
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

    /// Goals were declared, recordings were accepted, and none reached one.
    pub fn exercisedNothing(self: GoalSummary) bool {
        return self.declared != 0 and self.accepted != 0 and self.reached == 0;
    }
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
    source_sha256: ?[]const u8 = null,
    itf_loop: ?u64 = null,
    /// Its recordings among those of the run.
    first: usize = 0,
    count: usize = 0,
    /// The rows of those recordings.
    rows: u64 = 0,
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

// ---------------------------------------------------------------------------
// Quint ADR-015 `.itf.json` validation and canonical JSONL conversion

pub const ItfError = Allocator.Error || error{
    InvalidUtf8,
    RecordingTooLarge,
    ItfInvalidVars,
    ItfEmptyStates,
    ItfInvalidLoop,
    ItfReservedMetaKey,
    ItfUndeclaredVar,
    ItfFloatRejected,
    ItfBareIntegerRejected,
    ItfInvalidBigInt,
    ItfInvalidTag,
    ItfUnknownTag,
    ItfInvalidValue,
    CannotWriteRecording,
};

fn isAsciiDigit(byte: u8) bool {
    return byte >= '0' and byte <= '9';
}

fn isUnsignedDecimal(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |b| if (!isAsciiDigit(b)) return false;
    return true;
}

fn isSignedDecimal(text: []const u8) bool {
    if (text.len == 0) return false;
    const digits = if (text[0] == '-') text[1..] else text;
    return isUnsignedDecimal(digits);
}

fn isFloatNumberToken(raw: []const u8) bool {
    return std.mem.indexOfAny(u8, raw, ".eE") != null;
}

fn isReservedItfMetaKey(key: []const u8) bool {
    const reserved = [_][]const u8{
        "driver",
        "payload_encoding",
        "payloads",
        "itf_format",
        "itf_loop",
        "itf_vars",
        "source_sha256",
    };
    for (reserved) |name| {
        if (std.mem.eql(u8, key, name)) return true;
    }
    return false;
}

fn appendCanonicalJsonString(out: *std.ArrayList(u8), allocator: Allocator, text: []const u8) Allocator.Error!void {
    const digits = "0123456789abcdef";
    try out.append(allocator, '"');
    for (text) |byte| {
        switch (byte) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            8 => try out.appendSlice(allocator, "\\b"),
            12 => try out.appendSlice(allocator, "\\f"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            0...7, 11, 14...31 => try out.appendSlice(allocator, &.{ '\\', 'u', '0', '0', digits[byte >> 4], digits[byte & 0xf] }),
            else => try out.append(allocator, byte),
        }
    }
    try out.append(allocator, '"');
}

const KeyValuePair = struct { key: []const u8, value: []const u8 };

fn lessPairKey(_: void, a: KeyValuePair, b: KeyValuePair) bool {
    return std.mem.order(u8, a.key, b.key) == .lt;
}

fn appendCanonicalObject(out: *std.ArrayList(u8), allocator: Allocator, pairs: []KeyValuePair) Allocator.Error!void {
    std.mem.sort(KeyValuePair, pairs, {}, lessPairKey);
    try out.append(allocator, '{');
    for (pairs, 0..) |pair, idx| {
        if (idx != 0) try out.append(allocator, ',');
        try appendCanonicalJsonString(out, allocator, pair.key);
        try out.append(allocator, ':');
        try out.appendSlice(allocator, pair.value);
    }
    try out.append(allocator, '}');
}

fn appendCanonicalGenericJson(out: *std.ArrayList(u8), allocator: Allocator, value: std.json.Value) Allocator.Error!void {
    switch (value) {
        .null => try out.appendSlice(allocator, "null"),
        .bool => |b| try out.appendSlice(allocator, if (b) "true" else "false"),
        .number_string => |s| try out.appendSlice(allocator, s),
        .integer => |n| try out.print(allocator, "{d}", .{n}),
        .float => |f| try out.print(allocator, "{d}", .{f}),
        .string => |s| try appendCanonicalJsonString(out, allocator, s),
        .array => |arr| {
            try out.append(allocator, '[');
            for (arr.items, 0..) |item, idx| {
                if (idx != 0) try out.append(allocator, ',');
                try appendCanonicalGenericJson(out, allocator, item);
            }
            try out.append(allocator, ']');
        },
        .object => |obj| {
            var pairs: std.ArrayList(KeyValuePair) = .empty;
            defer pairs.deinit(allocator);
            var it = obj.iterator();
            while (it.next()) |entry| {
                var val_buf: std.ArrayList(u8) = .empty;
                try appendCanonicalGenericJson(&val_buf, allocator, entry.value_ptr.*);
                try pairs.append(allocator, .{ .key = entry.key_ptr.*, .value = val_buf.items });
            }
            try appendCanonicalObject(out, allocator, pairs.items);
        },
    }
}

fn appendCanonicalItfValue(out: *std.ArrayList(u8), allocator: Allocator, value: std.json.Value) ItfError!void {
    switch (value) {
        .null => try out.appendSlice(allocator, "null"),
        .bool => |b| try out.appendSlice(allocator, if (b) "true" else "false"),
        .string => |s| try appendCanonicalJsonString(out, allocator, s),
        .number_string => |s| {
            if (isFloatNumberToken(s)) return error.ItfFloatRejected;
            return error.ItfBareIntegerRejected;
        },
        .float => return error.ItfFloatRejected,
        .integer => return error.ItfBareIntegerRejected,
        .array => |arr| {
            try out.append(allocator, '[');
            for (arr.items, 0..) |item, idx| {
                if (idx != 0) try out.append(allocator, ',');
                try appendCanonicalItfValue(out, allocator, item);
            }
            try out.append(allocator, ']');
        },
        .object => |obj| {
            var has_hash_key = false;
            var it_check = obj.iterator();
            while (it_check.next()) |entry| {
                if (std.mem.startsWith(u8, entry.key_ptr.*, "#")) {
                    has_hash_key = true;
                    break;
                }
            }
            if (has_hash_key) {
                if (obj.count() != 1) return error.ItfInvalidTag;
                var it_one = obj.iterator();
                const entry = it_one.next().?;
                const key = entry.key_ptr.*;
                const inner = entry.value_ptr.*;
                if (std.mem.eql(u8, key, "#bigint")) {
                    const s = switch (inner) {
                        .string => |str| str,
                        else => return error.ItfInvalidBigInt,
                    };
                    if (!isSignedDecimal(s)) return error.ItfInvalidBigInt;
                    try out.appendSlice(allocator, "{\"#bigint\":");
                    try appendCanonicalJsonString(out, allocator, s);
                    try out.append(allocator, '}');
                    return;
                } else if (std.mem.eql(u8, key, "#set") or std.mem.eql(u8, key, "#tup")) {
                    const arr = switch (inner) {
                        .array => |a| a,
                        else => return error.ItfInvalidTag,
                    };
                    try out.appendSlice(allocator, "{\"");
                    try out.appendSlice(allocator, key);
                    try out.appendSlice(allocator, "\":[");
                    for (arr.items, 0..) |item, idx| {
                        if (idx != 0) try out.append(allocator, ',');
                        try appendCanonicalItfValue(out, allocator, item);
                    }
                    try out.appendSlice(allocator, "]}");
                    return;
                } else if (std.mem.eql(u8, key, "#map")) {
                    const arr = switch (inner) {
                        .array => |a| a,
                        else => return error.ItfInvalidTag,
                    };
                    try out.appendSlice(allocator, "{\"#map\":[");
                    for (arr.items, 0..) |item, idx| {
                        if (idx != 0) try out.append(allocator, ',');
                        const pair = switch (item) {
                            .array => |p| p,
                            else => return error.ItfInvalidTag,
                        };
                        if (pair.items.len != 2) return error.ItfInvalidTag;
                        try out.append(allocator, '[');
                        try appendCanonicalItfValue(out, allocator, pair.items[0]);
                        try out.append(allocator, ',');
                        try appendCanonicalItfValue(out, allocator, pair.items[1]);
                        try out.append(allocator, ']');
                    }
                    try out.appendSlice(allocator, "]}");
                    return;
                } else {
                    return error.ItfUnknownTag;
                }
            }
            var pairs: std.ArrayList(KeyValuePair) = .empty;
            defer pairs.deinit(allocator);
            var it = obj.iterator();
            while (it.next()) |entry| {
                var val_buf: std.ArrayList(u8) = .empty;
                try appendCanonicalItfValue(&val_buf, allocator, entry.value_ptr.*);
                try pairs.append(allocator, .{ .key = entry.key_ptr.*, .value = val_buf.items });
            }
            try appendCanonicalObject(out, allocator, pairs.items);
        },
    }
}

pub const ItfConverted = struct {
    jsonl: []u8,
    rows: u64,
    source_sha256: []const u8,
    itf_loop: ?u64,
    meta: []const MetaEntry,
};

pub fn convertItfToRecording(allocator: Allocator, raw: []const u8, limits: Limits) ItfError!ItfConverted {
    if (raw.len > limits.max_recording_bytes) return error.RecordingTooLarge;
    if (!std.unicode.utf8ValidateSlice(raw)) return error.InvalidUtf8;

    const parsed = std.json.parseFromSlice(std.json.Value, allocator, raw, .{
        .parse_numbers = false,
        .duplicate_field_behavior = .@"error",
    }) catch return error.ItfInvalidValue;
    defer parsed.deinit();
    const root = switch (parsed.value) {
        .object => |obj| obj,
        else => return error.ItfInvalidValue,
    };

    // Validate `vars`.
    const vars_val = root.get("vars") orelse return error.ItfInvalidVars;
    const vars_arr = switch (vars_val) {
        .array => |a| a,
        else => return error.ItfInvalidVars,
    };
    if (vars_arr.items.len == 0 or vars_arr.items.len > limits.max_columns) return error.ItfInvalidVars;
    var vars: std.ArrayList([]const u8) = .empty;
    for (vars_arr.items) |item| {
        const name = switch (item) {
            .string => |s| s,
            else => return error.ItfInvalidVars,
        };
        if (name.len == 0 or name[0] == '#') return error.ItfInvalidVars;
        for (vars.items) |prev| {
            if (std.mem.eql(u8, prev, name)) return error.ItfInvalidVars;
        }
        try vars.append(allocator, name);
    }

    // Validate `states`.
    const states_val = root.get("states") orelse return error.ItfEmptyStates;
    const states_arr = switch (states_val) {
        .array => |a| a,
        else => return error.ItfInvalidValue,
    };
    if (states_arr.items.len == 0) return error.ItfEmptyStates;

    // Validate optional `loop`.
    var itf_loop: ?u64 = null;
    if (root.get("loop")) |loop_val| {
        const loop_str = switch (loop_val) {
            .number_string => |s| s,
            else => return error.ItfInvalidLoop,
        };
        if (isFloatNumberToken(loop_str) or !isUnsignedDecimal(loop_str)) return error.ItfInvalidLoop;
        const idx = std.fmt.parseUnsigned(u64, loop_str, 10) catch return error.ItfInvalidLoop;
        if (idx >= states_arr.items.len) return error.ItfInvalidLoop;
        itf_loop = idx;
    }

    // Validate optional top-level `#meta`.
    var extra_meta: std.ArrayList(MetaEntry) = .empty;
    if (root.get("#meta")) |meta_val| {
        const meta_obj = switch (meta_val) {
            .object => |obj| obj,
            else => return error.ItfInvalidValue,
        };
        var it = meta_obj.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            if (isReservedItfMetaKey(key)) return error.ItfReservedMetaKey;
            const rendered = switch (entry.value_ptr.*) {
                .string => |s| try allocator.dupe(u8, s),
                else => blk: {
                    var buf: std.ArrayList(u8) = .empty;
                    try appendCanonicalGenericJson(&buf, allocator, entry.value_ptr.*);
                    break :blk buf.items;
                },
            };
            const prefixed = try std.fmt.allocPrint(allocator, "itf_meta_{s}", .{key});
            try extra_meta.append(allocator, .{ .key = prefixed, .value = rendered });
        }
    }

    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(raw, &digest, .{});
    const source_sha256 = try allocator.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
    const loop_str = if (itf_loop) |idx| try std.fmt.allocPrint(allocator, "{d}", .{idx}) else "";
    const vars_joined = try std.mem.join(allocator, ",", vars.items);

    var meta_entries: std.ArrayList(MetaEntry) = .empty;
    try meta_entries.appendSlice(allocator, &.{
        .{ .key = "driver", .value = "quint" },
        .{ .key = "itf_format", .value = "adr-015" },
        .{ .key = "itf_loop", .value = loop_str },
        .{ .key = "itf_vars", .value = vars_joined },
        .{ .key = "payload_encoding", .value = "json" },
        .{ .key = "payloads", .value = "full" },
        .{ .key = "source_sha256", .value = source_sha256 },
    });
    try meta_entries.appendSlice(allocator, extra_meta.items);

    var meta_pairs: std.ArrayList(KeyValuePair) = .empty;
    for (meta_entries.items) |entry| {
        var val_buf: std.ArrayList(u8) = .empty;
        try appendCanonicalJsonString(&val_buf, allocator, entry.value);
        try meta_pairs.append(allocator, .{ .key = entry.key, .value = val_buf.items });
    }

    var out: std.ArrayList(u8) = .empty;
    try out.print(allocator, "{{\"recording\":{{\"version\":1,\"records\":{d},\"lost\":0,\"ended\":1,\"rows\":{d},\"meta\":", .{ states_arr.items.len, states_arr.items.len });
    try appendCanonicalObject(&out, allocator, meta_pairs.items);
    try out.appendSlice(allocator, "}}\n");

    for (states_arr.items, 0..) |state_val, idx| {
        const st_obj = switch (state_val) {
            .object => |obj| obj,
            else => return error.ItfInvalidValue,
        };
        var state_pairs: std.ArrayList(KeyValuePair) = .empty;
        var state_meta: ?[]const u8 = null;
        var it = st_obj.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            if (std.mem.eql(u8, key, "#meta")) {
                if (entry.value_ptr.* != .null) {
                    var meta_buf: std.ArrayList(u8) = .empty;
                    try appendCanonicalGenericJson(&meta_buf, allocator, entry.value_ptr.*);
                    state_meta = meta_buf.items;
                }
                continue;
            }
            if (std.mem.startsWith(u8, key, "#")) return error.ItfUndeclaredVar;
            const declared = for (vars.items) |v| {
                if (std.mem.eql(u8, v, key)) break true;
            } else false;
            if (!declared) return error.ItfUndeclaredVar;
            var val_buf: std.ArrayList(u8) = .empty;
            try appendCanonicalItfValue(&val_buf, allocator, entry.value_ptr.*);
            try state_pairs.append(allocator, .{ .key = key, .value = val_buf.items });
        }
        for (vars.items) |v| {
            if (!st_obj.contains(v)) return error.ItfUndeclaredVar;
        }
        var state_canon: std.ArrayList(u8) = .empty;
        try appendCanonicalObject(&state_canon, allocator, state_pairs.items);
        const in_loop: u8 = if (itf_loop != null and idx >= itf_loop.?) 1 else 0;
        try out.print(allocator, "{{\"seq\":{d},\"state\":", .{idx + 1});
        try appendCanonicalJsonString(&out, allocator, state_canon.items);
        try out.appendSlice(allocator, ",\"state_meta\":");
        if (state_meta) |m| {
            try appendCanonicalJsonString(&out, allocator, m);
        } else {
            try out.appendSlice(allocator, "null");
        }
        try out.print(allocator, ",\"in_loop\":{d}}}\n", .{in_loop});
        if (out.items.len > limits.max_recording_bytes) return error.RecordingTooLarge;
    }
    return .{
        .jsonl = try out.toOwnedSlice(allocator),
        .rows = states_arr.items.len,
        .source_sha256 = source_sha256,
        .itf_loop = itf_loop,
        .meta = try meta_entries.toOwnedSlice(allocator),
    };
}

fn readItfSource(allocator: Allocator, source: *Source, limits: Limits, origin: Origin, output: *Output, sink: *FileSink) Unread![]Recording {
    const path = source.path;
    const stat = std.Io.Dir.cwd().statFile(io(), path, .{}) catch |err| return refuse(allocator, source, true, "cannot open the trace file {s}: {s}", .{ path, @errorName(err) });
    if (stat.kind != .file) return refuse(allocator, source, true, "cannot open the trace file {s}: it is not a file", .{path});
    if (stat.size > limits.max_recording_bytes) return refuse(allocator, source, false, "exceeds {d} bytes", .{limits.max_recording_bytes});
    const raw = std.Io.Dir.cwd().readFileAlloc(io(), path, allocator, .limited(limits.max_recording_bytes + 1)) catch |err|
        return refuse(allocator, source, true, "cannot read the trace file {s}: {s}", .{ path, @errorName(err) });
    const converted = convertItfToRecording(allocator, raw, limits) catch |err|
        return refuse(allocator, source, false, "invalid Quint ITF trace ({s})", .{@errorName(err)});
    source.integrity = .{ .records = converted.rows, .lost = 0, .ended = 1 };
    source.meta = converted.meta;
    source.source_sha256 = converted.source_sha256;
    source.itf_loop = converted.itf_loop;
    source.split_by_trace_column = false;

    output.ensure(sink);
    const kept = sink.paths.items.len;
    const rec = writeRecording(
        .{ .name = if (origin.qualify) origin.label else source.label, .rows = converted.rows },
        origin.recordings,
        "",
        "",
        converted.jsonl,
        sink,
    ) catch {
        sink.forget(kept);
        fail("cannot write a recording under {s}", .{output.recordings_dir});
    };
    const out = allocator.alloc(Recording, 1) catch fail("out of memory", .{});
    out[0] = rec;
    return out;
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
    // One read transaction, so that everything read is one state of a
    // database that its program may still be writing.
    database.exec("BEGIN") catch |err| return refuse(allocator, source, true, "cannot read {s}: {s} ({s})", .{ path, database.message(), @errorName(err) });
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

    const stmt = database.prepareExtraction(sql, allowance(deadline, limits)) catch |err| return switch (err) {
        error.InvalidQuery => refuse(allocator, source, false, "the query must be one read-only statement that returns rows and has no ? parameter{s}{s}", .{ if (sqlError(database)) |_| ": " else "", sqlError(database) orelse "" }),
        error.QueryTimeout => refuse(allocator, source, false, "the query did not finish within {d} s; --query-timeout=SECONDS raises the deadline", .{options.query_timeout_ms / 1000}),
        else => refuse(allocator, source, false, "the query failed: {s} ({s})", .{ database.message(), @errorName(err) }),
    };
    // Finalized before the order is checked: a connection has one deadline.
    var finalized = false;
    defer if (!finalized) stmt.finalize();
    const columns = stmt.columns();
    for (0..columns) |index| {
        if (std.mem.eql(u8, stmt.columnName(index), split_column)) source.split_by_trace_column = true;
    }

    output.ensure(sink);
    const kept = sink.paths.items.len;
    var origin = from;
    origin.header = .{ .integrity = integrity, .meta = meta };
    const recordings = extract(allocator, stmt, origin, limits, sink, &problem) catch |err| {
        // Nothing half-written is left to be mistaken for a recording.
        sink.forget(kept);
        // A disk that cannot be written fails every database after this one.
        if (err == error.CannotWriteRecording) fail("cannot write a recording under {s}", .{output.recordings_dir});
        return refuse(allocator, source, false, "{s}", .{explain(allocator, err, &problem, database, options, limits)});
    };
    stmt.finalize();
    finalized = true;

    // A recording of one row has one order.
    const ordered_rows = for (recordings) |recording| {
        if (recording.rows > 1) break true;
    } else false;
    if (!ordered_rows) return recordings;
    const order = query_order.check(allocator, database, sql, columns, allowance(monotonicMs() + options.query_timeout_ms, limits)) catch |err| {
        sink.forget(kept);
        if (err == error.QueryTimeout) return refuse(allocator, source, false, "reading the query again, to check that it fixes the order of its rows, did not finish within {d} s; --query-timeout=SECONDS raises the deadline", .{options.query_timeout_ms / 1000});
        return refuse(allocator, source, false, "cannot check that the query fixes the order of its rows: {s} ({s})", .{ database.message(), @errorName(err) });
    };
    const advice: []const u8 = if (source.split_by_trace_column) "ORDER BY " ++ split_column ++ ", seq" else "ORDER BY seq";
    switch (order) {
        .fixed => return recordings,
        .unordered => {
            sink.forget(kept);
            return refuse(allocator, source, false, "the query has no ORDER BY of its own, so SQLite may return its rows in any order, and a verdict depends on their order. End the query with an ORDER BY on the column that numbers the records, such as {s}. An ORDER BY inside a subquery, a WITH or an OVER does not count", .{advice});
        },
        .tied => |row| {
            sink.forget(kept);
            return refuse(allocator, source, false, "the query does not fix the order of its rows: two more reads of it differ from row {d} on. Rows that are equal in every ORDER BY column may come in any order, and a verdict depends on their order. Add a column that tells every row apart to the end of the ORDER BY, such as {s}, and select no value that changes from one read to the next", .{ row, advice });
        },
    }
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
    /// What an accepted recording's target said of how it accepted it.
    acceptance: ?quality.TraceFacts = null,
    log: struct { path: []const u8 = "run.log", offset: u64, length: u64 },
};

const ReportDatabase = struct {
    path: []const u8,
    label: []const u8,
    /// Zero when it was not read; `error` then says why.
    recordings: usize,
    @"error": ?[]const u8,
    split_by_trace_column: bool,
    /// The rows the query read from it, over all its recordings.
    /// `integrity.records` is how many records it holds.
    rows: u64,
    integrity: ?Integrity,
    meta: std.json.ArrayHashMap([]const u8),
};

const Report = struct {
    format: []const u8 = report_format,
    target: []const u8,
    command: []const u8 = "validate",
    source_kind: []const u8 = "sqlite",
    driver: ?[]const u8 = null,
    source_sha256: ?[]const u8 = null,
    itf_loop: ?u64 = null,
    outcome: []const u8,
    exit_code: u8,
    /// The first source given. `databases` has every one.
    database: []const u8,
    databases: []const ReportDatabase,
    databases_unread: usize,
    query_file: ?[]const u8,
    query_sha256: ?[]const u8,
    /// Null when each database's own `trace_integrity` was read, or in ITF mode.
    integrity_query_sha256: ?[]const u8,
    split_by_trace_column: bool,
    accepted: usize,
    rejected: usize,
    incomplete: usize,
    unreadable: usize,
    errors: usize,
    /// Recordings whose search for hidden steps reached a limit.
    inconclusive: usize = 0,
    vacuous_recordings: usize = 0,
    /// Accepted recordings that need steps they do not hold.
    needed_hidden_steps: usize = 0,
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

/// The exit code and outcome of a run. No recording reaching any declared
/// goal is not a finding, nor is a recording that could not be decided:
/// nothing says that the program is wrong.
fn conclude(failed: bool, refused: bool, undecided: bool, goals: GoalSummary) struct { code: u8, outcome: []const u8 } {
    if (failed) return .{ .code = 2, .outcome = "infrastructure_error" };
    if (refused) return .{ .code = 1, .outcome = "finding" };
    if (undecided or goals.exercisedNothing()) return .{ .code = 1, .outcome = "inconclusive" };
    return .{ .code = 0, .outcome = "passed" };
}

/// The stdout verdicts of recordings, held back while no recording has
/// reached a goal: until one does, an accepted recording may yet belong to a
/// run that exercised nothing, which must not say `passed`.
const Spoken = struct {
    allocator: Allocator,
    held: std.ArrayList(struct { name: []const u8, verdict: verdicts.Verdict, why: []const u8 }) = .empty,
    /// Whether an accepted recording can be called passed at once.
    settled: bool,

    fn say(self: *Spoken, name: []const u8, verdict: verdicts.Verdict, why: []const u8) void {
        self.held.append(self.allocator, .{ .name = name, .verdict = verdict, .why = why }) catch fail("out of memory", .{});
        if (self.settled) self.flush();
    }

    fn settle(self: *Spoken) void {
        self.settled = true;
        self.flush();
    }

    fn flush(self: *Spoken) void {
        for (self.held.items) |one| if (one.verdict == .passed and !self.settled)
            sayVerdict(self.allocator, one.name, .inconclusive, no_goal_reached)
        else
            sayVerdict(self.allocator, one.name, one.verdict, one.why);
        self.held.clearRetainingCapacity();
    }
};

const no_goal_reached = "The rules held, but no recording reached any of the target's goals, so they were hardly tested";

/// Run the command and exit: 0 when every recording of every database was
/// accepted, 1 when one was rejected, incomplete or unreadable or when no
/// recording reached any of the target's goals, 2 when the command could not
/// do all of its work, which includes a database it could not read.
pub fn run(argc: usize, argv: [*][*:0]u8, target_name: []const u8) noreturn {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    const allocator = arena.allocator();
    const options = parseOptions(allocator, argc, argv);
    const is_itf = options.resolved_format == .itf;
    const sql: ?[:0]const u8 = if (is_itf) null else readSql(allocator, "query", options.query, options.query_file);
    const integrity_sql: ?[:0]const u8 = if (!is_itf and (options.integrity != null or options.integrity_file != null)) readSql(allocator, "integrity query", options.integrity, options.integrity_file) else null;
    const executable = std.process.executablePathAlloc(io(), allocator) catch |err| fail("cannot find this executable: {s}", .{@errorName(err)});

    if (!is_itf) report_db.limitHeap(sqlite_heap_bytes);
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
        const read = (if (is_itf)
            readItfSource(allocator, source, limits, origin, &output, &sink)
        else
            readSource(allocator, source, sql.?, integrity_sql, options, limits, origin, &output, &sink)) catch {
            unread += 1;
            // An agent's report names it among the findings.
            if (!agent.enabled) {
                writeProblem(source.problem.?);
                sayVerdict(allocator, label, .@"error", unreadReason(source.*));
            }
            continue;
        };
        source.first = recordings.items.len;
        source.count = read.len;
        for (read) |recording| {
            recordings.append(allocator, recording) catch fail("out of memory", .{});
            owners.append(allocator, index) catch fail("out of memory", .{});
            bytes += recording.bytes;
            source.rows += recording.rows;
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
    var undecided: usize = 0;
    var vacuous_recordings: usize = 0;
    var needed_hidden_steps: usize = 0;
    var spoken = Spoken{ .allocator = allocator, .settled = inventory.len == 0 };
    for (recordings.items, checked, 0..) |recording, *slot, index| {
        const path = sink.paths.items[index];
        const worker_run = quality.runSavedInput(allocator, executable, path, result_path, log_path, options.timeout_ms, options.detect_leaks) catch |err|
            fail("cannot run the target on {s}: {s}", .{ path, @errorName(err) });
        slot.* = .{ .recording = recording, .path = path, .source = owners.items[index], .integrity = sources[owners.items[index]].integrity.?, .run = worker_run };
        const verdict = slot.verdict();
        if (slot.accepted()) {
            accepted += 1;
            if (slot.hiddenSteps() != 0) needed_hidden_steps += 1;
            if (inventory.len != 0 and slot.goalsReached().len == 0) vacuous_recordings += 1;
        }
        if (std.mem.eql(u8, verdict, "error")) errors += 1;
        if (std.mem.eql(u8, verdict, "incomplete")) incomplete += 1;
        if (std.mem.eql(u8, verdict, "unreadable")) unreadable += 1;
        if (std.mem.eql(u8, verdict, "inconclusive")) undecided += 1;
        tally.add(recording.name, if (slot.accepted()) slot.goalsReached() else null);
        if (!agent.enabled) {
            if (slot.goalsReached().len != 0) spoken.settle();
            printVerdict(allocator, slot.*, target_name, inventory, log_path, options, &spoken);
        }
    }
    spoken.flush();
    const total = recordings.items.len;
    const rejected = total - accepted - errors - undecided - incomplete - unreadable;
    const refused = rejected + incomplete + unreadable;
    const goals = tally.summary(allocator) catch fail("out of memory", .{});
    const conclusion = conclude(errors != 0 or unread != 0, refused != 0, undecided != 0, goals);
    const exit_code = conclusion.code;
    const outcome = conclusion.outcome;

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
        .acceptance = if (one.accepted()) one.run.trace else null,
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
            .rows = source.rows,
            .@"error" = source.problem,
            .split_by_trace_column = source.split_by_trace_column,
            .integrity = source.integrity,
            .meta = meta,
        };
        if (source.problem == null and !source.split_by_trace_column) split_by_trace_column = false;
    }
    var query_digest: [Sha256.digest_length]u8 = undefined;
    if (sql) |text| Sha256.hash(text, &query_digest, .{});
    var integrity_digest: [Sha256.digest_length]u8 = undefined;
    if (integrity_sql) |text| Sha256.hash(text, &integrity_digest, .{});
    const report = Report{
        .target = target_name,
        .source_kind = if (is_itf) "itf" else "sqlite",
        .driver = if (is_itf) "quint" else null,
        .source_sha256 = if (is_itf) sources[0].source_sha256 else null,
        .itf_loop = if (is_itf) sources[0].itf_loop else null,
        .outcome = outcome,
        .exit_code = exit_code,
        .database = sources[0].path,
        .databases = report_databases,
        .databases_unread = unread,
        .query_file = options.query_file,
        .query_sha256 = if (sql != null) hex(allocator, query_digest) else null,
        .integrity_query_sha256 = if (integrity_sql != null) hex(allocator, integrity_digest) else null,
        .split_by_trace_column = if (is_itf) false else split_by_trace_column,
        .accepted = accepted,
        .rejected = rejected,
        .incomplete = incomplete,
        .unreadable = unreadable,
        .errors = errors,
        .inconclusive = undecided,
        .vacuous_recordings = vacuous_recordings,
        .needed_hidden_steps = needed_hidden_steps,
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
        writeFd(2, summary.items);
    }
    std.c._exit(exit_code);
}

/// Why a source gave no recording, without the path that its verdict's name
/// already stands for.
fn unreadReason(source: Source) []const u8 {
    const problem = source.problem.?;
    if (std.mem.startsWith(u8, problem, source.path) and std.mem.startsWith(u8, problem[source.path.len..], ": ")) return problem[source.path.len + 2 ..];
    return problem;
}

fn writeProblem(problem: []const u8) void {
    writeFd(2, "roc-star: validate: ");
    writeFd(2, problem);
    writeFd(2, "\n");
}

/// The last lines of the console: the databases that were not read, one line
/// that counts every verdict, and where the report is.
fn appendRunSummary(out: *std.ArrayList(u8), allocator: Allocator, report: Report, sources: []const Source, report_path: []const u8) void {
    const is_itf = std.mem.eql(u8, report.source_kind, "itf");
    if (report.databases_unread != 0) {
        out.print(allocator, "Not read ({d}):\n", .{report.databases_unread}) catch {};
        for (sources) |source| if (source.problem) |problem| out.print(allocator, "  {s}\n", .{problem}) catch {};
    }
    const total = report.recordings.len;
    out.print(allocator, "validate: {d} {s} from ", .{ total, plural(total, "recording", "recordings") }) catch {};
    if (sources.len == 1) {
        out.appendSlice(allocator, sources[0].path) catch {};
    } else if (report.databases_unread != 0) {
        out.print(allocator, "{d} of {d} {s}", .{ sources.len - report.databases_unread, sources.len, if (is_itf) "trace files" else "databases" }) catch {};
    } else out.print(allocator, "{d} {s}", .{ sources.len, if (is_itf) "trace files" else "databases" }) catch {};
    out.print(allocator, ": {d} accepted, {d} rejected, {d} incomplete, {d} unreadable", .{ report.accepted, report.rejected, report.incomplete, report.unreadable }) catch {};
    if (report.inconclusive != 0) out.print(allocator, ", {d} inconclusive", .{report.inconclusive}) catch {};
    if (report.errors != 0) out.print(allocator, ", {d} not checked", .{report.errors}) catch {};
    if (report.databases_unread != 0) out.print(allocator, "; {d} {s} not read", .{ report.databases_unread, if (is_itf) plural(report.databases_unread, "trace file", "trace files") else plural(report.databases_unread, "database", "databases") }) catch {};
    if (report.goals.declared != 0) out.print(allocator, "; reached {d} of {d} goals{s}", .{ report.goals.reached, report.goals.declared, if (report.goals.accepted == 0) " (only an accepted recording reaches one)" else "" }) catch {};
    if (!is_itf) {
        const start = out.items.len;
        out.appendSlice(allocator, "; ") catch {};
        const empty = out.items.len;
        appendRowsRead(out, allocator, sources);
        if (out.items.len == empty) out.shrinkRetainingCapacity(start);
    }
    if (report.needed_hidden_steps != 0) out.print(allocator, "; {d} accepted only with hidden steps", .{report.needed_hidden_steps}) catch {};
    if (inconclusiveGoals(report)) out.print(allocator, "\nInconclusive: {s}. Check that the query selects the records the goals need, or record a run that reaches one", .{no_goal_reached}) catch {};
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
/// These lines go to stderr, and the recording's verdict to stdout.
fn printVerdict(allocator: Allocator, checked: Checked, target_name: []const u8, inventory: []const []const u8, log_path: []const u8, options: Options, spoken: *Spoken) void {
    var out: std.ArrayList(u8) = .empty;
    const why = reasons(allocator, checked, options.timeout_ms, log_path);
    appendVerdict(&out, allocator, checked, inventory, options.detailed, options.resolved_format == .itf, why, replayCommand(allocator, target_name, checked.path, false));
    writeFd(2, out.items);
    spoken.say(displayName(allocator, checked.recording.name), stdoutVerdict(checked.verdict()), stdoutReason(allocator, checked, why));
}

fn sayVerdict(allocator: Allocator, name: []const u8, verdict: verdicts.Verdict, why: []const u8) void {
    verdicts.say(verdicts.format(allocator, name, verdict, why, null) catch return);
}

/// A recording that is not whole decides nothing about the program.
fn stdoutVerdict(verdict: []const u8) verdicts.Verdict {
    if (std.mem.eql(u8, verdict, "accepted")) return .passed;
    if (std.mem.eql(u8, verdict, "rejected")) return .failed;
    if (std.mem.eql(u8, verdict, "incomplete") or std.mem.eql(u8, verdict, "inconclusive")) return .inconclusive;
    return .@"error";
}

fn stdoutReason(allocator: Allocator, checked: Checked, why: []const []const u8) []const u8 {
    if (checked.accepted()) return "";
    // The target's own words, or the database's account of its recording.
    if (checked.told()) |line| return line;
    if (!checked.integrity.complete()) {
        var buffer: [160]u8 = undefined;
        const fault = checked.integrity.fault(&buffer);
        if (fault.len > 0) return allocator.dupe(u8, fault) catch "the recording is not whole";
    }
    return verdicts.reason(allocator, checked.kind(), why) catch "out of memory";
}

test "a recording that is not whole never reads as passed" {
    try std.testing.expectEqual(verdicts.Verdict.passed, stdoutVerdict("accepted"));
    try std.testing.expectEqual(verdicts.Verdict.failed, stdoutVerdict("rejected"));
    try std.testing.expectEqual(verdicts.Verdict.inconclusive, stdoutVerdict("incomplete"));
    try std.testing.expectEqual(verdicts.Verdict.inconclusive, stdoutVerdict("inconclusive"));
    try std.testing.expectEqual(verdicts.Verdict.@"error", stdoutVerdict("unreadable"));
    try std.testing.expectEqual(verdicts.Verdict.@"error", stdoutVerdict("error"));
}

fn appendVerdict(out: *std.ArrayList(u8), allocator: Allocator, checked: Checked, inventory: []const []const u8, detailed: bool, is_itf: bool, why: []const []const u8, replay: []const u8) void {
    out.print(allocator, "{s}\t{s}\t{d} rows\t{d} bytes\t{s}\t", .{ checked.verdict(), displayName(allocator, checked.recording.name), checked.recording.rows, checked.recording.bytes, checked.path }) catch {};
    if (checked.accepted()) {
        if (inventory.len != 0) {
            out.print(allocator, "reached {d} of {d} goals\n", .{ checked.goalsReached().len, inventory.len }) catch {};
            appendRecordingGoals(out, allocator, inventory, checked.goalsReached(), detailed);
        } else out.appendSlice(allocator, "no goals declared\n") catch {};
        appendAcceptance(out, allocator, checked, "  ");
        return;
    }
    out.print(allocator, "{s}\n", .{checked.note()}) catch {};
    for (why) |message| out.print(allocator, "  {s}\n", .{message}) catch {};
    // A target that ignores the header passes the saved file too.
    if (!checked.unguarded()) out.print(allocator, "  {s}: {s}\n", .{ if (is_itf) "reproduce standalone" else "repeat without the database", replay }) catch {};
}

const snapshot_note = "Its start state was read from row 1, so the rules hold from there on. Whether the machine can reach that state from `init` was not checked";

/// What qualifies an accepted recording, one line each.
fn appendAcceptance(out: *std.ArrayList(u8), allocator: Allocator, checked: Checked, indent: []const u8) void {
    const facts = checked.run.trace orelse return;
    if (facts.from_snapshot) out.print(allocator, "{s}{s}\n", .{ indent, snapshot_note }) catch {};
    const steps = facts.hidden_steps orelse return;
    if (steps == 0) {
        out.print(allocator, "{s}It needed no hidden step\n", .{indent}) catch {};
    } else out.print(allocator, "{s}It is allowed only with {d} hidden {s}, the fewest that explain it, for its {d} rows. Without {s}: {s}\n", .{ indent, steps, plural(@intCast(steps), "step", "steps"), checked.recording.rows, if (steps == 1) "it" else "them", facts.without_hidden }) catch {};
}

/// Whether a run that found nothing wrong also reached no goal.
fn inconclusiveGoals(report: Report) bool {
    return std.mem.eql(u8, report.outcome, "inconclusive") and report.goals.exercisedNothing();
}

/// How much of what the databases hold the query read, as a clause. Empty
/// when a database does not say how many records it holds. The two are
/// counted apart: a query may join tables or leave records out.
fn appendRowsRead(out: *std.ArrayList(u8), allocator: Allocator, sources: []const Source) void {
    var rows: u64 = 0;
    var records: u64 = 0;
    for (sources) |source| {
        if (source.problem != null) continue;
        rows += source.rows;
        records +|= (source.integrity orelse return).records orelse return;
    }
    out.print(allocator, "the query read {d} {s} of {d} {s}", .{ rows, plural(@intCast(rows), "row", "rows"), records, plural(@intCast(records), "record", "records") }) catch {};
}

fn printAgent(allocator: Allocator, report: Report, checked: []const Checked, sources: []const Source, target_name: []const u8, argc: usize, argv: [*][*:0]u8, log_path: []const u8, report_path: []const u8, options: Options) void {
    const is_itf = std.mem.eql(u8, report.source_kind, "itf");
    const src_one: []const u8 = if (is_itf) "trace file" else "database";
    const src_many: []const u8 = if (is_itf) "trace files" else "databases";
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
        doc.p("{d} of {d} {s} not accepted ({d} rejected, {d} incomplete, {d} unreadable, {d} inconclusive), first '{s}' ({s})", .{ refused, total, plural(total, "recording", "recordings"), report.rejected, report.incomplete, report.unreadable, report.inconclusive, displayName(allocator, first.recording.name), first.note() });
    }
    if (report.databases_unread != 0) doc.p("; {d} of {d} {s} not read", .{ report.databases_unread, sources.len, src_many });
    if (report.goals.declared != 0) doc.p("; {d} of {d} goals reached", .{ report.goals.reached, report.goals.declared });
    doc.raw("\n");

    doc.section("Findings");
    const shown_limit = 10;
    var shown: usize = 0;
    // A source that was not read comes first: nothing is known about it.
    var unread_shown: usize = 0;
    for (sources) |source| {
        const problem = source.problem orelse continue;
        unread_shown += 1;
        if (unread_shown > shown_limit) continue;
        shown += 1;
        doc.p("{d}. {s} `{s}` was not read, so none of its recordings was checked\n", .{ shown, src_one, source.path });
        doc.p("- message: {s}\n", .{problem});
    }
    if (unread_shown > shown_limit) doc.p("- and {d} more {s} not read, listed in `{s}`\n", .{ unread_shown - shown_limit, src_many, report_path });
    var refused_shown: usize = 0;
    for (checked) |one| {
        if (one.accepted()) continue;
        refused_shown += 1;
        if (refused_shown > shown_limit) continue;
        shown += 1;
        doc.p("{d}. recording '{s}' {s} ({s})\n", .{ shown, displayName(allocator, one.recording.name), one.verdict(), one.note() });
        for (reasons(allocator, one, options.timeout_ms, log_path)) |message| doc.p("- message: {s}\n", .{message});
        doc.p("- saved recording: `{s}` ({d} rows, {d} bytes)\n", .{ one.path, one.recording.rows, one.recording.bytes });
        if (!one.unguarded()) doc.command(if (is_itf) "reproduce standalone" else "reproduce without the database", replayCommand(allocator, target_name, one.path, true));
    }
    if (refused_shown > shown_limit) doc.p("- and {d} more recordings not accepted, listed in `{s}`\n", .{ refused_shown - shown_limit, report_path });
    if (inconclusiveGoals(report)) {
        doc.p("- {s}. Check that the query selects the records the goals need, or record a run that reaches one.\n", .{no_goal_reached});
    } else if (shown == 0) doc.raw("- none\n");

    doc.section("Limits");
    if (is_itf) {
        doc.raw("- A verdict covers the states read from the Quint ADR-015 trace file (driver quint).\n");
        if (report.itf_loop) |loop_idx| doc.p("- itf_loop: {d}\n", .{loop_idx});
    } else {
        doc.raw("- A verdict covers the rows the query returned. The header of each saved recording is what its database says of itself (`records`, `lost`, `ended`), and a recording that lost records or did not end is `incomplete`; a database whose own account is wrong is not caught.\n");
        var read: std.ArrayList(u8) = .empty;
        appendRowsRead(&read, allocator, sources);
        if (read.items.len != 0) doc.p("- {s}. No verdict covers a record the query left out.\n", .{read.items});
    }
    var qualified: usize = 0;
    for (checked) |one| {
        if (!one.accepted()) continue;
        var lines: std.ArrayList(u8) = .empty;
        appendAcceptance(&lines, allocator, one, "");
        if (lines.items.len == 0) continue;
        qualified += 1;
        if (qualified > shown_limit) continue;
        var each = std.mem.tokenizeScalar(u8, lines.items, '\n');
        while (each.next()) |line| doc.p("- '{s}' was accepted. {s}.\n", .{ displayName(allocator, one.recording.name), line });
    }
    if (qualified > shown_limit) doc.p("- and {d} more accepted recordings with such a note; `acceptance` in `{s}` has each.\n", .{ qualified - shown_limit, report_path });
    // Goals left unreached are what the recordings did not exercise of the
    // machine, which is a limit of these verdicts and not a finding.
    const goals = report.goals;
    if (goals.declared != 0) {
        doc.p("- goals: {d} of {d} reached by the {d} accepted of {d} {s}; a recording that was not accepted reaches none.\n", .{ goals.reached, goals.declared, goals.accepted, goals.recordings, plural(goals.recordings, "recording", "recordings") });
        doc.p("- vacuous_recordings: {d}\n", .{report.vacuous_recordings});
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
            doc.p("- '{s}' was accepted and reached {d} of {d} goals{s}{s}; it did not exercise the others.\n", .{ displayName(allocator, one.recording.name), one.goalsReached().len, goals.declared, if (names.items.len != 0) ": " else "", names.items });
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

test "a REAL is written as Python's repr writes it" {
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

fn expectEncoded(expected: []const u8, value: report_db.Value) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try appendValue(&out, testing.allocator, value);
    try testing.expectEqualStrings(expected, out.items);
}

test "each SQLite type has one JSON spelling" {
    try expectEncoded("null", .null_value);
    // An INTEGER keeps every digit, past what a double holds and to both ends.
    try expectEncoded("0", .{ .integer = 0 });
    try expectEncoded("-1", .{ .integer = -1 });
    try expectEncoded("9007199254740993", .{ .integer = 9007199254740993 });
    try expectEncoded("9223372036854775807", .{ .integer = std.math.maxInt(i64) });
    try expectEncoded("-9223372036854775808", .{ .integer = std.math.minInt(i64) });
    // A REAL is a number with a fraction or an exponent, even when it is whole.
    try expectEncoded("2.5", .{ .real = 2.5 });
    try expectEncoded("2.0", .{ .real = 2.0 });
    try expectEncoded("-0.0", .{ .real = -0.0 });
    try expectEncoded("1e+300", .{ .real = 1e300 });
    try expectEncoded("\"\"", .{ .text = "" });
    try expectEncoded("\"job.requested\"", .{ .text = "job.requested" });
    try expectEncoded("\"a\\\"b\\\\c\\nd\\re\\tf\\bg\\fh\"", .{ .text = "a\"b\\c\nd\re\tf\x08g\x0ch" });
    try expectEncoded("\"\\u0000\\u0001\\u001f \x7f\"", .{ .text = "\x00\x01\x1f \x7f" });
    // Text outside ASCII is written as it is, the separators U+2028 and U+2029 included.
    try expectEncoded("\"caf\xc3\xa9 \xe2\x80\xa8 \xf0\x9f\x9a\x80\"", .{ .text = "caf\xc3\xa9 \xe2\x80\xa8 \xf0\x9f\x9a\x80" });
    // A BLOB is an array of its bytes, even when it would read as text.
    try expectEncoded("[]", .{ .blob = "" });
    try expectEncoded("[0,255,16,171]", .{ .blob = "\x00\xff\x10\xab" });
    try expectEncoded("[116,101,120,116]", .{ .blob = "text" });
    // Text that is not UTF-8 is the bytes the database holds.
    try expectEncoded("[98,97,100,32,255]", .{ .text = "bad \xff" });
    try expectEncoded("[99,117,116,32,226,128]", .{ .text = "cut \xe2\x80" });
    try expectEncoded("[237,160,128]", .{ .text = "\xed\xa0\x80" });

    // JSON has no infinity and no NaN.
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    for ([_]f64{ std.math.inf(f64), -std.math.inf(f64), std.math.nan(f64) }) |value| {
        try testing.expectError(error.NonFiniteReal, appendValue(&out, testing.allocator, .{ .real = value }));
        try testing.expectEqual(@as(usize, 0), out.items.len);
    }
}

test "a trace target's first line is its verdict, and a decode failure is told apart" {
    const recording = Recording{ .name = "run", .rows = 1, .bytes = 2, .sha256 = @splat(0) };
    const verdictOf = struct {
        fn of(one: Recording, outcome: []const u8, finding: ?[]const u8, messages: []const []const u8) []const u8 {
            return (Checked{ .recording = one, .path = "", .integrity = whole_recording, .run = .{ .timed_out = std.mem.eql(u8, outcome, "timeout"), .outcome = outcome, .finding_kind = finding, .messages = messages } }).verdict();
        }
    }.of;
    try testing.expectEqualStrings("accepted", verdictOf(recording, "passed", null, &.{}));
    try testing.expectEqualStrings("rejected", verdictOf(recording, "failed", "roc_crash", &.{"[roc crashed] recording rejected: Unfinished after 2 events; state: 2"}));
    try testing.expectEqualStrings("unreadable", verdictOf(recording, "failed", "roc_crash", &.{"[roc crashed] recording unreadable: line 3: Missing field: seq"}));
    // A target that reports some other way, and a worker that was stopped.
    try testing.expectEqualStrings("rejected", verdictOf(recording, "failed", "roc_crash", &.{"[roc crashed] Violated({ rule: \"x\" })"}));
    try testing.expectEqualStrings("error", verdictOf(recording, "timeout", "timeout", &.{}));
    try testing.expectEqualStrings("error", verdictOf(recording, "failed", "infrastructure_error", &.{"roc-star: FileNotFound"}));

    try testing.expectEqualStrings("recording rejected: Refused({ at: 2 })", verdictLine("[roc crashed] recording rejected: Refused({ at: 2 })").?);
    // Only the first line of a crash is the verdict; the words later in a
    // message, or without the crash marker, are not.
    try testing.expectEqual(null, verdictLine("[roc crashed] decode: recording unreadable: x"));
    try testing.expectEqual(null, verdictLine("recording rejected: said by something else"));
}

test "a recording that a limit left undecided is neither accepted nor rejected" {
    const undecided = Checked{
        .recording = .{ .name = "run", .rows = 1, .bytes = 2, .sha256 = @splat(0) },
        .path = "",
        .integrity = whole_recording,
        .run = .{ .outcome = "rejected", .trace = .{ .undecided = "recording inconclusive: why" } },
    };
    try testing.expectEqualStrings("inconclusive", undecided.verdict());
    try testing.expect(!undecided.accepted());
    try testing.expectEqualStrings("recording inconclusive: why", undecided.told().?);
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
    const expected =
        \\{"seq":1,"name":"job.requested","id":7,"outcome":"","ending":null}
        \\{"seq":2,"name":"job.completed","id":7,"outcome":"ok","ending":null}
        \\{"seq":3,"name":"job.requested","id":9007199254740993,"outcome":"","ending":null}
        \\{"seq":4,"name":"run.end","id":null,"outcome":"","ending":"\"exit\""}
        \\
    ;
    try testing.expectEqualStrings(expected, sink.bodies.items[0].items);
    try testing.expectEqual(@as(u64, expected.len), recordings[0].bytes);
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(expected, &digest, .{});
    try testing.expectEqualSlices(u8, &digest, &recordings[0].sha256);
}

test "rows that tie, or that only a subquery orders, have no fixed order" {
    var db = try TestDatabase.init(job_schema);
    defer db.deinit();
    const Case = struct { sql: [:0]const u8, order: query_order.Order };
    for ([_]Case{
        .{ .sql = "SELECT name FROM trace ORDER BY seq", .order = .fixed },
        .{ .sql = "SELECT name FROM trace ORDER BY seq DESC LIMIT 3 -- the last ones", .order = .fixed },
        .{ .sql = "SELECT run, name FROM trace ORDER BY run, seq;", .order = .fixed },
        // Rows 1 and 4 tie, and nothing tells them apart.
        .{ .sql = "SELECT name FROM trace ORDER BY name", .order = .fixed },
        .{ .sql = "SELECT run, seq FROM trace ORDER BY run", .order = .{ .tied = 1 } },
        .{ .sql = "SELECT seq, name FROM trace ORDER BY name", .order = .{ .tied = 2 } },
        // Which rows the LIMIT keeps is not fixed either.
        .{ .sql = "SELECT seq FROM trace ORDER BY run LIMIT 2", .order = .{ .tied = 1 } },
        .{ .sql = "SELECT seq FROM trace ORDER BY 1 + 0", .order = .{ .tied = 1 } },
        .{ .sql = "SELECT seq FROM trace WHERE run = 'a' UNION ALL SELECT seq FROM trace WHERE run = 'b' ORDER BY seq", .order = .fixed },
        .{ .sql = "SELECT row_number() OVER () AS n, seq FROM trace ORDER BY 1", .order = .{ .tied = 1 } },
        .{ .sql = "SELECT seq FROM trace", .order = .unordered },
        .{ .sql = "SELECT seq FROM (SELECT seq FROM trace ORDER BY seq)", .order = .unordered },
    }) |case| {
        const columns: usize = blk: {
            const stmt = try db.database.prepareExtraction(case.sql, .{ .deadline_ms = 10_000, .max_value_bytes = 1024 });
            defer stmt.finalize();
            break :blk stmt.columns();
        };
        errdefer std.debug.print("{s}\n", .{case.sql});
        try testing.expectEqual(case.order, try query_order.check(db.arena.allocator(), db.database, case.sql, columns, .{ .deadline_ms = 10_000, .max_value_bytes = 1024 }));
    }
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
        \\{"seq":1,"name":"job.requested"}
        \\{"seq":2,"name":"job.completed"}
        \\{"seq":3,"name":"note"}
        \\
    , sink.bodies.items[0].items);
    try testing.expectEqualStrings(
        \\{"seq":4,"name":"job.requested"}
        \\{"seq":5,"name":"run.end"}
        \\
    , sink.bodies.items[1].items);
    try testing.expectEqual(sink.open_count, sink.close_count);

    // Values of different types are different recordings, named as a row shows them.
    var typed = MemorySink{ .allocator = db.arena.allocator() };
    const by_type = try db.extractAll("WITH t(trace, v) AS (VALUES (1,'x'),(1,'y'),('1','z'),(NULL,'n'),(x'0aff','b'),(2.5,'r')) SELECT trace, v FROM t", .{}, &typed, &problem);
    try testing.expectEqual(@as(usize, 5), by_type.len);
    for ([_][]const u8{ "1", "1", "null", "0aff", "2.5" }, by_type) |name, recording| try testing.expectEqualStrings(name, recording.name);
    try testing.expectEqualStrings("{\"v\":\"x\"}\n{\"v\":\"y\"}\n", typed.bodies.items[0].items);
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

test "bytes are an array in a row, and an infinite REAL stops extraction and names its place" {
    var db = try TestDatabase.init(
        \\CREATE TABLE t(seq INTEGER PRIMARY KEY, note TEXT, cost REAL);
        \\INSERT INTO t VALUES (1, 'fine', 1.5), (2, CAST(x'66ff' AS TEXT), 2.5), (3, 'far', 9e999), (4, NULL, -9e999);
    );
    defer db.deinit();
    const allocator = db.arena.allocator();
    var problem: Problem = .{};

    // A BLOB, and TEXT that is not UTF-8, are the bytes the database holds.
    var sink = MemorySink{ .allocator = allocator };
    const recordings = try db.extractAll("SELECT seq, note, CAST(note AS BLOB) AS raw FROM t ORDER BY seq", .{}, &sink, &problem);
    try testing.expectEqual(@as(u64, 4), recordings[0].rows);
    try testing.expectEqualStrings(
        \\{"seq":1,"note":"fine","raw":[102,105,110,101]}
        \\{"seq":2,"note":[102,255],"raw":[102,255]}
        \\{"seq":3,"note":"far","raw":[102,97,114]}
        \\{"seq":4,"note":null,"raw":null}
        \\
    , sink.bodies.items[0].items);

    var real = MemorySink{ .allocator = allocator };
    try testing.expectError(error.NonFiniteReal, db.extractAll("SELECT seq, cost FROM t ORDER BY seq", .{}, &real, &problem));
    try testing.expectEqualStrings("row 3, column cost: the REAL value is an infinity, which JSON cannot hold; select a value that is finite or NULL", problem.message());

    // A recording cannot be named by text that is not UTF-8. An infinity can
    // name one: the `trace` column is not written.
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
    // Each row is `{"seq":N}` and a newline: ten bytes.
    const rows = "WITH RECURSIVE n(seq) AS (VALUES(1) UNION ALL SELECT seq+1 FROM n WHERE seq<9) SELECT seq FROM n";

    var fits = MemorySink{ .allocator = allocator };
    const whole = try db.extractAll(rows, .{ .max_recording_bytes = 90, .max_total_bytes = 90 }, &fits, &problem);
    try testing.expectEqual(@as(u64, 90), whole[0].bytes);

    var long = MemorySink{ .allocator = allocator };
    try testing.expectError(error.RecordingTooLarge, db.extractAll(rows, .{ .max_recording_bytes = 89 }, &long, &problem));
    try testing.expect(std.mem.startsWith(u8, problem.message(), "row 9: recording capture passes 89 bytes"));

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

test "the first line of a recording is its database's account of it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var out: std.ArrayList(u8) = .empty;

    try appendHeader(&out, allocator, .{ .records = 676, .lost = 0, .ended = 1 }, 55, &.{ .{ .key = "detail", .value = "debug" }, .{ .key = "payloads", .value = "full" } });
    try testing.expectEqualStrings("{\"recording\":{\"version\":1,\"records\":676,\"lost\":0,\"ended\":1,\"rows\":55,\"meta\":{\"detail\":\"debug\",\"payloads\":\"full\"}}}\n", out.items);

    // An `--integrity` query that gave no `records`, and a database without
    // `trace_meta`.
    out.clearRetainingCapacity();
    try appendHeader(&out, allocator, .{ .records = null, .lost = 3, .ended = 0 }, 1, &.{});
    try testing.expectEqualStrings("{\"recording\":{\"version\":1,\"records\":null,\"lost\":3,\"ended\":0,\"rows\":1,\"meta\":{}}}\n", out.items);
    // Counts to the end of 64 bits, and text that JSON escapes: the header stays one line.
    out.clearRetainingCapacity();
    try appendHeader(&out, allocator, .{ .records = std.math.maxInt(u64), .lost = 70000, .ended = 1 }, std.math.maxInt(u64), &.{.{ .key = "a\"b", .value = "caf\xc3\xa9\n" }});
    try testing.expectEqualStrings("{\"recording\":{\"version\":1,\"records\":18446744073709551615,\"lost\":70000,\"ended\":1,\"rows\":18446744073709551615,\"meta\":{\"a\\\"b\":\"caf\xc3\xa9\\n\"}}}\n", out.items);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.items, "\n"));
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
    const about = Header{ .integrity = .{ .records = 5, .lost = 0, .ended = 1 }, .meta = &.{.{ .key = "detail", .value = "debug" }} };

    // Two recordings of one database: the same account, and each its own count.
    var sink = MemorySink{ .allocator = allocator };
    const recordings = try db.extractFrom("SELECT run AS trace, seq FROM trace ORDER BY run, seq", .{ .label = "capture", .header = about }, .{}, &sink, &problem);
    try testing.expectEqual(@as(usize, 2), recordings.len);
    const whole = [_][]const u8{
        "{\"recording\":{\"version\":1,\"records\":5,\"lost\":0,\"ended\":1,\"rows\":3,\"meta\":{\"detail\":\"debug\"}}}\n{\"seq\":1}\n{\"seq\":2}\n{\"seq\":3}\n",
        "{\"recording\":{\"version\":1,\"records\":5,\"lost\":0,\"ended\":1,\"rows\":2,\"meta\":{\"detail\":\"debug\"}}}\n{\"seq\":4}\n{\"seq\":5}\n",
    };
    for (whole, recordings, sink.bodies.items, [_]u64{ 3, 2 }) |expected, recording, body, count| {
        try testing.expectEqualStrings(expected, body.items);
        try testing.expectEqual(count, recording.rows);
        try testing.expectEqual(@as(u64, expected.len), recording.bytes);
        var digest: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(expected, &digest, .{});
        try testing.expectEqualSlices(u8, &digest, &recording.sha256);
    }
    try testing.expectEqual(@as(usize, 2), sink.close_count);

    // The count is as long as it needs to be, and the bytes say so.
    var twelve = MemorySink{ .allocator = allocator };
    const long_run = try db.extractFrom("WITH RECURSIVE n(seq) AS (VALUES(1) UNION ALL SELECT seq+1 FROM n WHERE seq<12) SELECT seq FROM n", .{ .label = "capture", .header = about }, .{}, &twelve, &problem);
    try testing.expect(std.mem.startsWith(u8, twelve.bodies.items[0].items, "{\"recording\":{\"version\":1,\"records\":5,\"lost\":0,\"ended\":1,\"rows\":12,\"meta\":{\"detail\":\"debug\"}}}\n{\"seq\":1}\n"));
    try testing.expectEqual(@as(u64, 12), long_run[0].rows);
    try testing.expectEqual(@as(u64, twelve.bodies.items[0].items.len), long_run[0].bytes);
    const header_len = whole[0].len - 30;

    // No row can be taken for the header.
    var reserved = MemorySink{ .allocator = allocator };
    try testing.expectError(error.ReservedColumn, db.extractAll("SELECT seq, name AS recording FROM trace ORDER BY seq", .{}, &reserved, &problem));
    try testing.expect(std.mem.startsWith(u8, problem.message(), "the query returns a column named recording"));
    try testing.expectEqual(@as(usize, 0), reserved.open_count);

    // The header is part of what a recording and a run may hold, and a
    // recording over a limit gives the sink nothing.
    var long = MemorySink{ .allocator = allocator };
    try testing.expectError(error.HeaderTooLarge, db.extractFrom("SELECT seq FROM trace", .{ .label = "capture", .header = about }, .{ .max_recording_bytes = header_len - 1 }, &long, &problem));
    var short = MemorySink{ .allocator = allocator };
    try testing.expectError(error.RecordingTooLarge, db.extractFrom("SELECT seq FROM trace", .{ .label = "capture", .header = about }, .{ .max_recording_bytes = header_len + 9 }, &short, &problem));
    try testing.expectEqualStrings(try std.fmt.allocPrint(allocator, "row 1: recording capture passes {d} bytes, the most one recording may hold", .{header_len + 9}), problem.message());
    try testing.expectEqual(@as(usize, 0), short.open_count);
    // Five rows fit exactly, and the tenth row's second digit is one byte too many.
    var fits = MemorySink{ .allocator = allocator };
    _ = try db.extractFrom("SELECT seq FROM trace", .{ .label = "capture", .header = about }, .{ .max_recording_bytes = header_len + 50, .max_total_bytes = header_len + 50 }, &fits, &problem);
    var digit = MemorySink{ .allocator = allocator };
    try testing.expectError(error.RecordingTooLarge, db.extractFrom("WITH RECURSIVE n(seq) AS (VALUES(1) UNION ALL SELECT seq+1 FROM n WHERE seq<10) SELECT seq % 10 AS seq FROM n", .{ .label = "capture", .header = about }, .{ .max_recording_bytes = header_len + 100 }, &digit, &problem));
    try testing.expect(std.mem.startsWith(u8, problem.message(), "row 10: recording capture passes"));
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

    // Each row is `{"seq":N}` and a newline: ten bytes, fifty for the database.
    var room = IndexSink{ .allocator = allocator };
    _ = try two.extractFrom(by_run, .{ .label = "two", .bytes = 950 }, .{ .max_total_bytes = 1000 }, &room, &problem);
    var crowded = IndexSink{ .allocator = allocator };
    try testing.expectError(error.TotalTooLarge, two.extractFrom(by_run, .{ .label = "two", .bytes = 951 }, .{ .max_total_bytes = 1000 }, &crowded, &problem));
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
    // A crash that is no verdict is named as the crash that it is.
    const crashed = Checked{ .recording = recording, .path = "r/0001-run.recording", .integrity = whole_recording, .run = .{ .outcome = "failed", .finding_kind = "roc_crash", .messages = &.{"[roc crashed] Integer addition overflowed"} } };
    try testing.expectEqualStrings("roc_crash", crashed.note());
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
        appendVerdict(&out, allocator, passed, inventory, false, false, why, "jobs replay r/0001-run.recording");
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
    appendVerdict(&out, allocator, refused, inventory, false, false, refused_why, "jobs replay r/0001-run.recording");
    try testing.expectEqualStrings(
        "rejected\trun\t9 rows\t575 bytes\tr/0001-run.recording\ttarget verdict\n" ++
            "  recording rejected: Unfinished after 7 events; state: 2\n" ++
            "  the recording's header says it is not whole: the run did not end\n" ++
            "  repeat without the database: jobs replay r/0001-run.recording\n",
        out.items,
    );
    out.clearRetainingCapacity();
    appendVerdict(&out, allocator, refused, inventory, false, true, refused_why, "jobs replay r/0001-run.recording");
    try testing.expect(std.mem.indexOf(u8, out.items, "repeat without the database") == null);
    try testing.expect(std.mem.indexOf(u8, out.items, "reproduce standalone: jobs replay r/0001-run.recording") != null);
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
    appendVerdict(&out, allocator, accepted, inventory, false, false, &.{}, "");
    try testing.expectEqualStrings("accepted\tcapture\t9 rows\t575 bytes\tr/0001-capture.recording\treached 2 of 4 goals\n  reached: a job fails; the run ends\n", out.items);
    out.clearRetainingCapacity();
    appendVerdict(&out, allocator, accepted, &.{}, true, false, &.{}, "");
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

test "a run whose recordings reached no goal is inconclusive, and never a finding" {
    const none = GoalSummary{ .declared = 2, .accepted = 1, .recordings = 1 };
    try testing.expectEqualStrings("inconclusive", conclude(false, false, false, none).outcome);
    try testing.expectEqual(@as(u8, 1), conclude(false, false, false, none).code);
    try testing.expectEqual(@as(u8, 0), conclude(false, false, false, .{ .declared = 2, .reached = 1, .accepted = 1, .recordings = 1 }).code);
    try testing.expectEqualStrings("inconclusive", conclude(false, false, true, .{ .accepted = 1, .recordings = 2 }).outcome);
    try testing.expectEqual(@as(u8, 1), conclude(false, false, true, .{ .accepted = 1, .recordings = 2 }).code);
    // Without goals there is nothing to reach.
    try testing.expectEqual(@as(u8, 0), conclude(false, false, false, .{ .accepted = 1, .recordings = 1 }).code);
    try testing.expectEqualStrings("finding", conclude(false, true, true, none).outcome);
    try testing.expectEqual(@as(u8, 2), conclude(true, true, true, none).code);
}

test "the last lines say how many records the query read" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const sources = [_]Source{
        .{ .path = "a.sqlite", .label = "a", .rows = 1, .integrity = .{ .records = 5, .lost = 0, .ended = 1 } },
        .{ .path = "b.sqlite", .label = "b", .problem = "damaged" },
        .{ .path = "c.sqlite", .label = "c", .rows = 2, .integrity = .{ .records = 7, .lost = 0, .ended = 1 } },
        .{ .path = "d.sqlite", .label = "d", .rows = 2, .integrity = .{ .records = null, .lost = 0, .ended = 1 } },
    };
    var out: std.ArrayList(u8) = .empty;
    appendRowsRead(&out, allocator, sources[0..1]);
    try testing.expectEqualStrings("the query read 1 row of 5 records", out.items);
    out.clearRetainingCapacity();
    appendRowsRead(&out, allocator, sources[0..3]);
    try testing.expectEqualStrings("the query read 3 rows of 12 records", out.items);
    out.clearRetainingCapacity();
    appendRowsRead(&out, allocator, &sources);
    try testing.expectEqualStrings("", out.items);
}

test "convertItfToRecording enforces ADR-015 strictly and emits canonical sorted JSONL" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const valid =
        \\{
        \\  "#meta": { "source": "quint-run", "spec": "counter.qnt" },
        \\  "vars": ["balance", "seen", "limits", "cursor"],
        \\  "loop": 1,
        \\  "states": [
        \\    { "#meta": { "index": 0 }, "balance": { "#bigint": "9007199254740993" }, "seen": { "#set": [{ "#bigint": "1" }] }, "limits": { "#map": [["max", { "#bigint": "9007199254740995" }]] }, "cursor": { "#tup": [{ "#bigint": "0" }, "ok"] } },
        \\    { "#meta": { "index": 1 }, "balance": { "#bigint": "9007199254740994" }, "seen": { "#set": [{ "#bigint": "1" }, { "#bigint": "2" }] }, "limits": { "#map": [["max", { "#bigint": "9007199254740995" }]] }, "cursor": { "#tup": [{ "#bigint": "1" }, "ok"] } }
        \\  ]
        \\}
    ;
    const converted = try convertItfToRecording(allocator, valid, .{});
    try testing.expectEqual(@as(u64, 2), converted.rows);
    try testing.expectEqual(@as(?u64, 1), converted.itf_loop);
    try testing.expectEqual(@as(usize, 64), converted.source_sha256.len);
    try testing.expect(std.mem.indexOf(u8, converted.jsonl, "\"driver\":\"quint\"") != null);
    try testing.expect(std.mem.indexOf(u8, converted.jsonl, "\"itf_format\":\"adr-015\"") != null);
    try testing.expect(std.mem.indexOf(u8, converted.jsonl, "\"itf_loop\":\"1\"") != null);
    try testing.expect(std.mem.indexOf(u8, converted.jsonl, "\"itf_meta_source\":\"quint-run\"") != null);
    try testing.expect(std.mem.indexOf(u8, converted.jsonl, "9007199254740993") != null);
    try testing.expect(std.mem.indexOf(u8, converted.jsonl, "\"in_loop\":0") != null);
    try testing.expect(std.mem.indexOf(u8, converted.jsonl, "\"in_loop\":1") != null);

    try testing.expectError(error.ItfBareIntegerRejected, convertItfToRecording(allocator, "{\"vars\":[\"x\"],\"states\":[{\"x\":1}]}", .{}));
    try testing.expectError(error.ItfFloatRejected, convertItfToRecording(allocator, "{\"vars\":[\"x\"],\"states\":[{\"x\":1.5}]}", .{}));
    try testing.expectError(error.ItfUnknownTag, convertItfToRecording(allocator, "{\"vars\":[\"x\"],\"states\":[{\"x\":{\"#bogus\":\"1\"}}]}", .{}));
    try testing.expectError(error.ItfInvalidLoop, convertItfToRecording(allocator, "{\"vars\":[\"x\"],\"loop\":5,\"states\":[{\"x\":{\"#bigint\":\"1\"}}]}", .{}));
    try testing.expectError(error.ItfReservedMetaKey, convertItfToRecording(allocator, "{\"#meta\":{\"driver\":\"x\"},\"vars\":[\"x\"],\"states\":[{\"x\":{\"#bigint\":\"1\"}}]}", .{}));
    try testing.expectError(error.ItfEmptyStates, convertItfToRecording(allocator, "{\"vars\":[\"x\"],\"states\":[]}", .{}));
    try testing.expectError(error.ItfUndeclaredVar, convertItfToRecording(allocator, "{\"vars\":[\"x\"],\"states\":[{\"x\":{\"#bigint\":\"1\"},\"y\":{\"#bigint\":\"2\"}}]}", .{}));
    try testing.expectError(error.ItfInvalidBigInt, convertItfToRecording(allocator, "{\"vars\":[\"x\"],\"states\":[{\"x\":{\"#bigint\":\"+1\"}}]}", .{}));
    try testing.expectError(error.ItfInvalidVars, convertItfToRecording(allocator, "{\"vars\":[\"#meta\"],\"states\":[{\"#meta\":{\"index\":0}}]}", .{}));

    // Escaped top-level `#meta` string must survive `parsed.deinit()`.
    const escaped = try convertItfToRecording(allocator, "{\"#meta\":{\"note\":\"a\\\\nb\"},\"vars\":[\"x\"],\"states\":[{\"x\":{\"#bigint\":\"1\"}}]}", .{});
    const note_value = for (escaped.meta) |entry| {
        if (std.mem.eql(u8, entry.key, "itf_meta_note")) break entry.value;
    } else null;
    try testing.expect(note_value != null);
    try testing.expectEqualStrings("a\\nb", note_value.?);
    const escaped_nl = try convertItfToRecording(allocator, "{\"#meta\":{\"note\":\"a\\nb\"},\"vars\":[\"x\"],\"states\":[{\"x\":{\"#bigint\":\"1\"}}]}", .{});
    const nl_value = for (escaped_nl.meta) |entry| {
        if (std.mem.eql(u8, entry.key, "itf_meta_note")) break entry.value;
    } else null;
    try testing.expect(nl_value != null);
    try testing.expectEqualStrings("a\nb", nl_value.?);
}
