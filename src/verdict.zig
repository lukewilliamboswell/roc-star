//! What a checking command says on stdout: `NAME: VERDICT`, then on failure
//! the reason and, when it is known, the input. The same run says the same
//! thing on every machine, so a script or a test can compare it exactly.
//! Paths, times and counts stay on stderr.

const std = @import("std");
const native = @import("native.zig");
const wire = @import("suite_wire.zig");
const reasons = @import("suite_reasons.zig");
const Allocator = std.mem.Allocator;

pub const Verdict = enum { passed, failed, inconclusive, @"error" };

/// A selected target that has no recorded input, and what would give it one.
pub const Nothing = struct { target: []const u8, reason: []const u8 };

/// What a command exits with when no selected target had anything to check.
/// Nothing failed, and nothing passed either.
pub const nothing_exit: u8 = 0;

/// What every output says in place of a verdict when no target has anything to
/// check. The dashboard uses the same words.
pub const Empty = enum {
    targets,
    /// Each of them is a trace target without a recording.
    recordings,

    pub fn text(empty: Empty) []const u8 {
        return switch (empty) {
            .targets => "NIL targets to check",
            .recordings => "No recording to replay",
        };
    }
};

pub fn formatNothing(arena: Allocator, empty: Empty, targets: []const Nothing) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "{s}\n", .{empty.text()});
    for (targets) |one| try out.print(arena, "  {s}: {s}\n", .{ one.target, one.reason });
    return out.items;
}

/// The line under the verdict of the targets that were checked.
pub fn formatUnchecked(arena: Allocator, targets: []const Nothing) ![]const u8 {
    if (targets.len == 0) return "";
    var out: std.ArrayList(u8) = .empty;
    for (targets, 0..) |one, i| try out.print(arena, "{s}{s}", .{ if (i == 0) "NIL to check: " else ", ", one.target });
    try out.append(arena, '\n');
    return out.items;
}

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

/// Write what `format` made to stdout.
pub fn say(text: []const u8) void {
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

/// Why an input failed, in the words that a recording keeps, except for a
/// measured value. `messages` are the failure lines of the run's log.
pub fn reason(arena: Allocator, kind: ?[]const u8, messages: []const []const u8) ![]const u8 {
    const found = try reasons.finding(arena, kind orelse return "The target rejected the input", messages);
    return found.steady orelse found.message;
}

fn is(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// Collects why a Solve or Model target did not pass, from the rows it sends
/// to a suite. A run outside a suite observes its own rows.
pub const Evidence = struct {
    arena: Allocator,
    /// Most telling last: a rule that broke says more than a note about the search.
    rank: u8 = 0,
    said: union(enum) { nothing, text: []const u8, rule: struct { verdict: []const u8, name: []const u8 }, deadlock } = .nothing,
    steps: ?i64 = null,
    trace: std.ArrayList(u8) = .empty,
    values: std.ArrayList(u8) = .empty,
    values_claim: i64 = -1,
    failed_claim: i64 = -1,
    /// What a passing model leaves open: where it can stop for good although no
    /// rule says whether it may, or the actions no run was found to take.
    not_judged: ?[]const u8 = null,

    pub fn observe(self: *Evidence, tag: wire.Tag, payload: []const u8) void {
        self.read(tag, payload) catch {};
    }

    fn read(self: *Evidence, tag: wire.Tag, payload: []const u8) !void {
        switch (tag) {
            .model_runs, .model_rules, .model_trace_steps, .solve_claims, .solve_variables, .worker_note => {},
            else => return,
        }
        const a = self.arena;
        const row = try std.json.parseFromSliceLeaky(std.json.Value, a, payload, .{ .allocate = .alloc_always });
        switch (tag) {
            .model_runs => if (is(string(row, "verdict"), "Deadlock"))
                self.because(3, .deadlock)
            else if (reasons.idle(string(row, "verdict"), number(row, "total_steps"), number(row, "max_depth_reached"))) |cause|
                self.because(if (is(string(row, "verdict"), "VacuousAction")) 6 else 1, .{ .text = cause }),
            .model_rules => {
                const rule = string(row, "verdict");
                const undecided = for ([_][]const u8{ "held", "reached", "bounded", "conditional", "unchecked" }) |one| {
                    if (is(rule, one)) break true;
                } else false;
                if (undecided and !flagged(row, "blamed")) return;
                const rank: u8 = if (is(rule, "unreached")) 5 else if (is(rule, "unreached_bounded")) 4 else if (is(rule, "vacuous")) 3 else 6;
                self.because(rank, .{ .rule = .{ .verdict = rule, .name = string(row, "name") } });
            },
            .model_trace_steps => {
                if (!is(string(row, "trace_purpose"), "counterexample")) return;
                self.steps = @max(self.steps orelse 0, number(row, "step_idx"));
                const event = string(row, "event_name");
                if (event.len > 0) try self.trace.print(a, "{s}{s}", .{ if (self.trace.items.len == 0) "" else ", ", event });
            },
            .solve_claims => {
                const name = string(row, "name");
                const said = string(row, "verdict");
                const rank: u8 = if (is(said, "Refuted")) 6 else if (is(said, "Vacuous")) 5 else if (is(said, "GaveUp") or is(said, "Incomplete")) 3 else 4;
                const conflicts = try std.fmt.allocPrint(a, "{d}", .{number(row, "conflict_budget")});
                const cause = try reasons.claim(a, said, name, "", string(row, "error_message"), conflicts) orelse
                    (if (row.object.get("diagnostic_json")) |found| (if (found == .object and string(found, "summary").len > 0) string(found, "summary") else return) else return);
                if (rank > self.rank) self.failed_claim = number(row, "claim_index");
                self.because(rank, .{ .text = cause });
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
            .worker_note => if (reasons.aboutCompiled(string(row, "code"))) {
                if (self.said == .text) self.said = .{ .text = try reasons.compiled(a, self.said.text, string(row, "code"), string(row, "message")) };
            } else {
                if (is(string(row, "severity"), "error")) self.because(2, .{ .text = string(row, "message") });
                if (is(string(row, "code"), "resting_state") or is(string(row, "code"), "action_not_reached")) self.not_judged = string(row, "message");
            },
            else => unreachable,
        }
    }

    fn because(self: *Evidence, rank: u8, said: @FieldType(Evidence, "said")) void {
        if (rank <= self.rank) return; // The first of equals.
        self.rank = rank;
        self.said = said;
    }

    pub fn why(self: *const Evidence) ?[]const u8 {
        return switch (self.said) {
            .nothing => null,
            .text => |text| text,
            .rule => |rule| reasons.rule(self.arena, rule.verdict, rule.name, self.steps) catch null,
            .deadlock => reasons.deadlock(self.arena, self.steps) catch null,
        };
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

fn flagged(row: std.json.Value, key: []const u8) bool {
    const value = (if (row == .object) row.object.get(key) else null) orelse return false;
    return if (value == .bool) value.bool else value == .integer and value.integer != 0;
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
    evidence.observe(.model_trace_steps, "{\"trace_purpose\":\"counterexample\",\"step_idx\":0,\"event_name\":null}");
    evidence.observe(.model_trace_steps, "{\"trace_purpose\":\"counterexample\",\"step_idx\":1,\"event_name\":\"Add(2)\"}");
    evidence.observe(.model_trace_steps, "{\"trace_purpose\":\"counterexample\",\"step_idx\":2,\"event_name\":\"Up\"}");
    evidence.observe(.model_trace_steps, "{\"trace_purpose\":\"goal_witness\",\"event_name\":\"Other\"}");
    evidence.observe(.model_rules, "{\"name\":\"n is small\",\"verdict\":\"violated\"}");
    try std.testing.expectEqualStrings("Rule `n is small` is broken after 2 steps", evidence.why().?);
    try std.testing.expectEqualStrings("[Add(2), Up]", evidence.input().?);
}

test "evidence of a model in which nothing happened says what never did" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var evidence: Evidence = .{ .arena = arena.allocator() };
    evidence.observe(.model_runs, "{\"verdict\":\"Vacuous\",\"total_steps\":0}");
    try std.testing.expectEqualStrings("No step was taken, so no rule was tested", evidence.why().?);
    evidence.observe(.model_rules, "{\"name\":\"answered\",\"verdict\":\"vacuous\"}");
    try std.testing.expectEqualStrings("Rule `answered` was not tested, because its trigger never held", evidence.why().?);
    evidence.observe(.model_rules, "{\"name\":\"n is small\",\"verdict\":\"violated\"}");
    try std.testing.expectEqualStrings("Rule `n is small` is broken", evidence.why().?);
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
    try std.testing.expectEqualStrings("Claim `average` is false", evidence.why().?);
    try std.testing.expectEqualStrings("lo = 1, hi = 18446744073709551615", evidence.input().?);
}

test "a failed proof says what the compiled function did" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][2][]const u8{
        .{ "solve_compiled_fails", "Claim `average` crashes. It ran" },
        .{ "solve_copy_differs", "It ran" },
        .{ "solve_values_tried", "Claim `average` crashes" },
    }) |case| {
        var evidence: Evidence = .{ .arena = arena.allocator() };
        evidence.observe(.solve_claims, "{\"claim_index\":0,\"name\":\"average\",\"verdict\":\"Crashes\",\"diagnostic_json\":null}");
        evidence.observe(.worker_note, try std.fmt.allocPrint(arena.allocator(), "{{\"severity\":\"info\",\"code\":\"{s}\",\"message\":\"It ran\"}}", .{case[0]}));
        try std.testing.expectEqualStrings(case[1], evidence.why().?);
    }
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
        .{ "assertion", "[roc expect failed] a == b", "Expect failed: a == b" },
        .{ "performance_budget", "[roc-star budget exceeded] allocs: measured 12 (3-byte input), budget 5 (--max-allocs=5, command line)", "`allocs` is over its budget of 5" },
        .{ "performance_budget", "[roc-star budget exceeded] allocs per byte: measured 2.5 (80 over 3 bytes charged at the per-byte floor), budget 1 (--max-allocs-per-byte=1, command line)", "`allocs per byte` is over its budget of 1" },
        .{ "performance_budget", "[roc-star budget exceeded] growth of allocs: the worst input of each size grows as size^2.01 (r2 0.99, 9 size classes), claimed at most size^1.00 (--max-growth=allocs:1); witness x", "`allocs` grows faster than its limit of size^1.00" },
        .{ "unknown", "[roc crashed] crash contract \"empty list\" did not crash", "Crash contract `empty list` expected a crash and nothing crashed" },
        .{ "leak", "[roc-star leak] 3 allocation(s) from this input were never freed", "Memory allocated for this input was never freed" },
        .{ "infrastructure_error", "roc-star: CannotReadFile", "cannot read file" },
        .{ null, "", "The target rejected the input" },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case[2], try reason(a, case[0], &.{case[1]}));
}
