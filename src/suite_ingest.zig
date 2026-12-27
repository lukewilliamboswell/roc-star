//! Translates worker observations into the suite schema. Worker JSON is
//! always bound as data. Only this module chooses tables and columns.
const std = @import("std");
const db = @import("report_db.zig");
const reasons = @import("suite_reasons.zig");
const stacks_needed = @import("perf/model.zig").stacks_needed;
const wire = @import("suite_wire.zig");
const Tag = wire.Tag;
const Allocator = std.mem.Allocator;
const Json = std.json.Value;
const gpa = std.heap.c_allocator;
const nowNs = @import("perf/profile_command.zig").nowNs;

pub const State = struct {
    verdict: ?u8 = null,
    probe_seq: i64 = 0,
    solve_start: ?struct { index: i64, ns: u64 } = null,
    claims: std.AutoHashMapUnmanaged(i64, i64) = .empty,
    traces: std.AutoHashMapUnmanaged(i64, i64) = .empty,
    profile_witnesses: std.ArrayList(i64) = .empty,
    /// The witnesses this worker has sent. A frame may name no other.
    sent: std.AutoHashMapUnmanaged(i64, void) = .empty,

    pub fn deinit(self: *State) void {
        self.claims.deinit(gpa);
        self.traces.deinit(gpa);
        self.profile_witnesses.deinit(gpa);
        self.sent.deinit(gpa);
    }

    pub fn record(self: *State, database: *db.Database, target: i64, tag: Tag, payload: []const u8) !void {
        switch (tag) {
            .fuzz_witness => {
                try self.sent.put(gpa, try database.storeWitness(payload, null), {});
                return;
            },
            .profile_witness => {
                if (payload.len < 4) return error.BadWitnessRecord;
                const count = std.mem.readInt(u32, payload[0..4], .little);
                if (count > payload.len - 4) return error.BadWitnessRecord;
                const shown = payload[4..][0..count];
                const id = try database.storeWitness(payload[4 + count ..], if (shown.len > 0) shown else null);
                try self.profile_witnesses.append(gpa, id);
                return;
            },
            else => {},
        }
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const parsed = try std.json.parseFromSliceLeaky(Json, a, payload, .{ .allocate = .alloc_if_needed, .max_value_len = payload.len, .parse_numbers = false });
        if (tag == .verdict) {
            // A worker concludes once. A second verdict is not a correction.
            if (self.verdict != null) return error.DuplicateVerdict;
            self.verdict = std.math.cast(u8, int(parsed) orelse return error.BadVerdict) orelse return error.BadVerdict;
            return;
        }
        if (parsed != .object) return error.ExpectedTelemetryObject;
        const d = database.*;
        try d.exec("BEGIN");
        errdefer d.exec("ROLLBACK") catch {};
        switch (tag) {
            .model_runs => {
                const name = str(get(parsed, "paired_target_name")) orelse "";
                const mode = str(get(parsed, "mode")) orelse "";
                const is_symbolic = std.mem.startsWith(u8, mode, "symbolic_");
                const paired = try lookupModelPaired(d, target, name, is_symbolic);
                try insert(
                    a,
                    d,
                    "model_runs",
                    "target_id,paired_target_id",
                    .{ target, if (paired) |p| p.id else null },
                    "mode verdict extent depth_limit max_depth_reached total_states total_steps verify_mode blame_mode outside_rejects trace_len_p50 trace_len_max cycle_start_step bounded_reason k_bound actions_checked por_mode por_disabled_reason dedup_mode",
                    parsed,
                );
                if (paired) |p| try d.run(
                    "INSERT INTO evidence_links(from_target_id,to_target_id,link_kind,note) VALUES (?1,?2,?3,?4)",
                    .{ target, p.id, p.link_kind, p.note },
                );
            },
            .model_fuzz => try modelFuzz(d, target, parsed),
            .model_depth_frontier => try insert(a, d, "model_depth_frontier", "target_id", target, "depth new_states revisited_transitions self_loops deadlocks", parsed),
            .model_rules => {
                const trace = try self.traceId(d, get(parsed, "shortest_trace_id"));
                try insert(a, d, "model_rules", "target_id,shortest_trace_id,blamed", .{ target, trace, boolean(get(parsed, "blamed")) }, "name rule_kind verdict hit_count", parsed);
            },
            .model_events => try insert(a, d, "model_events", "target_id", target, "event_name times_enabled times_taken times_disabled self_loops rules_violated_json rules_reached_json", parsed),
            .model_trace_steps => {
                const trace = try self.traceId(d, get(parsed, "trace_id")) orelse return error.MissingTraceId;
                try insert(a, d, "model_trace_steps", "target_id,trace_id", .{ target, trace }, "trace_purpose rule_name step_idx event_name state_before_json state_after_json diff_json enabled_events_json disabled_events_json rules_triggered_json enabled_state", parsed);
            },
            .model_abstract_edges => try insert(a, d, "model_abstract_edges", "target_id", target, "from_state_id from_label from_depth to_state_id to_label to_depth event_name transition_count is_init is_at_rest is_stranded_scc on_counterexample", parsed),
            .solve_start => {
                const index = int(get(parsed, "claim_index")) orelse return error.MissingClaimIndex;
                self.solve_start = .{ .index = index, .ns = nowNs() };
            },
            .solve_claims => {
                const index = int(get(parsed, "claim_index")) orelse return error.MissingClaimIndex;
                const wall_ns = if (self.solve_start) |start| if (start.index == index) nowNs() - start.ns else null else null;
                self.solve_start = null;
                const certified = boolean(get(parsed, "certified"));
                const certify_requested = if (get(parsed, "certify_requested") != .null) boolean(get(parsed, "certify_requested")) else certified;
                const vacuous = boolean(get(parsed, "vacuous")) or std.mem.eql(u8, str(get(parsed, "verdict")) orelse "", "Vacuous");
                try insert(
                    a,
                    d,
                    "solve_claims",
                    "target_id,wall_ns,certified,certify_requested,vacuous",
                    .{ target, wall_ns orelse 0, certified, certify_requested, vacuous },
                    "name query_kind verdict free_variables input_bits solver_variables clauses conflicts conflict_budget decisions propagations restarts assumptions_json error_message proof_steps unsat_core_json dropped_hypotheses_json ranges_json vacuity_status necessity_status expect_mode diagnostic_json",
                    parsed,
                );
                try self.claims.putNoClobber(gpa, index, d.lastInsertRowId());
            },
            .solve_variables => try insert(a, d, "solve_variables", "claim_id", try self.claimId(parsed), "solution_index var_order name sort width_bits range_lo range_hi value_u64 signed_i64 near_proposal_u64 boundary_tag", parsed),
            .solve_blast_ops => try insert(a, d, "solve_blast_ops", "claim_id", try self.claimId(parsed), "op_name width_bits op_count clauses_added", parsed),
            .solve_eval_nodes => try insert(a, d, "solve_eval_nodes", "claim_id", try self.claimId(parsed), "solution_index node_id parent_node_id label op_name width_bits value_u64 signed_i64 defined claim_holds is_fault_origin", parsed),
            .fuzz_tick => try insert(a, d, "fuzz_progress_ticks", "target_id", target, "tick_idx elapsed_ms attempted accepted decode_rejected property_rejected cov_edges cov_features corpus_units corpus_bytes goals_reached exec_per_sec peak_rss_mb", parsed),
            .fuzz_example => {
                _ = try fuzzExample(self, d, target, parsed);
            },
            .fuzz_goal => try fuzzGoal(self, d, target, parsed, boolean(get(parsed, "required"))),
            .fuzz_frontier => {
                const witness = try self.named(d, get(parsed, "input_sha256"));
                try insert(a, d, "fuzz_worst_frontier", "target_id,witness_id", .{ target, witness }, "metric per_byte per_byte_floor budget_limit size_class_bytes typical_median worst_value", parsed);
            },
            .fuzz_region_summary => try fuzzRegionSummary(a, d, target, parsed),
            .fuzz_witness_text => try d.run("UPDATE witnesses SET shown_text=coalesce(shown_text,?) WHERE witness_id=?", .{ str(get(parsed, "shown_text")), try self.named(d, get(parsed, "sha256")) }),
            .fuzz_shrink => {
                const original = try self.named(d, get(parsed, "original_sha256"));
                const minimized = try self.named(d, get(parsed, "minimized_sha256"));
                try d.run(
                    \\UPDATE fuzz_findings SET minimized_witness_id=?1,minimized_bytes=(SELECT byte_len FROM witnesses WHERE witness_id=?1),
                    \\ shrink_steps=?2,shrink_duration_ms=?3 WHERE target_id=?4 AND witness_id=?5
                , .{ minimized, int(get(parsed, "steps")), int(get(parsed, "duration_ms")), target, original });
            },
            .fuzz_report => try fuzzReport(self, a, d, target, parsed),
            .bench_case => try benchCase(a, d, target, self.probe_seq, parsed),
            .bench_report => try benchReport(a, d, target, self.probe_seq, parsed),
            .profile_report => try self.profileReport(a, d, target, parsed),
            .run_measurement => if (self.probe_seq == 0) try d.run(
                "UPDATE run_meta SET floor_insns=?1,floor_cycles=?2,floor_ns=?3,floor_insns_mad=?4,floor_tolerance=?5,instruction_jitter=?6,large_blocks_enabled=?7,debug_info=?8 WHERE id=1",
                .{ int(get(parsed, "floor_insns")), int(get(parsed, "floor_cycles")), number(get(parsed, "floor_ns")), number(get(parsed, "floor_insns_mad")), number(get(parsed, "floor_tolerance")), number(get(parsed, "instruction_jitter")), boolean(get(parsed, "large_blocks_enabled")), boolean(get(parsed, "debug_info")) },
            ),
            // A repeated measurement says nothing about the recorded one.
            .worker_note => if (self.probe_seq == 0) try workerNote(a, d, target, parsed),
            .mutant_summary => try mutantSummary(d, target, parsed),
            .mutant_result => try mutantResult(a, d, target, parsed),
            else => unreachable,
        }
        try d.exec("COMMIT");
    }

    /// The witness a frame names: none when it names none, and an error when
    /// this worker has not sent it.
    fn named(self: *const State, d: db.Database, value: Json) !?i64 {
        if (str(value) == null) return null;
        const id = try witnessId(d, value) orelse return error.UnsentWitness;
        return if (self.sent.contains(id)) id else error.UnsentWitness;
    }

    fn claimId(self: *const State, row: Json) !i64 {
        const index = int(get(row, "claim_index")) orelse return error.MissingClaimIndex;
        return self.claims.get(index) orelse error.UnknownClaimIndex;
    }

    fn traceId(self: *State, d: db.Database, value: Json) !?i64 {
        const from = int(value) orelse return null;
        if (from <= 0) return null;
        const previous = self.traces.get(from);
        if (previous != null) return previous;
        const query = try d.prepare("SELECT coalesce(max(trace_id),0) FROM model_trace_steps");
        defer query.finalize();
        if (try query.step() != .row) return error.BadTraceId;
        var next = query.column(0).integer + 1;
        var reserved_ids = self.traces.valueIterator();
        while (reserved_ids.next()) |reserved| next = @max(next, reserved.* + 1);
        try self.traces.put(gpa, from, next);
        return next;
    }

    fn profileReport(self: *const State, a: Allocator, d: db.Database, target: i64, report: Json) !void {
        const assets = try saveAssets(a, d, report);
        const inputs = rows(get(report, "inputs"));
        if (inputs.len != self.profile_witnesses.items.len) return error.ProfileWitnessCount;
        for (inputs, self.profile_witnesses.items) |row, witness| {
            const name = str(get(row, "name")) orelse return error.MissingProfileInputName;
            const accepted = boolean(get(row, "accepted"));
            const source_kind = str(get(row, "source_kind")) orelse if (accepted) "corpus_accepted" else "corpus_rejected";
            try d.run(
                \\INSERT INTO profile_inputs(target_id,name,source_kind,witness_id,byte_len,accepted,ns_min,ns_median,ns_iqr,insns_min,insns_median,cycles_min,allocs,alloc_bytes,peak_live_bytes,realloc_moved_bytes,stack_bytes,edges_hit,probe_seq)
                \\VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15,?16,?17,?18,?19)
            , .{ target, name, source_kind, witness, int(get(row, "size")), accepted, int(get(row, "ns")), number(get(row, "ns_median")) orelse number(get(row, "ns")), number(get(row, "ns_iqr")) orelse 0, int(get(row, "instructions")), number(get(row, "insns_median")), int(get(row, "cycles")), int(get(row, "allocs")), int(get(row, "alloc_bytes")), int(get(row, "peak_live_bytes")), int(get(row, "realloc_moved_bytes")), int(get(row, "stack_bytes")), int(get(row, "edges")), self.probe_seq });
            if (self.probe_seq == 0) try d.run(
                \\INSERT INTO evidence_links(from_target_id,to_target_id,link_kind,witness_id)
                \\SELECT DISTINCT f.target_id,?1,'fuzz_to_profile',?2 FROM targets AS f
                \\JOIN targets AS p ON p.target_id=?1 AND p.name=f.name
                \\WHERE f.kind='fuzz' AND (
                \\ EXISTS (SELECT 1 FROM fuzz_examples WHERE target_id=f.target_id AND witness_id=?2)
                \\ OR EXISTS (SELECT 1 FROM fuzz_goals WHERE target_id=f.target_id AND witness_id=?2)
                \\ OR EXISTS (SELECT 1 FROM fuzz_findings WHERE target_id=f.target_id AND witness_id=?2)
                \\ OR EXISTS (SELECT 1 FROM fuzz_worst_frontier WHERE target_id=f.target_id AND witness_id=?2))
            , .{ target, witness });
        }
        const profiles = get(report, "profiles");
        try saveWeights(d, "profile_weights", "target_id", target, self.probe_seq, assets.stacks, profiles);
        const coverage = get(report, "coverage");
        for (rows(get(coverage, "lines"))) |line| {
            const module = str(get(line, "module")) orelse continue;
            const source_id = assets.sources.get(module) orelse continue;
            try d.run("INSERT INTO profile_coverage_lines(target_id,source_id,line,hits,probe_seq) VALUES (?1,?2,?3,?4,?5)", .{ target, source_id, int(get(line, "line")), int(get(line, "hits")), self.probe_seq });
        }
        for (rows(get(coverage, "functions"))) |f| {
            const frame = try saveFrame(d, f);
            try d.run("INSERT OR IGNORE INTO profile_coverage_functions(target_id,frame_id,edges_total,edges_hit,probe_seq) VALUES (?1,?2,?3,?4,?5)", .{ target, frame, int(get(f, "edges")), int(get(f, "edges_hit")), self.probe_seq });
        }
        try saveLineCosts(a, d, target, self.probe_seq, assets, report);
        if (self.probe_seq != 0) return;
        try saveNotes(d, target, get(report, "notes"));
        const complete = get(report, "complete");
        try noteIncompleteStacks(a, d, target, get(complete, "cpu"), get(complete, "alloc"));
        try d.run("UPDATE run_meta SET debug_info=coalesce(debug_info,?) WHERE id=1", .{boolean(get(report, "debug_info"))});
        try attributeModule(d, target);
        try d.run(
            "UPDATE targets AS f SET module_hint=(SELECT p.module_hint FROM targets p WHERE p.target_id=?) WHERE f.kind='fuzz' AND f.module_hint IS NULL AND f.name=(SELECT name FROM targets WHERE target_id=?)",
            .{ target, target },
        );
    }
};

fn get(row: Json, key: []const u8) Json {
    return if (row == .object) row.object.get(key) orelse .null else .null;
}

fn rows(value: Json) []const Json {
    return if (value == .array) value.array.items else &.{};
}

fn str(value: Json) ?[]const u8 {
    return if (value == .string) value.string else null;
}

fn int(value: Json) ?i64 {
    return switch (value) {
        .integer => value.integer,
        .number_string, .string => |text| std.fmt.parseInt(i64, text, 10) catch null,
        .bool => @intFromBool(value.bool),
        else => null,
    };
}

fn number(value: Json) ?f64 {
    return switch (value) {
        .integer => @floatFromInt(value.integer),
        .float => value.float,
        .number_string => std.fmt.parseFloat(f64, value.number_string) catch null,
        else => null,
    };
}

fn boolean(value: Json) bool {
    return if (value == .bool) value.bool else (int(value) orelse 0) != 0;
}

fn asSql(a: Allocator, value: Json) !db.Value {
    return switch (value) {
        .null => .null_value,
        .bool => .{ .integer = @intFromBool(value.bool) },
        .integer => .{ .integer = value.integer },
        .float => .{ .real = value.float },
        .string => .{ .text = value.string },
        .number_string => |text| if (int(value)) |n| .{ .integer = n } else if (std.fmt.parseInt(u64, text, 10)) |_| .{ .text = text } else |_| .{ .real = number(value) orelse return error.InvalidNumber },
        .array, .object => .{ .text = try std.json.Stringify.valueAlloc(a, value, .{}) },
    };
}

fn fields(comptime words: []const u8) comptime_int {
    return std.mem.count(u8, words, " ") + 1;
}

/// Column names come from schema-owned literals. Tuple members precede the
/// JSON fields and are used for keys allocated by the supervisor.
fn insert(a: Allocator, d: db.Database, comptime table: []const u8, comptime leading: []const u8, ids: anytype, comptime columns: []const u8, row: Json) !void {
    const is_tuple = @typeInfo(@TypeOf(ids)) == .@"struct";
    const id_count = if (is_tuple) ids.len else 1;
    const sql = comptime sql: {
        var text: []const u8 = "INSERT INTO " ++ table ++ "(" ++ leading;
        var it = std.mem.splitScalar(u8, columns, ' ');
        while (it.next()) |column| text = text ++ "," ++ column;
        text = text ++ ") VALUES (?";
        for (1..id_count + fields(columns)) |_| text = text ++ ",?";
        break :sql text ++ ")";
    };
    const stmt = try d.prepare(sql);
    defer stmt.finalize();
    if (is_tuple) {
        inline for (ids, 1..) |id, index| try stmt.bind(index, id);
    } else try stmt.bind(1, ids);
    var i: usize = id_count + 1;
    var it = std.mem.splitScalar(u8, columns, ' ');
    while (it.next()) |column| : (i += 1) {
        try stmt.bind(i, try asSql(a, get(row, column)));
    }
    if (try stmt.step() != .done) return error.InvalidTelemetryInsert;
}

fn writeId(d: db.Database, sql: [:0]const u8, values: anytype) !i64 {
    const stmt = try d.prepare(sql);
    defer stmt.finalize();
    inline for (values, 1..) |value, i| try stmt.bind(i, value);
    if (try stmt.step() != .row) return error.NoInsertedId;
    const id = stmt.column(0).integer;
    if (try stmt.step() != .done) return error.InvalidTelemetryInsert;
    return id;
}

fn lookupId(d: db.Database, sql: [:0]const u8, key: anytype) !?i64 {
    const stmt = try d.prepare(sql);
    defer stmt.finalize();
    try stmt.bind(1, key);
    return if (try stmt.step() == .row) stmt.column(0).integer else null;
}

fn lookupPairedTarget(d: db.Database, sql: [:0]const u8, name: []const u8, target: i64) !?i64 {
    if (name.len == 0) return null;
    const stmt = try d.prepare(sql);
    defer stmt.finalize();
    try stmt.bind(1, name);
    try stmt.bind(2, target);
    return if (try stmt.step() == .row) stmt.column(0).integer else null;
}

const PairedModelTarget = struct {
    id: i64,
    link_kind: []const u8,
    note: []const u8,
};

fn lookupModelPaired(d: db.Database, target: i64, name: []const u8, is_symbolic: bool) !?PairedModelTarget {
    if (name.len == 0) return null;
    const sql: [:0]const u8 = if (is_symbolic)
        "SELECT target_id, kind FROM targets WHERE name=?1 AND kind IN ('model_explore', 'fuzz') AND target_id!=?2 ORDER BY CASE kind WHEN 'model_explore' THEN 0 ELSE 1 END, seq_order LIMIT 1"
    else
        "SELECT target_id, kind FROM targets WHERE name=?1 AND kind IN ('fuzz', 'model_explore') AND target_id!=?2 ORDER BY CASE kind WHEN 'fuzz' THEN 0 ELSE 1 END, seq_order LIMIT 1";
    const stmt = try d.prepare(sql);
    defer stmt.finalize();
    try stmt.bind(1, name);
    try stmt.bind(2, target);
    if (try stmt.step() != .row) return null;
    const id = stmt.column(0).integer;
    const kind = if (stmt.column(1) == .text) stmt.column(1).text else "";
    if (std.mem.eql(u8, kind, "model_explore")) {
        return .{
            .id = id,
            .link_kind = "symbolic_to_model",
            .note = "Symbolic verification and this concrete model search exercise the same state machine.",
        };
    }
    return .{
        .id = id,
        .link_kind = "model_to_fuzz",
        .note = "The model search and this fuzz target exercise the same state machine.",
    };
}

pub fn normalizeTrustLevel(raw: []const u8) []const u8 {
    if (std.mem.eql(u8, raw, "degraded")) return "degraded";
    if (std.mem.eql(u8, raw, "caveat")) return "caveat";
    return "full";
}

pub fn trustRank(level: []const u8) i64 {
    if (std.mem.eql(u8, level, "degraded")) return 2;
    if (std.mem.eql(u8, level, "caveat")) return 1;
    return 0;
}

/// Upgrade trust severity monotonically: NULL < full < caveat < degraded.
pub fn escalateTrustLevel(d: db.Database, target: i64, level: []const u8) !void {
    const normalized = normalizeTrustLevel(level);
    const rank = trustRank(normalized);
    try d.run(
        \\UPDATE targets SET trust_level = CASE
        \\ WHEN trust_level IS NULL THEN ?2
        \\ WHEN (CASE trust_level WHEN 'degraded' THEN 2 WHEN 'caveat' THEN 1 WHEN 'full' THEN 0 ELSE -1 END) < ?1 THEN ?2
        \\ ELSE trust_level
        \\END WHERE target_id = ?3
    , .{ rank, normalized, target });
}

fn normalizeSeverity(raw: []const u8) []const u8 {
    if (std.mem.eql(u8, raw, "info") or std.mem.eql(u8, raw, "caveat") or std.mem.eql(u8, raw, "warning") or std.mem.eql(u8, raw, "error")) {
        return raw;
    }
    if (std.mem.eql(u8, raw, "warn")) return "warning";
    return "info";
}

fn workerNote(a: Allocator, d: db.Database, target: i64, note_obj: Json) !void {
    const code = str(get(note_obj, "code")) orelse return error.MissingNoteCode;
    const message = str(get(note_obj, "message")) orelse return error.MissingNoteMessage;
    const severity = normalizeSeverity(str(get(note_obj, "severity")) orelse "info");
    const raw_trust = str(get(note_obj, "trust_level")) orelse str(get(note_obj, "trust_downgrade")) orelse if (std.mem.eql(u8, severity, "caveat")) "caveat" else "full";
    const trust_level = normalizeTrustLevel(raw_trust);
    const raw_details = if (get(note_obj, "details_json") != .null) get(note_obj, "details_json") else get(note_obj, "details");
    try d.run(
        "INSERT INTO worker_notes(target_id,severity,code,trust_level,message,details_json) VALUES (?1,?2,?3,?4,?5,?6)",
        .{ target, severity, code, trust_level, message, try asSql(a, raw_details) },
    );
    try d.run(
        "INSERT INTO notes(target_id,severity,code,message) VALUES (?1,?2,?3,?4)",
        .{ target, severity, code, message },
    );
    if (trustRank(trust_level) > 0) try escalateTrustLevel(d, target, trust_level);
}

fn mutantSummary(d: db.Database, target: i64, summary: Json) !void {
    const mode = str(get(summary, "mode")) orelse return error.MissingMutantMode;
    const paired_name = str(get(summary, "paired_target_name")) orelse "";
    const paired = try lookupPairedTarget(
        d,
        "SELECT target_id FROM targets WHERE name=?1 AND kind IN ('solve','model_explore','fuzz') AND target_id!=?2 ORDER BY CASE kind WHEN 'model_explore' THEN 0 WHEN 'fuzz' THEN 1 ELSE 2 END, seq_order LIMIT 1",
        paired_name,
        target,
    );
    const baseline_ok = boolean(get(summary, "baseline_ok"));
    const total = int(get(summary, "total_mutants")) orelse 0;
    const killed = int(get(summary, "killed_mutants")) orelse 0;
    const survived = int(get(summary, "survived_mutants")) orelse 0;
    const crashed = int(get(summary, "crashed_mutants")) orelse 0;
    const errored = int(get(summary, "errored_mutants")) orelse 0;
    try d.run(
        \\INSERT INTO mutant_summaries(
        \\ target_id,mode,baseline_ok,baseline_status,baseline_duration_ms,
        \\ total_mutants,killed_mutants,survived_mutants,crashed_mutants,errored_mutants,
        \\ mutation_score_pct,seconds_per_mutant,paired_target_id
        \\) VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13)
        \\ON CONFLICT(target_id) DO UPDATE SET
        \\ mode=excluded.mode,baseline_ok=excluded.baseline_ok,baseline_status=excluded.baseline_status,
        \\ baseline_duration_ms=excluded.baseline_duration_ms,total_mutants=excluded.total_mutants,
        \\ killed_mutants=excluded.killed_mutants,survived_mutants=excluded.survived_mutants,
        \\ crashed_mutants=excluded.crashed_mutants,errored_mutants=excluded.errored_mutants,
        \\ mutation_score_pct=excluded.mutation_score_pct,seconds_per_mutant=excluded.seconds_per_mutant,
        \\ paired_target_id=coalesce(excluded.paired_target_id,mutant_summaries.paired_target_id)
    , .{
        target,
        mode,
        baseline_ok,
        str(get(summary, "baseline_status")),
        int(get(summary, "baseline_duration_ms")),
        total,
        killed,
        survived,
        crashed,
        errored,
        number(get(summary, "mutation_score_pct")),
        int(get(summary, "seconds_per_mutant")),
        paired,
    });
    if (paired) |spec_id| {
        try d.run(
            "INSERT INTO evidence_links(from_target_id,to_target_id,link_kind,note) VALUES (?1,?2,'mutants_to_spec','Mutation checks test whether this specification rejects seeded defects.')",
            .{ target, spec_id },
        );
    }
}

fn mutantResult(a: Allocator, d: db.Database, target: i64, row: Json) !void {
    const slot = int(get(row, "slot")) orelse return error.MissingMutantSlot;
    const name = str(get(row, "name")) orelse return error.MissingMutantName;
    const outcome = str(get(row, "outcome")) orelse return error.MissingMutantOutcome;
    const witness = try witnessId(d, if (get(row, "witness_sha256") != .null) get(row, "witness_sha256") else get(row, "input_sha256"));
    const blamed = if (get(row, "blamed_rules_json") != .null) get(row, "blamed_rules_json") else get(row, "blamed_rules");
    try d.run(
        \\INSERT INTO mutant_results(
        \\ target_id,slot,name,outcome,kill_kind,primary_rule,blamed_rules_json,
        \\ trace_len,states_visited,steps_checked,duration_ms,phase,witness_id,witness_text,error_message
        \\) VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15)
        \\ON CONFLICT(target_id,slot) DO UPDATE SET
        \\ name=excluded.name,outcome=excluded.outcome,kill_kind=excluded.kill_kind,
        \\ primary_rule=excluded.primary_rule,blamed_rules_json=excluded.blamed_rules_json,
        \\ trace_len=excluded.trace_len,states_visited=excluded.states_visited,steps_checked=excluded.steps_checked,
        \\ duration_ms=excluded.duration_ms,phase=excluded.phase,
        \\ witness_id=coalesce(excluded.witness_id,mutant_results.witness_id),
        \\ witness_text=coalesce(excluded.witness_text,mutant_results.witness_text),
        \\ error_message=coalesce(excluded.error_message,mutant_results.error_message)
    , .{
        target,
        slot,
        name,
        outcome,
        str(get(row, "kill_kind")),
        str(get(row, "primary_rule")),
        try asSql(a, blamed),
        int(get(row, "trace_len")),
        int(get(row, "states_visited")),
        int(get(row, "steps_checked")),
        int(get(row, "duration_ms")),
        str(get(row, "phase")),
        witness,
        str(get(row, "witness_text")),
        str(get(row, "error_message")),
    });
}

fn witnessId(d: db.Database, value: Json) !?i64 {
    const digest = str(value) orelse return null;
    return lookupId(d, "SELECT witness_id FROM witnesses WHERE sha256=?", digest);
}

fn saveNotes(d: db.Database, target: i64, notes: Json) !void {
    for (rows(notes)) |value| if (str(value)) |message| {
        try d.run("INSERT INTO notes(target_id,severity,code,message) VALUES (?1,'info','worker_note',?2)", .{ target, message });
    };
}

const Assets = struct {
    frames: []const i64,
    stacks: []const i64,
    sources: std.StringHashMapUnmanaged(i64),
};

fn saveFrame(d: db.Database, frame: Json) !i64 {
    return writeId(d,
        \\INSERT INTO frames(name,module,line,kind,inlined) VALUES (?,?,?,?,?)
        \\ON CONFLICT(name,module,line,kind,inlined) DO UPDATE SET name=excluded.name RETURNING frame_id
    , .{ str(get(frame, "name")) orelse "", str(get(frame, "module")) orelse "", int(get(frame, "line")) orelse 0, str(get(frame, "kind")) orelse "unknown", boolean(get(frame, "inlined")) });
}

fn saveAssets(a: Allocator, d: db.Database, report: Json) !Assets {
    const frames = try a.alloc(i64, rows(get(report, "frames")).len);
    for (rows(get(report, "frames")), frames) |frame, *id| id.* = try saveFrame(d, frame);
    const stacks = try a.alloc(i64, rows(get(report, "stacks")).len);
    for (rows(get(report, "stacks")), stacks) |stack, *id| {
        // Left out with its profile. No row has the id 0, so a use of it fails.
        if (rows(stack).len == 0) {
            id.* = 0;
            continue;
        }
        const members = try a.alloc(i64, rows(stack).len);
        for (rows(stack), members) |f, *member| {
            member.* = atIndex(frames, f) orelse return error.BadStackFrameId;
        }
        const json = try std.json.Stringify.valueAlloc(a, members, .{});
        id.* = try writeId(d,
            \\INSERT INTO stacks(depth,frame_ids_json) VALUES (?,?)
            \\ON CONFLICT(frame_ids_json) DO UPDATE SET depth=excluded.depth RETURNING stack_id
        , .{ members.len, json });
    }
    var sources: std.StringHashMapUnmanaged(i64) = .empty;
    const source_map = get(report, "sources");
    const paths = get(report, "source_paths");
    const verified = get(report, "source_verified");
    if (source_map == .object) {
        var iter = source_map.object.iterator();
        while (iter.next()) |entry| {
            const module = entry.key_ptr.*;
            const content = str(entry.value_ptr.*) orelse continue;
            const path = str(get(paths, module)) orelse module;
            const id = try storeSource(d, module, path, content, null, if (get(verified, module) == .bool) get(verified, module).bool else null);
            try sources.put(a, module, id);
        }
    }
    const mismatches = get(report, "source_mismatches");
    if (mismatches == .object) {
        var iter = mismatches.object.iterator();
        while (iter.next()) |entry| {
            const module = entry.key_ptr.*;
            if (sources.contains(module)) continue;
            const path = str(get(entry.value_ptr.*, "path")) orelse continue;
            const reason = str(get(entry.value_ptr.*, "reason")) orelse continue;
            // An edited source is still the module's; another file is not.
            const content = if (boolean(get(entry.value_ptr.*, "changed"))) @import("perf/profile_command.zig").readFile(a, path) catch "" else "";
            const id = try storeSource(d, module, path, content, reason, null);
            try sources.put(a, module, id);
        }
    }
    return .{ .frames = frames, .stacks = stacks, .sources = sources };
}

fn storeSource(d: db.Database, module: []const u8, path: []const u8, content: []const u8, mismatch_reason: ?[]const u8, verified: ?bool) !i64 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(content, &digest, .{});
    return writeId(d,
        \\INSERT INTO source_files(module,path,sha256,content,mtime_mismatch,mismatch_reason,verified) VALUES (?1,?2,?3,?4,?5 IS NOT NULL,?5,?6)
        \\ON CONFLICT(module,path,sha256) DO UPDATE SET mtime_mismatch=max(source_files.mtime_mismatch,excluded.mtime_mismatch),
        \\ mismatch_reason=coalesce(source_files.mismatch_reason,excluded.mismatch_reason),
        \\ verified=coalesce(max(source_files.verified,excluded.verified),source_files.verified,excluded.verified)
        \\RETURNING source_id
    , .{ module, path, &std.fmt.bytesToHex(digest, .lower), content, mismatch_reason, verified });
}

fn atIndex(ids: []const i64, index: Json) ?i64 {
    const offset = std.math.cast(usize, int(index) orelse return null) orelse return null;
    return if (offset < ids.len) ids[offset] else null;
}

fn saveWeights(d: db.Database, comptime table: []const u8, comptime id_column: []const u8, id: i64, probe_seq: i64, stacks: []const i64, profiles: Json) !void {
    if (profiles != .object) return;
    var iter = profiles.object.iterator();
    while (iter.next()) |entry| {
        const weights = rows(get(entry.value_ptr.*, "weights"));
        for (weights) |pair| {
            const values = rows(pair);
            if (values.len != 2) return error.BadStackWeight;
            const stack = atIndex(stacks, values[0]) orelse return error.BadWeightStackId;
            if (comptime std.mem.eql(u8, table, "profile_weights")) {
                try d.run("INSERT INTO profile_weights(target_id,probe_seq,series,stack_id,weight) VALUES (?,?,?,?,?) ON CONFLICT DO UPDATE SET weight=weight+excluded.weight", .{ id, probe_seq, entry.key_ptr.*, stack, int(values[1]) });
            } else {
                try d.run("INSERT INTO " ++ table ++ "(" ++ id_column ++ ",series,stack_id,weight) VALUES (?,?,?,?) ON CONFLICT DO UPDATE SET weight=weight+excluded.weight", .{ id, entry.key_ptr.*, stack, int(values[1]) });
            }
        }
    }
}

fn modelFuzz(d: db.Database, target: i64, record: Json) !void {
    try d.run(
        \\INSERT INTO model_runs(target_id,mode,verdict,extent,outside_rejects,trace_len_max)
        \\VALUES (?,?,'running','Fuzzing',?,?)
        \\ON CONFLICT(target_id) DO UPDATE SET outside_rejects=outside_rejects+excluded.outside_rejects,
        \\ trace_len_max=max(trace_len_max,excluded.trace_len_max)
    , .{ target, str(get(record, "mode")), int(get(record, "outside")), int(get(record, "max_trace")) });
    for (rows(get(record, "bins"))) |bin| {
        try d.run(
            "INSERT INTO model_trace_histogram(target_id,minimum,inputs) VALUES (?,?,?) ON CONFLICT DO UPDATE SET inputs=inputs+excluded.inputs",
            .{ target, int(get(bin, "minimum")), int(get(bin, "inputs")) },
        );
    }
    try d.run(
        \\WITH histogram AS (
        \\ SELECT minimum,sum(inputs) OVER(ORDER BY minimum) AS cumulative,sum(inputs) OVER() AS total
        \\ FROM model_trace_histogram WHERE target_id=?1
        \\)
        \\UPDATE model_runs SET trace_len_p50=(SELECT min(minimum) FROM histogram WHERE 2*cumulative>=total) WHERE target_id=?1
    , .{target});
}

fn fuzzReport(state: *const State, a: Allocator, d: db.Database, target: i64, report: Json) !void {
    const config = try std.json.Stringify.valueAlloc(a, get(report, "configuration"), .{});
    const baseline_status = str(get(report, "baseline_status")) orelse "not_checked";
    const summary = str(get(report, "error_message")) orelse str(get(report, "outcome")) orelse "Fuzz report";
    try d.run("UPDATE targets SET config_json=?1,summary_line=?2 WHERE target_id=?3", .{ config, summary, target });
    try d.run("UPDATE model_runs SET verdict=?1 WHERE target_id=?2 AND extent='Fuzzing'", .{ summary, target });
    if (str(get(report, "paired_target_name"))) |paired_name| {
        if (try lookupPairedTarget(
            d,
            "SELECT target_id FROM targets WHERE name=?1 AND kind='solve' AND target_id!=?2 ORDER BY seq_order LIMIT 1",
            paired_name,
            target,
        )) |solve_id| {
            try d.run(
                "INSERT INTO evidence_links(from_target_id,to_target_id,link_kind,note) VALUES (?1,?2,'solve_to_fuzz','This fuzz target cross-checks the paired symbolic Solve target.')",
                .{ solve_id, target },
            );
        } else if (try lookupPairedTarget(
            d,
            "SELECT target_id FROM targets WHERE name=?1 AND kind='model_explore' AND target_id!=?2 ORDER BY seq_order LIMIT 1",
            paired_name,
            target,
        )) |model_id| {
            try d.run(
                "INSERT INTO evidence_links(from_target_id,to_target_id,link_kind,note) VALUES (?1,?2,'model_to_fuzz','This fuzz target cross-checks or extends the paired Model target.')",
                .{ model_id, target },
            );
        }
    }
    const comparison = get(report, "baseline_comparison");
    for (rows(get(report, "examples"))) |example| {
        const name = str(get(example, "name")) orelse return error.MissingExampleName;
        const trace = get(example, "diagnostics");
        const id = try fuzzExample(state, d, target, example);
        const observations = get(example, "observations");
        try fuzzRegions(a, d, target, id, "example", name, if (observations == .array) observations else get(trace, "regions"), baseline_status, comparison);
        try fuzzTrace(d, target, id, "example", trace);
        if (str(get(example, "finding_kind"))) |kind| {
            const witness = try witnessId(d, get(example, "input_sha256")) orelse return error.MissingExampleWitness;
            const said = try findingOf(a, kind, get(get(report, "failure_messages"), name), trace);
            try d.run(
                \\INSERT INTO fuzz_findings(target_id,finding_kind,message,witness_id,original_bytes,breadcrumbs_json,input_captured,trace_complete,dropped_trace_events,contract_expected,contract_actual,budget_metric,budget_limit,budget_value)
                \\VALUES (?1,?2,?3,?4,(SELECT byte_len FROM witnesses WHERE witness_id=?4),?5,1,?6,?7,?8,?9,?10,?11,?12)
            , .{ target, kind, said.message, witness, try asSql(a, get(example, "breadcrumbs")), boolean(get(trace, "capture_complete")), int(get(get(trace, "gap"), "dropped")) orelse 0, said.contract_expected, said.contract_actual, said.budget_metric, said.budget_limit, said.budget_value });
        }
    }
    const goals = get(report, "goals");
    for (rows(get(goals, "inventory"))) |goal| try fuzzGoal(state, d, target, goal, boolean(get(goals, "required")));
    const exploration = get(report, "exploration");
    if (str(get(exploration, "finding_kind"))) |kind| {
        const evidence = get(report, "suite_finding_evidence");
        const trace = get(evidence, "trace");
        const breadcrumbs = try asSql(a, get(evidence, "breadcrumbs"));
        const said = try findingOf(a, kind, get(get(report, "failure_messages"), ""), trace);
        try d.run(
            \\INSERT INTO fuzz_findings(target_id,finding_kind,message,witness_id,original_bytes,breadcrumbs_json,input_captured,trace_complete,dropped_trace_events,contract_expected,contract_actual,budget_metric,budget_limit,budget_value)
            \\VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)
        , .{ target, kind, said.message, try state.named(d, wire.findingWitness(exploration)), int(get(exploration, "original_input_length")) orelse 0, breadcrumbs, boolean(get(exploration, "original_input_complete")), boolean(get(exploration, "original_trace_input_matches")) and boolean(get(trace, "capture_complete")), int(get(get(trace, "gap"), "dropped")) orelse 0, said.contract_expected, said.contract_actual, said.budget_metric, said.budget_limit, said.budget_value });
        if (boolean(get(exploration, "original_trace_input_matches"))) {
            try fuzzRegions(a, d, target, null, "finding", "", get(trace, "regions"), "unbaselined", .null);
            try fuzzTrace(d, target, null, "finding", trace);
        }
    }
}

fn fuzzRegionSummary(a: Allocator, d: db.Database, target: i64, report: Json) !void {
    const scope = str(get(report, "scope_kind")) orelse return error.MissingRegionScope;
    if (!std.mem.eql(u8, scope, "exploration_p50") and !std.mem.eql(u8, scope, "exploration_p95") and !std.mem.eql(u8, scope, "exploration_max")) return error.InvalidRegionScope;
    try fuzzRegions(a, d, target, null, scope, "", get(report, "regions"), "unbaselined", .null);
    if (!std.mem.eql(u8, scope, "exploration_p50")) return;
    const dropped = int(get(report, "dropped_observations")) orelse 0;
    if (dropped > 0 or boolean(get(report, "interrupted_capture"))) try d.run(
        "INSERT INTO notes(target_id,severity,code,message) VALUES (?,'caveat','fuzz_region_partial',?)",
        .{ target, try std.fmt.allocPrint(a, "Exploration region capture is partial ({d} observations exceeded the region inventory).", .{dropped}) },
    );
}

fn fuzzExample(state: *const State, d: db.Database, target: i64, example: Json) !i64 {
    const name = str(get(example, "name")) orelse return error.MissingExampleName;
    const witness = try witnessId(d, get(example, "input_sha256")) orelse return error.MissingExampleWitness;
    if (!state.sent.contains(witness)) return error.MissingExampleWitness;
    const outcome = str(get(example, "outcome")) orelse return error.MissingExampleOutcome;
    const trace = get(example, "diagnostics");
    return writeId(d,
        \\INSERT INTO fuzz_examples(target_id,name,revision,witness_id,outcome,duration_ms,finding_kind,trace_rules_passed,capture_complete,dropped_events)
        \\VALUES (?,?,?,?,?,?,?,?,?,?)
        \\ON CONFLICT(target_id,name) DO UPDATE SET outcome=excluded.outcome RETURNING example_id
    , .{ target, name, str(get(example, "revision")), witness, outcome, number(get(example, "duration_ms")) orelse 0, str(get(example, "finding_kind")), int(get(example, "trace_rules_passed")), int(get(example, "capture_complete")) orelse int(get(trace, "capture_complete")), int(get(get(trace, "gap"), "dropped")) });
}

fn fuzzGoal(state: *const State, d: db.Database, target: i64, goal: Json, required: bool) !void {
    const first = get(goal, "first");
    try d.run(
        \\INSERT INTO fuzz_goals(target_id,name,required,reached,hit_inputs,first_source,first_attempt,first_elapsed_ms,witness_id)
        \\VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9)
        \\ON CONFLICT(target_id,name) DO UPDATE SET
        \\ required=excluded.required,reached=excluded.reached,hit_inputs=excluded.hit_inputs,
        \\ first_source=excluded.first_source,first_attempt=excluded.first_attempt,
        \\ first_elapsed_ms=CASE WHEN excluded.first_attempt IS NULL THEN NULL ELSE coalesce(excluded.first_elapsed_ms,fuzz_goals.first_elapsed_ms) END,
        \\ witness_id=coalesce(excluded.witness_id,fuzz_goals.witness_id)
    , .{ target, str(get(goal, "name")), required, boolean(get(goal, "reached")), int(get(goal, "inputs")), str(get(first, "source")), int(get(first, "attempt")), int(get(first, "elapsed_ms")), try state.named(d, wire.goalWitness(first)) });
}

fn baselineValue(comparison: Json, name: []const u8, region: ?i64, key: []const u8, observed: ?i64, can_match: bool) ?i64 {
    for ([_][]const u8{ "improved", "exceeded" }) |change| {
        for (rows(get(comparison, change))) |row| {
            if (std.mem.eql(u8, str(get(row, "example")) orelse "", name) and
                int(get(row, "region_id")) == region and
                std.mem.eql(u8, str(get(row, "statistic")) orelse "", key)) return int(get(row, "accepted"));
        }
    }
    return if (can_match) observed else null;
}

fn fuzzRegions(a: Allocator, d: db.Database, target: i64, example: ?i64, scope: []const u8, name: []const u8, observations: Json, baseline_status: []const u8, comparison: Json) !void {
    var ids: std.AutoHashMapUnmanaged(i64, i64) = .empty;
    var can_match = std.mem.eql(u8, baseline_status, "matched") or std.mem.eql(u8, baseline_status, "improved") or std.mem.eql(u8, baseline_status, "exceeded");
    for (rows(get(comparison, "changed_examples"))) |change| {
        if (std.mem.eql(u8, name, str(get(change, "example")) orelse "")) can_match = false;
    }
    for (rows(observations)) |region| {
        const stats = get(region, "stats");
        if (stats != .object) continue;
        const local = int(get(region, "id")) orelse continue;
        const parent = ids.get(int(get(region, "parent_id")) orelse 0);
        const allocs = int(get(stats, "allocs"));
        const reallocs = int(get(stats, "reallocs"));
        const requested = int(get(stats, "requested_bytes"));
        const peak = int(get(stats, "peak_live_bytes"));
        const limits = .{
            baselineValue(comparison, name, local, "allocs", allocs, can_match),
            baselineValue(comparison, name, local, "reallocs", reallocs, can_match),
            baselineValue(comparison, name, local, "requested_bytes", requested, can_match),
            baselineValue(comparison, name, local, "peak_live_bytes", peak, can_match),
        };
        var improved = false;
        var exceeded = false;
        inline for (.{ allocs, reallocs, requested, peak }, limits) |value, limit| {
            if (value != null and limit != null) {
                improved = improved or value.? < limit.?;
                exceeded = exceeded or value.? > limit.?;
            }
        }
        const status = if (exceeded) "exceeded" else if (improved) "improved" else if (can_match) "matched" else if (std.mem.eql(u8, baseline_status, "changed")) "changed" else "unbaselined";
        const id = try writeId(d,
            \\INSERT INTO fuzz_regions(
            \\ target_id,scope_kind,example_id,parent_region_id,name,occurrence,complete,
            \\ allocs,reallocs,deallocs,requested_bytes,entry_live_allocs,entry_live_bytes,exit_live_allocs,exit_live_bytes,peak_live_bytes,
            \\ baseline_allocs,baseline_reallocs,baseline_requested_bytes,baseline_peak_live_bytes,baseline_status,observed_inputs,sampled_inputs)
            \\VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?) RETURNING region_id
        , .{ target, scope, example, parent, str(get(region, "name")), int(get(region, "occurrence")), boolean(get(region, "complete")), allocs, reallocs, int(get(stats, "deallocs")), requested, int(get(stats, "entry_live_allocs")), int(get(stats, "entry_live_bytes")), int(get(stats, "exit_live_allocs")), int(get(stats, "exit_live_bytes")), peak, limits[0], limits[1], limits[2], limits[3], status, int(get(region, "observed_inputs")), int(get(region, "sampled_inputs")) });
        try ids.put(a, local, id);
    }
}

fn fuzzTrace(d: db.Database, target: i64, example: ?i64, scope: []const u8, trace: Json) !void {
    const regions = rows(get(trace, "regions"));
    for (rows(get(trace, "events"))) |event| {
        const local = int(get(event, "region_id")) orelse 0;
        const region = if (local > 0 and local <= regions.len) regions[@intCast(local - 1)] else .null;
        try d.run("INSERT INTO fuzz_trace_events(target_id,scope_kind,example_id,seq,event_kind,region_name,name) VALUES (?,?,?,?,?,?,?)", .{ target, scope, example, int(get(event, "sequence")), str(get(event, "kind")), str(get(region, "name")), str(get(event, "name")) });
    }
    for (rows(get(trace, "rules"))) |rule| {
        const local = int(get(rule, "scope_id")) orelse 0;
        const region = if (local > 0 and local <= regions.len) regions[@intCast(local - 1)] else .null;
        try d.run(
            \\INSERT INTO fuzz_trace_rules(target_id,scope_kind,example_id,region_name,rule_kind,arg_a,arg_b,expected_count,observed_a,observed_b,passed)
            \\VALUES (?,?,?,?,?,?,?,?,?,?,?)
        , .{ target, scope, example, str(get(region, "name")) orelse "", str(get(rule, "kind")), str(get(rule, "a")), str(get(rule, "b")), int(get(rule, "expected")), int(get(rule, "observed_a")), int(get(rule, "observed_b")), boolean(get(rule, "passed")) });
    }
}

fn benchCase(a: Allocator, d: db.Database, target: i64, probe_seq: i64, record: Json) !void {
    try insert(a, d, "bench_cases", "target_id,probe_seq", .{ target, probe_seq }, "case_index label size_value x_value axis_name axis_source in_fit is_sentinel at_floor single_run wall_capped seed runs warmup_runs wall_ns cpu_ns cpu_ns_error cpu_rounds cpu_runs cpu_wall_ns start_offset_ms minor_page_faults major_page_faults failed_stage failed_reason unwind_mode unwind_samples unwind_rooted unwind_incomplete unwind_dropped unwind_elided unwind_too_deep unwind_signals unwind_ticks unwind_rule_misses unwind_read_failures", record);
    const id = d.lastInsertRowId();
    const params = get(record, "params");
    const sizes = get(record, "sizes");
    try benchParams(d, id, params, false);
    try benchParams(d, id, sizes, true);
    const metrics = get(record, "metrics");
    if (metrics == .object) {
        var it = metrics.object.iterator();
        while (it.next()) |entry| {
            const metric = entry.value_ptr.*;
            if (metric == .null) continue;
            try d.run(
                \\INSERT INTO bench_case_metrics(case_id,metric,n,min_val,p5,q1,median,mean,q3,p95,p99,max_val,stddev,mad,ci_low,ci_high,outliers,drift_score,bimodal)
                \\VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            , .{ id, entry.key_ptr.*, int(get(metric, "n")), number(get(metric, "min")), number(get(metric, "p5")), number(get(metric, "q1")), number(get(metric, "median")), number(get(metric, "mean")), number(get(metric, "q3")), number(get(metric, "p95")), number(get(metric, "p99")), number(get(metric, "max")), number(get(metric, "stddev")), number(get(metric, "mad")), number(get(metric, "ci_low")), number(get(metric, "ci_high")), int(get(metric, "outliers")), number(get(metric, "drift_score")), int(get(metric, "bimodal")) });
        }
    }
    const time = rows(get(record, "ns"));
    const instructions = rows(get(record, "instructions"));
    const cycles = rows(get(record, "cycles"));
    const stmt = try d.prepare("INSERT INTO bench_run_samples(case_id,run_idx,ns,instructions,cycles) VALUES (?,?,?,?,?)");
    defer stmt.finalize();
    for (time, 0..) |ns, index| {
        try stmt.bind(1, id);
        try stmt.bind(2, index);
        try stmt.bind(3, number(ns));
        try stmt.bind(4, if (index < instructions.len) number(instructions[index]) else null);
        try stmt.bind(5, if (index < cycles.len) number(cycles[index]) else null);
        if (try stmt.step() != .done) return error.BadBenchSample;
        try stmt.reset();
    }
}

fn benchParams(d: db.Database, case_id: i64, params: Json, is_size: bool) !void {
    if (params != .object) return;
    var pairs = params.object.iterator();
    while (pairs.next()) |pair| {
        const val = number(pair.value_ptr.*) orelse continue;
        try d.run("INSERT INTO bench_case_params(case_id,param_name,param_value,is_size) VALUES (?,?,?,?) ON CONFLICT DO UPDATE SET param_value=excluded.param_value,is_size=excluded.is_size", .{ case_id, pair.key_ptr.*, val, is_size });
    }
}

fn benchReport(a: Allocator, d: db.Database, target: i64, probe_seq: i64, report: Json) !void {
    const assets = try saveAssets(a, d, report);
    const workload = rows(get(report, "workloads"));
    if (workload.len != 1) return error.ExpectedSingleBenchTarget;
    const w = workload[0];
    const axis = get(w, "axis");
    const axis_name = str(get(axis, "name")) orelse "size";
    const axis_source = str(get(axis, "source")) orelse "case";
    const ceiling = get(w, "max_growth");
    const validity = get(report, "validity");
    if (probe_seq == 0) {
        try d.run("UPDATE targets SET validity_json=? WHERE target_id=?", .{ try asSql(a, validity), target });
        const level = if (boolean(get(validity, "machine_busy")) or @abs(number(get(validity, "sentinel_drift")) orelse 0) > 0.05 or boolean(get(report, "instrumented"))) "caveat" else "full";
        try escalateTrustLevel(d, target, level);
    }
    const reported_cases = rows(get(w, "cases"));
    const case_ids = try a.alloc(?i64, reported_cases.len);
    @memset(case_ids, null);
    for (reported_cases, case_ids) |c, *stored_id| {
        const label = str(get(c, "label")) orelse continue;
        const stmt = try d.prepare("SELECT case_id FROM bench_cases WHERE target_id=? AND label=? AND probe_seq=?");
        defer stmt.finalize();
        try stmt.bindInt(1, target);
        try stmt.bindText(2, label);
        try stmt.bindInt(3, probe_seq);
        if (try stmt.step() != .row) continue;
        const id = stmt.column(0).integer;
        stored_id.* = id;
        if (str(get(c, "profile_missing"))) |why| try addCaveat(d, target, "profile_missing", try std.fmt.allocPrint(a, "At {s}, {s}. The times and counts there are complete.", .{ label, why }));
        try d.run("UPDATE bench_cases SET x_value=?,axis_name=?,axis_source=?,in_fit=?,at_floor=?,seed_spread_json=? WHERE case_id=?", .{ number(get(c, "x")), axis_name, axis_source, boolean(get(c, "in_fit")), boolean(get(c, "at_floor")), try asSql(a, get(c, "instances")), id });
        try benchParams(d, id, get(c, "sizes"), true);
        try saveWeights(d, "bench_profile_weights", "case_id", id, probe_seq, assets.stacks, get(c, "profiles"));
        for (rows(get(c, "allocation_site_details"))) |site| {
            const frame = atIndex(assets.frames, get(site, "frame")) orelse return error.BadAllocationFrame;
            const stack = atIndex(assets.stacks, get(site, "stack")) orelse return error.BadAllocationStack;
            try insert(a, d, "bench_alloc_sites", "target_id,case_id,frame_id,stack_id", .{ target, id, frame, stack }, "allocs requested_bytes moved_bytes peak_live_bytes short_lived_allocs is_cow_copy", site);
        }
    }
    if (probe_seq != 0) return;
    try saveCeiling(a, d, target, axis_name, ceiling, w);
    const stacks = get(w, "stacks");
    try noteIncompleteStacks(a, d, target, get(stacks, "cpu_complete"), get(stacks, "alloc_complete"));
    for ([_][]const u8{ "functions", "alloc_functions" }, [_][]const u8{ "cpu", "alloc_bytes" }) |field, series| {
        for (rows(get(w, field))) |f| {
            const frame = atIndex(assets.frames, get(f, "frame")) orelse continue;
            const shares = rows(get(f, "per_case"));
            for (shares[0..@min(shares.len, case_ids.len)], 0..) |share, i| {
                const id = case_ids[i] orelse continue;
                const weight = number(share) orelse continue;
                try d.run("INSERT INTO bench_function_case_weights(case_id,frame_id,series,share) VALUES (?,?,?,?) ON CONFLICT DO NOTHING", .{ id, frame, series, weight });
            }
            if (get(f, "r2") == .null) continue;
            try d.run(
                \\INSERT INTO bench_function_growth(target_id,series,frame_id,decl_line,share_largest,exponent,r2,class,per_case_json)
                \\VALUES (?,?,?,?,?,?,?,?,?) ON CONFLICT DO NOTHING
            , .{ target, series, frame, int(get(f, "decl_line")), number(get(f, "share_largest")), number(get(f, "exponent")), number(get(f, "r2")), str(get(f, "class")), try asSql(a, get(f, "per_case")) });
        }
    }
    try saveNotes(d, target, get(report, "notes"));
    try saveNotes(d, target, get(w, "findings"));
    try attributeModule(d, target);
}

fn attributeModule(d: db.Database, target: i64) !void {
    try d.run(
        \\UPDATE targets SET module_hint = (
        \\ SELECT f.module FROM (
        \\  SELECT stack_id,weight FROM profile_weights WHERE target_id=?1 AND series='cpu'
        \\  UNION ALL SELECT p.stack_id,p.weight FROM bench_profile_weights p JOIN bench_cases c USING(case_id)
        \\   WHERE c.target_id=?1 AND p.series='cpu'
        \\ ) AS weights JOIN stacks s USING(stack_id) JOIN json_each(s.frame_ids_json) x JOIN frames f ON f.frame_id=x.value
        \\ WHERE f.kind='roc' AND f.module<>'' GROUP BY f.module ORDER BY sum(weights.weight) DESC,f.module LIMIT 1
        \\) WHERE target_id=?1 AND module_hint IS NULL
    , .{target});
}

/// Store the fits. Only the headline metric is held to the declared limit, on
/// each axis; a fit of another metric carries no limit. An axis that could not
/// be judged gets a row that says so, and the target a caveat. A limit that the
/// declared sizes can never check has a code of its own: the benchmark is at
/// fault there, not the measurements.
fn saveCeiling(a: Allocator, d: db.Database, target: i64, axis_name: []const u8, ceiling: Json, w: Json) !void {
    const axes = rows(get(w, "axes"));
    var main: Json = .null;
    for (axes) |axis| if (std.mem.eql(u8, str(get(axis, "name")) orelse "", axis_name)) {
        main = axis;
    };
    const headline = if (axes.len > 0) str(get(axes[0], "metric")) orelse "ns" else "ns";
    var main_saved = false;
    for (rows(get(w, "growth"))) |fit| {
        const judged = std.mem.eql(u8, str(get(fit, "metric")) orelse "", headline);
        main_saved = main_saved or judged;
        try saveGrowth(a, d, target, axis_name, if (judged) ceiling else .null, main, fit);
    }
    for (axes) |axis| {
        const name = str(get(axis, "name")) orelse continue;
        if (std.mem.eql(u8, name, axis_name) and main_saved) continue;
        try saveGrowth(a, d, target, name, ceiling, axis, axis);
    }
    const declared = str(get(ceiling, "declared")) orelse return;
    const note = str(get(ceiling, "note")) orelse "";
    const never = boolean(get(ceiling, "cannot_be_checked"));
    if (axes.len == 0 and !main_saved) {
        // "max_growth Linear is not judged: WHY"
        const why = if (never) note else if (std.mem.indexOf(u8, note, ": ")) |at| note[at + 2 ..] else "no axis to fit";
        try d.run(
            "INSERT INTO bench_growth_fits(target_id,axis_name,slice_at_json,metric,points,class,max_growth_declared,max_growth_judged,unsettled_reason) VALUES (?1,?2,'null',?3,0,'unsettled',?4,0,?5)",
            .{ target, axis_name, headline, declared, why },
        );
    }
    if (never) return addCaveat(d, target, "max_growth_cannot_be_checked", note);
    const unjudged = try d.prepare("SELECT axis_name,unsettled_reason FROM bench_growth_fits WHERE target_id=?1 AND max_growth_declared IS NOT NULL AND max_growth_judged=0 ORDER BY fit_id LIMIT 1");
    defer unjudged.finalize();
    try unjudged.bindInt(1, target);
    if (try unjudged.step() != .row) return;
    const why = if (unjudged.column(1) == .text) unjudged.column(1).text else "the fit is not settled";
    try addCaveat(d, target, "max_growth_not_judged", try std.fmt.allocPrint(a, "The declared {s} limit was not judged against {s}: {s}.", .{ declared, unjudged.column(0).text, why }));
}

/// A caveat the reader must see: a note, and trust that is not full.
fn addCaveat(d: db.Database, target: i64, code: []const u8, message: []const u8) !void {
    try d.run("INSERT INTO notes(target_id,severity,code,message) VALUES (?1,'caveat',?2,?3)", .{ target, code, message });
    try escalateTrustLevel(d, target, "caveat");
}

/// Where a cost comes from is known only from stacks that reach the entry
/// point. `cpu` and `alloc` are the shares that do, null without a profile.
fn noteIncompleteStacks(a: Allocator, d: db.Database, target: i64, cpu: Json, alloc: Json) !void {
    for ([_]Json{ cpu, alloc }, [_][]const u8{ "CPU samples", "allocations" }) |share, unit| {
        const complete = number(share) orelse continue;
        if (complete >= stacks_needed) continue;
        try addCaveat(d, target, "stacks_incomplete", try std.fmt.allocPrint(a, "Only {d:.0}% of the {s} have a stack that reaches the Roc entry point, so shares of functions and lines are lower bounds.", .{ @floor(complete * 100), unit }));
    }
}

/// Charge every stack to the line of the application nearest its leaf, once.
/// Time in a builtin or the platform is time that line's call took. A series
/// that was not recorded stays NULL. So does a line without a cost when a stack
/// that may have stopped short reached no line: its cost could belong to any.
fn saveLineCosts(a: Allocator, d: db.Database, target: i64, probe_seq: i64, assets: Assets, report: Json) !void {
    const frames = rows(get(report, "frames"));
    const stacks = rows(get(report, "stacks"));
    inline for (.{ "cpu", "alloc_bytes" }, .{ "cpu_samples", "alloc_bytes" }, .{ "cpu", "alloc" }) |series, column, share| {
        const profile = get(get(report, "profiles"), series);
        if (profile == .object) {
            const whole = (number(get(get(report, "complete"), share)) orelse 0) >= 1;
            var all_placed = true;
            var costs: std.AutoArrayHashMapUnmanaged([2]i64, i64) = .empty;
            for (rows(get(profile, "weights"))) |pair| {
                const values = rows(pair);
                if (values.len != 2) return error.BadStackWeight;
                const stack = std.math.cast(usize, int(values[0]) orelse -1) orelse return error.BadWeightStackId;
                if (stack >= stacks.len) return error.BadWeightStackId;
                const members = rows(stacks[stack]);
                var at = members.len;
                while (at > 0) {
                    at -= 1;
                    const frame = frames[std.math.cast(usize, int(members[at]) orelse -1) orelse return error.BadStackFrameId];
                    const line = int(get(frame, "line")) orelse 0;
                    if (line <= 0 or !std.mem.eql(u8, str(get(frame, "kind")) orelse "", "roc")) continue;
                    const source = assets.sources.get(str(get(frame, "module")) orelse "") orelse continue;
                    const cost = try costs.getOrPutValue(a, .{ source, line }, 0);
                    cost.value_ptr.* += int(values[1]) orelse 0;
                    break;
                } else all_placed = false;
            }
            for (costs.keys(), costs.values()) |place, cost| try d.run(
                "INSERT INTO profile_coverage_lines(target_id,probe_seq,source_id,line," ++ column ++ ") VALUES (?1,?2,?3,?4,?5) ON CONFLICT(target_id,probe_seq,source_id,line) DO UPDATE SET " ++ column ++ "=excluded." ++ column,
                .{ target, probe_seq, place[0], place[1], cost },
            );
            if (whole or all_placed) try d.run("UPDATE profile_coverage_lines SET " ++ column ++ "=coalesce(" ++ column ++ ",0) WHERE target_id=?1 AND probe_seq=?2", .{ target, probe_seq });
        }
    }
}

/// The reason one input failed, from its log lines and its trace.
fn findingOf(a: Allocator, kind: []const u8, messages: Json, trace: Json) !reasons.Finding {
    if (std.mem.eql(u8, kind, "trace_violation")) if (try reasons.brokenTraceRule(a, trace)) |why| return .{ .message = why };
    const lines = try a.alloc([]const u8, rows(messages).len);
    for (rows(messages), lines) |message, *line| line.* = str(message) orelse "";
    return reasons.finding(a, kind, lines);
}

fn saveGrowth(a: Allocator, d: db.Database, target: i64, axis: []const u8, ceiling: Json, verdict: Json, fit: Json) !void {
    const limited = ceiling == .object;
    const reason = str(get(fit, "reason")) orelse if (limited and !boolean(get(verdict, "judged"))) str(get(verdict, "reason")) else null;
    const slice = try std.json.Stringify.valueAlloc(a, get(fit, "at"), .{});
    try insert(a, d, "bench_growth_fits", "target_id,axis_name,slice_at_json,points,class,max_growth_declared,max_growth_over,max_growth_judged,unsettled_reason,growth_ruled_out", .{
        target, axis, slice, int(get(fit, "points")) orelse 0, str(get(fit, "class")) orelse "unsettled", if (limited) str(get(ceiling, "declared")) else null, limited and boolean(get(verdict, "over")), limited and boolean(get(verdict, "judged")), reason, if (limited) number(get(verdict, "growth_ruled_out")) else null,
    }, "metric exponent r2 class_low class_high shape fixed scale power power_low power_high fixed_share misfit spread step_from step_to", fit);
}

fn testDbPath(dir: std.testing.TmpDir) ![:0]u8 {
    const root = try dir.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    return std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/ingest.sqlite", .{root}, 0);
}

test "worker_note and escalateTrustLevel maintain monotonic trust severity" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const path = try testDbPath(dir);
    defer std.testing.allocator.free(path);
    var database = try db.Database.create(path);
    defer database.close();

    try database.exec(
        \\INSERT INTO targets(target_id,seq_order,name,kind,status) VALUES
        \\ (1,1,'m1','model_explore','running'),
        \\ (2,2,'b1','bench_workload','running'),
        \\ (3,3,'b2','bench_workload','running');
    );
    var state: State = .{};
    defer state.deinit();

    // Informational note leaves trust_level untouched (NULL), while caveat escalates it.
    try state.record(&database, 1, .worker_note,
        \\{"severity":"info","code":"por_auto_disabled","message":"POR off","trust_downgrade":"none"}
    );
    try state.record(&database, 1, .worker_note,
        \\{"severity":"caveat","code":"probabilistic_state_dedup","message":"128-bit dedup","trust_downgrade":"caveat","details":{"bits":128}}
    );
    // Subsequent 'none' note never downgrades caveat back to full.
    try state.record(&database, 1, .worker_note,
        \\{"severity":"info","code":"extra","message":"still running","trust_downgrade":"none"}
    );

    const t1 = try database.prepare("SELECT trust_level FROM targets WHERE target_id=1");
    defer t1.finalize();
    try std.testing.expectEqual(.row, try t1.step());
    try std.testing.expectEqualStrings("caveat", t1.column(0).text);

    const wn = try database.prepare("SELECT code,trust_level,details_json FROM worker_notes WHERE target_id=1 AND code='probabilistic_state_dedup'");
    defer wn.finalize();
    try std.testing.expectEqual(.row, try wn.step());
    try std.testing.expectEqualStrings("caveat", wn.column(1).text);
    try std.testing.expectEqualStrings("{\"bits\":128}", wn.column(2).text);

    // Degraded target cannot be overwritten back to 'full' by clean bench_report.
    try state.record(&database, 2, .worker_note,
        \\{"severity":"error","code":"timer_broken","message":"broken clock","trust_level":"degraded"}
    );
    try state.record(&database, 2, .bench_report,
        \\{"instrumented":false,"validity":{"machine_busy":false,"sentinel_drift":0.0},"workloads":[{"axis":{"name":"size","source":"case"},"cases":[]}]}
    );
    const t2 = try database.prepare("SELECT trust_level FROM targets WHERE target_id=2");
    defer t2.finalize();
    try std.testing.expectEqual(.row, try t2.step());
    try std.testing.expectEqualStrings("degraded", t2.column(0).text);

    // NULL trust_level on target 3 becomes 'full' on clean bench_report.
    try state.record(&database, 3, .bench_report,
        \\{"instrumented":false,"validity":{"machine_busy":false,"sentinel_drift":0.0},"workloads":[{"axis":{"name":"size","source":"case"},"cases":[]}]}
    );
    const t3 = try database.prepare("SELECT trust_level FROM targets WHERE target_id=3");
    defer t3.finalize();
    try std.testing.expectEqual(.row, try t3.step());
    try std.testing.expectEqualStrings("full", t3.column(0).text);
}

fn testQuery(d: db.Database, sql: [:0]const u8, expected: []const u8) !void {
    const stmt = try d.prepare(sql);
    defer stmt.finalize();
    try std.testing.expectEqual(.row, try stmt.step());
    const value = stmt.column(0);
    try std.testing.expectEqualStrings(expected, if (value == .text) value.text else "(null)");
}

test "a declared limit is judged on the headline fit alone, and an unjudged one is a caveat" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const path = try testDbPath(dir);
    defer std.testing.allocator.free(path);
    var database = try db.Database.create(path);
    defer database.close();
    try database.exec(
        \\INSERT INTO targets(target_id,seq_order,name,kind,status) VALUES
        \\ (1,1,'over','bench_workload','finding'),(2,2,'within','bench_workload','verified'),
        \\ (3,3,'unjudged','bench_workload','verified'),(4,4,'no axis','bench_workload','verified'),
        \\ (5,5,'too few sizes','bench_workload','inconclusive');
    );
    var state: State = .{};
    defer state.deinit();
    const growth = "\"growth\":[{\"metric\":\"ns\",\"class\":\"n^2.03 (quadratic)\"},{\"metric\":\"instructions\",\"class\":\"n^2.00 (quadratic)\"},{\"metric\":\"allocs\",\"class\":\"constant\"}],\"axis\":{\"name\":\"size\"}";
    try state.record(&database, 1, .bench_report, "{\"workloads\":[{" ++ growth ++ ",\"axes\":[{\"name\":\"size\",\"metric\":\"instructions\",\"judged\":true,\"over\":true}],\"max_growth\":{\"declared\":\"Linear\",\"judged\":true,\"over\":true},\"stacks\":{\"cpu_complete\":0.8,\"alloc_complete\":null}}]}");
    try state.record(&database, 2, .bench_report, "{\"workloads\":[{" ++ growth ++ ",\"axes\":[{\"name\":\"size\",\"metric\":\"instructions\",\"judged\":true,\"over\":false}],\"max_growth\":{\"declared\":\"Quadratic\",\"judged\":true,\"over\":false},\"stacks\":{\"cpu_complete\":0.79,\"alloc_complete\":1}}]}");
    try state.record(&database, 3, .bench_report, "{\"workloads\":[{\"axis\":{\"name\":\"size\"},\"growth\":[],\"axes\":[{\"name\":\"size\",\"metric\":\"instructions\",\"judged\":false,\"over\":false,\"growth_ruled_out\":1.3,\"reason\":\"too few cases\"}],\"max_growth\":{\"declared\":\"Linear\",\"judged\":false,\"over\":false}}]}");
    try state.record(&database, 4, .bench_report, "{\"workloads\":[{\"axis\":{\"name\":\"size\"},\"growth\":[],\"axes\":[],\"max_growth\":{\"declared\":\"Linear\",\"judged\":false,\"over\":false}}]}");
    try state.record(&database, 5, .bench_report, "{\"workloads\":[{\"axis\":{\"name\":\"size\"},\"growth\":[],\"axes\":[],\"max_growth\":{\"declared\":\"Linear\",\"judged\":false,\"over\":false,\"cannot_be_checked\":true,\"note\":\"max_growth Linear cannot be checked. Try these values of n: [2, 4].\"}}]}");
    try testQuery(database, "SELECT group_concat(target_id || metric || coalesce(max_growth_declared,'-') || max_growth_judged || max_growth_over,' ') FROM bench_growth_fits", "1ns-00 1instructionsLinear11 1allocs-00 2ns-00 2instructionsQuadratic10 2allocs-00 3instructionsLinear00 4nsLinear00 5nsLinear00");
    // What was ruled out has a column of its own, and changes no verdict.
    try testQuery(database, "SELECT group_concat(target_id || ' ' || growth_ruled_out,' ') FROM bench_growth_fits", "3 1.3");
    // Eighty per cent of whole stacks is the least a fully trusted profile has.
    try testQuery(database, "SELECT group_concat(trust_level,' ') FROM targets", "full caveat caveat caveat caveat");
    try testQuery(database, "SELECT group_concat(target_id || code,' ') FROM notes WHERE severity='caveat'", "2stacks_incomplete 3max_growth_not_judged 4max_growth_not_judged 5max_growth_cannot_be_checked");
    try testQuery(database, "SELECT group_concat(failure_mode,' ') FROM v_repair_queue WHERE status='verified'", "stacks_incomplete max_growth_not_judged max_growth_not_judged");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("The instruction count grows quadratically with size (n^2.00), over the declared Linear limit", (try reasons.target(arena.allocator(), database, 1)).?);
    try std.testing.expectEqual(null, try reasons.target(arena.allocator(), database, 3));
    // The benchmark is at fault, and nothing is said of the code.
    try testQuery(database, "SELECT failure_mode || ' ' || repair_class FROM v_repair_queue WHERE target_id=5", "max_growth_cannot_be_checked spec_or_invariant_defect");
    try std.testing.expectEqualStrings("max_growth Linear cannot be checked. Try these values of n: [2, 4].", (try reasons.target(arena.allocator(), database, 5)).?);
}

test "an uncheckable growth limit remains a spec defect even when the machine looks busy" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const path = try testDbPath(dir);
    defer std.testing.allocator.free(path);
    var database = try db.Database.create(path);
    defer database.close();
    try database.exec("INSERT INTO targets(target_id,seq_order,name,kind,status) VALUES (1,1,'too few sizes','bench_workload','inconclusive')");
    var state: State = .{};
    defer state.deinit();
    try state.record(
        &database,
        1,
        .bench_report,
        "{\"instrumented\":false,\"validity\":{\"machine_busy\":true,\"sentinel_drift\":0.12},\"workloads\":[{\"axis\":{\"name\":\"size\"},\"growth\":[],\"axes\":[],\"max_growth\":{\"declared\":\"Linear\",\"judged\":false,\"over\":false,\"cannot_be_checked\":true,\"note\":\"max_growth Linear cannot be checked.\"}}]}",
    );
    try testQuery(database, "SELECT failure_mode || ' ' || repair_class FROM v_repair_queue WHERE target_id=1", "max_growth_cannot_be_checked spec_or_invariant_defect");
}

test "a case keeps the CPU time that its growth is fitted to, and none when it was not measured" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const path = try testDbPath(dir);
    defer std.testing.allocator.free(path);
    var database = try db.Database.create(path);
    defer database.close();
    try database.exec("INSERT INTO targets(target_id,seq_order,name,kind,status) VALUES (1,1,'t','bench_workload','verified')");
    var state: State = .{};
    defer state.deinit();
    const counts = "\"in_fit\":1,\"is_sentinel\":0,\"at_floor\":0,\"single_run\":0,\"wall_capped\":0,\"runs\":9,\"warmup_runs\":1,\"wall_ns\":10,\"cpu_runs\":0,\"cpu_wall_ns\":0,\"start_offset_ms\":0,\"unwind_samples\":0,\"unwind_rooted\":0,\"unwind_incomplete\":0,\"unwind_dropped\":0,\"unwind_elided\":0,\"unwind_too_deep\":0,\"unwind_signals\":0,\"unwind_ticks\":0,\"unwind_rule_misses\":0,\"unwind_read_failures\":0";
    try state.record(&database, 1, .bench_case, "{\"case_index\":0,\"label\":\"new\",\"cpu_ns\":4700.5,\"cpu_ns_error\":0.02,\"cpu_rounds\":3," ++ counts ++ "}");
    try state.record(&database, 1, .bench_case, "{\"case_index\":1,\"label\":\"old\"," ++ counts ++ "}");
    try testQuery(database, "SELECT group_concat(label || ' ' || coalesce(cpu_ns,'-') || ' ' || coalesce(cpu_ns_error,'-') || ' ' || coalesce(cpu_rounds,'-'),', ') FROM bench_cases", "new 4700.5 0.02 3, old - - -");
}

test "a line is charged once per stack, and a series that was not recorded stays unknown" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const path = try testDbPath(dir);
    defer std.testing.allocator.free(path);
    var database = try db.Database.create(path);
    defer database.close();
    try database.exec("INSERT INTO targets(target_id,seq_order,name,kind,status) VALUES (1,1,'p','profile','running'),(2,2,'q','profile','running')");
    const report =
        \\{"complete":{"cpu":0.5,"alloc":null},"inputs":[],
        \\ "frames":[{"name":"run","module":"main","line":9,"kind":"platform"},{"name":"outer","module":"main","line":3,"kind":"roc"},{"name":"walk","module":"main","line":5,"kind":"roc"},
        \\  {"name":"List.map","module":"Builtin","line":70,"kind":"builtin"},{"name":"roc_alloc","module":"","line":0,"kind":"host"},{"name":"other","module":"Lost","line":4,"kind":"roc"}],
        \\ "stacks":[[0,1,2,2,3,4],[0,1],[0,3],[0,1,5]],
        \\ "sources":{"main":"app"},"source_paths":{"main":"main.roc"},
        \\ "coverage":{"lines":[{"module":"main","line":3,"hits":2},{"module":"main","line":8,"hits":0}]},
        \\ "profiles":{"cpu":{"weights":[[0,7],[1,2],[2,5],[3,1]]}
    ;
    var state: State = .{};
    defer state.deinit();
    try state.record(&database, 1, .profile_report, report ++ "}}");
    try state.record(&database, 2, .profile_report, report ++ ",\"alloc_bytes\":{\"weights\":[[0,64]]}}}");
    // The recursive `walk` counts its stack once; a stack without code of the
    // application counts nowhere; a file that was not found passes the cost up.
    // Line 8 has no known cost: half the CPU stacks stop short, and one of them
    // reached no line, so its samples may belong here.
    try testQuery(database, "SELECT group_concat(line || ':' || coalesce(hits,'-') || ':' || coalesce(cpu_samples,'-') || ':' || coalesce(alloc_bytes,'-'),' ') FROM (SELECT * FROM profile_coverage_lines WHERE target_id=1 ORDER BY line)", "3:2:3:- 5:-:7:- 8:0:-:-");
    try testQuery(database, "SELECT group_concat(line || ':' || alloc_bytes,' ') FROM (SELECT * FROM profile_coverage_lines WHERE target_id=2 ORDER BY line)", "3:0 5:64 8:0");
    try testQuery(database, "SELECT trust_level FROM targets WHERE target_id=1", "caveat");

    // A repeated measurement leaves the recorded target's evidence alone.
    state.probe_seq = 1;
    try state.record(&database, 2, .worker_note, "{\"severity\":\"error\",\"code\":\"broken\",\"message\":\"m\",\"trust_level\":\"degraded\"}");
    try testQuery(database, "SELECT trust_level || (SELECT count(*) FROM worker_notes) FROM targets WHERE target_id=2", "caveat0");
}

test "a refused source keeps its path, its reason and only its own text" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const path = try testDbPath(dir);
    defer std.testing.allocator.free(path);
    var database = try db.Database.create(path);
    defer database.close();
    try dir.dir.writeFile(std.testing.io, .{ .sub_path = "Edited.roc", .data = "edited" });
    const edited = try dir.dir.realPathFileAlloc(std.testing.io, "Edited.roc", std.testing.allocator);
    defer std.testing.allocator.free(edited);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const report = try std.json.Stringify.valueAlloc(a, .{ .source_mismatches = .{
        .main = .{ .path = edited, .reason = "does not declare `run`", .changed = false },
        .Edited = .{ .path = edited, .reason = "changed since the build", .changed = true },
    }, .sources = .{ .Sum = "a", .Path = "b", .Old = "c" }, .source_verified = .{ .Sum = true, .Path = false } }, .{});
    _ = try saveAssets(a, database, try std.json.parseFromSliceLeaky(Json, a, report, .{}));
    try testQuery(database, "SELECT group_concat(module || ':' || (length(path)>10) || mtime_mismatch || ':' || mismatch_reason || ':' || content,' ') FROM (SELECT * FROM source_files WHERE mtime_mismatch ORDER BY module)", "Edited:11:changed since the build:edited main:11:does not declare `run`:");
    try testQuery(database, "SELECT group_concat(module || coalesce(verified,'-'),' ') FROM (SELECT * FROM source_files WHERE NOT mtime_mismatch ORDER BY module)", "Old- Path0 Sum1");
}

test "ingest handles v2 solve_claims, model_runs, evidence links, and mutant tags 30 and 31" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const path = try testDbPath(dir);
    defer std.testing.allocator.free(path);
    var database = try db.Database.create(path);
    defer database.close();

    try database.exec(
        \\INSERT INTO targets(target_id,seq_order,name,kind,status) VALUES
        \\ (1,1,'queue','solve','running'),
        \\ (2,2,'queue_fuzz','fuzz','running'),
        \\ (3,3,'ring','fuzz','running'),
        \\ (4,4,'ring','model_explore','running'),
        \\ (5,5,'ring_inductive','model_explore','running'),
        \\ (6,6,'ring_mutants','model_mutants','running');
    );

    var state: State = .{};
    defer state.deinit();

    // Legacy v1-shaped solve_claims without certified/vacuous/core fields still succeeds.
    try state.record(&database, 1, .solve_start, "{\"claim_index\":0}");
    try state.record(&database, 1, .solve_claims,
        \\{"claim_index":0,"name":"legacy","query_kind":"prove","verdict":"Proved","conflict_budget":1000}
    );
    // New v2 solve_claims with certified, vacuous, unsat_core_json, dropped_hypotheses_json, expect_mode, diagnostic_json.
    try state.record(&database, 1, .solve_start, "{\"claim_index\":1}");
    try state.record(&database, 1, .solve_claims,
        \\{"claim_index":1,"name":"v2_claim","query_kind":"prove_when","verdict":"Vacuous","conflict_budget":5000,"clauses":120,"conflicts":12,"certified":true,"proof_steps":42,"unsat_core_json":["h1","h2"],"dropped_hypotheses_json":["h3"],"expect_mode":"Satisfiable","diagnostic_json":{"kind":"vacuous"}}
    );
    try state.record(&database, 1, .solve_blast_ops,
        \\{"claim_index":1,"op_name":"multiply","width_bits":64,"op_count":2,"clauses_added":90}
    );

    // Fuzz report pairing back to Solve target -> solve_to_fuzz.
    try state.record(&database, 2, .fuzz_report,
        \\{"paired_target_name":"queue","outcome":"verified","examples":[],"goals":{"required":false,"inventory":[]}}
    );

    // Concrete model_explore pairing with 'ring' prefers fuzz -> model_to_fuzz.
    try state.record(&database, 4, .model_runs,
        \\{"mode":"bfs_search","verdict":"Unfulfilled","extent":"Counterexample","cycle_start_step":3,"bounded_reason":"None","por_disabled_reason":"liveness","dedup_mode":"Exact","paired_target_name":"ring"}
    );
    try state.record(&database, 4, .model_rules,
        \\{"name":"eventually_drained","rule_kind":"eventually","verdict":"unfulfilled","hit_count":0}
    );

    // Symbolic model_explore pairing with 'ring' prefers concrete model_explore -> symbolic_to_model.
    try state.record(&database, 5, .model_runs,
        \\{"mode":"symbolic_k_inductive","verdict":"Holds","extent":"Proved","k_bound":4,"actions_checked":3,"paired_target_name":"ring"}
    );

    // Mutant witness + tags 31 & 30 + phase update upsert.
    const witness_raw = &[_]u8{ 1, 2, 3, 4 };
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(witness_raw, &digest, .{});
    const sha_hex = std.fmt.bytesToHex(digest, .lower);
    try state.record(&database, 6, .fuzz_witness, witness_raw);
    const m1_json = try std.fmt.allocPrint(std.testing.allocator, "{{\"slot\":1,\"name\":\"skip_step\",\"outcome\":\"Killed\",\"kill_kind\":\"Violated\",\"primary_rule\":\"safe\",\"blamed_rules\":[\"safe\"],\"trace_len\":2,\"states_visited\":5,\"steps_checked\":8,\"duration_ms\":15,\"phase\":\"replay\",\"witness_sha256\":\"{s}\",\"witness_text\":\"[StepA, StepB]\"}}", .{sha_hex});
    defer std.testing.allocator.free(m1_json);
    try state.record(&database, 6, .mutant_result, m1_json);
    try state.record(&database, 6, .mutant_result,
        \\{"slot":2,"name":"weak_guard","outcome":"Survived","phase":"replay"}
    );
    try state.record(&database, 6, .mutant_result,
        \\{"slot":2,"name":"weak_guard","outcome":"KilledByCrash","kill_kind":"Crashed","phase":"explore","error_message":"crashed"}
    );
    try state.record(&database, 6, .mutant_summary,
        \\{"mode":"model_mutants","baseline_ok":true,"baseline_status":"Holds","baseline_duration_ms":20,"total_mutants":2,"killed_mutants":2,"survived_mutants":0,"crashed_mutants":1,"errored_mutants":0,"mutation_score_pct":100.0,"seconds_per_mutant":5,"paired_target_name":"ring"}
    );

    const claims = try database.prepare("SELECT certified,vacuous,proof_steps,unsat_core_json,expect_mode FROM solve_claims WHERE name='v2_claim'");
    defer claims.finalize();
    try std.testing.expectEqual(.row, try claims.step());
    try std.testing.expectEqual(@as(i64, 1), claims.column(0).integer);
    try std.testing.expectEqual(@as(i64, 1), claims.column(1).integer);
    try std.testing.expectEqual(@as(i64, 42), claims.column(2).integer);
    try std.testing.expectEqualStrings("[\"h1\",\"h2\"]", claims.column(3).text);
    try std.testing.expectEqualStrings("Satisfiable", claims.column(4).text);

    const model_q = try database.prepare("SELECT cycle_start_step,bounded_reason,por_disabled_reason,dedup_mode,k_bound,actions_checked FROM model_runs ORDER BY target_id");
    defer model_q.finalize();
    try std.testing.expectEqual(.row, try model_q.step());
    try std.testing.expectEqual(@as(i64, 3), model_q.column(0).integer);
    try std.testing.expectEqualStrings("None", model_q.column(1).text);
    try std.testing.expectEqualStrings("liveness", model_q.column(2).text);
    try std.testing.expectEqualStrings("Exact", model_q.column(3).text);
    try std.testing.expectEqual(.row, try model_q.step());
    try std.testing.expectEqual(@as(i64, 4), model_q.column(4).integer);
    try std.testing.expectEqual(@as(i64, 3), model_q.column(5).integer);

    const links = try database.prepare("SELECT from_target_id,to_target_id,link_kind FROM evidence_links ORDER BY link_id");
    defer links.finalize();
    try std.testing.expectEqual(.row, try links.step());
    try std.testing.expectEqual(@as(i64, 1), links.column(0).integer);
    try std.testing.expectEqual(@as(i64, 2), links.column(1).integer);
    try std.testing.expectEqualStrings("solve_to_fuzz", links.column(2).text);
    try std.testing.expectEqual(.row, try links.step());
    try std.testing.expectEqual(@as(i64, 4), links.column(0).integer);
    try std.testing.expectEqual(@as(i64, 3), links.column(1).integer);
    try std.testing.expectEqualStrings("model_to_fuzz", links.column(2).text);
    try std.testing.expectEqual(.row, try links.step());
    try std.testing.expectEqual(@as(i64, 5), links.column(0).integer);
    try std.testing.expectEqual(@as(i64, 4), links.column(1).integer);
    try std.testing.expectEqualStrings("symbolic_to_model", links.column(2).text);
    try std.testing.expectEqual(.row, try links.step());
    try std.testing.expectEqual(@as(i64, 6), links.column(0).integer);
    try std.testing.expectEqual(@as(i64, 4), links.column(1).integer);
    try std.testing.expectEqualStrings("mutants_to_spec", links.column(2).text);
    try std.testing.expectEqual(.done, try links.step());

    const score = try database.prepare("SELECT killed_mutants,crashed_mutants,mutation_score_pct FROM v_spec_mutation_score WHERE target_id=6");
    defer score.finalize();
    try std.testing.expectEqual(.row, try score.step());
    try std.testing.expectEqual(@as(i64, 2), score.column(0).integer);
    try std.testing.expectEqual(@as(i64, 1), score.column(1).integer);
    try std.testing.expectEqual(@as(f64, 100.0), score.column(2).real);

    const mut2 = try database.prepare("SELECT outcome,phase,error_message FROM spec_mutants WHERE target_id=6 AND slot=2");
    defer mut2.finalize();
    try std.testing.expectEqual(.row, try mut2.step());
    try std.testing.expectEqualStrings("KilledByCrash", mut2.column(0).text);
    try std.testing.expectEqualStrings("explore", mut2.column(1).text);
    try std.testing.expectEqualStrings("crashed", mut2.column(2).text);
}

test "ingest binds por_mode, vacuity_status, necessity_status, and certify_requested with clean defaults" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const path = try testDbPath(dir);
    defer std.testing.allocator.free(path);
    var database = try db.Database.create(path);
    defer database.close();

    try database.exec(
        \\INSERT INTO targets(target_id,seq_order,name,kind,status) VALUES
        \\ (1,1,'solve_t','solve','running'),
        \\ (2,2,'model_t','model_explore','running');
    );
    var state: State = .{};
    defer state.deinit();

    // Legacy solve_claims omits new fields -> NULLs + certify_requested=0.
    try state.record(&database, 1, .solve_start, "{\"claim_index\":0}");
    try state.record(&database, 1, .solve_claims,
        \\{"claim_index":0,"name":"legacy_c","query_kind":"prove","verdict":"Proved","conflict_budget":500}
    );
    // New solve_claims sets all new fields explicitly.
    try state.record(&database, 1, .solve_start, "{\"claim_index\":1}");
    try state.record(&database, 1, .solve_claims,
        \\{"claim_index":1,"name":"hardened_c","query_kind":"prove_when","verdict":"Proved","conflict_budget":500,"certified":true,"certify_requested":true,"vacuity_status":"checked_witnessed","necessity_status":"necessary"}
    );
    // Model run with por_mode.
    try state.record(&database, 2, .model_runs,
        \\{"mode":"bfs_search","verdict":"Holds","extent":"Exhausted","total_states":10,"verify_mode":"EveryStep","dedup_mode":"Exact","por_mode":"active"}
    );

    const sc = try database.prepare("SELECT name,certify_requested,vacuity_status,necessity_status FROM solve_claims ORDER BY claim_id");
    defer sc.finalize();
    try std.testing.expectEqual(.row, try sc.step());
    try std.testing.expectEqualStrings("legacy_c", sc.column(0).text);
    try std.testing.expectEqual(@as(i64, 0), sc.column(1).integer);
    try std.testing.expectEqual(db.Value.null_value, sc.column(2));
    try std.testing.expectEqual(db.Value.null_value, sc.column(3));
    try std.testing.expectEqual(.row, try sc.step());
    try std.testing.expectEqualStrings("hardened_c", sc.column(0).text);
    try std.testing.expectEqual(@as(i64, 1), sc.column(1).integer);
    try std.testing.expectEqualStrings("checked_witnessed", sc.column(2).text);
    try std.testing.expectEqualStrings("necessary", sc.column(3).text);

    const mr = try database.prepare("SELECT por_mode,dedup_mode,verify_mode FROM model_runs WHERE target_id=2");
    defer mr.finalize();
    try std.testing.expectEqual(.row, try mr.step());
    try std.testing.expectEqualStrings("active", mr.column(0).text);
    try std.testing.expectEqualStrings("Exact", mr.column(1).text);
    try std.testing.expectEqualStrings("EveryStep", mr.column(2).text);
}
