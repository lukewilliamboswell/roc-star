//! Says in one plain sentence why a suite target failed, or why it did not
//! run. The words come from what the recording holds: the app's own crash
//! message, the rule or claim that broke, the budget or limit exceeded.
const std = @import("std");
const db = @import("report_db.zig");
const Allocator = std.mem.Allocator;
const print = std.fmt.allocPrint;

/// What the log of one failing input says.
pub const Finding = struct {
    message: []const u8,
    /// `message` without a measured value, which can differ from run to run.
    /// Null when `message` holds none.
    steady: ?[]const u8 = null,
    contract_expected: ?[]const u8 = null,
    contract_actual: ?[]const u8 = null,
    budget_metric: ?[]const u8 = null,
    budget_limit: ?f64 = null,
    budget_value: ?f64 = null,
};

/// Read a failing input's `kind` and the marked lines of its log.
pub fn finding(a: Allocator, kind: []const u8, messages: []const []const u8) !Finding {
    if (is(kind, "roc_crash") or is(kind, "unknown")) {
        if (try contract(a, messages)) |found| return found;
        if (after(messages, "[roc crashed] ")) |text| return .{ .message = text };
    }
    if (is(kind, "assertion")) if (after(messages, "[roc expect failed] ")) |text| return .{ .message = try print(a, "Expect failed: {s}", .{text}) };
    if (is(kind, "performance_budget")) if (after(messages, "[roc-star budget exceeded] ")) |text| return budget(a, text);
    if (is(kind, "leak")) return .{ .message = "Memory allocated for this input was never freed" };
    if (is(kind, "timeout")) return .{ .message = "This input used more processor time than the limit" };
    if (is(kind, "oom") and after(messages, "[roc-star out of memory] ") != null) return .{ .message = "The program ran out of memory" };
    if (is(kind, "oom")) return .{ .message = "This input used more memory than the limit" };
    if (is(kind, "trace_violation")) return .{ .message = "A trace rule does not hold" };
    if (is(kind, "invalid_observation")) return .{ .message = "The measurements of this input are incomplete or invalid" };
    if (is(kind, "native_crash")) return .{ .message = "The program was stopped by a native crash" };
    if (after(messages, "roc-star: ")) |text| return .{ .message = plain(a, text) };
    if (messages.len > 0) return .{ .message = plain(a, messages[0]) };
    return .{ .message = "The program ended without saying why" };
}

/// `[roc-star crash probe] "TAG" crashed with wrong message: ACTUAL` and then
/// `[roc crashed] crash contract "TAG" ... (expected substring "EXPECTED")`.
fn contract(a: Allocator, messages: []const []const u8) !?Finding {
    const said = after(messages, "[roc crashed] crash contract ") orelse return null;
    const middle = "\" crashed with wrong message (expected substring \"";
    if (said.len > 0 and said[0] == '"') if (std.mem.indexOf(u8, said, middle)) |at| if (std.mem.endsWith(u8, said, "\")")) {
        const tag = said[1..at];
        const expected = said[at + middle.len .. said.len - 2];
        const start = try print(a, "[roc-star crash probe] \"{s}\" crashed with wrong message: ", .{tag});
        const actual = after(messages, start) orelse "";
        return .{
            .message = try print(a, "Crash contract `{s}` expected a message with \"{s}\" and got \"{s}\"", .{ tag, expected, actual }),
            .contract_expected = expected,
            .contract_actual = actual,
        };
    };
    if (std.mem.endsWith(u8, said, "\" did not crash") and said[0] == '"') return .{
        .message = try print(a, "Crash contract `{s}` expected a crash and nothing crashed", .{said[1 .. said.len - "\" did not crash".len]}),
        .contract_expected = "a crash",
        .contract_actual = "no crash",
    };
    return .{ .message = try print(a, "Crash contract {s}", .{said}) };
}

/// `METRIC: measured N (...), budget LIMIT (...)`, or a claimed growth.
fn budget(a: Allocator, text: []const u8) !Finding {
    if (std.mem.startsWith(u8, text, "growth of ")) {
        const metric = text["growth of ".len .. std.mem.indexOfScalar(u8, text, ':') orelse text.len];
        const claimed = " claimed at most ";
        const at = std.mem.indexOf(u8, text, claimed) orelse return .{ .message = try print(a, "`{s}` grows faster than its limit", .{metric}), .budget_metric = metric };
        return .{ .message = try print(a, "`{s}` grows faster than its limit of {s}", .{ metric, untilSpace(text[at + claimed.len ..]) }), .budget_metric = metric };
    }
    const measured = ": measured ";
    const at = std.mem.indexOf(u8, text, measured) orelse return .{ .message = "A cost is over its budget" };
    const metric = text[0..at];
    const value = untilSpace(text[at + measured.len ..]);
    const limit_mark = "), budget ";
    const limit = if (std.mem.indexOf(u8, text, limit_mark)) |l| untilSpace(text[l + limit_mark.len ..]) else return .{ .message = try print(a, "`{s}` is over its budget", .{metric}), .budget_metric = metric };
    return .{
        .message = try print(a, "`{s}` is {s}, over its budget of {s}", .{ metric, value, limit }),
        .steady = try print(a, "`{s}` is over its budget of {s}", .{ metric, limit }),
        .budget_metric = metric,
        .budget_limit = std.fmt.parseFloat(f64, limit) catch null,
        .budget_value = std.fmt.parseFloat(f64, value) catch null,
    };
}

/// The first rule of a recorded trace that did not hold.
pub fn brokenTraceRule(a: Allocator, trace: ?std.json.Value) !?[]const u8 {
    const all = member(trace orelse return null, "rules") orelse return null;
    if (all != .array) return null;
    for (all.array.items) |one| {
        const passed = member(one, "passed") orelse continue;
        if (passed != .bool or passed.bool) continue;
        return try traceRule(a, textOf(one, "kind"), textOf(one, "a"), textOf(one, "b"), countOf(one, "expected"), countOf(one, "observed_a"));
    }
    return null;
}

fn member(value: std.json.Value, key: []const u8) ?std.json.Value {
    return if (value == .object) value.object.get(key) else null;
}

fn textOf(value: std.json.Value, key: []const u8) []const u8 {
    const found = member(value, key) orelse return "";
    return if (found == .string) found.string else "";
}

fn countOf(value: std.json.Value, key: []const u8) i64 {
    const found = member(value, key) orelse return 0;
    return if (found == .integer) found.integer else 0;
}

/// A trace rule that did not hold, from what it wants and what it saw.
pub fn traceRule(a: Allocator, kind: []const u8, first: []const u8, second: []const u8, expected: i64, seen: i64) ![]const u8 {
    if (is(kind, "before")) return print(a, "Trace rule: `{s}` must come before `{s}`", .{ first, second });
    if (is(kind, "count")) return print(a, "Trace rule: `{s}` must happen {d} {s} and happened {d}", .{ first, expected, if (expected == 1) "time" else "times", seen });
    if (is(kind, "forbidden")) return print(a, "Trace rule: `{s}` must not happen", .{first});
    return "A trace rule does not hold";
}

/// Why the recorded target failed, went undecided or did not run; null when it
/// passed.
pub fn target(a: Allocator, d: db.Database, id: i64) !?[]const u8 {
    const row = try d.prepare("SELECT kind,status,summary_line FROM targets WHERE target_id=?1");
    defer row.finalize();
    try row.bindInt(1, id);
    if (try row.step() != .row) return null;
    const kind = try copy(a, row, 0);
    const status = try copy(a, row, 1);
    const summary = try copy(a, row, 2);
    if (is(status, "nothing_to_check")) return if (summary.len == 0 or is(summary, status)) "It had nothing to check" else summary;
    const errored = is(status, "error");
    if (!errored and !is(status, "finding") and !is(status, "inconclusive")) return null;
    if (std.mem.endsWith(u8, kind, "_mutants")) if (try mutants(a, d, id)) |why| return why;
    if (!errored) {
        if (is(kind, "solve")) if (try solve(a, d, id)) |why| return why;
        if (is(kind, "model_explore")) if (try model(a, d, id)) |why| return why;
        if (is(kind, "fuzz")) if (try fuzz(a, d, id)) |why| return why;
        if (std.mem.startsWith(u8, kind, "bench_")) if (try bench(a, d, id)) |why| return why;
    }
    const said = if (is(summary, status)) "" else plain(a, summary);
    if (errored) {
        if (said.len == 0 and is(kind, "solve")) if (try solve(a, d, id)) |why| return why;
        if (said.len == 0) return "Did not run to the end, and its worker did not say why";
        if (is(kind, "profile") and std.mem.startsWith(u8, summary, "[roc crashed] ")) return try print(a, "Not profiled: an input crashed with \"{s}\"", .{said});
        return try print(a, "Did not run to the end: {s}", .{said});
    }
    if (said.len > 0 and !std.mem.startsWith(u8, said, "Report: ")) return said;
    return if (is(status, "inconclusive")) "The evidence is incomplete, so nothing is decided" else "The run failed without saying why";
}

/// An input is also given as a signed number where its claim reads one.
fn solve(a: Allocator, d: db.Database, id: i64) !?[]const u8 {
    const row = try d.prepare(
        \\SELECT name,verdict,error_message,json_extract(diagnostic_json,'$.summary'),conflict_budget,
        \\ (SELECT group_concat(v.name || ' = ' || CASE WHEN v.sort='flag' THEN iif(v.value_u64='0','false','true') ELSE v.value_u64 || iif(v.signed_i64<0 AND EXISTS(SELECT 1 FROM solve_eval_nodes n WHERE n.claim_id=c.claim_id AND n.solution_index=0 AND substr(n.op_name,1,7)='signed_'),' (' || v.signed_i64 || ' if signed)','') END,', ' ORDER BY v.var_order)
        \\  FROM solve_variables v WHERE v.claim_id=c.claim_id AND v.solution_index=0 AND v.value_u64 IS NOT NULL)
        \\FROM solve_claims c WHERE target_id=?1
        \\ORDER BY CASE verdict WHEN 'Disagreement' THEN -1 WHEN 'InvalidProof' THEN -1 WHEN 'Refuted' THEN 0 WHEN 'Crashes' THEN 0 WHEN 'Vacuous' THEN 1 WHEN 'GaveUp' THEN 3 WHEN 'Incomplete' THEN 3 ELSE 2 END,claim_id
    );
    defer row.finalize();
    try row.bindInt(1, id);
    while (try row.step() == .row) {
        const name = try copy(a, row, 0);
        const verdict = try copy(a, row, 1);
        const failed = try copy(a, row, 2);
        const said = try copy(a, row, 3);
        const values = try copy(a, row, 5);
        if (try claim(a, verdict, name, values, failed, try copy(a, row, 4))) |why| {
            if (!is(verdict, "Refuted") and !is(verdict, "Crashes")) return why;
            return try withCompiled(a, d, id, why);
        }
        if (said.len > 0) return said;
    }
    return null;
}

/// A failed proof, with what the compiled function did on the same input.
fn withCompiled(a: Allocator, d: db.Database, id: i64, why: []const u8) ![]const u8 {
    const note = try d.prepare("SELECT code,message FROM worker_notes WHERE target_id=?1 AND code IN ('solve_compiled_fails','solve_copy_differs','solve_compiled_untried') ORDER BY note_id DESC LIMIT 1");
    defer note.finalize();
    try note.bindInt(1, id);
    if (try note.step() != .row) return why;
    return try compiled(a, why, try copy(a, note, 0), try copy(a, note, 1));
}

/// `why` a proof failed, followed or replaced by what the compiled function did.
pub fn compiled(a: Allocator, why: []const u8, code: []const u8, message: []const u8) ![]const u8 {
    if (is(code, "solve_copy_differs")) return message;
    return try print(a, "{s}. {s}", .{ why, message });
}

pub fn aboutCompiled(code: []const u8) bool {
    return is(code, "solve_copy_differs") or is(code, "solve_compiled_fails") or is(code, "solve_compiled_untried");
}

/// Why a claim with this verdict did not pass, or null when its verdict does
/// not say. `values` refute it, and are empty when they are shown elsewhere.
pub fn claim(a: Allocator, verdict: []const u8, name: []const u8, values: []const u8, failed: []const u8, conflicts: []const u8) !?[]const u8 {
    if (is(verdict, "Refuted")) return if (values.len > 0) try print(a, "Claim `{s}` is false for {s}", .{ name, values }) else try print(a, "Claim `{s}` is false", .{name});
    if (is(verdict, "Crashes")) return if (values.len > 0) try print(a, "Claim `{s}` crashes for {s}", .{ name, values }) else try print(a, "Claim `{s}` crashes", .{name});
    if (is(verdict, "Vacuous")) return try print(a, "Claim `{s}` says nothing, because its assumptions cannot all be true", .{name});
    if (is(verdict, "Disagreement")) return try print(a, "The answer for claim `{s}` did not hold when the claim was evaluated on real values. This is a fault in roc-star, not in your program", .{name});
    if (is(verdict, "InvalidProof")) return try print(a, "The proof of claim `{s}` failed an independent check. This is a fault in roc-star, not in your program", .{name});
    if (failed.len > 0) return try print(a, "Claim `{s}` was not checked: {s}", .{ name, plain(a, failed) });
    if (is(verdict, "Incomplete")) return try print(a, "Claim `{s}` was not broken, but its assumptions could not all be checked", .{name});
    if (is(verdict, "GaveUp")) return try print(a, "Claim `{s}` was not decided within its budget of {s} conflicts", .{ name, conflicts });
    return null;
}

fn model(a: Allocator, d: db.Database, id: i64) !?[]const u8 {
    const run = try d.prepare(
        \\SELECT verdict,
        \\ (SELECT max(step_idx) FROM model_trace_steps s WHERE s.target_id=m.target_id AND trace_purpose='counterexample'),
        \\ coalesce(total_steps,-1),coalesce(max_depth_reached,-1)
        \\FROM model_runs m WHERE target_id=?1
    );
    defer run.finalize();
    try run.bindInt(1, id);
    if (try run.step() != .row) return null;
    const verdict = try copy(a, run, 0);
    const steps: ?i64 = if (run.column(1) == .integer) run.column(1).integer else null;
    // The summary line holds the app's message.
    if (is(verdict, "Crashed")) return null;
    const rules = try d.prepare(
        \\SELECT name,verdict,rule_kind FROM model_rules WHERE target_id=?1 AND (blamed<>0 OR verdict NOT IN ('held','reached','bounded','conditional','unchecked'))
        \\ORDER BY CASE verdict WHEN 'unreached' THEN 1 WHEN 'unreached_bounded' THEN 2 WHEN 'vacuous' THEN 3 ELSE 0 END,rule_id
    );
    defer rules.finalize();
    try rules.bindInt(1, id);
    if (try rules.step() == .row) {
        return try rule(a, try copy(a, rules, 1), try copy(a, rules, 0), steps);
    }
    if (is(verdict, "Deadlock")) return try deadlock(a, steps);
    return idle(verdict, run.column(2).integer, run.column(3).integer);
}

/// What never happened in a model, or null when this does not say. A count is
/// negative when the run has none: a bounded solver run counts no steps.
pub fn idle(verdict: []const u8, steps: i64, depth: i64) ?[]const u8 {
    if (is(verdict, "VacuousAction")) return "An action can never happen: no state that the rules allow satisfies its guard";
    if (steps == 0 or (steps < 0 and depth == 0 and (is(verdict, "Vacuous") or is(verdict, "Holds")))) return "No step was taken, so no rule was tested";
    return null;
}

/// Why a rule with this verdict did not hold.
pub fn rule(a: Allocator, said: []const u8, name: []const u8, steps: ?i64) ![]const u8 {
    if (is(said, "unreached")) return try print(a, "Goal `{s}` is out of reach: no state the machine can get to satisfies it", .{name});
    if (is(said, "unreached_bounded")) return try print(a, "Goal `{s}` was not reached, and the search did not cover every state", .{name});
    if (is(said, "vacuous")) return try print(a, "Rule `{s}` was not tested, because its trigger never held", .{name});
    if (is(said, "stranded")) return try print(a, "A run can get to a state from which `{s}` is out of reach", .{name});
    if (is(said, "unfulfilled")) return try print(a, "A run can go on for ever without `{s}`", .{name});
    return try print(a, "Rule `{s}` is broken{s}", .{ name, try afterSteps(a, steps) });
}

pub fn deadlock(a: Allocator, steps: ?i64) ![]const u8 {
    return try print(a, "The machine is stuck{s}: no event is possible and the state is not at rest", .{try afterSteps(a, steps)});
}

fn afterSteps(a: Allocator, steps: ?i64) ![]const u8 {
    const count = steps orelse return "";
    return try print(a, " after {d} {s}", .{ count, if (count == 1) "step" else "steps" });
}

/// Why some mutants are neither killed nor survived, in one line.
fn undecided(a: Allocator, count: i64, total: i64, first: []const u8, why: []const u8) !?[]const u8 {
    // A model that ended at a limit has only the name of its extent.
    if (count == 0) return null;
    const line = if (is(why, "Bounded") or is(why, "Conditional")) "its search did not cover every state" else if (is(why, "Vacuous")) "nothing happened that its rules could test" else why;
    if (count == 1) return try print(a, "The mutant `{s}` is undecided{s}{s}", .{ first, if (line.len > 0) ": " else "", line });
    return try print(a, "{d} of {d} mutants are undecided, the first `{s}`{s}{s}", .{ count, total, first, if (line.len > 0) ": " else "", line });
}

/// The code of the note that says how the property without a mutant fails.
pub const original_fails = "mutants_original_fails";

fn mutants(a: Allocator, d: db.Database, id: i64) !?[]const u8 {
    // A bug in the program itself comes before what its mutants show.
    if (try lookup(a, d, "SELECT message FROM worker_notes WHERE target_id=?1 AND code='" ++ original_fails ++ "' LIMIT 1", id)) |message| return message;
    const row = try d.prepare(
        \\SELECT baseline_ok,baseline_status,survived_mutants,errored_mutants,total_mutants,
        \\ (SELECT name FROM mutant_results r WHERE r.target_id=s.target_id AND outcome='Survived' ORDER BY slot LIMIT 1),
        \\ (SELECT error_message FROM mutant_results r WHERE r.target_id=s.target_id AND outcome='Error' ORDER BY slot LIMIT 1),
        \\ (SELECT count(*) FROM mutant_results r WHERE r.target_id=s.target_id AND outcome='NotTried'),
        \\ (SELECT count(*) FROM mutant_results r WHERE r.target_id=s.target_id AND outcome IN ('Inconclusive','BoundedMiss')),
        \\ (SELECT name FROM mutant_results r WHERE r.target_id=s.target_id AND outcome IN ('Inconclusive','BoundedMiss') ORDER BY slot LIMIT 1),
        \\ (SELECT error_message FROM mutant_results r WHERE r.target_id=s.target_id AND outcome IN ('Inconclusive','BoundedMiss') ORDER BY slot LIMIT 1)
        \\FROM mutant_summaries s WHERE target_id=?1
    );
    defer row.finalize();
    try row.bindInt(1, id);
    if (try row.step() != .row) return null;
    const total = row.column(4).integer;
    if (row.column(0).integer == 0) return try print(a, "No mutant was tried, because the checks do not pass without one ({s})", .{try copy(a, row, 1)});
    const survived = row.column(2).integer;
    if (survived == 1) return try print(a, "No check noticed the mutant `{s}`", .{try copy(a, row, 5)});
    if (survived > 1) return try print(a, "No check noticed {d} of {d} mutants, the first `{s}`", .{ survived, total, try copy(a, row, 5) });
    const not_tried = row.column(7).integer;
    const errored = row.column(3).integer - not_tried;
    if (errored == 0 and not_tried == 0) return try undecided(a, row.column(8).integer, total, try copy(a, row, 9), plain(a, try copy(a, row, 10)));
    if (errored == 0) return try print(a, "{d} of {d} mutants were not tried: they declare no example and there is no saved input; add an example, or build with `--fuzz` to search for one", .{ not_tried, total });
    const why = plain(a, try copy(a, row, 6));
    return try print(a, "{d} of {d} mutants did not run to the end{s}{s}", .{ errored, total, if (why.len > 0) ": " else "", why });
}

fn fuzz(a: Allocator, d: db.Database, id: i64) !?[]const u8 {
    // Before 0.12 a finding held only its kind, and the summary line the words.
    if (try lookup(a, d, "SELECT iif(message=finding_kind,'',message) FROM fuzz_findings WHERE target_id=?1 ORDER BY finding_id LIMIT 1", id)) |message| return if (message.len > 0) message else null;
    if (try lookup(a, d, "SELECT name FROM fuzz_examples WHERE target_id=?1 AND outcome NOT IN ('passed','undecided','stopped','error') ORDER BY example_id LIMIT 1", id)) |name| return try print(a, "Example `{s}` was rejected", .{name});
    if (try lookup(a, d, "SELECT name FROM fuzz_examples WHERE target_id=?1 AND outcome='undecided' ORDER BY example_id LIMIT 1", id)) |name| return try print(a, "The search for hidden steps in example `{s}` reached a limit, so it was not decided", .{name});
    if (try lookup(a, d, "SELECT DISTINCT e.name FROM fuzz_regions r JOIN fuzz_examples e USING(example_id) WHERE r.target_id=?1 AND r.baseline_status='exceeded' LIMIT 1", id)) |name| return try print(a, "Example `{s}` allocates more than its accepted baseline", .{name});
    if (try lookup(a, d, "SELECT name FROM fuzz_goals WHERE target_id=?1 AND required=1 AND reached=0 ORDER BY goal_id LIMIT 1", id)) |name| return try print(a, "Goal `{s}` was never reached", .{name});
    return null;
}

fn bench(a: Allocator, d: db.Database, id: i64) !?[]const u8 {
    const failed = try d.prepare("SELECT label,failed_reason FROM bench_cases WHERE target_id=?1 AND probe_seq=0 AND failed_reason IS NOT NULL ORDER BY failed_reason LIKE '%timed out after%' OR failed_reason LIKE '%stopped from outside: %' OR failed_reason LIKE '%ended without an answer: %',case_index LIMIT 1");
    defer failed.finalize();
    try failed.bindInt(1, id);
    if (try failed.step() == .row) return try benchCase(a, try copy(a, failed, 0), try copy(a, failed, 1));
    const over = try d.prepare("SELECT metric,class,max_growth_declared,axis_name FROM bench_growth_fits WHERE target_id=?1 AND max_growth_over=1 ORDER BY fit_id LIMIT 1");
    defer over.finalize();
    try over.bindInt(1, id);
    if (try over.step() != .row) return try lookup(a, d, "SELECT message FROM notes WHERE target_id=?1 AND code='max_growth_cannot_be_checked' LIMIT 1", id);
    return try growth(a, try copy(a, over, 0), try copy(a, over, 1), try copy(a, over, 3), try copy(a, over, 2));
}

/// `failed` is what the case's process left: where it was, its message, and
/// how it ended. After a crash's own message, the end adds nothing.
pub fn benchCase(a: Allocator, label: []const u8, failed: []const u8) ![]const u8 {
    for ([_][]const u8{ "timed out after ", "interrupted ", "not run: ", "stopped from outside: ", "ended without an answer: " }) |stopped| {
        if (std.mem.startsWith(u8, failed, stopped)) return try print(a, "Case `{s}` was not judged: {s}", .{ label, failed });
    }
    if (std.mem.indexOf(u8, failed, " instances were not judged: ") != null) return try print(a, "Case `{s}` was not judged: {s}", .{ label, failed });
    const in_setup = std.mem.startsWith(u8, failed, "in setup: ");
    var message = failed;
    for ([_][]const u8{ "in setup: ", "in run: " }) |where| {
        if (std.mem.startsWith(u8, message, where)) message = message[where.len..];
    }
    if (std.mem.startsWith(u8, message, "[roc crashed] ") or std.mem.startsWith(u8, message, "[roc expect failed] ")) {
        if (std.mem.endsWith(u8, message, ")")) if (std.mem.lastIndexOf(u8, message, " (")) |end| {
            message = message[0..end];
        };
    }
    return try print(a, "Case `{s}` failed{s}: {s}", .{ label, if (in_setup) " in setup" else "", plain(a, message) });
}

test "a crashed benchmark case is told in the crash's own words" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("Case `size 9` failed: too large", try benchCase(a, "size 9", "in run: [roc crashed] too large (exited with status 1)"));
    try std.testing.expectEqualStrings("Case `size 9` failed in setup: no (more) room", try benchCase(a, "size 9", "in setup: [roc crashed] no (more) room (exit code 1)"));
    try std.testing.expectEqualStrings("Case `size 9` was not judged: timed out after 5 s (--timeout)", try benchCase(a, "size 9", "timed out after 5 s (--timeout)"));
}

/// `class` is the fitted growth of `metric` along `axis`. Since 0.12 the time
/// is CPU time, and before it was wall time.
pub fn growth(a: Allocator, metric: []const u8, class: []const u8, axis: []const u8, limit: []const u8) ![]const u8 {
    const subject = if (is(metric, "ns")) "Time" else if (is(metric, "instructions")) "The instruction count" else try print(a, "`{s}`", .{metric});
    return try print(a, "{s} grows {s}, over the declared {s} limit", .{ subject, try growthWords(a, class, axis), limit });
}

/// How a cost grows with `axis`: `n^2.03 (quadratic)` is `quadratically with
/// size (n^2.03)`, and `n log n` is `as n log n with size`.
fn growthWords(a: Allocator, class: []const u8, axis: []const u8) ![]const u8 {
    const adverbs = .{ .{ "linear", "linearly" }, .{ "quadratic", "quadratically" }, .{ "cubic", "cubically" } };
    const open = std.mem.indexOf(u8, class, " (");
    const powered = open != null and std.mem.startsWith(u8, class, "n^") and std.mem.endsWith(u8, class, ")");
    const shape = if (powered) class[open.? + 2 .. class.len - 1] else class;
    inline for (adverbs) |pair| if (is(shape, pair[0])) {
        return if (powered) try print(a, "{s} with {s} ({s})", .{ pair[1], axis, class[0..open.?] }) else try print(a, "{s} with {s}", .{ pair[1], axis });
    };
    if (is(shape, "exponential") or std.mem.startsWith(u8, shape, "exponential: ")) return try print(a, "exponentially with {s}{s}", .{ axis, if (shape.len > "exponential".len) try print(a, " ({s})", .{shape["exponential: ".len..]}) else "" });
    if (std.mem.startsWith(u8, class, "faster than ") or std.mem.startsWith(u8, class, "between ")) return try print(a, "{s} with {s}", .{ class, axis });
    return try print(a, "as {s} with {s}", .{ class, axis });
}

/// The first line without the mark that says where it came from, and an error
/// name as words: `CannotReadLog` is `cannot read log`.
fn plain(a: Allocator, raw: []const u8) []const u8 {
    var line = std.mem.trim(u8, raw[0 .. std.mem.indexOfScalar(u8, raw, '\n') orelse raw.len], " \t\r");
    for ([_][]const u8{ "[roc crashed] ", "[roc expect failed] ", "roc-star: ", "roc-star profile: ", "roc-star bench: " }) |mark| {
        if (std.mem.startsWith(u8, line, mark)) line = line[mark.len..];
    }
    if (line.len < 2 or !std.ascii.isUpper(line[0]) or !std.ascii.isLower(line[1])) return line;
    var words: std.ArrayList(u8) = .empty;
    for (line, 0..) |c, i| {
        if (!std.ascii.isAlphanumeric(c)) return line;
        if (std.ascii.isUpper(c) and i > 0) words.append(a, ' ') catch return line;
        words.append(a, std.ascii.toLower(c)) catch return line;
    }
    return if (std.mem.indexOfScalar(u8, words.items, ' ') == null) line else words.items;
}

fn lookup(a: Allocator, d: db.Database, sql: [:0]const u8, id: i64) !?[]const u8 {
    const row = try d.prepare(sql);
    defer row.finalize();
    try row.bindInt(1, id);
    return if (try row.step() == .row) try copy(a, row, 0) else null;
}

fn copy(a: Allocator, row: db.Statement, column: usize) ![]const u8 {
    return switch (row.column(column)) {
        .text => |value| a.dupe(u8, value),
        .integer => |value| print(a, "{d}", .{value}),
        else => "",
    };
}

fn after(messages: []const []const u8, start: []const u8) ?[]const u8 {
    for (messages) |message| if (std.mem.startsWith(u8, message, start)) return std.mem.trim(u8, message[start.len..], " \r\n");
    return null;
}

fn untilSpace(value: []const u8) []const u8 {
    return value[0 .. std.mem.indexOfScalar(u8, value, ' ') orelse value.len];
}

fn is(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

test "a failing input's log gives the reason, the contract and the budget" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("row changed after split and join", (try finding(a, "roc_crash", &.{"[roc crashed] row changed after split and join"})).message);
    const wrong = try finding(a, "roc_crash", &.{ "[roc-star crash probe] \"rejects\" crashed with wrong message: list was empty", "[roc crashed] crash contract \"rejects\" crashed with wrong message (expected substring \"index out of range\")" });
    try std.testing.expectEqualStrings("Crash contract `rejects` expected a message with \"index out of range\" and got \"list was empty\"", wrong.message);
    try std.testing.expectEqualStrings("index out of range", wrong.contract_expected.?);
    try std.testing.expectEqualStrings("list was empty", wrong.contract_actual.?);
    const none = try finding(a, "roc_crash", &.{ "[roc-star crash probe] \"rejects\" did not crash", "[roc crashed] crash contract \"rejects\" did not crash" });
    try std.testing.expectEqualStrings("Crash contract `rejects` expected a crash and nothing crashed", none.message);
    const over = try finding(a, "performance_budget", &.{"[roc-star budget exceeded] alloc-bytes per byte: measured 98.5 (985 over 10 bytes charged at the per-byte floor), budget 64 (--max-alloc-bytes-per-byte=64, command line)"});
    try std.testing.expectEqualStrings("`alloc-bytes per byte` is 98.5, over its budget of 64", over.message);
    try std.testing.expectEqual(98.5, over.budget_value.?);
    try std.testing.expectEqual(64, over.budget_limit.?);
    try std.testing.expectEqualStrings("The program ended without saying why", (try finding(a, "unknown", &.{})).message);
}

test "reasons hold no marks or error names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("cannot read log", plain(a, "CannotReadLog"));
    try std.testing.expectEqualStrings("Target exceeded its deadline", plain(a, "Target exceeded its deadline"));
    try std.testing.expectEqualStrings("too large", plain(a, "[roc crashed] too large\n[roc-star bench] the case that failed"));
    try std.testing.expectEqualStrings("Time grows quadratically with size (n^2.03), over the declared Linear limit", try growth(a, "ns", "n^2.03 (quadratic)", "size", "Linear"));
    for ([_][2][]const u8{
        .{ "linear", "linearly with size" },
        .{ "n log n", "as n log n with size" },
        .{ "n^1.42 (super-linear)", "as n^1.42 (super-linear) with size" },
        .{ "between linear and n log n", "between linear and n log n with size" },
        .{ "exponential: about 1.20x per unit of size", "exponentially with size (about 1.20x per unit of size)" },
        .{ "faster than any fitted polynomial (at least n^6)", "faster than any fitted polynomial (at least n^6) with size" },
    }) |case| try std.testing.expectEqualStrings(case[1], try growthWords(a, case[0], "size"));
}
