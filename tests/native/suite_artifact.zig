//! Verify the databases produced by the real heterogeneous suite executable.
const std = @import("std");
const report_db = @import("report_db");

const Database = report_db.Database;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 4) return error.ExpectedPlainInstrumentedAndFindingsDatabases;
    {
        const path = args[1];
        const plain = try Database.openReadOnly(path);
        defer plain.close();
        try checkDatabase(plain, "completed", false);
        try expectText(plain, "SELECT group_concat(kind || ':' || name, ',') FROM (SELECT kind,name FROM targets ORDER BY seq_order)", "solve:wrapping-add,solve:counter-queries,model_explore:counter-model,fuzz:counter-walk,profile:counter-walk,bench_workload:scan-list");
        try expectInt(plain, "SELECT count(*) FROM targets WHERE status NOT IN ('verified','improved') OR started_ms IS NULL OR duration_ms IS NULL", 0);
        // The ledger stores truncated milliseconds from separate clock reads.
        try expectInt(plain, "SELECT count(*) FROM targets AS a JOIN targets AS b ON b.seq_order=a.seq_order+1 WHERE a.started_ms+a.duration_ms>b.started_ms+1", 0);

        try expectInt(plain, "SELECT count(*) FROM solve_claims WHERE name='wrapping-add' AND verdict='Proved'", 1);
        try expectInt(plain, "SELECT count(*) FROM solve_claims WHERE name='near-two' AND query_kind='find_near' AND verdict='Found'", 1);
        try expectInt(plain, "SELECT count(*) FROM solve_claims WHERE name='all-counts' AND verdict='Listed'", 1);
        try expectInt(plain, "SELECT count(*) FROM solve_claims WHERE name='three-by-assumption' AND query_kind='ask' AND verdict='Found' AND assumptions_json IS NOT NULL", 1);
        try expectInt(plain, "SELECT count(DISTINCT value_u64) FROM solve_variables JOIN solve_claims USING(claim_id) WHERE solve_claims.name='all-counts' AND value_u64 IN ('0','1','2','3')", 4);

        try expectInt(plain, "SELECT count(*) FROM model_runs WHERE extent='Exhausted' AND total_states=4 AND paired_target_id IS NOT NULL", 1);
        try expectInt(plain, "SELECT count(*) FROM model_rules WHERE name='counter reaches three' AND verdict='reached' AND shortest_trace_id IS NOT NULL", 1);
        try expectInt(plain, "SELECT count(*) FROM model_trace_steps WHERE event_name IS NOT NULL AND trace_purpose='goal_witness'", 3);

        try expectInt(plain, "SELECT count(*) FROM fuzz_progress_ticks", 0);
        try expectInt(plain, "SELECT count(*) FROM fuzz_examples WHERE name='up-three'", 1);
        try expectInt(plain, "SELECT count(*) FROM fuzz_goals WHERE reached=1 AND witness_id IS NOT NULL", 1);
        try expectInt(plain, "SELECT count(*) FROM profile_inputs JOIN fuzz_examples USING(witness_id) WHERE source_kind='example'", 1);

        try expectInt(plain, "SELECT count(*) FROM bench_cases", 3);
        // Without hardware counters the growth is not that of the wall clock.
        try expectInt(plain, "SELECT count(*) FROM notes WHERE code='no_pmu' AND message NOT LIKE '%growth of a benchmark is that of the CPU time of the measured thread%'", 0);
        try expectInt(plain, "SELECT count(DISTINCT case_id) FROM bench_run_samples WHERE ns>0", 3);
        try expectInt(plain, "SELECT count(DISTINCT case_id) FROM v_bench_case_summary WHERE metric='ns' AND median>0", 3);
    }
    {
        const path = args[2];
        const instrumented = try Database.openReadOnly(path);
        defer instrumented.close();
        try checkDatabase(instrumented, "completed", true);
        try expectText(instrumented, "SELECT kind || ':' || name FROM targets", "fuzz:counter-walk");
        try expectInt(instrumented, "SELECT count(*)>0 FROM fuzz_progress_ticks WHERE attempted>0 AND accepted>0", 1);
        try expectInt(instrumented, "SELECT count(*) FROM fuzz_progress_ticks WHERE decode_rejected+property_rejected>attempted", 0);
        try expectInt(instrumented, "SELECT count(DISTINCT scope_kind) FROM fuzz_regions WHERE scope_kind LIKE 'exploration_%' AND observed_inputs>0 AND sampled_inputs>0", 3);
    }
    {
        const findings = try Database.openReadOnly(args[3]);
        defer findings.close();
        try checkDatabase(findings, "error", false);
        try checkModelFindings(findings);
        try checkProfileFindings(findings);
        try checkReasons(findings);
        try checkCaveats(findings);
    }
    for (args[1..]) |path| {
        for ([_][]const u8{ "-wal", "-shm" }) |suffix| {
            const sidecar = try std.fmt.allocPrint(init.arena.allocator(), "{s}{s}", .{ path, suffix });
            std.Io.Dir.cwd().access(init.io, sidecar, .{}) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            std.log.err("finished report retained sidecar {s}", .{sidecar});
            return error.ReportNotStandalone;
        }
    }
}

/// A search that did not visit the whole graph proves no rule and rules out
/// no goal, and says so.
fn checkModelFindings(db: Database) !void {
    for ([_][3][:0]const u8{
        .{ "search stopped by its depth", "bounded", "unreached_bounded" },
        .{ "conditional search", "conditional", "unreached_bounded" },
        .{ "goal out of reach", "held", "unreached" },
        .{ "rule broken after ten steps", "violated", "reached" },
        .{ "goal beyond the symbolic depth", "held", "unreached_bounded" },
    }) |case| {
        const stmt = try prepare(db,
            \\SELECT max(CASE WHEN rule_kind='always' THEN r.verdict END),max(CASE WHEN rule_kind='sometimes' THEN r.verdict END)
            \\FROM model_rules r JOIN targets t USING(target_id) WHERE t.name=?
        );
        defer stmt.finalize();
        try stmt.bindText(1, case[0]);
        if (try stmt.step() != .row) return error.MissingReportEvidence;
        for (case[1..], 0..) |expected, column| {
            const actual = stmt.column(column);
            if (actual != .text or !std.mem.eql(u8, actual.text, expected)) {
                std.log.err("{s}: expected {s}, got {any}", .{ case[0], expected, actual });
                return error.UnexpectedReportEvidence;
            }
        }
    }
    try expectText(db, "SELECT extent || ' ' || bounded_reason || ' ' || depth_limit || ' ' || max_depth_reached FROM model_runs JOIN targets USING(target_id) WHERE name='search stopped by its depth'", "Bounded max_steps 5 5");
    // The counter offers Down above zero and Up below its top of twenty.
    // Each row's lists are those of the state it says they belong to.
    try expectInt(db,
        \\WITH steps AS (
        \\ SELECT s.*,CAST(json_extract(CASE WHEN enabled_state='after' THEN state_after_json ELSE state_before_json END,'$.summary') AS INTEGER) AS n
        \\ FROM model_trace_steps s JOIN targets USING(target_id) WHERE name='rule broken after ten steps')
        \\SELECT count(*) FROM steps WHERE (SELECT count(*) FROM json_each(enabled_events_json) WHERE value='Up')<>(n<20)
        \\ OR (SELECT count(*) FROM json_each(enabled_events_json) WHERE value='Down')<>(n>0)
        \\ OR json_array_length(enabled_events_json)+json_array_length(disabled_events_json)<>2
    , 0);
    try expectText(db, "SELECT group_concat(coalesce(enabled_state,'before'),' ') FROM (SELECT enabled_state FROM model_trace_steps JOIN targets USING(target_id) WHERE name='rule broken after ten steps' AND trace_purpose='counterexample' ORDER BY step_idx)", "after after after after after after after after after after before");
}

/// Every target that failed, or went undecided, says why in one sentence. A
/// target that passed has nothing to explain.
fn checkReasons(db: Database) !void {
    for ([_][3][:0]const u8{
        .{ "claim refuted", "solve", "Claim `claim refuted` is false for x = %" },
        .{ "search stopped by its depth", "model_explore", "Goal `reaches nineteen` was not reached, and the search did not cover every state" },
        .{ "rule broken after ten steps", "model_explore", "Rule `count stays below ten` is broken after 10 steps" },
        .{ "goal out of reach", "model_explore", "Goal `reaches nine` is out of reach: no state the machine can get to satisfies it" },
        .{ "step crashes", "model_explore", "Crashed during step at depth 3 on Up: stepped off the end" },
        .{ "mutant survives", "model_mutants", "No check noticed the mutant `stops at four`" },
        .{ "mutation baseline fails", "model_mutants", "No mutant was tried, because the checks do not pass without one (Violated)" },
        .{ "property crashes", "fuzz", "expected an odd length, got 2" },
        .{ "crash with another message", "fuzz", "Crash contract `rejects` expected a message with \"index out of range\" and got \"list was empty\"" },
        .{ "expected crash missing", "fuzz", "Crash contract `rejects` expected a crash and nothing crashed" },
        .{ "allocation budget exceeded", "fuzz", "`alloc-bytes` is %, over its budget of 100" },
        .{ "marks out of order", "fuzz", "Trace rule: `open` must come before `close`" },
        .{ "property crashes", "profile", "Not profiled: an input crashed with \"expected an odd length, got 2\"" },
        .{ "growth over its limit", "bench_workload", "% grows % with size%, over the declared Linear limit%" },
        .{ "too few sizes to judge", "bench_workload", "max_growth Linear cannot be checked. It has 2 sizes (500, 1000), and measuring how a cost grows takes at least 4, the largest at least 4 times the smallest. Try [62, 125, 250, 500, 1000]." },
        .{ "largest size crashes", "bench_workload", "Case `size 1000` failed: too large" },
    }) |case| {
        const stmt = try prepare(db, "SELECT failure_reason,failure_reason LIKE ?3 FROM targets WHERE name=?1 AND kind=?2");
        defer stmt.finalize();
        for (case, 1..) |value, index| try stmt.bindText(index, value);
        if (try stmt.step() != .row) return error.MissingReportEvidence;
        if (stmt.column(1) != .integer or stmt.column(1).integer != 1) {
            std.log.err("{s} {s}: expected {s}, got {any}", .{ case[1], case[0], case[2], stmt.column(0) });
            return error.UnexpectedReportEvidence;
        }
    }
    try expectInt(db, "SELECT count(*) FROM targets WHERE (failure_reason IS NULL)<>(status IN ('verified','improved','passed_bounded'))", 0);
    try expectInt(db, "SELECT count(*) FROM targets WHERE failure_reason LIKE '[%' OR failure_reason LIKE '%\n%'", 0);
    // The finding itself holds the reason and its parts.
    try expectInt(db, "SELECT count(*) FROM fuzz_findings f JOIN targets t USING(target_id) WHERE f.message<>t.failure_reason", 0);
    try expectText(db, "SELECT contract_expected || ' / ' || contract_actual FROM fuzz_findings JOIN targets USING(target_id) WHERE name='crash with another message'", "index out of range / list was empty");
    try expectText(db, "SELECT budget_metric || ' ' || CAST(budget_limit AS INTEGER) FROM fuzz_findings WHERE budget_value>budget_limit", "alloc-bytes 100");
}

/// A part of the evidence that is missing is said, never counted as success.
fn checkCaveats(db: Database) !void {
    try expectText(db, "SELECT max_growth_judged || ' ' || max_growth_over || ' ' || max_growth_declared FROM bench_growth_fits JOIN targets USING(target_id) WHERE name='too few sizes to judge' AND max_growth_declared IS NOT NULL", "0 0 Linear");
    try expectInt(db, "SELECT count(*) FROM notes JOIN targets USING(target_id) WHERE name='too few sizes to judge' AND code='max_growth_cannot_be_checked' AND severity='caveat' AND trust_level='caveat' AND status='inconclusive'", 1);
    try expectInt(db, "SELECT count(*) FROM bench_growth_fits JOIN targets USING(target_id) WHERE name='too few sizes to judge' AND growth_ruled_out IS NULL AND unsettled_reason LIKE '%it has 2 sizes%'", 1);
    // The benchmark is at fault, not the code.
    try expectText(db, "SELECT failure_mode || ' ' || repair_class FROM v_repair_queue JOIN targets USING(target_id) WHERE name='too few sizes to judge'", "max_growth_cannot_be_checked spec_or_invariant_defect");
    try expectInt(db, "SELECT count(*) FROM bench_growth_fits WHERE growth_ruled_out IS NOT NULL AND (max_growth_declared IS NULL OR max_growth_judged=1)", 0);
    // One fit carries the verdict, whatever else was fitted.
    try expectInt(db, "SELECT count(*) FROM bench_growth_fits JOIN targets USING(target_id) WHERE name='growth over its limit' AND max_growth_over=1", 1);
    try expectInt(db, "SELECT count(*) FROM bench_growth_fits JOIN targets USING(target_id) WHERE max_growth_declared IS NULL AND (max_growth_over=1 OR max_growth_judged=1)", 0);
    // Too few stacks reach the entry point: the profile is not fully trusted.
    try expectInt(db, "SELECT count(*) FROM targets t WHERE trust_level='full' AND EXISTS (SELECT 1 FROM notes n WHERE n.target_id=t.target_id AND n.code='stacks_incomplete')", 0);
    try expectText(db, "SELECT evidence_summary FROM v_assurance_summary WHERE name='enumeration cut off'", "enumeration limit reached · 0% budget");
    try expectText(db, "SELECT evidence_summary FROM v_assurance_summary WHERE name='mutation baseline fails'", "baseline does not pass, no mutant tried");
    try expectInt(db, "SELECT count(*) FROM v_spec_mutation_score WHERE target_name='mutation baseline fails' AND baseline_ok=0 AND mutation_score_pct IS NULL", 1);
}

/// The app has a module `Engine`, as the platform does.
fn checkProfileFindings(db: Database) !void {
    // Each stack counts once, for the app's line nearest its leaf.
    try expectInt(db,
        \\SELECT count(*) FROM targets t WHERE kind='profile'
        \\ AND (SELECT coalesce(sum(cpu_samples),0) FROM profile_coverage_lines l WHERE l.target_id=t.target_id)
        \\   >(SELECT coalesce(sum(weight),0) FROM profile_weights w WHERE w.target_id=t.target_id AND series='cpu')
    , 0);
    try expectInt(db, "SELECT count(*)>0 FROM profile_coverage_lines JOIN targets USING(target_id) JOIN source_files USING(source_id) WHERE name='allocation budget exceeded' AND module='main' AND alloc_bytes>0", 1);
    try expectInt(db, "SELECT count(*)>1 FROM profile_coverage_lines JOIN source_files USING(source_id) WHERE module='Engine' AND cpu_samples>0", 1);
    try expectInt(db, "SELECT count(*) FROM source_files WHERE module IN ('main','Engine') AND (mtime_mismatch=1 OR mismatch_reason IS NOT NULL OR content NOT LIKE '%positions%')", 0);
    try expectText(db, "SELECT group_concat(DISTINCT kind) FROM frames WHERE module='Engine'", "roc");
    try expectInt(db, "SELECT count(*)>0 FROM frames WHERE module='Engine' AND name='Engine.positions'", 1);
    try expectInt(db, "SELECT count(*)>0 FROM frames WHERE module='main' AND kind='roc'", 1);
    try expectInt(db, "SELECT count(*) FROM frames WHERE kind='roc' AND module NOT IN ('main','Engine')", 0);
    // Both sides have a main.roc. The platform's calls its other modules and
    // is never called by them, in stacks of allocations and of time alike.
    try expectInt(db, "SELECT count(DISTINCT series) FROM profile_weights WHERE series IN ('cpu','alloc_bytes')", 2);
    try expectInt(db,
        \\SELECT count(*) FROM stacks s, json_each(s.frame_ids_json) outer_call, json_each(s.frame_ids_json) inner_call
        \\ JOIN frames o ON o.frame_id=outer_call.value JOIN frames i ON i.frame_id=inner_call.value
        \\ WHERE outer_call.key<inner_call.key AND o.module IN ('Target','Fuzz','Star','Bench') AND i.module='main' AND i.kind='platform'
    , 0);
    try expectInt(db, "SELECT count(*) FROM frames WHERE module='main' AND kind<>'platform' AND (name LIKE 'roc_star_%' OR name LIKE '%_for_host' OR name LIKE '%_for_host!')", 0);
    try expectInt(db, "SELECT count(*)>0 FROM frames WHERE module='main' AND kind='platform'", 1);
    // Code whose file is not known has neither a file nor a line.
    try expectInt(db, "SELECT count(*) FROM frames WHERE kind='unknown' AND (module<>'' OR line<>0)", 0);
    try expectInt(db, "SELECT count(*) FROM frames WHERE module IN ('Bench','Star','Target','Fuzz') AND kind<>'platform'", 0);
    try expectInt(db, "SELECT count(*) FROM frames WHERE module='main' AND (name LIKE 'roc_star_%' OR name LIKE '%_for_host%') AND kind<>'platform'", 0);
}

fn checkDatabase(db: Database, status: []const u8, instrumented: bool) !void {
    try expectText(db, "PRAGMA integrity_check", "ok");
    try expectText(db, "PRAGMA journal_mode", "delete");
    try expectText(db, "SELECT status FROM run_meta WHERE finished_at_utc IS NOT NULL", status);
    try expectInt(db, "SELECT instrumented FROM run_meta", @intFromBool(instrumented));
    try expectInt(db, "SELECT count(*) FROM pragma_foreign_key_check", 0);
}

fn expectText(db: Database, sql: [:0]const u8, expected: []const u8) !void {
    const stmt = try prepare(db, sql);
    defer stmt.finalize();
    if (try stmt.step() != .row) {
        std.log.err("query returned no row: {s}", .{sql});
        return error.MissingReportEvidence;
    }
    const actual = stmt.column(0);
    if (actual != .text or !std.mem.eql(u8, actual.text, expected)) {
        std.log.err("query expected {s}, got {any}: {s}", .{ expected, actual, sql });
        return error.UnexpectedReportEvidence;
    }
    if (try stmt.step() != .done) return error.ExtraReportEvidence;
}

fn expectInt(db: Database, sql: [:0]const u8, expected: i64) !void {
    const stmt = try prepare(db, sql);
    defer stmt.finalize();
    if (try stmt.step() != .row) {
        std.log.err("query returned no row: {s}", .{sql});
        return error.MissingReportEvidence;
    }
    const actual = stmt.column(0);
    if (actual != .integer or actual.integer != expected) {
        std.log.err("query expected {d}, got {any}: {s}", .{ expected, actual, sql });
        return error.UnexpectedReportEvidence;
    }
    if (try stmt.step() != .done) return error.ExtraReportEvidence;
}

fn prepare(db: Database, sql: [:0]const u8) !report_db.Statement {
    return db.prepare(sql) catch |err| {
        std.log.err("{s}: {s}", .{ sql, db.message() });
        return err;
    };
}
