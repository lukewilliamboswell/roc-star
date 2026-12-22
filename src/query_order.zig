//! Whether a query fixes the order of its rows.
//!
//! A verdict on a recording is a verdict on the order of its rows. SQLite
//! may return the rows of a query without an ORDER BY in any order, and rows
//! that tie under an ORDER BY in any order too: the order it happens to use
//! can change with an index, `ANALYZE` or another version. `validate`
//! refuses such a query for a recording of more than one row.
//!
//! The check has two parts. The statement must have an ORDER BY of its own,
//! outside every parenthesis. The query is then read twice more with every
//! result column added to that ORDER BY, ascending and then descending. Rows
//! that the user's own terms tell apart come in the same order both times;
//! rows that tie change places, unless they are equal in every column, when
//! their order cannot matter. The second read also asks SQLite to reverse
//! the subqueries that have no order.
//!
//! Two rows that tie and differ only in the storage class of equal numbers
//! (`1` and `1.0`) are not told apart.

const std = @import("std");
const report_db = @import("report_db.zig");
const trace_validate = @import("trace_validate.zig");
const Allocator = std.mem.Allocator;

/// The end of the statement's own ORDER BY, where more terms can be added.
/// Null when the statement has none.
pub fn orderByEnd(sql: []const u8) ?usize {
    var depth: usize = 0;
    var at: usize = 0;
    var end: usize = 0;
    var after_order = false;
    var found = false;
    while (at < sql.len) {
        const start = at;
        const byte = sql[at];
        switch (byte) {
            ' ', '\t', '\n', '\r', 0x0c => {
                at += 1;
                continue;
            },
            '-' => if (std.mem.startsWith(u8, sql[at..], "--")) {
                at = std.mem.indexOfScalarPos(u8, sql, at, '\n') orelse sql.len;
                continue;
            } else {
                at += 1;
            },
            '/' => if (std.mem.startsWith(u8, sql[at..], "/*")) {
                at = if (std.mem.indexOfPos(u8, sql, at + 2, "*/")) |close| close + 2 else sql.len;
                continue;
            } else {
                at += 1;
            },
            '\'', '"', '`' => at = quotedEnd(sql, at, byte),
            '[' => at = if (std.mem.indexOfScalarPos(u8, sql, at, ']')) |close| close + 1 else sql.len,
            '(' => {
                depth += 1;
                at += 1;
            },
            ')' => {
                depth -|= 1;
                at += 1;
            },
            ';' => if (depth == 0) break else {
                at += 1;
            },
            else => if (wordByte(byte)) {
                while (at < sql.len and wordByte(sql[at])) at += 1;
            } else {
                at += 1;
            },
        }
        const token = sql[start..at];
        if (depth == 0) {
            if (found and std.ascii.eqlIgnoreCase(token, "LIMIT")) break;
            if (after_order and std.ascii.eqlIgnoreCase(token, "BY")) found = true;
            after_order = std.ascii.eqlIgnoreCase(token, "ORDER");
        }
        end = at;
    }
    return if (found) end else null;
}

fn wordByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '$' or byte >= 0x80;
}

/// A quote inside a quoted token is written twice.
fn quotedEnd(sql: []const u8, start: usize, quote: u8) usize {
    var at = start + 1;
    while (at < sql.len) : (at += 1) {
        if (sql[at] != quote) continue;
        if (at + 1 < sql.len and sql[at + 1] == quote) {
            at += 1;
            continue;
        }
        return at + 1;
    }
    return sql.len;
}

pub const Order = union(enum) {
    fixed,
    /// The statement has no ORDER BY of its own.
    unordered,
    /// The first row, counted from 1, that another read put elsewhere.
    tied: u64,
};

/// Read the query twice more and compare. `database` must hold a read
/// transaction, so that a program still writing it cannot make the reads
/// differ. `deadline_ms` bounds each of the two reads.
pub fn check(allocator: Allocator, database: report_db.Database, sql: []const u8, columns: usize, allowed: report_db.Database.Extraction) !Order {
    const end = orderByEnd(sql) orelse return .unordered;
    const ascending = try read(allocator, database, sql, end, columns, .ascending, allowed);
    const descending = try read(allocator, database, sql, end, columns, .descending, allowed);
    const shared = @min(ascending.len, descending.len);
    for (ascending[0..shared], descending[0..shared], 1..) |a, b, row| if (a != b) return .{ .tied = row };
    return if (ascending.len == descending.len) .fixed else .{ .tied = shared + 1 };
}

const Direction = enum { ascending, descending };

/// A digest of each row, with every result column added to the ORDER BY.
fn read(allocator: Allocator, database: report_db.Database, sql: []const u8, end: usize, columns: usize, direction: Direction, allowed: report_db.Database.Extraction) ![]const u64 {
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(allocator, sql[0..end]);
    for (1..columns + 1) |column| try text.print(allocator, ", {d} COLLATE BINARY {s}", .{ column, if (direction == .ascending) "ASC" else "DESC" });
    try text.appendSlice(allocator, sql[end..]);
    const statement = try allocator.dupeSentinel(u8, text.items, 0);

    if (direction == .descending) try database.exec("PRAGMA reverse_unordered_selects=ON");
    defer if (direction == .descending) database.exec("PRAGMA reverse_unordered_selects=OFF") catch {};
    var limits = allowed;
    limits.max_sql_bytes = @max(limits.max_sql_bytes, statement.len);
    const stmt = try database.prepareExtraction(statement, limits);
    defer stmt.finalize();
    var digests: std.ArrayList(u64) = .empty;
    var row: std.ArrayList(u8) = .empty;
    while (try stmt.step() == .row) {
        row.clearRetainingCapacity();
        for (0..stmt.columns()) |column| {
            try trace_validate.appendValue(&row, allocator, stmt.column(column));
            try row.append(allocator, ',');
        }
        try digests.append(allocator, std.hash.Wyhash.hash(0, row.items));
    }
    return digests.items;
}

const testing = std.testing;

test "only an ORDER BY outside every parenthesis is the statement's own" {
    const cases = [_]struct { sql: []const u8, kept: ?[]const u8 }{
        .{ .sql = "SELECT a FROM t ORDER BY seq;", .kept = "SELECT a FROM t ORDER BY seq" },
        .{ .sql = "select a from t order\n by (seq) -- the end", .kept = "select a from t order\n by (seq)" },
        .{ .sql = "SELECT a FROM t ORDER /* why */ BY a, b DESC LIMIT 5", .kept = "SELECT a FROM t ORDER /* why */ BY a, b DESC" },
        .{ .sql = "WITH x AS (SELECT 1 ORDER BY 1) SELECT * FROM x ORDER BY 1", .kept = "WITH x AS (SELECT 1 ORDER BY 1) SELECT * FROM x ORDER BY 1" },
        .{ .sql = "SELECT a FROM (SELECT a FROM t ORDER BY seq)", .kept = null },
        .{ .sql = "SELECT row_number() OVER (ORDER BY seq) FROM t", .kept = null },
        .{ .sql = "SELECT a FROM t -- ORDER BY seq", .kept = null },
        .{ .sql = "SELECT a FROM t /* ORDER BY seq */", .kept = null },
        .{ .sql = "SELECT 'it''s ORDER BY seq', \"ORDER BY\", [ORDER BY], `ORDER BY` FROM t", .kept = null },
        .{ .sql = "SELECT \"order\" AS by FROM t", .kept = null },
        .{ .sql = "SELECT a FROM t LIMIT 5", .kept = null },
    };
    for (cases) |case| {
        const end = orderByEnd(case.sql);
        if (case.kept) |kept| try testing.expectEqualStrings(kept, case.sql[0..end.?]) else try testing.expectEqual(null, end);
    }
}
