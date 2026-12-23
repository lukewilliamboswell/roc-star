//! Verify the recording of tests/dashboard/checks.roc, whose failures are known.
//! Every rule is checked before it exits, so one run lists all that is wrong.
//! No fact depends on how busy the machine is. A growth limit is judged only
//! where instructions are counted. A time of this --fuzz build is never judged,
//! and then the recording must say so. How a limit is judged and shown is
//! tested on made-up measurements, in src/perf and report/app/specs.
const std = @import("std");
const report_db = @import("report_db");

const Database = report_db.Database;

/// One fact about the recording. The query gives one value; null means NULL.
const Rule = struct { target: []const u8, about: []const u8, sql: [:0]const u8, expected: ?[]const u8 };

fn rule(target: []const u8, about: []const u8, sql: [:0]const u8, expected: ?[]const u8) Rule {
    return .{ .target = target, .about = about, .sql = sql, .expected = expected };
}

/// The status of one target.
fn status(comptime kind: []const u8, comptime name: []const u8, expected: []const u8) Rule {
    return rule(kind ++ " \"" ++ name ++ "\"", "status", "SELECT status FROM targets WHERE kind='" ++ kind ++ "' AND name=" ++ quote(name), expected);
}

/// A text the recorded reason must contain.
fn reason(comptime kind: []const u8, comptime name: []const u8, comptime words: []const u8) Rule {
    return rule(kind ++ " \"" ++ name ++ "\"", "failure_reason names \"" ++ words ++ "\"", "SELECT instr(lower(coalesce(failure_reason,'')), lower(" ++ quote(words) ++ "))>0 FROM targets WHERE kind='" ++ kind ++ "' AND name=" ++ quote(name), "1");
}

fn of(comptime table: []const u8, comptime column: []const u8, comptime name: []const u8, comptime rest: []const u8) [:0]const u8 {
    return "SELECT x." ++ column ++ " FROM " ++ table ++ " x JOIN targets t USING(target_id) WHERE t.name=" ++ quote(name) ++ rest;
}

fn quote(comptime text: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(1_000_000);
        var out: []const u8 = "'";
        for (text) |byte| out = out ++ (if (byte == '\'') "''" else &[_]u8{byte});
        return out ++ "'";
    }
}

/// The app's modules. Everything else is the platform or a package.
const app_modules = "('checks','Engine')";

const rules = blk: {
    @setEvalBranchQuota(1_000_000);
    break :blk [_]Rule{
        rule("recording", "integrity", "PRAGMA integrity_check", "ok"),
        rule("recording", "foreign keys that do not resolve", "SELECT count(*) FROM pragma_foreign_key_check", "0"),
        rule("recording", "it is standalone", "PRAGMA journal_mode", "delete"),
        rule("recording", "status, with one profile that could not run", "SELECT status FROM run_meta WHERE finished_at_utc IS NOT NULL", "error"),

        // Every status, and a sentence for each failure.
        status("solve", "twice a half is no larger", "verified"),
        status("solve", "every byte is below 200", "finding"),
        status("solve", "some bytes below 100", "verified"),
        status("solve", "two bytes add up to a byte", "finding"),
        status("solve", "claims that compare a byte", "finding"),
        status("model_explore", "one worker holds the lock", "verified"),
        status("model_explore", "two workers race", "finding"),
        status("model_explore", "count to six", "inconclusive"),
        status("model_explore", "count four states", "inconclusive"),
        status("model_mutants", "rules catch a race", "verified"),
        status("model_mutants", "rules miss a slow leaver", "finding"),
        status("fuzz", "tidy is stable", "verified"),
        status("fuzz", "the parser's crash", "finding"),
        status("fuzz", "search finds the magic", "finding"),
        status("fuzz", "the wrong crash", "finding"),
        status("fuzz", "tidy within one allocation", "finding"),
        status("fuzz", "a worker records its steps", "verified"),
        status("fuzz", "the recorded lock", "nothing_to_check"),
        status("fuzz_mutants", "tidy catches a parser crash", "verified"),
        status("profile", "tidy is stable", "verified"),
        status("profile", "the parser's crash", "error"),
        status("bench_workload", "count marks", "verified"),
        rule("targets", "failures without a reason", "SELECT group_concat(kind || ' \"' || name || '\"', ', ') FROM targets WHERE status IN ('finding','error') AND coalesce(trim(failure_reason),'')=''", null),
        rule("targets", "checks that did not fail and have a reason", "SELECT group_concat(kind || ' \"' || name || '\"', ', ') FROM targets WHERE status IN ('verified','improved') AND failure_reason IS NOT NULL", null),
        rule("targets", "reasons that only name a file or a stage", "SELECT group_concat(kind || ' \"' || name || '\"', ', ') FROM targets WHERE failure_reason IN ('finding','error') OR failure_reason LIKE 'Report:%' OR failure_reason LIKE 'bench: measuring%' OR failure_reason LIKE 'Example %failed'", null),
        reason("solve", "every byte is below 200", "200"),
        reason("solve", "two bytes add up to a byte", "crashes for input_2 = "),
        // A signed reading is worth a word only where the claim makes one.
        rule("solve \"every byte is below 200\"", "its reason says nothing about signed numbers", "SELECT failure_reason LIKE '%signed%' FROM targets WHERE name='every byte is below 200'", "0"),
        reason("model_explore", "two workers race", "at most one worker holds the lock"),
        reason("model_mutants", "rules miss a slow leaver", "wait after leaving"),
        reason("fuzz", "the parser's crash", "LET needs a name"),
        reason("fuzz", "search finds the magic", "found the magic number"),
        reason("fuzz", "the wrong crash", "expected a name"),
        reason("fuzz", "tidy within one allocation", "alloc"),

        // Solving.
        rule("solve \"twice a half is no larger\"", "verdict", of("solve_claims", "verdict", "twice a half is no larger", ""), "Proved"),
        rule("solve \"every byte is below 200\"", "verdict", of("solve_claims", "verdict", "every byte is below 200", ""), "Refuted"),
        rule("solve \"every byte is below 200\"", "the counterexample is 200 or more", "SELECT CAST(v.value_u64 AS INTEGER)>=200 FROM solve_variables v JOIN solve_claims c USING(claim_id) WHERE c.name='every byte is below 200' AND v.name='x'", "1"),
        rule("solve \"some bytes below 100\"", "solutions listed", "SELECT count(DISTINCT value_u64) FROM solve_variables JOIN solve_claims c USING(claim_id) WHERE c.name='bytes below 100'", "3"),

        // Models. Only an exhaustive search can say that a rule holds.
        rule("model_explore \"one worker holds the lock\"", "extent", of("model_runs", "extent", "one worker holds the lock", " AND t.kind='model_explore'"), "Exhausted"),
        rule("model_explore \"one worker holds the lock\"", "verdict of its rule", of("model_rules", "verdict", "one worker holds the lock", " AND x.name='at most one worker holds the lock'"), "held"),
        rule("model_explore \"two workers race\"", "verdict of the broken rule", of("model_rules", "verdict", "two workers race", " AND x.name='at most one worker holds the lock'"), "violated"),
        rule("model_explore \"two workers race\"", "the rule blamed", of("model_rules", "name", "two workers race", " AND x.blamed=1"), "at most one worker holds the lock"),
        // The search does not ask a state it never expanded, so that row keeps
        // the events of the state before and must not say 'after'.
        rule("model_explore \"two workers race\"", "a state in the middle of the path lists its own events", of("model_trace_steps", "enabled_state", "two workers race", " AND x.trace_purpose='counterexample' AND x.step_idx=3"), "after"),
        rule("model_explore \"two workers race\"", "steps whose events are not those of the state the row names", "SELECT group_concat(step_idx) FROM (SELECT step_idx,enabled_events_json AS events,CASE WHEN enabled_state='after' THEN state_after_json ELSE state_before_json END AS state FROM model_trace_steps JOIN targets USING(target_id) WHERE name='two workers race') WHERE (events LIKE '%Enter%')<>(CAST(json_extract(state,'$.fields.waiting') AS INTEGER)>0) OR (events LIKE '%Leave%')<>(CAST(json_extract(state,'$.fields.inside') AS INTEGER)>0) OR (events LIKE '%Arrive%')<>(CAST(json_extract(state,'$.fields.waiting') AS INTEGER)<2)", null),
        rule("model_explore \"count to six\"", "extent", of("model_runs", "extent", "count to six", ""), "Bounded"),
        rule("model_explore \"count to six\"", "depth reached", of("model_runs", "max_depth_reached", "count to six", ""), "6"),
        rule("model_explore \"count to six\"", "verdict of a rule that breaks at depth 10", of("model_rules", "verdict", "count to six", " AND x.name='the count stays below ten'"), "bounded"),
        rule("model_explore \"count to six\"", "verdict of a goal at depth 9", of("model_rules", "verdict", "count to six", " AND x.name='the count reaches nine'"), "unreached_bounded"),
        rule("model_explore \"count four states\"", "depth reached", of("model_runs", "max_depth_reached", "count four states", ""), "3"),
        rule("model_explore \"count four states\"", "verdict of a rule that breaks at depth 10", of("model_rules", "verdict", "count four states", " AND x.name='the count stays below ten'"), "bounded"),

        // Mutants.
        rule("model_mutants \"rules catch a race\"", "killed of total", of("mutant_summaries", "killed_mutants || ' of ' || total_mutants", "rules catch a race", ""), "1 of 1"),
        rule("model_mutants \"rules miss a slow leaver\"", "killed of total", of("mutant_summaries", "killed_mutants || ' of ' || total_mutants", "rules miss a slow leaver", ""), "1 of 2"),
        rule("model_mutants \"rules miss a slow leaver\"", "the survivor", of("mutant_results", "name", "rules miss a slow leaver", " AND x.outcome='Survived'"), "wait after leaving"),
        rule("fuzz_mutants \"tidy catches a parser crash\"", "killed of total", of("mutant_summaries", "killed_mutants || ' of ' || total_mutants", "tidy catches a parser crash", ""), "1 of 1"),

        // Fuzzing.
        rule("fuzz \"tidy is stable\"", "its goal is reached", of("fuzz_goals", "reached", "tidy is stable", " AND t.kind='fuzz' AND x.name='a line changed'"), "1"),
        rule("fuzz \"search finds the magic\"", "coverage feedback reaches the search", of("fuzz_progress_ticks", "tick_idx IS NOT NULL AND max(coalesce(x.cov_edges,0))>0", "search finds the magic", " AND t.kind='fuzz'"), "1"),
        rule("fuzz \"search finds the magic\"", "the input that was found", "SELECT CAST(substr(w.raw_bytes,1,4) AS TEXT) FROM fuzz_findings f JOIN targets t USING(target_id) JOIN witnesses w ON w.witness_id=coalesce(f.minimized_witness_id,f.witness_id) WHERE t.name='search finds the magic' LIMIT 1", "ROC!"),
        rule("fuzz \"the parser's crash\"", "the finding's message says what crashed", of("fuzz_findings", "message LIKE '%LET needs a name%'", "the parser's crash", ""), "1"),
        rule("fuzz \"the wrong crash\"", "contract_expected", of("fuzz_findings", "contract_expected", "the wrong crash", ""), "expected a name"),
        rule("fuzz \"the wrong crash\"", "contract_actual", of("fuzz_findings", "contract_actual", "the wrong crash", ""), "LET needs a name"),
        rule("fuzz \"tidy within one allocation\"", "budget_metric is recorded", of("fuzz_findings", "budget_metric IS NOT NULL", "tidy within one allocation", ""), "1"),
        rule("fuzz \"tidy within one allocation\"", "budget_limit", of("fuzz_findings", "budget_limit=1", "tidy within one allocation", ""), "1"),
        rule("fuzz \"tidy within one allocation\"", "budget_value is over the limit", of("fuzz_findings", "budget_value>1", "tidy within one allocation", ""), "1"),

        rule("source_files", "sources without their text and without a reason", "SELECT group_concat(path, ', ') FROM source_files WHERE coalesce(content,'')='' AND coalesce(mismatch_reason,'')=''", null),
        // Workloads.
        rule("bench_cases", "measured cases without the CPU time that their growth is fitted to", "SELECT group_concat(label, ', ') FROM bench_cases WHERE failed_reason IS NULL AND runs>0 AND (cpu_ns IS NULL OR cpu_ns_error IS NULL OR cpu_rounds IS NULL)", null),
        rule("bench_workload \"tidy two sizes\"", "a row says its limit was not judged", "SELECT count(*)>0 FROM bench_growth_fits JOIN targets t USING(target_id) WHERE t.name='tidy two sizes' AND max_growth_declared='Linear' AND max_growth_judged=0", "1"),
        rule("bench_workload \"tidy two sizes\"", "a caveat says its limit cannot be checked", "SELECT count(*)>0 FROM notes n JOIN targets t USING(target_id) WHERE t.name='tidy two sizes' AND n.code='max_growth_cannot_be_checked' AND n.severity='caveat'", "1"),
        rule("bench_workload \"tidy two sizes\"", "it has full trust", "SELECT trust_level='full' FROM targets WHERE name='tidy two sizes'", "0"),
        rule("bench_workload \"tidy two sizes\"", "its status", "SELECT status FROM targets WHERE name='tidy two sizes'", "inconclusive"),

        // Profiles, their stacks and their sources.
        rule("profile", "full trust with under 80% of stacks rooted", "SELECT group_concat(DISTINCT t.name) FROM targets t JOIN notes n USING(target_id) WHERE t.trust_level='full' AND n.message LIKE 'cpu: %rooted at%' AND CAST(substr(n.message,6) AS REAL)<80", null),
        rule("profile", "stack notes this check can read", "SELECT count(*)>0 FROM notes WHERE message LIKE 'cpu: %rooted at%' AND CAST(substr(message,6) AS REAL)>0", "1"),
        // A name without a module counts as the app's when the app declares it.
        rule("frames", "other code marked as the app's (12 shown at most)", "SELECT group_concat(what, ', ') FROM (SELECT DISTINCT CASE module WHEN '' THEN name ELSE module END AS what FROM frames f WHERE kind='roc' AND module NOT IN " ++ app_modules ++ " AND NOT (module='' AND EXISTS (SELECT 1 FROM source_files s WHERE s.module IN " ++ app_modules ++ " AND instr(s.content, char(10) || f.name || ' = ')>0)) ORDER BY 1 LIMIT 12)", null),
        rule("frames", "functions of the app's Engine marked as something else", "SELECT group_concat(DISTINCT name) FROM frames WHERE module='Engine' AND name IN ('Engine.words','Engine.tidy','Engine.rescans','Engine.parse','Engine.magic') AND kind<>'roc'", null),
        rule("frames", "functions of the platform's Engine marked as the app's", "SELECT group_concat(DISTINCT name) FROM frames WHERE module='Engine' AND name IN ('Engine.prove_certified_clauses','Engine.run_with_flags','Engine.check_certified_assuming') AND kind='roc'", null),
        rule("sources", "files the app is not built from", "SELECT group_concat(path, ', ') FROM source_files WHERE path LIKE '%unrelated%'", null),
        rule("sources", "Engine.roc is recorded and matches the build", "SELECT count(*) FROM source_files WHERE replace(path,'\\','/') LIKE '%Engine.roc' AND content LIKE '%rescans%' AND mismatch_reason IS NULL", "1"),
        rule("sources", "paths that are not paths", "SELECT group_concat(path, ', ') FROM source_files WHERE path NOT LIKE '%.roc'", null),
        rule("profile \"tidy is stable\"", "allocation is attributed to lines of Engine.roc", "SELECT coalesce(sum(l.alloc_bytes),0)>0 FROM profile_coverage_lines l JOIN targets t USING(target_id) JOIN source_files s USING(source_id) WHERE t.name='tidy is stable' AND s.module='Engine'", "1"),
    };
};

/// Where instructions are counted, the limits are judged on them.
const counted = blk: {
    @setEvalBranchQuota(1_000_000);
    break :blk [_]Rule{
        status("bench_workload", "rescan marks", "finding"),
        reason("bench_workload", "rescan marks", "quadratic"),
        limit("count marks", "its limit is judged and kept", "1/0"),
        limit("rescan marks", "its limit is judged and exceeded", "1/1"),
    };
};

/// Where only time is known, no limit is judged and none may look kept.
const timed = blk: {
    @setEvalBranchQuota(1_000_000);
    break :blk [_]Rule{
        status("bench_workload", "rescan marks", "verified"),
        limit("count marks", "its limit is not judged on the time of a --fuzz build", "0/0"),
        limit("rescan marks", "its limit is not judged on the time of a --fuzz build", "0/0"),
        unjudged("count marks"),
        unjudged("rescan marks"),
    };
};

fn limit(comptime name: []const u8, about: []const u8, expected: []const u8) Rule {
    return rule("bench_workload \"" ++ name ++ "\"", about, of("bench_growth_fits", "max_growth_judged || '/' || x.max_growth_over", name, " AND x.max_growth_declared='Linear' AND x.metric=(SELECT headline_metric FROM run_meta)"), expected);
}

/// The caveat gives the build as the reason, and the target has no full trust.
fn unjudged(comptime name: []const u8) Rule {
    return rule("bench_workload \"" ++ name ++ "\"", "a caveat says that the --fuzz build is why its limit was not judged", "SELECT count(*)>0 FROM notes n JOIN targets t USING(target_id) WHERE t.name='" ++ name ++ "' AND t.trust_level<>'full' AND n.code='max_growth_not_judged' AND n.severity='caveat' AND n.message LIKE '%fuzz%'", "1");
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) return error.ExpectedOneRecording;
    const db = try Database.openReadOnly(args[1]);
    defer db.close();
    const headline = try value(arena, db, "SELECT headline_metric FROM run_meta") orelse return error.NoHeadlineMetric;
    const limits: []const Rule = if (std.mem.eql(u8, headline, "instructions")) &counted else &timed;
    var failed: usize = 0;
    for (try std.mem.concat(arena, Rule, &.{ &rules, limits })) |r| {
        const actual = value(arena, db, r.sql) catch |err| {
            failed += 1;
            std.debug.print("FAIL {s}: {s}: {s}\n", .{ r.target, r.about, if (err == error.NoRow) "nothing is recorded" else db.message() });
            continue;
        };
        const same = if (r.expected) |want| actual != null and std.mem.eql(u8, actual.?, want) else actual == null;
        if (same) continue;
        failed += 1;
        std.debug.print("FAIL {s}: {s}: expected {s}, got {s}\n", .{ r.target, r.about, r.expected orelse "none", actual orelse "none" });
    }
    failed += try checkCoveredLines(arena, db);
    for ([_][]const u8{ "-wal", "-shm" }) |suffix| {
        const sidecar = try std.fmt.allocPrint(arena, "{s}{s}", .{ args[1], suffix });
        std.Io.Dir.cwd().access(init.io, sidecar, .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        failed += 1;
        std.debug.print("FAIL recording: it is standalone: {s} is still there\n", .{sidecar});
    }
    if (failed == 0) return;
    std.debug.print("{d} facts of the recording are wrong.\n", .{failed});
    std.process.exit(1);
}

/// The first column of the first row as text; null for NULL.
fn value(arena: std.mem.Allocator, db: Database, sql: [:0]const u8) !?[]const u8 {
    const stmt = try db.prepare(sql);
    defer stmt.finalize();
    if (try stmt.step() != .row) return error.NoRow;
    return switch (stmt.column(0)) {
        .null_value => null,
        .integer => |n| try std.fmt.allocPrint(arena, "{d}", .{n}),
        .real => |n| try std.fmt.allocPrint(arena, "{d}", .{n}),
        inline .text, .blob => |bytes| try arena.dupe(u8, bytes),
    };
}

/// A line that ran is code: never blank, a comment, or past the end of the file.
/// A source that is not the one that was built is withheld with a reason, so it
/// has no lines to compare.
fn checkCoveredLines(arena: std.mem.Allocator, db: Database) !usize {
    const files = try db.prepare("SELECT source_id, path, content FROM source_files WHERE content<>'' AND mtime_mismatch=0 ORDER BY path");
    defer files.finalize();
    var failed: usize = 0;
    var checked: usize = 0;
    while (try files.step() == .row) {
        const path = try arena.dupe(u8, files.column(1).text);
        var source: std.ArrayList([]const u8) = .empty;
        var split = std.mem.splitScalar(u8, try arena.dupe(u8, files.column(2).text), '\n');
        while (split.next()) |line| try source.append(arena, std.mem.trim(u8, line, " \t\r"));
        const covered = try db.prepare("SELECT DISTINCT line FROM profile_coverage_lines WHERE source_id=?1 AND hits>0 ORDER BY line");
        defer covered.finalize();
        try covered.bindInt(1, files.column(0).integer);
        var wrong: std.ArrayList(u8) = .empty;
        while (try covered.step() == .row) {
            checked += 1;
            const line = covered.column(0).integer;
            const why = if (line < 1 or line > source.items.len) "past the end" else if (source.items[@intCast(line - 1)].len == 0) "blank" else if (source.items[@intCast(line - 1)][0] == '#') "a comment" else continue;
            try wrong.print(arena, "{s}{d} ({s})", .{ if (wrong.items.len == 0) "" else ", ", line, why });
        }
        if (wrong.items.len == 0) continue;
        failed += 1;
        std.debug.print("FAIL sources: {s} has covered lines that are not code: {s}\n", .{ path, wrong.items });
    }
    if (checked == 0) {
        failed += 1;
        std.debug.print("FAIL sources: no covered line is recorded\n", .{});
    }
    return failed;
}
