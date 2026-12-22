//! Read-only endpoints over one suite database snapshot per request.

const std = @import("std");
const advice = @import("../suite_advice.zig");
const db = @import("../report_db.zig");
const serve = @import("serve.zig");
const recorded_commands = @import("../recorded_commands.zig");
const commands = @import("../commands.zig");
const stats = @import("bench_stats.zig");
const growth_limit = @import("growth_limit.zig");

const Query = struct {
    key: []const u8,
    statement: [:0]const u8,
    requires_table: ?[]const u8 = null,
    /// A column that recordings from older releases lack. Without it, the
    /// fallback statement runs.
    requires_column: ?struct { table: []const u8, name: []const u8 } = null,
    fallback_statement: ?[:0]const u8 = null,
};
const eql = std.mem.eql;
const gpa = std.heap.c_allocator;
const profile_command = @import("profile_command.zig");

fn scoped(comptime key: []const u8, comptime table: []const u8, comptime order: []const u8) Query {
    return .{ .key = key, .statement = "SELECT * FROM " ++ table ++ " WHERE target_id=?1 ORDER BY " ++ order };
}

fn forCases(comptime key: []const u8, comptime table: []const u8, comptime order: []const u8) Query {
    return .{ .key = key, .statement = "SELECT detail.* FROM " ++ table ++ " AS detail JOIN bench_cases USING(case_id) WHERE target_id=?1 ORDER BY " ++ order };
}

fn forClaims(comptime key: []const u8, comptime table: []const u8, comptime order: []const u8) Query {
    return .{ .key = key, .statement = "SELECT detail.* FROM " ++ table ++ " AS detail JOIN solve_claims USING(claim_id) WHERE target_id=?1 ORDER BY " ++ order };
}

const run_metadata: Query = .{ .key = "run_meta", .statement = "SELECT * FROM run_meta WHERE id=1" };
/// How roc-star was built. A debug build distorts every measurement.
const host: Query = .{ .key = "host", .statement = "SELECT value AS build FROM trace_meta WHERE key='host_build'", .requires_table = "trace_meta" };

/// What `bench` needs before it judges a growth. The dashboard names these
/// numbers in its advice, and has none of its own. A page of one target binds
/// its id, and the list does not, so the statement takes both.
const growth_rules: Query = .{ .key = "growth_rules", .statement = std.fmt.comptimePrint("SELECT {d} AS min_sizes,{d} AS min_span,{d} AS time_sizes WHERE ?1 IS ?1", .{ stats.min_sizes, stats.min_span, growth_limit.time_sizes }) };

const overview = [_]Query{
    run_metadata,
    host,
    .{ .key = "targets", .statement = "SELECT * FROM targets ORDER BY seq_order" },
    .{ .key = "assurance", .statement = "SELECT * FROM v_assurance_summary ORDER BY seq_order", .requires_table = "v_assurance_summary" },
    .{ .key = "repairs", .statement = "SELECT target_id,failure_mode FROM v_repair_queue WHERE status IN ('finding','error','inconclusive')", .requires_table = "v_repair_queue" },
    .{ .key = "notes", .statement = "SELECT * FROM notes ORDER BY note_id" },
    .{ .key = "evidence_links", .statement = "SELECT min(link_id) AS link_id,from_target_id,to_target_id,link_kind,min(witness_id) AS witness_id,CASE WHEN count(*)>1 AND max(note) IS NULL THEN count(*)||' shared inputs' ELSE max(note) END AS note FROM evidence_links GROUP BY from_target_id,to_target_id,link_kind ORDER BY link_id" },
    .{ .key = "coverage", .statement = "SELECT module_hint,kind,count(*) AS targets FROM targets WHERE module_hint IS NOT NULL GROUP BY module_hint,kind ORDER BY module_hint,kind" },
    .{ .key = "bench_growth", .statement = "SELECT target_id,metric,class,exponent,points,max_growth_declared,max_growth_over FROM bench_growth_fits WHERE points>=2 AND exponent IS NOT NULL ORDER BY target_id,exponent DESC", .requires_table = "bench_growth_fits" },
    // Why a declared limit has no verdict, for the row of its target. The fit
    // calls a time `ns` whichever clock it used: CPU time where the cases have it.
    .{
        .key = "bench_limits",
        .statement = "SELECT target_id,CASE WHEN metric='ns' AND EXISTS(SELECT 1 FROM bench_cases c WHERE c.target_id=bench_growth_fits.target_id AND c.cpu_ns>0) THEN 'cpu_ns' ELSE metric END AS metric,class,class_low,class_high,points,max_growth_declared,max_growth_over,max_growth_judged,unsettled_reason,growth_ruled_out FROM bench_growth_fits WHERE max_growth_declared IS NOT NULL ORDER BY fit_id",
        .requires_column = .{ .table = "bench_growth_fits", .name = "growth_ruled_out" },
        .fallback_statement = "SELECT target_id FROM targets WHERE 0",
    },
    growth_rules,
    .{ .key = "profile_summary", .statement = "SELECT target_id,count(*) AS inputs,min(ns_median) AS ns_min,max(ns_median) AS ns_max FROM profile_inputs WHERE probe_seq=0 GROUP BY target_id ORDER BY target_id" },
};

const scoped_assurance: Query = .{
    .key = "assurance",
    .statement = "SELECT * FROM v_assurance_summary WHERE target_id=?1",
    .requires_table = "v_assurance_summary",
};

const related_links: Query = .{
    .key = "related_links",
    .statement =
    \\SELECT min(el.link_id) AS link_id,
    \\       el.link_kind,
    \\       CASE WHEN el.from_target_id=?1 THEN 'outgoing' ELSE 'incoming' END AS direction,
    \\       CASE WHEN count(*)>1 AND max(el.note) IS NULL THEN count(*)||' shared inputs' ELSE max(el.note) END AS note,
    \\       peer.target_id AS peer_target_id,
    \\       peer.name AS peer_name,
    \\       peer.kind AS peer_kind,
    \\       peer.status AS peer_status,
    \\       peer.trust_level AS peer_trust_level,
    \\       CASE
    \\           WHEN peer.kind IN ('model_mutants','fuzz_mutants') THEN coalesce(
    \\               ms.mutation_score_pct,
    \\               CASE WHEN ms.baseline_ok=1 AND ms.total_mutants>0
    \\                   AND NOT EXISTS (SELECT 1 FROM mutant_results r WHERE r.target_id=ms.target_id AND r.phase='skipped') THEN ROUND(100.0*ms.killed_mutants/ms.total_mutants,2) END
    \\           )
    \\           ELSE NULL
    \\       END AS peer_mutation_score_pct
    \\FROM evidence_links el
    \\JOIN targets peer ON peer.target_id=CASE WHEN el.from_target_id=?1 THEN el.to_target_id ELSE el.from_target_id END
    \\LEFT JOIN mutant_summaries ms ON ms.target_id=peer.target_id
    \\WHERE el.from_target_id=?1 OR el.to_target_id=?1
    \\GROUP BY el.from_target_id, el.to_target_id, el.link_kind
    \\ORDER BY link_id
    ,
    .requires_table = "mutant_summaries",
    .fallback_statement =
    \\SELECT min(el.link_id) AS link_id,
    \\       el.link_kind,
    \\       CASE WHEN el.from_target_id=?1 THEN 'outgoing' ELSE 'incoming' END AS direction,
    \\       CASE WHEN count(*)>1 AND max(el.note) IS NULL THEN count(*)||' shared inputs' ELSE max(el.note) END AS note,
    \\       peer.target_id AS peer_target_id,
    \\       peer.name AS peer_name,
    \\       peer.kind AS peer_kind,
    \\       peer.status AS peer_status,
    \\       peer.trust_level AS peer_trust_level,
    \\       NULL AS peer_mutation_score_pct
    \\FROM evidence_links el
    \\JOIN targets peer ON peer.target_id=CASE WHEN el.from_target_id=?1 THEN el.to_target_id ELSE el.from_target_id END
    \\WHERE el.from_target_id=?1 OR el.to_target_id=?1
    \\GROUP BY el.from_target_id, el.to_target_id, el.link_kind
    \\ORDER BY link_id
    ,
};

/// The source rows of one target, with nothing for the reason and the check
/// of recordings made before they were stored.
fn sources(comptime where: []const u8) Query {
    const select = "SELECT source_id,module,path,mtime_mismatch,";
    // A file that matches the build comes before one that does not.
    const order = " ORDER BY mtime_mismatch,(CASE WHEN path LIKE 'platform/%' OR path LIKE '%/platform/%' THEN 1 ELSE 0 END),path";
    return .{
        .key = "sources",
        .statement = select ++ "mismatch_reason,verified FROM source_files WHERE " ++ where ++ order,
        .requires_column = .{ .table = "source_files", .name = "verified" },
        .fallback_statement = select ++ "NULL AS mismatch_reason,NULL AS verified FROM source_files WHERE " ++ where ++ order,
    };
}

/// The text of the files that a profile is likely to show first comes with it,
/// so that it does not appear late: those of the reader's own code where most
/// of the CPU samples ended. The page asks for any other one by its id.
fn firstSources(comptime probe: []const u8) Query {
    return .{ .key = "source_texts", .statement =
    \\WITH own AS (
    \\ SELECT w.weight,(SELECT f.module FROM json_each(s.frame_ids_json) j JOIN frames f ON f.frame_id=j.value
    \\  WHERE f.kind='roc' ORDER BY j.key DESC LIMIT 1) AS module
    \\ FROM profile_weights w JOIN stacks s USING(stack_id) WHERE w.target_id=?1 AND w.series LIKE 'cpu%'
    ++ probe ++
        \\), cost AS (SELECT module,sum(weight) AS weight FROM own WHERE module IS NOT NULL GROUP BY module)
        \\SELECT s.* FROM source_files s LEFT JOIN cost USING(module)
        \\ WHERE length(s.content)<=262144 AND s.source_id IN (SELECT source_id FROM profile_coverage_lines WHERE target_id=?1
    ++ probe ++ ") ORDER BY (s.path LIKE 'platform/%' OR s.path LIKE '%/platform/%' OR s.path LIKE 'stdlib/%'),coalesce(cost.weight,0) DESC,s.mtime_mismatch,s.path LIMIT 2" };
}

const bench = [_]Query{
    scoped("cases", "bench_cases", "case_index,probe_seq,case_id"),
    forCases("params", "bench_case_params", "case_id,param_name"),
    forCases("metrics", "bench_case_metrics", "case_id,metric"),
    scoped("growth", "bench_growth_fits", "fit_id"),
    growth_rules,
    .{ .key = "functions", .statement = "SELECT g.*,f.name,f.module,f.line,f.kind FROM bench_function_growth g JOIN frames f USING(frame_id) WHERE g.target_id=?1 ORDER BY g.series,g.share_largest DESC,g.frame_id" },
    .{ .key = "alloc_sites", .statement = "SELECT a.*,f.name,f.module,f.line,f.kind,CASE WHEN json_array_length(st.frame_ids_json)>=2 THEN (SELECT cf.name||CASE WHEN cf.line>0 THEN ':'||cf.line ELSE '' END FROM frames cf WHERE cf.frame_id=json_extract(st.frame_ids_json,'$[#-2]')) ELSE '' END AS caller_name FROM bench_alloc_sites a LEFT JOIN frames f USING(frame_id) LEFT JOIN stacks st ON st.stack_id=a.stack_id WHERE a.target_id=?1 ORDER BY a.site_id" },
    .{ .key = "function_cases", .statement = "SELECT w.* FROM bench_function_case_weights w JOIN bench_cases USING(case_id) WHERE target_id=?1 ORDER BY case_index,series,frame_id", .requires_table = "bench_function_case_weights" },
    .{ .key = "frames", .statement = "SELECT * FROM frames WHERE frame_id IN (SELECT frame_id FROM bench_function_growth WHERE target_id=?1 UNION SELECT frame_id FROM bench_alloc_sites WHERE target_id=?1) ORDER BY frame_id" },
    sources("module IN (SELECT f.module FROM bench_function_growth g JOIN frames f USING(frame_id) WHERE g.target_id=?1 UNION SELECT f.module FROM bench_alloc_sites g JOIN frames f USING(frame_id) WHERE g.target_id=?1)"),
};
const fuzz = [_]Query{
    scoped_assurance,
    scoped("progress", "fuzz_progress_ticks", "tick_idx"),
    scoped("examples", "fuzz_examples", "example_id"),
    scoped("regions", "fuzz_regions", "region_id"),
    scoped("goals", "fuzz_goals", "goal_id"),
    scoped("trace_events", "fuzz_trace_events", "scope_kind,example_id,seq"),
    scoped("trace_rules", "fuzz_trace_rules", "rule_id"),
    scoped("findings", "fuzz_findings", "finding_id"),
    witnesses("SELECT witness_id FROM fuzz_findings WHERE target_id=?1 UNION SELECT minimized_witness_id FROM fuzz_findings WHERE target_id=?1" ++
        " UNION SELECT witness_id FROM (SELECT witness_id FROM fuzz_goals WHERE target_id=?1 AND witness_id IS NOT NULL ORDER BY goal_id LIMIT 10)" ++
        " UNION SELECT witness_id FROM (SELECT witness_id,min(size_class_bytes) FROM fuzz_worst_frontier WHERE target_id=?1 AND witness_id IS NOT NULL AND size_class_bytes>0 AND worst_value>0 GROUP BY metric)"),
    scoped("frontier", "fuzz_worst_frontier", "metric,size_class_bytes"),
};
const model = [_]Query{
    scoped_assurance,
    scoped("run", "model_runs", "target_id"),
    scoped("claims", "solve_claims", "claim_id"),
    scoped("frontier", "model_depth_frontier", "depth"),
    scoped("rules", "model_rules", "rule_id"),
    scoped("events", "model_events", "event_name"),
    scoped("traces", "model_trace_steps", "trace_id,step_idx"),
    scoped("edges", "model_abstract_edges", "edge_id"),
    .{ .key = "companion", .statement = "SELECT t.*,f.mode,f.outside_rejects,f.trace_len_p50,f.trace_len_max FROM targets t" ++
        " JOIN model_runs m ON t.target_id=m.paired_target_id LEFT JOIN model_runs f ON f.target_id=t.target_id WHERE m.target_id=?1" },
    .{ .key = "companion_histogram", .statement = "SELECT h.minimum,CASE WHEN h.minimum<64 THEN h.minimum ELSE h.minimum+(1 << (CAST(log2(h.minimum) AS INTEGER)-3))-1 END AS maximum,h.inputs AS count FROM model_trace_histogram h JOIN model_runs m ON m.paired_target_id=h.target_id WHERE m.target_id=?1 ORDER BY minimum", .requires_table = "model_trace_histogram" },
    .{ .key = "companion_goals", .statement = "SELECT g.* FROM fuzz_goals g JOIN model_runs m ON m.paired_target_id=g.target_id WHERE m.target_id=?1 ORDER BY name" },
};
const solve = [_]Query{
    scoped_assurance,
    scoped("claims", "solve_claims", "claim_id"),
    forClaims("variables", "solve_variables", "claim_id,solution_index,var_order"),
    forClaims("blast_ops", "solve_blast_ops", "claim_id,clauses_added DESC,op_name,width_bits"),
    forClaims("eval_nodes", "solve_eval_nodes", "claim_id,solution_index,node_id"),
};
/// One row for each mutant with the summary of its check. A check without a
/// recorded mutant still has one row.
const mutants = [_]Query{
    scoped_assurance,
    .{
        .key = "mutants",
        .statement = "SELECT m.slot,m.name,m.outcome,m.kill_kind,m.primary_rule,m.phase,m.states_visited,m.steps_checked,m.duration_ms,m.witness_id,m.witness_text,m.error_message," ++
            "s.baseline_ok,s.baseline_status,s.baseline_duration_ms,s.total_mutants,s.seconds_per_mutant FROM targets t LEFT JOIN mutant_summaries s ON s.target_id=t.target_id" ++
            " LEFT JOIN mutant_results m ON m.target_id=t.target_id WHERE t.target_id=?1 ORDER BY m.slot",
        .requires_table = "mutant_summaries",
    },
    witnesses("SELECT witness_id FROM mutant_results WHERE target_id=?1"),
};
const profile = [_]Query{
    witnesses("SELECT witness_id FROM (SELECT witness_id FROM profile_inputs WHERE target_id=?1 ORDER BY input_id LIMIT 40)"),
    scoped("inputs", "profile_inputs", "input_id"),
    scoped("weights", "profile_weights", "series,stack_id"),
    scoped("lines", "profile_coverage_lines", "source_id,line"),
    scoped("functions", "profile_coverage_functions", "frame_id"),
    sources("source_id IN (SELECT source_id FROM profile_coverage_lines WHERE target_id=?1)"),
    firstSources(""),
    .{ .key = "stacks", .statement = "SELECT * FROM stacks WHERE stack_id IN (SELECT stack_id FROM profile_weights WHERE target_id=?1) ORDER BY stack_id" },
    .{ .key = "frames", .statement = "SELECT * FROM frames WHERE frame_id IN (SELECT p.frame_id FROM profile_coverage_functions p WHERE p.target_id=?1 UNION SELECT j.value FROM profile_weights p JOIN stacks s USING(stack_id) JOIN json_each(s.frame_ids_json) j WHERE p.target_id=?1) ORDER BY frame_id" },
};

const profile_probe = [_]Query{
    witnesses("SELECT witness_id FROM (SELECT witness_id FROM profile_inputs WHERE target_id=?1 AND probe_seq=?2 ORDER BY input_id LIMIT 40)"),
    .{ .key = "inputs", .statement = "SELECT * FROM profile_inputs WHERE target_id=?1 AND probe_seq=?2 ORDER BY input_id" },
    .{ .key = "weights", .statement = "SELECT * FROM profile_weights WHERE target_id=?1 AND probe_seq=?2 ORDER BY series,stack_id" },
    .{ .key = "lines", .statement = "SELECT * FROM profile_coverage_lines WHERE target_id=?1 AND probe_seq=?2 ORDER BY source_id,line" },
    .{ .key = "functions", .statement = "SELECT * FROM profile_coverage_functions WHERE target_id=?1 AND probe_seq=?2 ORDER BY frame_id" },
    sources("source_id IN (SELECT source_id FROM profile_coverage_lines WHERE target_id=?1 AND probe_seq=?2)"),
    firstSources(" AND probe_seq=?2"),
    .{ .key = "stacks", .statement = "SELECT * FROM stacks WHERE stack_id IN (SELECT stack_id FROM profile_weights WHERE target_id=?1 AND probe_seq=?2) ORDER BY stack_id" },
    .{ .key = "frames", .statement = "SELECT * FROM frames WHERE frame_id IN (SELECT p.frame_id FROM profile_coverage_functions p WHERE p.target_id=?1 AND p.probe_seq=?2 UNION SELECT j.value FROM profile_weights p JOIN stacks s USING(stack_id) JOIN json_each(s.frame_ids_json) j WHERE p.target_id=?1 AND p.probe_seq=?2) ORDER BY frame_id" },
};
const probe_rows = Query{ .key = "probes", .statement = "SELECT * FROM probes WHERE target_id=?1 ORDER BY probe_id DESC", .requires_table = "probes" };

/// Each wall time of a case once, with how many runs took it and how many took
/// no longer, and the middle 95% of the runs.
const run_times =
    \\WITH times AS (
    \\ SELECT ns,n,sum(n) OVER (ORDER BY ns) AS upto,sum(n) OVER () AS total FROM (
    \\  SELECT s.ns,count(*) AS n FROM bench_run_samples s
    \\  JOIN bench_cases c USING(case_id) WHERE c.target_id=?1 AND s.case_id=?2 GROUP BY s.ns)
    \\), middle AS (SELECT min(ns) AS lo,max(ns) AS hi FROM times WHERE upto>total/40 AND upto-n<total-total/40)
    \\
;

const runs = [_]Query{
    .{
        .key = "runs",
        .statement =
        \\WITH RECURSIVE last(n) AS (
        \\ SELECT max(run_idx) FROM bench_run_samples WHERE case_id=?2
        \\), chosen(run_idx, final_idx, stride) AS (
        \\ SELECT 0,n,max(1,(n+1998)/1999) FROM last WHERE n IS NOT NULL
        \\ UNION ALL SELECT min(run_idx+stride,final_idx),final_idx,stride FROM chosen WHERE run_idx<final_idx
        \\)
        \\SELECT r.run_idx,r.ns,r.instructions,r.cycles,1.0*r.instructions/nullif(r.cycles,0) AS ipc,
        \\ 1.0*r.cycles/nullif(r.ns,0) AS effective_ghz
        \\FROM chosen CROSS JOIN bench_run_samples r ON r.case_id=?2 AND r.run_idx=chosen.run_idx
        \\ WHERE EXISTS (SELECT 1 FROM bench_cases c WHERE c.case_id=?2 AND c.target_id=?1) ORDER BY r.run_idx
        ,
    },
    // The step above can pass over the runs that matter most.
    .{
        .key = "slowest",
        .statement =
        \\SELECT r.run_idx,r.ns,r.instructions,r.cycles,1.0*r.instructions/nullif(r.cycles,0) AS ipc,
        \\ 1.0*r.cycles/nullif(r.ns,0) AS effective_ghz
        \\FROM bench_run_samples r JOIN bench_cases c USING(case_id)
        \\ WHERE c.target_id=?1 AND r.case_id=?2 AND (SELECT count(*) FROM bench_run_samples n WHERE n.case_id=?2)>2000
        \\ ORDER BY r.ns DESC,r.run_idx LIMIT 10
        ,
    },
    .{
        // All runs, and the middle 95% of them for the closer look. A bin never
        // splits what the clock cannot tell apart: it is as wide as some whole
        // number of the smallest steps between two times, or at least two such
        // steps where the bins widen with the time.
        .key = "histogram",
        .statement = run_times ++
            \\, step(tick) AS (SELECT coalesce(min(gap),1) FROM (SELECT ns-lag(ns) OVER (ORDER BY ns) AS gap FROM times)
            \\), parts(part,lo,hi) AS (
            \\ SELECT 'all',1.0*min(ns),1.0*max(ns) FROM times HAVING count(*)>0
            \\ UNION ALL SELECT 'middle',1.0*lo,1.0*hi FROM middle WHERE lo IS NOT NULL
            \\), shapes AS (
            \\ SELECT part,lo,hi,tick,part='all' AND lo>0 AND hi>=4*lo AS log,tick*max(1,ceil((hi-lo+tick)/(12.0*tick))) AS width,
            \\ CASE WHEN lo>0 AND hi>lo THEN max(1,min(24,CAST(ln(hi/lo)/ln(1+2.0*tick/lo) AS INTEGER))) END AS bins
            \\ FROM parts CROSS JOIN step
            \\), placed AS (
            \\ SELECT p.*,t.n,CASE WHEN log THEN min(bins-1,CAST(bins*ln(t.ns/lo)/ln(hi/lo) AS INTEGER)) ELSE CAST((t.ns-lo)/width AS INTEGER) END AS bin
            \\ FROM shapes p JOIN times t ON t.ns BETWEEN p.lo AND p.hi
            \\)
            \\SELECT part,log,CASE WHEN log THEN lo*exp(ln(hi/lo)*bin/bins) ELSE lo+bin*width END AS lo,
            \\ CASE WHEN log THEN lo*exp(ln(hi/lo)*(bin+1)/bins) ELSE min(lo+(bin+1)*width,hi+tick) END AS hi,sum(n) AS count
            \\FROM placed GROUP BY part,bin ORDER BY part,bin
        ,
    },
    // The middle 95% of all runs, how many take less and more time, and how
    // many take more than twice the median. A sample with the slowest runs
    // added cannot tell.
    .{
        .key = "middle",
        .statement = run_times ++
            \\SELECT lo,hi,(SELECT coalesce(sum(n),0) FROM times WHERE ns<lo) AS below,(SELECT coalesce(sum(n),0) FROM times WHERE ns>hi) AS above,
            \\ (SELECT coalesce(sum(n),0) FROM times WHERE ns>2*(SELECT min(ns) FROM times WHERE 2*upto>=total)) AS over_twice,
            \\ (SELECT max(total) FROM times) AS total
            \\FROM middle WHERE lo IS NOT NULL
        ,
    },
};

const flame_cte =
    \\WITH w AS (
    \\ SELECT w.stack_id, sum(CASE WHEN w.case_id=?2 THEN w.weight ELSE 0 END) AS a,
    \\ sum(CASE WHEN w.case_id=?3 THEN w.weight ELSE 0 END) AS b
    \\ FROM bench_profile_weights w JOIN bench_cases c USING(case_id)
    \\ WHERE c.target_id=?1 AND w.case_id IN (?2,?3) AND w.series=?4 GROUP BY w.stack_id
    \\), totals AS (SELECT sum(a) a,sum(b) b FROM w), shares AS (
    \\ SELECT stack_id,w.a AS weight,w.b AS diff_weight,
    \\ coalesce(1.0*w.a/nullif(totals.a,0),0) AS share_a,
    \\ coalesce(1.0*w.b/nullif(totals.b,0),0) AS share_b FROM w CROSS JOIN totals
    \\)
;
const flame = [_]Query{
    .{ .key = "weights", .statement = flame_cte ++ " SELECT *,CASE WHEN ?3>0 THEN 100*(share_b-share_a) END AS delta_pp FROM shares ORDER BY stack_id" },
    .{ .key = "stacks", .statement = flame_cte ++ " SELECT s.* FROM stacks s JOIN w USING(stack_id) ORDER BY stack_id" },
    .{ .key = "frames", .statement = flame_cte ++ " SELECT * FROM frames WHERE frame_id IN (SELECT j.value FROM w JOIN stacks s USING(stack_id) JOIN json_each(s.frame_ids_json) j) ORDER BY frame_id" },
};

const witness_select = "SELECT witness_id,sha256,byte_len,shown_text,lower(hex(substr(raw_bytes,1,256))) AS hex_preview FROM witnesses WHERE ";
const witness = [_]Query{.{ .key = "witness", .statement = witness_select ++ "witness_id=?1" }};
/// The inputs that a check is likely to show first come with it, so that they
/// do not appear late. The page asks for any other one by its id.
fn witnesses(comptime chosen: []const u8) Query {
    return .{ .key = "witnesses", .statement = witness_select ++ "byte_len<=65536 AND witness_id IN (" ++ chosen ++ ") LIMIT 40" };
}
const source = [_]Query{.{ .key = "source", .statement = "SELECT * FROM source_files WHERE source_id=?1" }};
const target = scoped("target", "targets", "target_id");
/// The notes of one target and of the whole run, which limit it as well.
const notes: Query = .{ .key = "notes", .statement = "SELECT * FROM notes WHERE target_id=?1 OR target_id IS NULL ORDER BY note_id" };
const target_lookup = "SELECT kind FROM targets WHERE target_id=?1";

const max_query_bytes = 8 * 1024 * 1024;
const max_read_rows = 200_000;
const max_sql_rows = 5000;

fn valueJson(j: *std.json.Stringify, value: db.Value) !void {
    switch (value) {
        .null_value => try j.write(null),
        .integer => |v| try j.write(v),
        .real => |v| if (std.math.isFinite(v)) try j.write(v) else try j.write(null),
        .text => |v| if (std.unicode.utf8ValidateSlice(v)) try j.write(v) else try j.write(null),
        .blob => |v| {
            var hex: [512]u8 = undefined;
            const n = @min(v.len, hex.len / 2);
            for (v[0..n], 0..) |byte, i| {
                hex[i * 2] = "0123456789abcdef"[byte >> 4];
                hex[i * 2 + 1] = "0123456789abcdef"[byte & 15];
            }
            try j.write(.{ .blob_bytes = v.len, .hex_preview = hex[0 .. n * 2] });
        },
    }
}

/// The recording and the program serving it, for the commands of a target.
const Source = struct {
    database_path: []const u8,
    program: ?[]const u8 = null,
    shells: []const commands.Shell = commands.host_shells,
};

const Params = struct { target_id: i64 = 0, case_id: i64 = 0, diff_case: i64 = 0, series: ?[]const u8 = null, report_name: ?[]const u8 = null };

fn queryRows(database: db.Database, out: *std.Io.Writer.Allocating, j: *std.json.Stringify, query: Query, params: Params, count: u8) !usize {
    var sql = query.statement;
    if (query.requires_column) |column| {
        const check = try database.prepare("SELECT 1 FROM pragma_table_info(?) WHERE name=?");
        defer check.finalize();
        try check.bindText(1, column.table);
        try check.bindText(2, column.name);
        if (try check.step() != .row) sql = query.fallback_statement.?;
    }
    if (query.requires_table) |table| {
        const check = try database.prepare("SELECT 1 FROM sqlite_schema WHERE type IN ('table','view') AND name=?");
        defer check.finalize();
        try check.bindText(1, table);
        if (try check.step() != .row) {
            if (query.fallback_statement) |fallback| {
                sql = fallback;
            } else {
                try j.objectField(query.key);
                try j.beginArray();
                try j.endArray();
                return 0;
            }
        }
    }
    var statement = try database.prepare(sql);
    defer statement.finalize();
    if (count >= 1) try statement.bindInt(1, params.target_id);
    if (count >= 2) try statement.bindInt(2, params.case_id);
    if (count >= 3) try statement.bindInt(3, params.diff_case);
    if (count >= 4) try statement.bindText(4, params.series orelse "cpu");
    try j.objectField(query.key);
    try j.beginArray();
    const columns = statement.columns();
    var rows: usize = 0;
    while (try statement.step() == .row) : (rows += 1) {
        if (rows >= max_read_rows or out.written().len > max_query_bytes) return error.ResultTooLarge;
        try j.beginObject();
        for (0..columns) |column| {
            try j.objectField(statement.columnName(column));
            try valueJson(j, statement.column(column));
        }
        try j.endObject();
    }
    try j.endArray();
    if (out.written().len > max_query_bytes) return error.ResultTooLarge;
    return rows;
}

fn slice(arena: std.mem.Allocator, database: db.Database, queries: []const Query, params: Params, count: u8, detail: ?Source) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var j: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
    try j.beginObject();
    if (params.report_name) |name| {
        try j.objectField("report_file");
        // `writer_gone` is 1 when the run never finished and its suite is gone,
        // 0 when that suite still runs, and null when neither is known.
        const gone: ?u8 = if (try database.writerGone()) |gone| @intFromBool(gone) else null;
        try j.write(.{.{ .name = name, .writer_gone = gone }});
    }
    if (detail) |from| {
        _ = try queryRows(database, &out, &j, run_metadata, .{}, 0);
        _ = try queryRows(database, &out, &j, host, .{}, 0);
        _ = try queryRows(database, &out, &j, target, params, 1);
        _ = try queryRows(database, &out, &j, notes, params, 1);
        _ = try queryRows(database, &out, &j, related_links, params, 1);
        try j.objectField("commands");
        const program = try recorded_commands.executable(arena, profile_command.io(), database, params.target_id, from.program);
        try j.write(if (program) |executable| try recorded_commands.rows(arena, database, params.target_id, .{ .database_path = from.database_path, .executable = executable, .shells = from.shells }) else &.{});
    }
    for (queries) |query| {
        const rows = try queryRows(database, &out, &j, query, params, count);
        if (rows == 0 and (eql(u8, query.key, "witness") or eql(u8, query.key, "source"))) return error.NotFound;
    }
    try j.endObject();
    return out.written();
}

fn userQuery(arena: std.mem.Allocator, database: db.Database, body: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, body, " \t\r\n");
    const input = if (std.mem.startsWith(u8, trimmed, "{"))
        (std.json.parseFromSlice(struct { sql: []const u8 }, arena, trimmed, .{}) catch return error.BadSqlRequest).value.sql
    else
        trimmed;
    if (input.len == 0 or std.mem.indexOfScalar(u8, input, 0) != null) return error.BadSqlRequest;
    const sql = try arena.dupeSentinel(u8, input, 0);
    const start = serve.nowNs();
    var statement = try database.prepareUserQuery(sql);
    defer statement.finalize();
    var out: std.Io.Writer.Allocating = .init(arena);
    var j: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
    try j.beginObject();
    try j.objectField("columns");
    try j.beginArray();
    const columns = statement.columns();
    for (0..columns) |column| try j.write(statement.columnName(column));
    try j.endArray();
    try j.objectField("rows");
    try j.beginArray();
    var rows: usize = 0;
    var truncated = false;
    while (try statement.step() == .row) : (rows += 1) {
        if (rows >= max_sql_rows or out.written().len > max_query_bytes) {
            truncated = true;
            break;
        }
        try j.beginArray();
        for (0..columns) |column| try valueJson(&j, statement.column(column));
        try j.endArray();
    }
    try j.endArray();
    try j.objectField("truncated");
    try j.write(truncated);
    try j.objectField("elapsed_ms");
    try j.write((serve.nowNs() -| start) / std.time.ns_per_ms);
    try j.endObject();
    return out.written();
}

fn isDiscipline(kind: []const u8, discipline: []const u8) bool {
    if (eql(u8, discipline, "bench")) return eql(u8, kind, "bench_workload") or eql(u8, kind, "bench_scenario");
    if (eql(u8, discipline, "model")) return eql(u8, kind, "model_explore");
    if (eql(u8, discipline, "mutants")) return eql(u8, kind, "model_mutants") or eql(u8, kind, "fuzz_mutants");
    return eql(u8, kind, discipline);
}

fn targetMatches(database: db.Database, target_id: i64, discipline: []const u8) !bool {
    var statement = try database.prepare(target_lookup);
    defer statement.finalize();
    try statement.bindInt(1, target_id);
    if (try statement.step() != .row) return false;
    return switch (statement.column(0)) {
        .text => |kind| isDiscipline(kind, discipline),
        else => false,
    };
}

fn rawWitness(arena: std.mem.Allocator, database: db.Database, witness_id: i64) !serve.Response {
    var statement = try database.prepare("SELECT raw_bytes FROM witnesses WHERE witness_id=?1");
    defer statement.finalize();
    try statement.bindInt(1, witness_id);
    if (try statement.step() != .row) return error.NotFound;
    const bytes = switch (statement.column(0)) {
        .blob => |value| value,
        else => return error.InvalidWitness,
    };
    return .{
        .content_type = "application/octet-stream",
        .extra_headers = "Content-Disposition: attachment\r\n",
        .body = try arena.dupe(u8, bytes),
    };
}

fn caseBelongs(database: db.Database, target_id: i64, case_id: i64) !bool {
    var statement = try database.prepare("SELECT 1 FROM bench_cases WHERE target_id=?1 AND case_id=?2");
    defer statement.finalize();
    try statement.bindInt(1, target_id);
    try statement.bindInt(2, case_id);
    return try statement.step() == .row;
}

fn parseId(raw: []const u8) ?i64 {
    if (raw.len == 0) return null;
    for (raw) |c| if (!std.ascii.isDigit(c)) return null;
    const id = std.fmt.parseInt(i64, raw, 10) catch return null;
    return if (id > 0) id else null;
}

fn read(arena: std.mem.Allocator, database: db.Database, api: []const u8, req: serve.Request, from: Source) !serve.Response {
    const report_name = std.fs.path.basename(from.database_path);
    if (eql(u8, api, "suite")) return .{ .body = try slice(arena, database, &overview, .{ .report_name = report_name }, 0, null) };
    var path = std.mem.splitScalar(u8, api, '/');
    const discipline = path.next() orelse return error.NotFound;
    const id = parseId(path.next() orelse return error.NotFound) orelse return error.BadId;
    const suffix = path.next() orelse "";
    if (path.next() != null) return error.NotFound;
    var params: Params = .{ .target_id = id };
    if (eql(u8, discipline, "witness")) {
        if (eql(u8, suffix, "raw")) return rawWitness(arena, database, id);
        if (suffix.len != 0) return error.NotFound;
        return .{ .body = try slice(arena, database, &witness, params, 1, null) };
    }
    if (eql(u8, discipline, "source") and suffix.len == 0) return .{ .body = try slice(arena, database, &source, params, 1, null) };
    if (!try targetMatches(database, id, discipline)) return error.NotFound;
    if (eql(u8, discipline, "bench") and suffix.len > 0) {
        params.case_id = parseId(serve.queryParam(arena, req.query, "case") orelse "") orelse return error.BadId;
        if (!try caseBelongs(database, id, params.case_id)) return error.NotFound;
        if (eql(u8, suffix, "runs")) return .{ .body = try slice(arena, database, &runs, params, 2, null) };
        if (!eql(u8, suffix, "flame")) return error.NotFound;
        params.series = serve.queryParam(arena, req.query, "series") orelse "cpu";
        if (serve.queryParam(arena, req.query, "diff_case")) |diff| {
            params.diff_case = parseId(diff) orelse return error.BadId;
            if (!try caseBelongs(database, id, params.diff_case)) return error.NotFound;
        }
        return .{ .body = try slice(arena, database, &flame, params, 4, null) };
    }
    if (suffix.len > 0) return error.NotFound;
    params.report_name = report_name;
    if (eql(u8, discipline, "profile") and try tableExists(database, "probes")) {
        if (serve.queryParam(arena, req.query, "probe")) |value| params.case_id = parseId(value) orelse return error.BadId;
        return .{ .body = try slice(arena, database, &profile_probe, params, 2, from) };
    }
    const queries: []const Query = if (eql(u8, discipline, "bench")) &bench else if (eql(u8, discipline, "fuzz")) &fuzz else if (eql(u8, discipline, "model")) &model else if (eql(u8, discipline, "solve")) &solve else if (eql(u8, discipline, "mutants")) &mutants else if (eql(u8, discipline, "profile")) &profile else return error.NotFound;
    return .{ .body = try slice(arena, database, queries, params, 1, from) };
}

fn tableExists(database: db.Database, table: []const u8) !bool {
    const check = try database.prepare("SELECT 1 FROM sqlite_schema WHERE type='table' AND name=?");
    defer check.finalize();
    try check.bindText(1, table);
    return try check.step() == .row;
}

/// Whether the suite is done with its recording. It still closes the file and
/// reads its report from it after it has saved that the run has finished, and
/// a measurement that starts then makes it fail.
fn runFinished(database: db.Database) !bool {
    if (database.writer_held == true) return false;
    const stmt = try database.prepare("SELECT 1 FROM run_meta WHERE id=1 AND finished_at_utc IS NOT NULL");
    defer stmt.finalize();
    return try stmt.step() == .row;
}

const ProbeRequest = struct { target_id: i64, sizes: ?[]const u64 = null, witness_ids: ?[]const i64 = null };
const CancelRequest = struct { id: i64 };

/// A measurement holds the database alone for a moment while it opens and
/// closes its write-ahead log, and a request that arrives then finds it busy
/// or finds the log gone. Wait that out, so the page never sees it.
const settle_ns = 2 * std.time.ns_per_s;

fn openSnapshot(path: [:0]const u8) db.Error!db.Database {
    const deadline = serve.nowNs() + settle_ns;
    while (true) {
        return trySnapshot(path) catch |err| {
            if (err == error.UnsupportedSchema or serve.nowNs() >= deadline) return err;
            serve.napMs(20);
            continue;
        };
    }
}

/// One view of the database until it is closed. The read in it takes the
/// shared lock, which `BEGIN` alone does not.
fn trySnapshot(path: [:0]const u8) db.Error!db.Database {
    const database = try db.Database.openReadOnly(path);
    errdefer database.close();
    try database.exec("BEGIN; SELECT id FROM run_meta;");
    return database;
}

const State = struct {
    path: [:0]const u8,
    /// The program for new measurements, when the report is live.
    executable: ?[]const u8 = null,
    source: Source,
    job: serve.Job = .{},
    probe_id: i64 = 0,
    probe_target: i64 = 0,
    scratch: ?[]const u8 = null,
    /// Whether the recording can hold a new measurement, once that was asked.
    takes_measurements: ?bool = null,

    fn takesMeasurements(self: *State, database: db.Database) !bool {
        if (self.takes_measurements == null) self.takes_measurements = try database.takesMeasurements();
        return self.takes_measurements.?;
    }

    fn start(self: *State, arena: std.mem.Allocator, database: db.Database, api: []const u8, body: []const u8) !serve.Response {
        const executable = self.executable orelse return error.ArchiveOnly;
        if (!try self.takesMeasurements(database)) return error.OlderRecording;
        if (self.probe_id != 0 or !try runFinished(database)) return error.Busy;
        const req = std.json.parseFromSliceLeaky(ProbeRequest, arena, body, .{}) catch return error.BadProbe;
        const is_profile = eql(u8, api, "profile");
        if (req.target_id <= 0 or !try targetMatches(database, req.target_id, if (is_profile) "profile" else "bench")) return error.NotFound;
        if (is_profile and req.sizes != null or !is_profile and req.witness_ids != null) return error.BadProbe;
        const sequence = blk: {
            const stmt = try database.prepare("SELECT coalesce(max(probe_id),0)+1 FROM probes");
            defer stmt.finalize();
            if (try stmt.step() != .row) return error.BadProbe;
            break :blk stmt.column(0).integer;
        };
        const scratch = try @import("../suite_command.zig").scratchDir(arena, "roc-star-probe") orelse return error.CannotCreateProbeDirectory;
        errdefer std.Io.Dir.cwd().deleteTree(profile_command.io(), scratch) catch {};
        const stored_scratch = try gpa.dupe(u8, scratch);
        errdefer gpa.free(stored_scratch);
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(arena, &.{ executable, "__suite_probe", self.path, try std.fmt.allocPrint(arena, "{d}", .{req.target_id}), try std.fmt.allocPrint(arena, "{d}", .{sequence}), stored_scratch });
        if (is_profile) {
            const ids = req.witness_ids orelse return error.BadProbe;
            if (ids.len == 0 or ids.len > 64) return error.BadProbe;
            const valid = try database.prepare("SELECT 1 FROM profile_inputs WHERE target_id=?1 AND witness_id=?2 LIMIT 1");
            defer valid.finalize();
            for (ids) |id| {
                if (id < 1) return error.BadProbe;
                try valid.bindInt(1, req.target_id);
                try valid.bindInt(2, id);
                if (try valid.step() != .row) return error.NotFound;
                try valid.reset();
                try argv.append(arena, try std.fmt.allocPrint(arena, "{d}", .{id}));
            }
        } else if (req.sizes) |sizes| {
            if (sizes.len == 0 or sizes.len > 64) return error.BadProbe;
            const workload = try database.prepare("SELECT 1 FROM targets WHERE target_id=? AND kind='bench_workload'");
            defer workload.finalize();
            try workload.bindInt(1, req.target_id);
            if (try workload.step() != .row) return error.BadProbe;
            var words: std.ArrayList(u8) = .empty;
            for (sizes, 0..) |size, i| {
                if (size == 0) return error.BadProbe;
                try words.print(arena, "{s}{d}", .{ if (i == 0) "" else ",", size });
            }
            try argv.append(arena, words.items);
        }
        try self.job.exec(arena, argv.items, &.{});
        self.job.deadline_ns = self.job.started_ns + 30 * 60 * std.time.ns_per_s;
        self.probe_id = sequence;
        self.probe_target = req.target_id;
        self.scratch = stored_scratch;
        return .{ .status = 202, .body = serve.writeJson(arena, .{ .probe_id = sequence, .status = "running" }) };
    }

    fn cancel(self: *State, arena: std.mem.Allocator, body: []const u8) !serve.Response {
        if (self.executable == null) return error.ArchiveOnly;
        const req = std.json.parseFromSliceLeaky(CancelRequest, arena, body, .{}) catch return error.BadProbe;
        if (!self.job.running() or req.id != self.probe_id) return error.NotFound;
        self.job.cancel();
        return .{ .status = 202, .body = serve.writeJson(arena, .{ .probe_id = self.probe_id, .status = "cancelled" }) };
    }

    fn list(self: *State, arena: std.mem.Allocator, database: db.Database, req: serve.Request) !serve.Response {
        const enabled = self.executable != null and try self.takesMeasurements(database);
        const ready = try runFinished(database);
        const target_id = parseId(serve.queryParam(arena, req.query, "target") orelse "") orelse return error.BadId;
        var out: std.Io.Writer.Allocating = .init(arena);
        var j: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        try j.beginObject();
        try j.objectField("live");
        try j.write(.{.{ .enabled = @as(u8, @intFromBool(enabled)), .busy = @as(u8, @intFromBool(enabled and (!ready or self.job.running()))) }});
        _ = try queryRows(database, &out, &j, probe_rows, .{ .target_id = target_id }, 1);
        try j.endObject();
        return .{ .body = out.written() };
    }

    fn probeError(arena: std.mem.Allocator, err: anyerror) serve.Response {
        return switch (err) {
            error.ArchiveOnly => serve.errorJson(arena, 409, "Run the suite with --serve to take new measurements."),
            error.OlderRecording => serve.errorJson(arena, 409, "An older version made this recording, and it cannot hold a new measurement. Run the suite again."),
            error.Busy => serve.errorJson(arena, 409, "Wait for the current suite or probe to finish."),
            error.BadProbe, error.BadId => serve.errorJson(arena, 400, "Supply a target ID and valid probe inputs."),
            error.NotFound => serve.errorJson(arena, 404, "No matching target, witness or probe."),
            else => serve.errorJson(arena, 500, "Could not run the suite probe."),
        };
    }

    fn handle(ctx: *anyopaque, arena: std.mem.Allocator, api: []const u8, req: serve.Request) serve.Response {
        const self: *State = @ptrCast(@alignCast(ctx));
        const sql = eql(u8, api, "sql");
        const start_probe = eql(u8, api, "bench/runs") or (eql(u8, api, "profile") and req.isPost());
        const cancel_probe = eql(u8, api, "bench/cancel");
        if ((sql or start_probe or cancel_probe) and !req.isPost()) return serve.methodNotAllowed(arena, "POST");
        if (cancel_probe) return self.cancel(arena, req.body) catch |err| probeError(arena, err);
        if (!sql and !start_probe and !req.isGet()) return serve.methodNotAllowed(arena, "GET, HEAD");
        const database = openSnapshot(self.path) catch return serve.errorJson(arena, 503, "The suite database is unavailable.");
        defer database.close();
        if (start_probe) return self.start(arena, database, api, req.body) catch |err| probeError(arena, err);
        if (eql(u8, api, "probes")) return self.list(arena, database, req) catch |err| probeError(arena, err);
        if (sql) {
            const body = userQuery(arena, database, req.body) catch |err| return serve.errorJson(arena, 400, switch (err) {
                error.BadSqlRequest => "Enter one read-only SQL query.",
                error.InvalidQuery => "Submit one read-only SELECT without parameters.",
                error.QueryTimeout => "Query exceeded the two-second limit.",
                else => if (arena.dupe(u8, database.message())) |message| message else |_| "SQL query failed.",
            });
            return .{ .body = body };
        }
        return read(arena, database, api, req, self.source) catch |err| switch (err) {
            error.NotFound => serve.errorJson(arena, 404, "No matching suite data."),
            error.BadId => serve.errorJson(arena, 400, "Supply a positive numeric ID."),
            error.ResultTooLarge => serve.errorJson(arena, 413, "This slice is too large. Use a narrower SQL query."),
            else => serve.errorJson(arena, 500, "Could not read the suite data."),
        };
    }

    fn later(_: *anyopaque, _: std.mem.Allocator, _: u32) ?serve.Response {
        return null;
    }
    fn tick(ctx: *anyopaque) void {
        const self: *State = @ptrCast(@alignCast(ctx));
        if (self.probe_id == 0) return;
        self.job.poll(gpa);
        if (!self.job.finished()) return;
        self.complete() catch return;
        self.job.deinit(gpa);
        self.probe_id = 0;
        if (self.scratch) |folder| {
            std.Io.Dir.cwd().deleteTree(profile_command.io(), folder) catch {};
            gpa.free(folder);
            self.scratch = null;
        }
    }

    fn complete(self: *State) !void {
        if (self.job.succeeded()) return;
        // The job and its descendants are gone. Recover a cancellation or
        // abrupt failure while preserving any complete cases it committed.
        const database = try db.Database.openProbeWriter(self.path);
        defer database.close();
        var message: [128]u8 = undefined;
        try database.run(
            \\INSERT INTO probes(probe_id,target_id,status,started_at_utc,finished_at_utc,summary)
            \\VALUES (?1,?2,?3,strftime('%Y-%m-%dT%H:%M:%fZ','now'),strftime('%Y-%m-%dT%H:%M:%fZ','now'),?4)
            \\ON CONFLICT(probe_id) DO UPDATE SET status=excluded.status,finished_at_utc=excluded.finished_at_utc,summary=excluded.summary
            \\WHERE probes.status='running'
        , .{ self.probe_id, self.probe_target, if (self.job.cancelled) "cancelled" else "error", self.job.outcome(&message) });
        try database.finish();
    }

    fn fds(ctx: *anyopaque, out: *std.ArrayList(c_int), allocator: std.mem.Allocator) void {
        const self: *State = @ptrCast(@alignCast(ctx));
        self.job.addFds(out, allocator);
    }

    fn shutdown(ctx: *anyopaque) void {
        const self: *State = @ptrCast(@alignCast(ctx));
        self.job.cancel();
        const deadline = serve.nowNs() + std.time.ns_per_s;
        while (self.probe_id != 0 and serve.nowNs() < deadline) {
            tick(ctx);
            if (self.probe_id != 0) {
                if (@import("builtin").os.tag == .windows) @import("../native.zig").Sleep(10) else _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 10 * std.time.ns_per_ms }, null);
            }
        }
    }
};

pub fn run(path: []const u8, executable: ?[]const u8, options: serve.Options) noreturn {
    const z_path = std.heap.c_allocator.dupeSentinel(u8, path, 0) catch std.c._exit(2);
    const database = db.Database.openReadOnly(z_path) catch |err| {
        const what_to_do = if (advice.find("serve", err)) |known| known.text else "the recording cannot be opened";
        serve.print("roc-star serve: {s}: {s}: {s}\n", .{ @errorName(err), path, what_to_do });
        std.c._exit(2);
    };
    database.close();
    // The commands sent must run from any directory.
    const root = std.process.currentPathAlloc(profile_command.io(), gpa) catch std.c._exit(2);
    var state: State = .{
        .path = z_path,
        .executable = executable,
        .source = .{
            .database_path = std.fs.path.resolve(gpa, &.{ root, path }) catch std.c._exit(2),
            .program = std.process.executablePathAlloc(profile_command.io(), gpa) catch null,
        },
    };
    serve.run(.{
        .ctx = &state,
        .handle = State.handle,
        .later = State.later,
        .tick = State.tick,
        .fds = State.fds,
        .shutdown = State.shutdown,
        .what = path,
        .initial_route = "/suite",
    }, options);
}

test "a measurement waits until the suite has let its recording go" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/held.sqlite", .{dir.sub_path}, 0);
    defer std.testing.allocator.free(path);
    const writer = try db.Database.create(path);
    defer writer.close();
    const lock = db.WriterLock.take(path) orelse return error.SkipZigTest;
    try writer.exec("UPDATE run_meta SET status='completed',finished_at_utc='2026-01-01T00:00:00.000Z'");
    for ([_]bool{ false, true }) |finished| {
        const reader = try openSnapshot(path);
        defer reader.close();
        try std.testing.expectEqual(finished, try runFinished(reader));
        if (!finished) lock.release();
    }
}

test "suite endpoints read independent slices and preserve raw witnesses" {
    const arena = std.heap.page_allocator;
    // Use a fresh writeable test DB and read through the same snapshot setup
    // as the HTTP handler. This exercises route SQL against the built schema.
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const path = try std.fmt.allocPrintSentinel(arena, ".zig-cache/tmp/{s}/report.sqlite", .{dir.sub_path}, 0);
    defer arena.free(path);
    const writer = try db.Database.create(path);
    defer writer.close();
    try writer.exec(
        \\INSERT INTO targets(target_id,seq_order,name,kind,status) VALUES
        \\  (1,1,'solve','solve','verified'), (2,2,'model','model_explore','verified'),
        \\  (3,3,'fuzz','fuzz','verified'), (4,4,'bench','bench_workload','verified'),
        \\  (5,5,'profile','profile','verified'), (6,6,'mutants','model_mutants','verified');
    );
    try writer.exec(
        \\INSERT INTO solve_claims(claim_id,target_id,name,query_kind,verdict,conflicts,conflict_budget,certified,certify_requested)
        \\ VALUES (1,1,'c1','prove','Proved',4,100,1,1),(2,2,'sym_step','prove','Proved',2,100,1,1);
        \\INSERT INTO mutant_summaries(target_id,mode,baseline_ok,total_mutants,killed_mutants,survived_mutants,mutation_score_pct,paired_target_id)
        \\ VALUES (6,'model_mutants',1,4,4,0,100.0,2);
        \\INSERT INTO evidence_links(from_target_id,to_target_id,link_kind,note) VALUES
        \\  (1,3,'solve_to_fuzz','paired'),(2,3,'model_to_fuzz','paired'),(6,2,'mutants_to_spec','mutants');
    );
    try writer.exec(
        \\INSERT INTO bench_cases(case_id,target_id,case_index,label,runs,warmup_runs,wall_ns,cpu_runs,cpu_wall_ns,start_offset_ms)
        \\ VALUES(1,4,0,'small',1,0,10,1,10,0),(2,4,1,'large',1,0,20,1,20,0);
        \\INSERT INTO bench_run_samples(case_id,run_idx,ns,instructions,cycles) VALUES (1,0,10,40,20);
        \\INSERT INTO frames(frame_id,name,module,line,kind) VALUES (1,'test','Main',1,'roc');
        \\INSERT INTO stacks(stack_id,depth,frame_ids_json) VALUES (1,1,'[1]');
        \\INSERT INTO bench_profile_weights(case_id,series,stack_id,weight) VALUES (1,'cpu',1,10),(2,'cpu',1,20);
        \\INSERT INTO source_files(source_id,module,path,sha256,content) VALUES (1,'Main','Main.roc','test-sha','hello');
    );
    try writer.exec(
        \\INSERT INTO model_runs(target_id,mode,verdict,extent,paired_target_id)
        \\ VALUES (2,'bfs_search','Holds','Exhausted',3),(3,'walk_fuzz','passed','Fuzzing',NULL);
        \\INSERT INTO model_trace_histogram(target_id,minimum,inputs) VALUES (3,63,3),(3,64,5);
    );
    const id = try writer.storeWitness(&.{ 'r', 0, 255 }, "an input");
    const witness_path = try std.fmt.allocPrint(arena, "witness/{d}", .{id});
    defer arena.free(witness_path);
    const raw_path = try std.fmt.allocPrint(arena, "{s}/raw", .{witness_path});
    defer arena.free(raw_path);
    var state: State = .{ .path = path, .source = .{ .database_path = "/tmp/report.sqlite" } };
    var reply_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer reply_arena.deinit();
    const reply = reply_arena.allocator();
    const get: serve.Request = .{ .method = "GET", .path = "", .target = "", .query = "", .keep_alive = true };
    for ([_][]const u8{ "suite", "solve/1", "model/2", "fuzz/3", "bench/4", "profile/5", witness_path }) |api| {
        const response = State.handle(&state, reply, api, get);
        try std.testing.expectEqual(@as(u16, 200), response.status);
        const parsed = try std.json.parseFromSlice(std.json.Value, reply, response.body, .{});
        try std.testing.expect(parsed.value.object.count() > 0);
        // No program is known to run this recording, so none is offered.
        const detail = !eql(u8, api, "suite") and !std.mem.startsWith(u8, api, "witness");
        if (parsed.value.object.get("commands")) |sent| try std.testing.expectEqual(@as(usize, 0), sent.array.items.len) else try std.testing.expect(!detail);
    }
    try writer.exec("UPDATE targets SET status='finding' WHERE target_id=3");
    try writer.exec("INSERT INTO fuzz_findings(target_id,finding_kind,message,original_bytes) VALUES(3,'roc_crash','example failed',3)");
    const suite_resp = State.handle(&state, reply, "suite", get);
    try std.testing.expectEqual(@as(u16, 200), suite_resp.status);
    const suite_read = try std.json.parseFromSlice(std.json.Value, reply, suite_resp.body, .{});
    const suite_assurance = suite_read.value.object.get("assurance").?.array.items;
    try std.testing.expectEqual(@as(usize, 6), suite_assurance.len);
    const repairs = suite_read.value.object.get("repairs").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), repairs.len);
    try std.testing.expectEqualStrings("roc_crash", repairs[0].object.get("failure_mode").?.string);

    const model_body = State.handle(&state, reply, "model/2", get);
    try std.testing.expectEqual(@as(u16, 200), model_body.status);
    const model_read = try std.json.parseFromSlice(std.json.Value, reply, model_body.body, .{});
    // The page reads the list of checks once, from the answer for the suite.
    try std.testing.expect(model_read.value.object.get("navigation") == null);
    const model_claims = model_read.value.object.get("claims").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), model_claims.len);
    try std.testing.expectEqualStrings("sym_step", model_claims[0].object.get("name").?.string);
    const model_assurance = model_read.value.object.get("assurance").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), model_assurance.len);
    const model_links = model_read.value.object.get("related_links").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), model_links.len);
    var saw_mutant_link = false;
    for (model_links) |lnk| {
        if (std.mem.eql(u8, lnk.object.get("link_kind").?.string, "mutants_to_spec")) {
            saw_mutant_link = true;
            try std.testing.expectEqualStrings("incoming", lnk.object.get("direction").?.string);
            const score_val = lnk.object.get("peer_mutation_score_pct").?;
            const score_num: f64 = switch (score_val) {
                .float => |f| f,
                .integer => |n| @floatFromInt(n),
                else => return error.UnexpectedType,
            };
            try std.testing.expectEqual(@as(f64, 100.0), score_num);
        }
    }
    try std.testing.expect(saw_mutant_link);

    const mutants_resp = State.handle(&state, reply, "mutants/6", get);
    try std.testing.expectEqual(@as(u16, 200), mutants_resp.status);
    const mutants_read = try std.json.parseFromSlice(std.json.Value, reply, mutants_resp.body, .{});
    const mutant_rows = mutants_read.value.object.get("mutants").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), mutant_rows.len);
    try std.testing.expectEqual(@as(i64, 4), mutant_rows[0].object.get("total_mutants").?.integer);
    try std.testing.expectEqual(@as(usize, 1), mutants_read.value.object.get("related_links").?.array.items.len);
    try std.testing.expectEqual(@as(u16, 404), State.handle(&state, reply, "mutants/2", get).status);

    const solve_resp = State.handle(&state, reply, "solve/1", get);
    try std.testing.expectEqual(@as(u16, 200), solve_resp.status);
    const solve_read = try std.json.parseFromSlice(std.json.Value, reply, solve_resp.body, .{});
    try std.testing.expectEqual(@as(usize, 1), solve_read.value.object.get("assurance").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 1), solve_read.value.object.get("related_links").?.array.items.len);

    const fuzz_resp = State.handle(&state, reply, "fuzz/3", get);
    try std.testing.expectEqual(@as(u16, 200), fuzz_resp.status);
    const fuzz_read = try std.json.parseFromSlice(std.json.Value, reply, fuzz_resp.body, .{});
    try std.testing.expectEqual(@as(usize, 1), fuzz_read.value.object.get("assurance").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 2), fuzz_read.value.object.get("related_links").?.array.items.len);

    // Multiple witness-level fuzz_to_profile links between the same pair must
    // collapse to one grouped row with a witness count in both overview and detail views.
    _ = try writer.storeWitness(&.{ 'r', 1, 255 }, "second input");
    _ = try writer.storeWitness(&.{ 'r', 2, 255 }, "third input");
    try writer.exec(
        \\INSERT INTO evidence_links(from_target_id,to_target_id,link_kind,witness_id) VALUES
        \\  (3,5,'fuzz_to_profile',1),(3,5,'fuzz_to_profile',2),(3,5,'fuzz_to_profile',3);
    );
    const grouped_suite_resp = State.handle(&state, reply, "suite", get);
    try std.testing.expectEqual(@as(u16, 200), grouped_suite_resp.status);
    const grouped_suite = try std.json.parseFromSlice(std.json.Value, reply, grouped_suite_resp.body, .{});
    const grouped_links = grouped_suite.value.object.get("evidence_links").?.array.items;
    try std.testing.expectEqual(@as(usize, 4), grouped_links.len);
    try std.testing.expectEqualStrings("3 shared inputs", grouped_links[3].object.get("note").?.string);
    const grouped_fuzz_resp = State.handle(&state, reply, "fuzz/3", get);
    try std.testing.expectEqual(@as(u16, 200), grouped_fuzz_resp.status);
    const grouped_fuzz = try std.json.parseFromSlice(std.json.Value, reply, grouped_fuzz_resp.body, .{});
    try std.testing.expectEqual(@as(usize, 3), grouped_fuzz.value.object.get("related_links").?.array.items.len);
    const file_rows = model_read.value.object.get("report_file").?.array.items;
    try std.testing.expectEqualStrings("report.sqlite", file_rows[0].object.get("name").?.string);
    const model_bins = model_read.value.object.get("companion_histogram").?.array.items;
    try std.testing.expectEqual(@as(i64, 63), model_bins[0].object.get("maximum").?.integer);
    try std.testing.expectEqual(@as(i64, 71), model_bins[1].object.get("maximum").?.integer);
    try std.testing.expectEqual(@as(i64, 5), model_bins[1].object.get("count").?.integer);
    var flame_req = get;
    flame_req.query = "case=1&series=cpu&diff_case=2";
    const diff = State.handle(&state, reply, "bench/4/flame", flame_req);
    try std.testing.expectEqual(@as(u16, 200), diff.status);
    try std.testing.expect(std.mem.indexOf(u8, diff.body, "\"delta_pp\":0") != null);
    // Exercise the indexed display path separately from exact histogram
    // counts with more rows than a browser needs to draw.
    try writer.exec(
        \\WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<3999)
        \\INSERT INTO bench_run_samples(case_id,run_idx,ns,instructions,cycles)
        \\SELECT 1,i,10+(i%12),40,20 FROM n
    );
    var runs_req = get;
    runs_req.query = "case=1";
    const samples = State.handle(&state, reply, "bench/4/runs", runs_req);
    try std.testing.expectEqual(@as(u16, 200), samples.status);
    try std.testing.expect(std.mem.indexOf(u8, samples.body, "\"ipc\":2") != null);
    const run_read = try std.json.parseFromSlice(std.json.Value, reply, samples.body, .{});
    const display = run_read.value.object.get("runs").?.array.items;
    try std.testing.expect(display.len <= 2000);
    try std.testing.expectEqual(@as(i64, 3999), display[display.len - 1].object.get("run_idx").?.integer);
    try std.testing.expectEqual(@as(usize, 10), run_read.value.object.get("slowest").?.array.items.len);
    // A slow run that the display path does not sample is still sent.
    try writer.exec("UPDATE bench_run_samples SET ns=20000 WHERE case_id=1 AND run_idx=2002");
    const outlier = try std.json.parseFromSlice(std.json.Value, reply, State.handle(&state, reply, "bench/4/runs", runs_req).body, .{});
    try std.testing.expectEqual(@as(i64, 2002), outlier.value.object.get("slowest").?.array.items[0].object.get("run_idx").?.integer);
    // The middle comes from all runs, and says that this one is outside it.
    const middle = rowsOf(outlier.value, "middle")[0].object;
    for ([_][]const u8{ "lo", "hi", "below", "above" }, [_]i64{ 10, 21, 0, 1 }) |key, expected| try std.testing.expectEqual(expected, middle.get(key).?.integer);
    try writer.exec("UPDATE bench_run_samples SET ns=20 WHERE case_id=1 AND run_idx=2002");
    var count: i64 = 0;
    for (rowsOf(run_read.value, "histogram")) |bin| if (std.mem.eql(u8, bin.object.get("part").?.string, "all")) {
        count += bin.object.get("count").?.integer;
    };
    try std.testing.expectEqual(@as(i64, 4000), count);
    // One run far out leaves the usual runs apart in both ranges, and in each
    // the bins and the runs outside them add up to all runs.
    try std.testing.expectEqual(@as(i64, 1), middle.get("over_twice").?.integer);
    try std.testing.expectEqual(@as(i64, 4000), middle.get("total").?.integer);
    var sums = [_]i64{ 0, 0 };
    var bins = [_]usize{ 0, 0 };
    for (rowsOf(outlier.value, "histogram")) |bin| {
        const all = std.mem.eql(u8, bin.object.get("part").?.string, "all");
        try std.testing.expectEqual(@as(i64, @intFromBool(all)), bin.object.get("log").?.integer);
        const at = @intFromBool(all);
        sums[at] += bin.object.get("count").?.integer;
        bins[at] += 1;
        // These times are whole numbers, so a narrower bin would be empty
        // only because no time can be in it.
        var ends: [2]f64 = undefined;
        for (&ends, [_][]const u8{ "lo", "hi" }) |*end, key| end.* = switch (bin.object.get(key).?) {
            .integer => |n| @floatFromInt(n),
            .float => |n| n,
            else => return error.TestUnexpectedResult,
        };
        try std.testing.expect(ends[1] - ends[0] >= 0.999);
    }
    try std.testing.expectEqual([_]i64{ 3999, 4000 }, sums);
    try std.testing.expectEqual(@as(usize, 12), bins[0]);
    try std.testing.expect(bins[1] >= 3);
    try std.testing.expectEqual(@as(u16, 200), State.handle(&state, reply, "source/1", get).status);
    try std.testing.expectEqualSlices(u8, &.{ 'r', 0, 255 }, State.handle(&state, reply, raw_path, get).body);
    try std.testing.expectEqual(@as(u16, 404), State.handle(&state, reply, "bench/1", get).status);
    try std.testing.expectEqual(@as(u16, 405), State.handle(&state, reply, "sql", get).status);

    var sql = get;
    sql.method = "POST";
    sql.body = "SELECT count(*) AS n FROM targets";
    const result = State.handle(&state, reply, "sql", sql);
    if (result.status != 200) std.debug.print("SQL response: {s}n", .{result.body});

    try std.testing.expectEqual(@as(u16, 200), result.status);
    const decoded = try std.json.parseFromSlice(std.json.Value, reply, result.body, .{});
    try std.testing.expectEqual(@as(i64, 6), decoded.value.object.get("rows").?.array.items[0].array.items[0].integer);
    sql.body = "DELETE FROM targets";
    try std.testing.expectEqual(@as(u16, 400), State.handle(&state, reply, "sql", sql).status);
}

const TestSuite = struct {
    dir: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    path: [:0]const u8,

    fn init() !TestSuite {
        var self: TestSuite = .{ .dir = std.testing.tmpDir(.{}), .arena = .init(std.testing.allocator), .path = undefined };
        self.path = try std.fmt.allocPrintSentinel(self.arena.allocator(), ".zig-cache/tmp/{s}/report.sqlite", .{self.dir.sub_path}, 0);
        const writer = try db.Database.create(self.path);
        defer writer.close();
        try writer.exec(
            \\INSERT INTO targets(target_id,seq_order,name,kind,status) VALUES (1,1,'bench','bench_workload','verified');
            \\UPDATE run_meta SET finished_at_utc='2026-01-01T00:00:00.000Z';
        );
        try writer.finish();
        return self;
    }

    fn deinit(self: *TestSuite) void {
        self.arena.deinit();
        self.dir.cleanup();
    }
};

test "one server measures again after a measurement" {
    const fixture = std.c.getenv("ROC_STAR_SUITE_WORKER_FIXTURE") orelse return error.SkipZigTest;
    var suite: TestSuite = try .init();
    defer suite.deinit();
    const arena = suite.arena.allocator();
    // The fixture stands in for a probe: it runs for a moment and exits 0.
    var state: State = .{ .path = suite.path, .executable = std.mem.span(fixture), .source = .{ .database_path = suite.path } };
    const post: serve.Request = .{ .method = "POST", .path = "", .target = "", .query = "", .keep_alive = true, .body = "{\"target_id\":1}" };
    for (0..3) |_| {
        try std.testing.expectEqual(@as(u16, 202), State.handle(&state, arena, "bench/runs", post).status);
        const started = serve.nowNs();
        // The next look must find it running, not finished like the last one.
        State.tick(&state);
        try std.testing.expect(state.probe_id != 0 and state.job.running());
        try std.testing.expectEqual(@as(u16, 409), State.handle(&state, arena, "bench/runs", post).status);
        while (state.probe_id != 0 and serve.nowNs() - started < 20 * std.time.ns_per_s) {
            State.tick(&state);
            serve.napMs(5);
        }
        try std.testing.expectEqual(@as(i64, 0), state.probe_id);
        // A probe that was stopped or failed is recorded by the server.
        const database = try db.Database.openReadOnly(suite.path);
        defer database.close();
        const stmt = try database.prepare("SELECT count(*) FROM probes");
        defer stmt.finalize();
        try std.testing.expect(try stmt.step() == .row);
        try std.testing.expectEqual(@as(i64, 0), stmt.column(0).integer);
    }
}

test "a recording of an older version is not measured again" {
    var suite: TestSuite = try .init();
    defer suite.deinit();
    const arena = suite.arena.allocator();
    {
        const writer = try db.Database.openProbeWriter(suite.path);
        defer writer.close();
        try writer.exec("ALTER TABLE bench_cases DROP COLUMN cpu_ns");
    }
    var state: State = .{ .path = suite.path, .executable = "never started", .source = .{ .database_path = suite.path } };
    const list: serve.Request = .{ .method = "GET", .path = "", .target = "", .query = "target=1", .keep_alive = true };
    try std.testing.expect(std.mem.indexOf(u8, State.handle(&state, arena, "probes", list).body, "\"enabled\":0") != null);
    const post: serve.Request = .{ .method = "POST", .path = "", .target = "", .query = "", .keep_alive = true, .body = "{\"target_id\":1}" };
    const refused = State.handle(&state, arena, "bench/runs", post);
    try std.testing.expectEqual(@as(u16, 409), refused.status);
    try std.testing.expect(std.mem.indexOf(u8, refused.body, "An older version made this recording") != null);
    try std.testing.expectEqual(@as(i64, 0), state.probe_id);
}

test "a request waits for a measurement that holds the database" {
    var suite: TestSuite = try .init();
    defer suite.deinit();
    var state: State = .{ .path = suite.path, .source = .{ .database_path = suite.path } };
    const get: serve.Request = .{ .method = "GET", .path = "", .target = "", .query = "target=1", .keep_alive = true };
    const writer = try db.Database.openProbeWriter(suite.path);
    try writer.finish();
    // Longer than SQLite itself waits for a reader.
    try writer.exec("BEGIN EXCLUSIVE");
    const release = struct {
        fn release(held: db.Database) void {
            serve.napMs(1200);
            held.exec("COMMIT") catch {};
        }
    }.release;
    const thread = try std.Thread.spawn(.{}, release, .{writer});
    const suite_status = State.handle(&state, suite.arena.allocator(), "suite", get).status;
    thread.join();
    writer.close();
    try std.testing.expectEqual(@as(u16, 200), suite_status);
    try std.testing.expectEqual(@as(u16, 200), State.handle(&state, suite.arena.allocator(), "probes", get).status);
}

fn rowsOf(value: std.json.Value, key: []const u8) []const std.json.Value {
    return value.object.get(key).?.array.items;
}

test "the overview summarises every original profile input, and never a repeat" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    var reply_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer reply_arena.deinit();
    const arena = reply_arena.allocator();
    const path = try std.fmt.allocPrintSentinel(arena, ".zig-cache/tmp/{s}/overview.sqlite", .{dir.sub_path}, 0);
    const writer = try db.Database.create(path);
    defer writer.close();
    var state: State = .{ .path = path, .source = .{ .database_path = path } };
    const get: serve.Request = .{ .method = "GET", .path = "", .target = "", .query = "", .keep_alive = true };

    // Every section is present and empty before anything is recorded.
    const empty = try std.json.parseFromSliceLeaky(std.json.Value, arena, State.handle(&state, arena, "suite", get).body, .{});
    for (overview) |query| try std.testing.expect(empty.object.get(query.key).? == .array);
    try std.testing.expectEqual(@as(usize, 0), rowsOf(empty, "profile_summary").len);

    // The summary counts every input of the first run, and no repeat.
    try writer.exec(
        \\INSERT INTO targets(target_id,seq_order,name,kind,status) VALUES (1,1,'p','profile','verified');
        \\INSERT INTO witnesses(witness_id,sha256,byte_len,raw_bytes) VALUES (1,'w',1,x'00');
        \\WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<100)
        \\INSERT INTO profile_inputs(target_id,name,source_kind,witness_id,byte_len,accepted,ns_min,ns_median,ns_iqr,allocs,alloc_bytes,peak_live_bytes)
        \\SELECT 1,'i'||i,'example',1,i,1,1,CASE i WHEN 2 THEN 5.5 WHEN 3 THEN 9000.5 ELSE 100+i END,0,0,0,0 FROM n;
    );
    for (0..2) |round| {
        const suite = try std.json.parseFromSliceLeaky(std.json.Value, arena, State.handle(&state, arena, "suite", get).body, .{});
        const summary = rowsOf(suite, "profile_summary");
        try std.testing.expectEqual(@as(usize, 1), summary.len);
        const query = try writer.prepare("SELECT count(*),min(ns_median),max(ns_median) FROM profile_inputs WHERE target_id=1 AND probe_seq=0");
        defer query.finalize();
        _ = try query.step();
        try std.testing.expectEqual(query.column(0).integer, summary[0].object.get("inputs").?.integer);
        try std.testing.expectEqual(query.column(1).real, summary[0].object.get("ns_min").?.float);
        try std.testing.expectEqual(query.column(2).real, summary[0].object.get("ns_max").?.float);
        if (round == 0) try writer.exec(
            \\INSERT INTO profile_inputs(target_id,probe_seq,name,source_kind,witness_id,byte_len,accepted,ns_min,ns_median,ns_iqr,allocs,alloc_bytes,peak_live_bytes)
            \\VALUES (1,1,'i2','example',1,2,1,1,1,0,0,0,0),(1,1,'i3','example',1,3,1,1,99999,0,0,0,0);
        );
    }
    // A profile's detail keeps the original run and each repeat apart.
    for ([_][]const u8{ "", "probe=1" }, [_]usize{ 100, 2 }, [_]i64{ 0, 1 }) |query, count, sequence| {
        var req = get;
        req.query = query;
        const detail = try std.json.parseFromSliceLeaky(std.json.Value, arena, State.handle(&state, arena, "profile/1", req).body, .{});
        const inputs = rowsOf(detail, "inputs");
        try std.testing.expectEqual(count, inputs.len);
        for (inputs) |input| try std.testing.expectEqual(sequence, input.object.get("probe_seq").?.integer);
    }
}

test "sources carry the reason a file was refused, and recordings without one still open" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    var reply_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer reply_arena.deinit();
    const arena = reply_arena.allocator();
    const path = try std.fmt.allocPrintSentinel(arena, ".zig-cache/tmp/{s}/sources.sqlite", .{dir.sub_path}, 0);
    const writer = try db.Database.create(path);
    defer writer.close();
    try writer.exec(
        \\INSERT INTO targets(target_id,seq_order,name,kind,status) VALUES (1,1,'p','profile','verified');
        \\INSERT INTO source_files(source_id,module,path,sha256,content,mtime_mismatch,mismatch_reason) VALUES (1,'main','other/main.roc','x','',1,'declares nothing the build has');
        \\INSERT INTO profile_coverage_lines(target_id,source_id,line,hits) VALUES (1,1,7,1);
    );
    var state: State = .{ .path = path, .source = .{ .database_path = path } };
    const get: serve.Request = .{ .method = "GET", .path = "", .target = "", .query = "", .keep_alive = true };
    const now = try std.json.parseFromSliceLeaky(std.json.Value, arena, State.handle(&state, arena, "profile/1", get).body, .{});
    try std.testing.expectEqualStrings("declares nothing the build has", rowsOf(now, "sources")[0].object.get("mismatch_reason").?.string);
    try std.testing.expectEqual(1, rowsOf(now, "source_texts")[0].object.get("source_id").?.integer);
    try writer.exec("ALTER TABLE source_files DROP COLUMN mismatch_reason; ALTER TABLE source_files DROP COLUMN verified");
    const before = try std.json.parseFromSliceLeaky(std.json.Value, arena, State.handle(&state, arena, "profile/1", get).body, .{});
    try std.testing.expect(rowsOf(before, "sources")[0].object.get("mismatch_reason").? == .null);
}

test "a fuzz target comes with the inputs that its goals and costs open with" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    var reply_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer reply_arena.deinit();
    const arena = reply_arena.allocator();
    const path = try std.fmt.allocPrintSentinel(arena, ".zig-cache/tmp/{s}/inputs.sqlite", .{dir.sub_path}, 0);
    const writer = try db.Database.create(path);
    defer writer.close();
    try writer.exec(
        \\INSERT INTO targets(target_id,seq_order,name,kind,status) VALUES (1,1,'f','fuzz','verified');
        \\INSERT INTO witnesses(witness_id,sha256,byte_len,raw_bytes) VALUES (1,'a',1,x'01'),(2,'b',1,x'02'),(3,'c',1,x'03'),(4,'d',1,x'04');
        \\INSERT INTO fuzz_goals(target_id,name,witness_id) VALUES (1,'g',1);
        \\INSERT INTO fuzz_worst_frontier(target_id,metric,size_class_bytes,worst_value,witness_id) VALUES (1,'allocs',8,5,2),(1,'allocs',16,9,3),(1,'time',4,7,4);
    );
    var state: State = .{ .path = path, .source = .{ .database_path = path } };
    const get: serve.Request = .{ .method = "GET", .path = "", .target = "", .query = "", .keep_alive = true };
    const answer = try std.json.parseFromSliceLeaky(std.json.Value, arena, State.handle(&state, arena, "fuzz/1", get).body, .{});
    const sent = rowsOf(answer, "witnesses");
    try std.testing.expectEqual(3, sent.len);
    for (sent, [_]i64{ 1, 2, 4 }) |row, id| try std.testing.expectEqual(id, row.object.get("witness_id").?.integer);
}

test "every check gets the limits of the whole run, from older recordings too" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    var reply_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer reply_arena.deinit();
    const arena = reply_arena.allocator();
    const path = try std.fmt.allocPrintSentinel(arena, ".zig-cache/tmp/{s}/limits.sqlite", .{dir.sub_path}, 0);
    const writer = try db.Database.create(path);
    defer writer.close();
    try writer.exec(
        \\INSERT INTO targets(target_id,seq_order,name,kind,status) VALUES (1,1,'s','solve','verified'),(2,2,'m','model_explore','verified'),
        \\ (3,3,'f','fuzz','verified'),(4,4,'b','bench_workload','verified'),(5,5,'p','profile','verified');
        \\INSERT INTO notes(target_id,severity,code,message) VALUES (NULL,'caveat','no_pmu','no counters'),(4,'caveat','own','of the benchmark');
        \\UPDATE run_meta SET instrumented=1;
        \\INSERT OR REPLACE INTO trace_meta(key,value) VALUES ('host_build','0.12.0+windows-x86_64-gnu+zig0.17.1+Debug');
    );
    var state: State = .{ .path = path, .source = .{ .database_path = path } };
    const get: serve.Request = .{ .method = "GET", .path = "", .target = "", .query = "", .keep_alive = true };
    const pages = [_][]const u8{ "solve/1", "model/2", "fuzz/3", "bench/4", "profile/5" };
    for (0..2) |round| {
        for (pages) |api| {
            const page = try std.json.parseFromSliceLeaky(std.json.Value, arena, State.handle(&state, arena, api, get).body, .{});
            const sent = rowsOf(page, "notes");
            try std.testing.expectEqualStrings("no_pmu", sent[0].object.get("code").?.string);
            try std.testing.expectEqual(@as(usize, if (eql(u8, api, "bench/4")) 2 else 1), sent.len);
            try std.testing.expectEqual(@as(i64, 1), rowsOf(page, "run_meta")[0].object.get("instrumented").?.integer);
            const built = rowsOf(page, "host");
            if (round == 0) try std.testing.expect(std.mem.endsWith(u8, built[0].object.get("build").?.string, "+Debug")) else try std.testing.expectEqual(@as(usize, 0), built.len);
        }
        // A recording from before suites were traced.
        if (round == 0) try writer.exec("DROP TABLE trace_meta");
    }
}

test "the dashboard gets the numbers of the growth rules, and why a limit is open" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const root = try dir.dir.realPathFileAlloc(std.testing.io, ".", arena);
    const path = try std.fmt.allocPrintSentinel(arena, "{s}/limits.sqlite", .{root}, 0);
    const writer = try db.Database.create(path);
    defer writer.close();
    try writer.exec(
        \\UPDATE run_meta SET status='completed',finished_at_utc='2026-01-01T00:00:00.000Z';
        \\INSERT INTO targets(target_id,seq_order,name,kind,status) VALUES(1,1,'open','bench_workload','verified');
        \\INSERT INTO bench_growth_fits(target_id,axis_name,slice_at_json,metric,points,class,class_low,class_high,max_growth_declared,max_growth_judged,unsettled_reason,growth_ruled_out)
        \\VALUES(1,'size','null','ns',6,'between linear and n log n','linear','n log n','Linear',0,'why',1.3),(1,'size','null','allocs',6,'constant',NULL,NULL,NULL,0,NULL,NULL);
        \\INSERT INTO bench_cases(target_id,case_index,label,runs,warmup_runs,wall_ns,cpu_ns,cpu_runs,cpu_wall_ns,start_offset_ms) VALUES(1,0,'64',1,1,1,10,1,1,0);
    );
    var state: State = .{ .path = path, .source = .{ .database_path = path } };
    const get: serve.Request = .{ .method = "GET", .path = "", .target = "", .query = "", .keep_alive = true };
    for ([_][]const u8{ "suite", "bench/1" }) |api| {
        const page = try std.json.parseFromSliceLeaky(std.json.Value, arena, State.handle(&state, arena, api, get).body, .{});
        const rules = rowsOf(page, "growth_rules")[0].object;
        try std.testing.expectEqual(@as(i64, stats.min_sizes), rules.get("min_sizes").?.integer);
        try std.testing.expectEqual(@as(i64, stats.min_span), rules.get("min_span").?.integer);
        try std.testing.expectEqual(@as(i64, growth_limit.time_sizes), rules.get("time_sizes").?.integer);
        // Only the fit that is held to the limit is in the list, by its clock.
        if (eql(u8, api, "suite")) {
            try std.testing.expectEqualStrings("cpu_ns", rowsOf(page, "bench_limits")[0].object.get("metric").?.string);
            const limits = rowsOf(page, "bench_limits");
            try std.testing.expectEqual(@as(usize, 1), limits.len);
            try std.testing.expectEqual(1.3, limits[0].object.get("growth_ruled_out").?.float);
        }
    }
    // A recording from before the ruled out growth was stored.
    try writer.exec("DROP VIEW v_assurance_summary; DROP VIEW v_repair_queue; ALTER TABLE bench_growth_fits DROP COLUMN growth_ruled_out");
    const old = try std.json.parseFromSliceLeaky(std.json.Value, arena, State.handle(&state, arena, "suite", get).body, .{});
    try std.testing.expectEqual(@as(usize, 0), rowsOf(old, "bench_limits").len);
}
