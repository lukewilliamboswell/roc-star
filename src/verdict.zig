//! What a checking command says on stdout: `NAME: VERDICT`, then on failure
//! the reason and, when it is known, the input. The same run says the same
//! thing on every machine, so a script or a test can compare it exactly.
//! Paths, times and counts stay on stderr.

const std = @import("std");
const native = @import("native.zig");
const wire = @import("suite_wire.zig");
const Allocator = std.mem.Allocator;

pub const Verdict = enum { passed, failed, inconclusive, @"error", skipped };

const max_reason = 1000;
const max_input = 2000;

pub fn format(arena: Allocator, name: []const u8, verdict: Verdict, why: ?[]const u8, input: ?[]const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "{s}: {s}\n", .{ name, @tagName(verdict) });
    if (verdict != .passed) {
        if (why) |text| try indented(arena, &out, "", text, max_reason);
        if (input) |text| if (text.len > 0) try indented(arena, &out, "input: ", text, max_input);
    }
    return out.items;
}

extern "c" fn _setmode(c_int, c_int) c_int;
const binary = 0x8000;

/// Write what `format` made to stdout, with the same line ends everywhere.
pub fn say(text: []const u8) void {
    const windows = @import("builtin").os.tag == .windows;
    const before = if (windows) _setmode(1, binary) else 0;
    defer if (windows and before != -1) {
        _ = _setmode(1, before);
    };
    var left = text;
    while (left.len > 0) {
        const written = native.write(1, left.ptr, left.len);
        if (written <= 0) return;
        left = left[@intCast(written)..];
    }
}

fn indented(arena: Allocator, out: *std.ArrayList(u8), label: []const u8, text: []const u8, limit: usize) !void {
    var end = @min(limit, text.len);
    while (end > 0 and end < text.len and text[end] & 0xC0 == 0x80) end -= 1;
    try out.print(arena, "  {s}", .{label});
    for (std.mem.trimEnd(u8, text[0..end], "\r\n")) |c| {
        if (c == '\r') continue;
        try out.append(arena, c);
        if (c == '\n') try out.appendSlice(arena, "    ");
    }
    try out.appendSlice(arena, if (end < text.len) " ...\n" else "\n");
}

/// Starts the line on which a suite's worker tells its supervisor why the
/// target failed, in the words that a run outside a suite prints.
pub const worker_mark = "[roc-star failed] ";

/// Why an input failed, as one plain sentence: the program's own words when it
/// crashed or an expect failed, and otherwise what the kind of failure means.
/// `messages` are the failure lines of the run's log.
pub fn reason(arena: Allocator, kind: ?[]const u8, messages: []const []const u8) ![]const u8 {
    const known = kind orelse return "the target rejected the input";
    if (is(known, "timeout")) return "the input did not finish before its deadline";
    if (is(known, "oom")) return "the input used more memory than the limit";
    if (is(known, "leak")) return "memory allocated for the input was never freed";
    if (is(known, "roc_crash")) if (words(messages, "[roc crashed] ")) |text| return text;
    if (is(known, "assertion")) if (words(messages, "[roc expect failed] ")) |text| return std.fmt.allocPrint(arena, "expect failed: {s}", .{text});
    if (is(known, "performance_budget")) if (words(messages, "[roc-star budget exceeded] ")) |text| return budget(arena, text);
    if (words(messages, "[roc-star crash probe] ")) |text| return std.fmt.allocPrint(arena, "crash contract {s}", .{text});
    if (is(known, "trace_violation")) return "a trace rule failed";
    if (is(known, "invalid_observation")) return "the observations of this run are incomplete or invalid";
    if (is(known, "native_crash")) return "the program was stopped by a native crash";
    if (words(messages, "roc-star: ")) |text| return text;
    return "the run ended without saying why";
}

fn is(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn words(messages: []const []const u8, code: []const u8) ?[]const u8 {
    for (messages) |message| if (std.mem.startsWith(u8, message, code)) return std.mem.trim(u8, message[code.len..], " \r\n");
    return null;
}

/// `allocs: measured 12 (3-byte input), budget 5 (...)`, without the measured
/// value, which differs from run to run for some costs.
fn budget(arena: Allocator, text: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, text, "growth of ")) {
        const metric = text["growth of ".len .. std.mem.indexOfScalar(u8, text, ':') orelse text.len];
        const claim = " claimed at most ";
        const at = (std.mem.indexOf(u8, text, claim) orelse return std.fmt.allocPrint(arena, "{s} grows faster than its limit", .{metric})) + claim.len;
        return std.fmt.allocPrint(arena, "{s} grows faster than its limit of {s}", .{ metric, untilSpace(text[at..]) });
    }
    const metric = text[0 .. std.mem.indexOf(u8, text, ": measured") orelse return "a cost is over its budget"];
    const mark = "), budget ";
    const at = (std.mem.lastIndexOf(u8, text, mark) orelse return std.fmt.allocPrint(arena, "{s} is over its budget", .{metric})) + mark.len;
    return std.fmt.allocPrint(arena, "{s} is over its budget of {s}", .{ metric, untilSpace(text[at..]) });
}

fn untilSpace(text: []const u8) []const u8 {
    return text[0 .. std.mem.indexOfScalar(u8, text, ' ') orelse text.len];
}

/// Collects why a Solve or Model target did not pass, from the rows it sends
/// to a suite. A run outside a suite observes its own rows.
pub const Evidence = struct {
    arena: Allocator,
    /// Most telling last: a rule that broke says more than a note about the search.
    rank: u8 = 0,
    why: ?[]const u8 = null,
    trace: std.ArrayList(u8) = .empty,
    values: std.ArrayList(u8) = .empty,
    values_claim: i64 = -1,
    failed_claim: i64 = -1,
    unreached: std.ArrayList(u8) = .empty,

    pub fn observe(self: *Evidence, tag: wire.Tag, payload: []const u8) void {
        self.read(tag, payload) catch {};
    }

    fn read(self: *Evidence, tag: wire.Tag, payload: []const u8) !void {
        switch (tag) {
            .model_rules, .model_trace_steps, .solve_claims, .solve_variables, .worker_note => {},
            else => return,
        }
        const a = self.arena;
        const row = try std.json.parseFromSliceLeaky(std.json.Value, a, payload, .{ .allocate = .alloc_always });
        switch (tag) {
            .model_rules => {
                const name = string(row, "name");
                const said = string(row, "verdict");
                if (is(said, "violated")) self.because(4, try std.fmt.allocPrint(a, "the rule \"{s}\" is broken", .{name}));
                if (is(said, "stranded")) self.because(4, try std.fmt.allocPrint(a, "a run can reach a state from which \"{s}\" is out of reach", .{name}));
                if (is(said, "unfulfilled")) self.because(4, try std.fmt.allocPrint(a, "a run can go on for ever without \"{s}\"", .{name}));
                if (is(said, "unreached") or is(said, "unreached_bounded")) {
                    try self.unreached.print(a, "{s}{s}", .{ if (self.unreached.items.len == 0) "" else ", ", name });
                    self.because(3, try std.fmt.allocPrint(a, "never reached: {s}", .{self.unreached.items}));
                }
            },
            .model_trace_steps => {
                if (is(string(row, "trace_purpose"), "goal_witness")) return;
                const event = string(row, "event_name");
                if (event.len > 0) try self.trace.print(a, "{s}{s}", .{ if (self.trace.items.len == 0) "" else ", ", event });
            },
            .solve_claims => {
                const name = string(row, "name");
                const said = string(row, "verdict");
                const why = if (is(said, "Refuted"))
                    try std.fmt.allocPrint(a, "the claim \"{s}\" is false", .{name})
                else if (is(said, "GaveUp") or is(said, "Incomplete"))
                    try std.fmt.allocPrint(a, "\"{s}\" was not decided within its budget", .{name})
                else if (is(said, "Vacuous"))
                    try std.fmt.allocPrint(a, "\"{s}\" says nothing: its assumptions cannot all be true", .{name})
                else if (string(row, "error_message").len > 0)
                    try std.fmt.allocPrint(a, "\"{s}\" could not be checked: {s}", .{ name, string(row, "error_message") })
                else if (row.object.get("diagnostic_json")) |found| (if (found == .object and string(found, "summary").len > 0) string(found, "summary") else return) else return;
                if (self.rank < 4 or self.failed_claim < 0) self.failed_claim = number(row, "claim_index");
                self.because(4, why);
            },
            .solve_variables => {
                const claim = number(row, "claim_index");
                if (number(row, "solution_index") != 0) return;
                if (claim != self.values_claim) {
                    // Keep those of the claim that failed.
                    if (self.values_claim >= 0 and self.values_claim == self.failed_claim) return;
                    self.values.clearRetainingCapacity();
                    self.values_claim = claim;
                }
                const found = (if (row == .object) row.object.get("value_u64") else null) orelse return;
                const flag = is(string(row, "sort"), "flag");
                // A number above the signed range comes as text.
                const value = switch (found) {
                    .integer => |n| if (flag) (if (n == 0) "false" else "true") else try std.fmt.allocPrint(a, "{d}", .{n}),
                    .string => |text| text,
                    else => "",
                };
                if (value.len > 0) try self.values.print(a, "{s}{s} = {s}", .{ if (self.values.items.len == 0) "" else ", ", string(row, "name"), value });
            },
            .worker_note => if (is(string(row, "severity"), "error")) self.because(2, string(row, "message")),
            else => unreachable,
        }
    }

    fn because(self: *Evidence, rank: u8, why: []const u8) void {
        // The first of equals, except a list that grows.
        if (rank < self.rank or (rank == self.rank and rank != 3)) return;
        self.rank = rank;
        self.why = why;
    }

    pub fn input(self: *const Evidence) ?[]const u8 {
        if (self.trace.items.len > 0) return std.fmt.allocPrint(self.arena, "[{s}]", .{self.trace.items}) catch null;
        return if (self.values.items.len > 0 and self.values_claim == self.failed_claim) self.values.items else null;
    }
};

fn string(row: std.json.Value, key: []const u8) []const u8 {
    const value = (if (row == .object) row.object.get(key) else null) orelse return "";
    return switch (value) {
        .string, .number_string => |text| text,
        else => "",
    };
}

fn number(row: std.json.Value, key: []const u8) i64 {
    const value = (if (row == .object) row.object.get(key) else null) orelse return -1;
    return if (value == .integer) value.integer else -1;
}

test "evidence of a model names the broken rule and its events" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var evidence: Evidence = .{ .arena = arena.allocator() };
    evidence.observe(.model_rules, "{\"name\":\"goal\",\"verdict\":\"unreached\"}");
    evidence.observe(.model_trace_steps, "{\"trace_purpose\":\"counterexample\",\"event_name\":null}");
    evidence.observe(.model_trace_steps, "{\"trace_purpose\":\"counterexample\",\"event_name\":\"Add(2)\"}");
    evidence.observe(.model_trace_steps, "{\"trace_purpose\":\"counterexample\",\"event_name\":\"Up\"}");
    evidence.observe(.model_trace_steps, "{\"trace_purpose\":\"goal_witness\",\"event_name\":\"Other\"}");
    evidence.observe(.model_rules, "{\"name\":\"n is small\",\"verdict\":\"violated\"}");
    try std.testing.expectEqualStrings("the rule \"n is small\" is broken", evidence.why.?);
    try std.testing.expectEqualStrings("[Add(2), Up]", evidence.input().?);
}

test "evidence of a claim names it and the values that refute it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var evidence: Evidence = .{ .arena = arena.allocator() };
    evidence.observe(.solve_claims, "{\"claim_index\":0,\"name\":\"fits\",\"verdict\":\"Proved\",\"diagnostic_json\":null}");
    evidence.observe(.solve_variables, "{\"claim_index\":0,\"solution_index\":0,\"name\":\"other\",\"value_u64\":9}");
    evidence.observe(.solve_claims, "{\"claim_index\":1,\"name\":\"average\",\"verdict\":\"Refuted\",\"diagnostic_json\":null}");
    evidence.observe(.solve_variables, "{\"claim_index\":1,\"solution_index\":0,\"name\":\"lo\",\"value_u64\":1}");
    evidence.observe(.solve_variables, "{\"claim_index\":1,\"solution_index\":0,\"name\":\"hi\",\"value_u64\":\"18446744073709551615\"}");
    evidence.observe(.solve_variables, "{\"claim_index\":1,\"solution_index\":1,\"name\":\"hi\",\"value_u64\":\"7\"}");
    try std.testing.expectEqualStrings("the claim \"average\" is false", evidence.why.?);
    try std.testing.expectEqualStrings("lo = 1, hi = 18446744073709551615", evidence.input().?);
}

test "a verdict is one line, then the reason and the input" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("parser: passed\n", try format(a, "parser", .passed, null, "ab"));
    try std.testing.expectEqualStrings("it's: failed\n  too long\n  input: {\n      a: 1 }\n", try format(a, "it's", .failed, "too long", "{\n  a: 1 }\n"));
    const long = try a.alloc(u8, max_input + 1);
    @memset(long, 'x');
    try std.testing.expect(std.mem.endsWith(u8, try format(a, "p", .failed, "r", long), "xx ...\n"));
}

test "a reason has no codes, measurements or paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { ?[]const u8, []const u8, []const u8 }{
        .{ "roc_crash", "[roc crashed] too long", "too long" },
        .{ "assertion", "[roc expect failed] a == b", "expect failed: a == b" },
        .{ "performance_budget", "[roc-star budget exceeded] allocs: measured 12 (3-byte input), budget 5 (--max-allocs=5, command line)", "allocs is over its budget of 5" },
        .{ "performance_budget", "[roc-star budget exceeded] allocs per byte: measured 2.5 (80 over 3 bytes charged at the per-byte floor), budget 1 (--max-allocs-per-byte=1, command line)", "allocs per byte is over its budget of 1" },
        .{ "performance_budget", "[roc-star budget exceeded] growth of allocs: the worst input of each size grows as size^2.01 (r2 0.99, 9 size classes), claimed at most size^1.00 (--max-growth=allocs:1); witness x", "allocs grows faster than its limit of size^1.00" },
        .{ "unknown", "[roc-star crash probe] \"empty list\" did not crash", "crash contract \"empty list\" did not crash" },
        .{ "leak", "[roc-star leak] 3 allocation(s) from this input were never freed", "memory allocated for the input was never freed" },
        .{ "infrastructure_error", "roc-star: CannotReadFile", "CannotReadFile" },
        .{ null, "", "the target rejected the input" },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case[2], try reason(a, case[0], &.{case[1]}));
}
