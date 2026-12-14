//! `TARGET validate SOURCE.sqlite --query-file=FILE.sql`: check recordings
//! that another program's host wrote to a SQLite database against the
//! selected target.
//!
//! The command reads the database, never the target. It runs the user's one
//! query, writes each result row as one JSON object on its own line, and
//! gives those bytes to a supervised worker exactly as `replay` gives it a
//! file. The bytes are saved first, so `TARGET replay SAVED_FILE` repeats a
//! verdict after the database has gone.
//!
//! Extraction is all or nothing: a row that cannot be written faithfully
//! (text that is not UTF-8, an infinite REAL, a result over a limit) ends the
//! command with exit code 2 before any recording is checked, so no verdict is
//! ever given on part of a result.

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
    /// Every recording of one run together: what the run leaves on disk.
    max_total_bytes: u64 = 1024 * 1024 * 1024,
    /// Each recording is one supervised process.
    max_recordings: usize = 4096,
    /// The result's columns are the fields of every JSON object.
    max_columns: usize = 256,
};

/// The SQL text, and the query's whole run including the integrity check.
const max_sql_bytes = 1024 * 1024;
const default_query_timeout_ms = 60_000;
const default_timeout_ms = 10_000;
/// SQLite's heap in this process. A value is at most one recording, and a
/// sort spills to a temporary file, so sixteen recordings is ample.
const sqlite_heap_bytes = 16 * quality.max_recording_len;

pub const Recording = struct {
    /// The `trace` value, or the database file's name without its extension.
    name: []const u8,
    rows: u64 = 0,
    bytes: u64 = 0,
    sha256: [Sha256.digest_length]u8 = @splat(0),
};

/// Where and why extraction stopped, for the message.
pub const Problem = struct {
    buffer: [640]u8 = undefined,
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

pub const EncodeError = error{ InvalidUtf8, NonFiniteReal, OutOfMemory };
pub const ExtractError = report_db.Error || EncodeError || error{
    NoRows,
    TooManyColumns,
    DuplicateColumn,
    InvalidColumnName,
    RecordingTooLarge,
    TotalTooLarge,
    TooManyRecordings,
    SplitRecording,
    CannotWriteRecording,
};

// ---------------------------------------------------------------------------
// Row encoding
//
// The mapping is the one docs/traces.adoc states, and its bytes are those of
// Python's `json.dumps(row, separators=(",", ":"), ensure_ascii=False)` over
// the values of its `sqlite3` module, so a file exported that way and one
// saved here are the same file.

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

/// `text` as a JSON string. Bytes outside ASCII are written as they are, so
/// the text must be valid UTF-8 for the line to be.
pub fn appendString(out: *std.ArrayList(u8), allocator: Allocator, text: []const u8) EncodeError!void {
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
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

/// One SQLite value as JSON: INTEGER and REAL as numbers, TEXT as a string,
/// NULL as `null`, and a BLOB as a string of lowercase hexadecimal digits.
pub fn appendValue(out: *std.ArrayList(u8), allocator: Allocator, value: report_db.Value) EncodeError!void {
    switch (value) {
        .null_value => try out.appendSlice(allocator, "null"),
        .integer => |number| try out.print(allocator, "{d}", .{number}),
        .real => |number| {
            var buffer: [32]u8 = undefined;
            try out.appendSlice(allocator, formatReal(&buffer, number) orelse return error.NonFiniteReal);
        },
        .text => |text| try appendString(out, allocator, text),
        .blob => |bytes| {
            try out.ensureUnusedCapacity(allocator, bytes.len * 2 + 2);
            out.appendAssumeCapacity('"');
            for (bytes) |byte| out.appendSliceAssumeCapacity(&std.fmt.bytesToHex([1]u8{byte}, .lower));
            out.appendAssumeCapacity('"');
        },
    }
}

/// A `trace` value as the recording's name: text as it is, a number as its
/// row would show it, NULL as `null`, a BLOB as hexadecimal digits.
fn recordingName(allocator: Allocator, value: report_db.Value) EncodeError![]const u8 {
    switch (value) {
        .text => |text| {
            if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
            return allocator.dupe(u8, text);
        },
        .blob => |bytes| {
            const digits = try allocator.alloc(u8, bytes.len * 2);
            for (bytes, 0..) |byte, index| digits[index * 2 ..][0..2].* = std.fmt.bytesToHex([1]u8{byte}, .lower);
            return digits;
        },
        else => {
            var out: std.ArrayList(u8) = .empty;
            try appendValue(&out, allocator, value);
            return out.toOwnedSlice(allocator);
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

// ---------------------------------------------------------------------------
// From rows to recordings

/// Step `stmt` to its end, writing each row to `sink` as one JSON line.
///
/// Without a `trace` column every row belongs to one recording named
/// `default_name`. With one, consecutive rows that share its value form a
/// recording named by that value, and the column is left out of the line. A
/// value that comes back after another recording began is an error: its rows
/// were split by the query's order, and checking the two halves would give
/// two verdicts on one run.
///
/// `sink` has `open(index, name)`, `write(bytes)` and `close()`, each failing
/// only with `error.CannotWriteRecording`.
pub fn extract(allocator: Allocator, stmt: report_db.Statement, default_name: []const u8, limits: Limits, sink: anytype, problem: *Problem) ExtractError![]Recording {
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
        if (std.mem.eql(u8, name.*, split_column)) split = index;
        var encoded: std.ArrayList(u8) = .empty;
        appendString(&encoded, allocator, name.*) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                problem.set("column {d} has a name that is not UTF-8", .{index + 1});
                return error.InvalidColumnName;
            },
        };
        try encoded.append(allocator, ':');
        key.* = try encoded.toOwnedSlice(allocator);
    }

    var recordings: std.ArrayList(Recording) = .empty;
    var seen: std.AutoHashMapUnmanaged([Sha256.digest_length]u8, void) = .empty;
    var line: std.ArrayList(u8) = .empty;
    var key: std.ArrayList(u8) = .empty;
    var current_key: std.ArrayList(u8) = .empty;
    var current: ?Recording = null;
    var hasher = Sha256.init(.{});
    var total: u64 = 0;
    var row: u64 = 0;

    while (try stmt.step() == .row) {
        row += 1;
        var begin: ?[]const u8 = null;
        if (split) |index| {
            const value = stmt.column(index);
            key.clearRetainingCapacity();
            try appendKey(&key, allocator, value);
            if (current == null or !std.mem.eql(u8, key.items, current_key.items)) {
                begin = recordingName(allocator, value) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {
                        problem.set("row {d}: the trace column holds {s}", .{ row, if (err == error.InvalidUtf8) "text that is not UTF-8" else "a REAL that is not finite" });
                        return err;
                    },
                };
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
        } else if (current == null) begin = default_name;

        if (begin) |name| {
            if (current) |finished| {
                try sink.close();
                try recordings.append(allocator, finish(finished, &hasher));
            }
            if (recordings.items.len == limits.max_recordings) {
                problem.set("row {d} begins recording {d}; the limit is {d} recordings in one run", .{ row, limits.max_recordings + 1, limits.max_recordings });
                return error.TooManyRecordings;
            }
            current = .{ .name = name };
            hasher = Sha256.init(.{});
            try sink.open(recordings.items.len, name);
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
                error.InvalidUtf8 => {
                    problem.set("row {d}, column {s}: the TEXT value is not UTF-8; select it as a BLOB (CAST(... AS BLOB)) to receive hexadecimal digits", .{ row, displayName(allocator, names[index]) });
                    return err;
                },
                error.NonFiniteReal => {
                    problem.set("row {d}, column {s}: the REAL value is an infinity, which JSON cannot hold", .{ row, displayName(allocator, names[index]) });
                    return err;
                },
            };
        }
        try line.appendSlice(allocator, "}\n");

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

/// Recordings as files `NNNN-NAME.jsonl` in one directory.
const FileSink = struct {
    allocator: Allocator,
    directory: []const u8,
    paths: std.ArrayList([]const u8) = .empty,
    file: ?*std.c.FILE = null,

    const Error = error{CannotWriteRecording};

    pub fn open(self: *FileSink, index: usize, name: []const u8) Error!void {
        var stem: [80]u8 = undefined;
        const path = std.fmt.allocPrintSentinel(self.allocator, "{s}/{d:0>4}-{s}.jsonl", .{ self.directory, index + 1, fileStem(&stem, name) }, 0) catch return error.CannotWriteRecording;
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

    fn abandon(self: *FileSink) void {
        if (self.file) |file| _ = std.c.fclose(file);
        self.file = null;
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
    \\usage: TARGET validate SOURCE.sqlite --query-file=FILE.sql [OPTION...]
    \\  --query-file=FILE   the file holding the one SELECT that returns the recording's rows, in order
    \\  --query=SQL         the same statement on the command line, in place of --query-file
    \\  --timeout=SECONDS   deadline for the target on each recording (default: 10)
    \\  --query-timeout=SECONDS  deadline for reading the database (default: 60)
    \\  --report-dir=DIR    absent or empty directory for the saved recordings, run.log and report.json
    \\  --no-detect-leaks   disable the invocation leak check
    \\  --target=NAME       select one property from a suite
    \\  --agent             print one compact Markdown report on stdout
;

const Options = struct {
    source: [:0]const u8,
    query_file: ?[]const u8 = null,
    query: ?[]const u8 = null,
    timeout_ms: u64 = default_timeout_ms,
    query_timeout_ms: u64 = default_query_timeout_ms,
    report_dir: ?[]const u8 = null,
    detect_leaks: bool = true,
};

fn valueAfter(arg: []const u8, prefix: []const u8) ?[]const u8 {
    return if (std.mem.startsWith(u8, arg, prefix)) arg[prefix.len..] else null;
}

fn seconds(option: []const u8, value: []const u8) u64 {
    const parsed = std.fmt.parseUnsigned(u64, value, 10) catch 0;
    if (parsed == 0 or parsed > 24 * 60 * 60) fail("{s} needs a number of seconds from 1 to 86400", .{option});
    return parsed * 1000;
}

fn parseOptions(argc: usize, argv: [*][*:0]u8) Options {
    var source: ?[:0]const u8 = null;
    var options = Options{ .source = "" };
    for (2..argc) |index| {
        const arg = std.mem.span(argv[index]);
        if (valueAfter(arg, "--query-file=")) |value| {
            if (options.query_file != null or value.len == 0) fail("give one --query-file=FILE", .{});
            options.query_file = value;
        } else if (valueAfter(arg, "--query=")) |value| {
            if (options.query != null or value.len == 0) fail("give one --query=SQL", .{});
            options.query = value;
        } else if (valueAfter(arg, "--timeout=")) |value| {
            options.timeout_ms = seconds("--timeout", value);
        } else if (valueAfter(arg, "--query-timeout=")) |value| {
            options.query_timeout_ms = seconds("--query-timeout", value);
        } else if (valueAfter(arg, "--report-dir=")) |value| {
            if (options.report_dir != null or value.len == 0) fail("give one --report-dir=DIR", .{});
            options.report_dir = value;
        } else if (std.mem.eql(u8, arg, "--no-detect-leaks")) {
            options.detect_leaks = false;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            fail("unknown option {s}\n{s}", .{ arg, usage });
        } else {
            if (source != null) fail("give one database; {s} is a second\n{s}", .{ arg, usage });
            source = arg;
        }
    }
    options.source = source orelse fail("no database given\n{s}", .{usage});
    if (options.query_file == null and options.query == null) fail("no query given\n{s}", .{usage});
    if (options.query_file != null and options.query != null) fail("give the query once: with --query-file=FILE or with --query=SQL", .{});
    return options;
}

fn readQuery(allocator: Allocator, options: Options) [:0]const u8 {
    var text: []const u8 = options.query orelse "";
    if (options.query_file) |path| {
        text = std.Io.Dir.cwd().readFileAlloc(io(), path, allocator, .limited(max_sql_bytes + 1)) catch |err|
            fail("cannot read the query file {s}: {s}", .{ path, @errorName(err) });
        // Editors on Windows put a byte-order mark before the first keyword.
        if (std.mem.startsWith(u8, text, "\xEF\xBB\xBF")) text = text[3..];
    }
    if (text.len > max_sql_bytes) fail("the query is longer than {d} bytes", .{max_sql_bytes});
    if (std.mem.indexOfScalar(u8, text, 0) != null) fail("the query holds a NUL byte", .{});
    return allocator.dupeSentinel(u8, text, 0) catch fail("out of memory", .{});
}

/// How `Model.trace_target` (platform/Model.roc) reports a recording it does
/// not accept: it crashes, and the first line of the message is its verdict,
/// beginning with one of these. A target built another way has no such line,
/// and whatever ends its worker is a rejection.
const unreadable_prefix = "recording unreadable:";
const rejected_prefix = "recording rejected:";
const crash_marker = "[roc crashed] ";

/// The target's verdict line inside a failure message, when it is one.
pub fn verdictLine(message: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, message, crash_marker)) return null;
    const line = message[crash_marker.len..];
    if (std.mem.startsWith(u8, line, unreadable_prefix) or std.mem.startsWith(u8, line, rejected_prefix)) return line;
    return null;
}

const Checked = struct {
    recording: Recording,
    path: []const u8,
    run: quality.SavedInputRun,

    /// `accepted`; `unreadable` when the target could not decode the rows;
    /// `rejected`; or `error` when the worker itself failed.
    fn verdict(self: Checked) []const u8 {
        if (self.run.passed()) return "accepted";
        if (self.infrastructure()) return "error";
        if (self.told()) |line| {
            if (std.mem.startsWith(u8, line, unreadable_prefix)) return "unreadable";
        }
        return "rejected";
    }

    /// The target's own verdict line, when it gave one.
    fn told(self: Checked) ?[]const u8 {
        if (self.run.passed() or self.run.messages.len == 0) return null;
        return verdictLine(self.run.messages[0]);
    }

    /// The last column of the console line: that the target gave the
    /// verdict, or the kind of failure that stood in for one.
    fn note(self: Checked) []const u8 {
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
    if (checked.run.messages.len != 0) {
        const short = allocator.alloc([]const u8, checked.run.messages.len) catch return &.{};
        for (checked.run.messages, short) |message, *slot| slot.* = shorten(allocator, verdictLine(message) orelse message, log_path);
        return short;
    }
    const only = allocator.alloc([]const u8, 1) catch return &.{};
    only[0] = if (checked.run.timed_out)
        std.fmt.allocPrint(allocator, "the target did not finish within {d} s; --timeout=SECONDS raises the deadline", .{timeout_ms / 1000}) catch "timeout"
    else if (std.mem.eql(u8, checked.run.outcome, "rejected"))
        std.fmt.allocPrint(allocator, "the target refused the bytes as an input outside its domain ({s})", .{@tagName(checked.run.reject_reason)}) catch "rejected"
    else if (checked.run.signal) |signal|
        std.fmt.allocPrint(allocator, "the worker ended abnormally (code {d}) without a message", .{signal}) catch "crash"
    else
        std.fmt.allocPrint(allocator, "the worker ended with outcome {s} and no message", .{checked.run.outcome}) catch "failed";
    return only;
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

const ReportRecording = struct {
    name: []const u8,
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
    goals_declared: u64,
    goals_reached: []const []const u8,
    log: struct { path: []const u8 = "run.log", offset: u64, length: u64 },
};

const Report = struct {
    format: []const u8 = report_format,
    target: []const u8,
    command: []const u8 = "validate",
    outcome: []const u8,
    exit_code: u8,
    database: []const u8,
    query_file: ?[]const u8,
    query_sha256: []const u8,
    split_by_trace_column: bool,
    accepted: usize,
    rejected: usize,
    unreadable: usize,
    errors: usize,
    recordings: []const ReportRecording,
    configuration: struct { timeout_ms: u64, query_timeout_ms: u64, leak_detection: bool },
    limits: Limits,
};

fn hex(allocator: Allocator, digest: [Sha256.digest_length]u8) []const u8 {
    return allocator.dupe(u8, &std.fmt.bytesToHex(digest, .lower)) catch "";
}

/// Run the command and exit: 0 when every recording was accepted, 1 when one
/// was rejected, 2 when the command could not do its work.
pub fn run(argc: usize, argv: [*][*:0]u8, target_name: []const u8) noreturn {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    const allocator = arena.allocator();
    const options = parseOptions(argc, argv);
    const sql = readQuery(allocator, options);
    const executable = std.process.executablePathAlloc(io(), allocator) catch |err| fail("cannot find this executable: {s}", .{@errorName(err)});

    const stat = std.Io.Dir.cwd().statFile(io(), options.source, .{}) catch |err| fail("cannot open the database {s}: {s}", .{ options.source, @errorName(err) });
    if (stat.kind != .file) fail("cannot open the database {s}: it is not a file", .{options.source});

    report_db.limitHeap(sqlite_heap_bytes);
    const database = report_db.Database.openForeign(options.source) catch |err| switch (err) {
        error.DatabaseCorrupt => fail("{s} is not a SQLite database, or its schema is damaged", .{options.source}),
        error.DatabaseBusy => fail("{s} is locked by another program", .{options.source}),
        // The file exists. A database in write-ahead-log mode is read
        // through a `-shm` file that SQLite must be able to create beside it.
        error.DatabaseOpen => fail("SQLite cannot open {s}; if it is in a read-only directory, copy it, with its -wal file if it has one, and check the copy", .{options.source}),
        else => fail("cannot open the database {s}: {s}", .{ options.source, @errorName(err) }),
    };
    const deadline = monotonicMs() + options.query_timeout_ms;
    const damage = database.quickCheck(allocator, @intCast(options.query_timeout_ms)) catch |err| switch (err) {
        error.QueryTimeout => fail("checking {s} for damage did not finish within {d} s; --query-timeout=SECONDS raises the deadline", .{ options.source, options.query_timeout_ms / 1000 }),
        else => fail("{s} is damaged: {s} ({s})", .{ options.source, database.message(), @errorName(err) }),
    };
    if (damage) |found| fail("{s} is damaged: {s}", .{ options.source, found });

    const limits = Limits{};
    const stmt = database.prepareExtraction(sql, .{
        .deadline_ms = @intCast(deadline -| monotonicMs()),
        .max_value_bytes = limits.max_recording_bytes,
        .max_sql_bytes = max_sql_bytes,
    }) catch |err| switch (err) {
        error.InvalidQuery => fail("the query must be one read-only statement that returns rows and has no ? parameter{s}{s}", .{ if (sqlError(database)) |_| ": " else "", sqlError(database) orelse "" }),
        error.QueryTimeout => fail("the query did not finish within {d} s; --query-timeout=SECONDS raises the deadline", .{options.query_timeout_ms / 1000}),
        else => fail("the query failed: {s} ({s})", .{ database.message(), @errorName(err) }),
    };

    const report_dir = quality.createReportDirectory(allocator, options.report_dir) catch |err| fail("cannot use the report directory: {s}", .{@errorName(err)});
    const recordings_dir = std.fmt.allocPrint(allocator, "{s}/recordings", .{report_dir}) catch fail("out of memory", .{});
    std.Io.Dir.createDirPath(.cwd(), io(), recordings_dir) catch |err| fail("cannot create {s}: {s}", .{ recordings_dir, @errorName(err) });

    var sink = FileSink{ .allocator = allocator, .directory = recordings_dir };
    var problem: Problem = .{};
    var split_by_trace_column = false;
    for (0..stmt.columns()) |index| {
        if (std.mem.eql(u8, stmt.columnName(index), split_column)) split_by_trace_column = true;
    }
    const recordings = extract(allocator, stmt, std.fs.path.stem(options.source), limits, &sink, &problem) catch |err| {
        // Nothing half-written is left to be mistaken for a recording.
        sink.abandon();
        std.Io.Dir.cwd().deleteTree(io(), if (options.report_dir == null) report_dir else recordings_dir) catch {};
        if (problem.len != 0) fail("{s}", .{problem.message()});
        switch (err) {
            error.QueryTimeout => fail("the query did not finish within {d} s; --query-timeout=SECONDS raises the deadline", .{options.query_timeout_ms / 1000}),
            error.DatabaseCorrupt => fail("{s} is damaged: {s}", .{ options.source, database.message() }),
            error.ResultTooLarge => fail("a value or row passes {d} bytes, the most one recording may hold", .{limits.max_recording_bytes}),
            error.CannotWriteRecording => fail("cannot write a recording under {s}", .{recordings_dir}),
            error.OutOfMemory => fail("out of memory while reading the database; SQLite may use {d} MiB here", .{sqlite_heap_bytes / (1024 * 1024)}),
            error.InvalidQuery => fail("the query was refused while it ran: {s}; it may only read the database, and a PRAGMA cannot be read as a table", .{database.message()}),
            else => fail("the query failed: {s} ({s})", .{ database.message(), @errorName(err) }),
        }
    };
    stmt.finalize();
    database.close();

    const log_path = std.fmt.allocPrint(allocator, "{s}/run.log", .{report_dir}) catch fail("out of memory", .{});
    const result_path = std.fmt.allocPrint(allocator, "{s}/worker-result.json", .{report_dir}) catch fail("out of memory", .{});
    const checked = allocator.alloc(Checked, recordings.len) catch fail("out of memory", .{});
    var accepted: usize = 0;
    var unreadable: usize = 0;
    var errors: usize = 0;
    for (recordings, checked, 0..) |recording, *slot, index| {
        const path = sink.paths.items[index];
        const worker_run = quality.runSavedInput(allocator, executable, path, result_path, log_path, options.timeout_ms, options.detect_leaks) catch |err|
            fail("cannot run the target on {s}: {s}", .{ path, @errorName(err) });
        slot.* = .{ .recording = recording, .path = path, .run = worker_run };
        if (worker_run.passed()) accepted += 1;
        if (slot.infrastructure()) errors += 1;
        if (std.mem.eql(u8, slot.verdict(), "unreadable")) unreadable += 1;
        if (!agent.enabled) printVerdict(allocator, slot.*, target_name, log_path, options.timeout_ms);
    }
    const rejected = recordings.len - accepted - errors - unreadable;
    const exit_code: u8 = if (errors != 0) 2 else if (rejected + unreadable != 0) 1 else 0;
    const outcome: []const u8 = if (errors != 0) "infrastructure_error" else if (rejected + unreadable != 0) "finding" else "passed";

    const report_recordings = allocator.alloc(ReportRecording, checked.len) catch fail("out of memory", .{});
    for (checked, report_recordings) |one, *entry| entry.* = .{
        .name = one.recording.name,
        .verdict = one.verdict(),
        .rows = one.recording.rows,
        .bytes = one.recording.bytes,
        .sha256 = hex(allocator, one.recording.sha256),
        .path = one.path,
        .outcome = one.run.outcome,
        .finding_kind = one.run.finding_kind,
        .messages = if (one.run.passed()) &.{} else reasons(allocator, one, options.timeout_ms, log_path),
        .exit_code = one.run.exit_code,
        .signal = one.run.signal,
        .timed_out = one.run.timed_out,
        .duration_ms = one.run.duration_ms,
        .goals_declared = one.run.goals_declared,
        .goals_reached = one.run.goals_reached,
        .log = .{ .offset = one.run.log_offset, .length = one.run.log_length },
    };
    var query_digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(sql, &query_digest, .{});
    const report = Report{
        .target = target_name,
        .outcome = outcome,
        .exit_code = exit_code,
        .database = options.source,
        .query_file = options.query_file,
        .query_sha256 = hex(allocator, query_digest),
        .split_by_trace_column = split_by_trace_column,
        .accepted = accepted,
        .rejected = rejected,
        .unreadable = unreadable,
        .errors = errors,
        .recordings = report_recordings,
        .configuration = .{ .timeout_ms = options.timeout_ms, .query_timeout_ms = options.query_timeout_ms, .leak_detection = options.detect_leaks },
        .limits = limits,
    };
    const report_path = std.fmt.allocPrint(allocator, "{s}/report.json", .{report_dir}) catch fail("out of memory", .{});
    const encoded = std.json.Stringify.valueAlloc(allocator, report, .{}) catch fail("out of memory", .{});
    quality.atomicWrite(allocator, report_path, encoded) catch |err| fail("cannot write {s}: {s}", .{ report_path, @errorName(err) });

    if (agent.enabled) {
        printAgent(allocator, report, checked, target_name, argc, argv, log_path, report_path, options);
    } else {
        var summary: std.ArrayList(u8) = .empty;
        summary.print(allocator, "validate: {d} {s} from {s}: {d} accepted, {d} rejected, {d} unreadable", .{ recordings.len, if (recordings.len == 1) "recording" else "recordings", options.source, accepted, rejected, unreadable }) catch {};
        if (errors != 0) summary.print(allocator, ", {d} not checked", .{errors}) catch {};
        summary.print(allocator, "\nReport: {s}\n", .{report_path}) catch {};
        writeFd(1, summary.items);
    }
    std.c._exit(exit_code);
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
/// `VERDICT<TAB>NAME<TAB>N rows<TAB>N bytes<TAB>SAVED FILE<TAB>NOTE`, then
/// for a recording that was not accepted the target's failure message and
/// the command that repeats it, indented.
fn printVerdict(allocator: Allocator, checked: Checked, target_name: []const u8, log_path: []const u8, timeout_ms: u64) void {
    var out: std.ArrayList(u8) = .empty;
    out.print(allocator, "{s}\t{s}\t{d} rows\t{d} bytes\t{s}\t", .{ checked.verdict(), displayName(allocator, checked.recording.name), checked.recording.rows, checked.recording.bytes, checked.path }) catch {};
    if (checked.run.passed()) {
        if (checked.run.goals_declared != 0) {
            out.print(allocator, "reached {d} of {d} goals", .{ checked.run.goals_reached.len, checked.run.goals_declared }) catch {};
        } else out.appendSlice(allocator, "no goals declared") catch {};
        out.append(allocator, '\n') catch {};
    } else {
        out.print(allocator, "{s}\n", .{checked.note()}) catch {};
        for (reasons(allocator, checked, timeout_ms, log_path)) |message| out.print(allocator, "  {s}\n", .{message}) catch {};
        out.print(allocator, "  repeat without the database: {s}\n", .{replayCommand(allocator, target_name, checked.path, false)}) catch {};
    }
    writeFd(1, out.items);
}

fn printAgent(allocator: Allocator, report: Report, checked: []const Checked, target_name: []const u8, argc: usize, argv: [*][*:0]u8, log_path: []const u8, report_path: []const u8, options: Options) void {
    var doc = agent.Doc.init(allocator);
    doc.p("# roc-star validate: {s}\n", .{target_name});
    doc.p("verdict: {s} (exit {d}): ", .{ report.outcome, report.exit_code });
    const total = checked.len;
    if (report.exit_code == 0) {
        doc.p("{d} of {d} {s} accepted\n", .{ report.accepted, total, if (total == 1) "recording" else "recordings" });
    } else {
        const first = for (checked) |one| {
            if (!one.run.passed()) break one;
        } else checked[0];
        doc.p("{d} of {d} {s} not accepted ({d} rejected, {d} unreadable), first {s} ({s})\n", .{ total - report.accepted, total, if (total == 1) "recording" else "recordings", report.rejected, report.unreadable, agent.shellWord(allocator, displayName(allocator, first.recording.name)), first.note() });
    }

    doc.section("Findings");
    const shown_limit = 10;
    var shown: usize = 0;
    for (checked) |one| {
        if (one.run.passed()) continue;
        shown += 1;
        if (shown > shown_limit) continue;
        doc.p("{d}. recording {s} {s} ({s})\n", .{ shown, agent.shellWord(allocator, displayName(allocator, one.recording.name)), one.verdict(), one.note() });
        for (reasons(allocator, one, options.timeout_ms, log_path)) |message| doc.p("- message: {s}\n", .{message});
        doc.p("- saved recording: `{s}` ({d} rows, {d} bytes)\n", .{ one.path, one.recording.rows, one.recording.bytes });
        doc.command("reproduce without the database", replayCommand(allocator, target_name, one.path, true));
    }
    if (shown > shown_limit) doc.p("- and {d} more recordings not accepted, listed in `{s}`\n", .{ shown - shown_limit, report_path });
    if (shown == 0) doc.raw("- none\n");

    doc.section("Limits");
    doc.raw("- A verdict covers the rows the query returned. A recording that lost rows can be accepted; the target's decoder and `finished` must require an unbroken sequence and the end record.\n");
    // An accepted recording that left goals unreached exercised less than the
    // machine describes, which is a limit of this verdict and not a finding.
    var listed: usize = 0;
    for (checked) |one| {
        if (!one.run.passed() or one.run.goals_reached.len == one.run.goals_declared) continue;
        listed += 1;
        if (listed > shown_limit) continue;
        doc.p("- {s} was accepted and reached {d} of {d} goals; it did not exercise the others.\n", .{ agent.shellWord(allocator, displayName(allocator, one.recording.name)), one.run.goals_reached.len, one.run.goals_declared });
    }
    if (listed > shown_limit) doc.p("- and {d} more accepted recordings left goals unreached; `{s}` lists what each reached.\n", .{ listed - shown_limit, report_path });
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
    try expectEncoded("0", .{ .integer = 0 });
    try expectEncoded("9007199254740993", .{ .integer = 9007199254740993 });
    try expectEncoded("9223372036854775807", .{ .integer = std.math.maxInt(i64) });
    try expectEncoded("-9223372036854775808", .{ .integer = std.math.minInt(i64) });
    try expectEncoded("2.5", .{ .real = 2.5 });
    try expectEncoded("\"\"", .{ .text = "" });
    try expectEncoded("\"job.requested\"", .{ .text = "job.requested" });
    try expectEncoded("\"a\\\"b\\\\c\\nd\\re\\tf\\bg\\fh\"", .{ .text = "a\"b\\c\nd\re\tf\x08g\x0ch" });
    try expectEncoded("\"\\u0000\\u0001\\u001f \x7f\"", .{ .text = "\x00\x01\x1f \x7f" });
    // Text outside ASCII is written as it is, the separators U+2028 and U+2029 included.
    try expectEncoded("\"caf\xc3\xa9 \xe2\x80\xa8 \xf0\x9f\x9a\x80\"", .{ .text = "caf\xc3\xa9 \xe2\x80\xa8 \xf0\x9f\x9a\x80" });
    try expectEncoded("\"\"", .{ .blob = "" });
    try expectEncoded("\"00ff10ab\"", .{ .blob = "\x00\xff\x10\xab" });

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try testing.expectError(error.InvalidUtf8, appendValue(&out, testing.allocator, .{ .text = "bad \xff" }));
    try testing.expectError(error.InvalidUtf8, appendValue(&out, testing.allocator, .{ .text = "cut \xe2\x80" }));
    try testing.expectError(error.InvalidUtf8, appendValue(&out, testing.allocator, .{ .text = "surrogate \xed\xa0\x80" }));
    try testing.expectError(error.NonFiniteReal, appendValue(&out, testing.allocator, .{ .real = std.math.inf(f64) }));
}

test "a trace target's first line is its verdict, and a decode failure is told apart" {
    const recording = Recording{ .name = "run", .rows = 1, .bytes = 2, .sha256 = @splat(0) };
    const verdictOf = struct {
        fn of(one: Recording, outcome: []const u8, finding: ?[]const u8, messages: []const []const u8) []const u8 {
            return (Checked{ .recording = one, .path = "", .run = .{ .outcome = outcome, .finding_kind = finding, .messages = messages } }).verdict();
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
        const stmt = try self.database.prepareExtraction(sql, .{ .deadline_ms = 10_000, .max_value_bytes = limits.max_recording_bytes });
        defer stmt.finalize();
        return extract(self.arena.allocator(), stmt, "capture", limits, sink, problem);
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

test "a row that cannot be written faithfully stops extraction and names its place" {
    var db = try TestDatabase.init(
        \\CREATE TABLE t(seq INTEGER PRIMARY KEY, note TEXT, cost REAL);
        \\INSERT INTO t VALUES (1, 'fine', 1.5), (2, CAST(x'66ff' AS TEXT), 2.5), (3, 'far', 9e999);
    );
    defer db.deinit();
    const allocator = db.arena.allocator();
    var problem: Problem = .{};

    var text = MemorySink{ .allocator = allocator };
    try testing.expectError(error.InvalidUtf8, db.extractAll("SELECT seq, note FROM t ORDER BY seq", .{}, &text, &problem));
    try testing.expect(std.mem.startsWith(u8, problem.message(), "row 2, column note: the TEXT value is not UTF-8"));

    var real = MemorySink{ .allocator = allocator };
    try testing.expectError(error.NonFiniteReal, db.extractAll("SELECT seq, cost FROM t ORDER BY seq", .{}, &real, &problem));
    try testing.expect(std.mem.startsWith(u8, problem.message(), "row 3, column cost: the REAL value is an infinity"));

    // The same bytes selected as a BLOB are hexadecimal digits.
    var blob = MemorySink{ .allocator = allocator };
    _ = try db.extractAll("SELECT CAST(note AS BLOB) AS note FROM t WHERE seq = 2", .{}, &blob, &problem);
    try testing.expectEqualStrings("{\"note\":\"66ff\"}\n", blob.bodies.items[0].items);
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
