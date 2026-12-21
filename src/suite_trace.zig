//! The suite's recording: every supervisor decision and every worker frame as
//! one numbered sequence in the report database, so that a `Model.Machine` can
//! check the order of the same rows that give each member's cost.
//!
//! A record takes its number when the supervisor acts, before the row is
//! written. A row that cannot be written leaves its number unused, and the
//! recorder never changes how a member is graded.
const std = @import("std");
const builtin = @import("builtin");
const native = @import("native.zig");
const db = @import("report_db.zig");
const wire = @import("suite_wire.zig");
const Tag = wire.Tag;
const observation = @import("observation.zig");
const nowNs = @import("perf/profile_command.zig").nowNs;

/// The meaning of the `trace` table's names and payloads. Raise it when a
/// name keeps its spelling and changes its meaning.
pub const trace_version = "roc-star-suite-trace/1";

const gpa = std.heap.c_allocator;
const Json = std.json.Value;

/// Which records a run keeps. `members` omits the records of each frame and
/// of the events an app marked.
pub const Detail = enum {
    off,
    members,
    frames,

    /// `ROC_STAR_TRACE` selects the level; anything else records frames.
    pub fn fromEnvironment() Detail {
        const value = std.c.getenv("ROC_STAR_TRACE") orelse return .frames;
        return std.meta.stringToEnum(Detail, std.mem.span(value)) orelse .frames;
    }
};

pub const Scope = enum { host, app };
pub const Phase = enum { begin, end, point };

/// A relayed record's number and time in the worker that made it.
const Origin = struct { seq: ?i64 = null, ns: ?i64 = null };

/// What identifies the run. The host is linked into the application, so the
/// executable's hash covers both.
pub const Identity = struct {
    app: []const u8,
    app_build: ?[]const u8 = null,
    platform_release: ?[]const u8 = null,
};

/// What a frame says that the order of frames depends on. The frame's bytes
/// stay in the tables the supervisor writes them to.
pub const Facts = struct {
    verdict: ?i64 = null,
    /// The digest of the witness a witness frame carries.
    sha256: ?[]const u8 = null,
    /// Witnesses the ingest refuses the frame without.
    needs: ?[]const []const u8 = null,
    /// Witnesses the frame links to; the ingest stores no link for one it has not received.
    names: ?[]const []const u8 = null,
    claim: ?i64 = null,
    trace: ?i64 = null,
    inputs: ?usize = null,
};

pub const Recorder = struct {
    database: ?db.Database = null,
    insert: ?db.Statement = null,
    detail: Detail = .off,
    next: i64 = 1,
    started_ns: u64 = 0,
    /// Records whose rows could not be written. Each left its number unused.
    lost: u64 = 0,
    /// The open `suite` and `member` records and the member's target.
    suite: ?i64 = null,
    member: ?i64 = null,
    target: ?i64 = null,

    /// Begin recording into `database`, whose `targets` rows already exist.
    pub fn start(self: *Recorder, database: db.Database, detail: Detail, identity: Identity) void {
        self.* = .{ .detail = detail, .started_ns = nowNs() };
        const host_build = std.fmt.allocPrint(gpa, "{s}+{s}-{s}-{s}+zig{s}+{s}", .{
            identity.platform_release orelse "unreleased", @tagName(builtin.os.tag),   @tagName(builtin.cpu.arch),
            @tagName(builtin.abi),                         builtin.zig_version_string, @tagName(builtin.mode),
        }) catch null;
        defer if (host_build) |text| gpa.free(text);
        inline for (.{
            .{ "trace_version", @as(?[]const u8, trace_version) },
            .{ "app", @as(?[]const u8, identity.app) },
            .{ "app_build", identity.app_build },
            .{ "host_build", host_build },
            .{ "host_os", @as(?[]const u8, @tagName(builtin.os.tag)) },
            // Written at every level, `off` too, so that a reader can tell a
            // run recorded without records from one that lost them.
            .{ "detail", @as(?[]const u8, @tagName(detail)) },
            .{ "payloads", @as(?[]const u8, "full") },
            // The supervisor's own payloads and the value of a `Star.event!`
            // record alike. A platform is free to choose another encoding
            // and to say so here.
            .{ "payload_encoding", @as(?[]const u8, "json") },
            // The recorder has no buffer: the supervisor writes each record
            // before it acts again.
            .{ "full_buffer", @as(?[]const u8, "wait") },
            // No user drives a suite: the runner gives the app its declared
            // examples and the inputs it generates.
            .{ "driver", @as(?[]const u8, "spec") },
            // A frame's bytes are not copied into `payload`: the record holds
            // its tag, its length and the facts in `Facts`.
            .{ "frame_bodies", @as(?[]const u8, "facts") },
            // `Star` events reach the supervisor inside a `fuzz_report`
            // frame. They take their number and time when it relays them;
            // `worker_seq` and `worker_ns` are the worker's own.
            .{ "app_order", @as(?[]const u8, "relayed") },
            // The inputs whose events are recorded, and what one input keeps.
            // Events past a limit are counted by an `app.gap` record.
            .{ "app_inputs", @as(?[]const u8, "examples,findings") },
            .{ "app_full_buffer", @as(?[]const u8, "drop") },
            .{ "app_event_limit", @as(?[]const u8, std.fmt.comptimePrint("{d}", .{observation.max_trace_events})) },
            .{ "app_value_limit", @as(?[]const u8, std.fmt.comptimePrint("{d}", .{observation.max_value_bytes})) },
            .{ "app_values_limit", @as(?[]const u8, std.fmt.comptimePrint("{d}", .{observation.max_trace_value_bytes})) },
        }) |row| {
            database.run("INSERT OR REPLACE INTO trace_meta(key,value) VALUES (?1,?2)", .{ row[0], row[1] orelse "unknown" }) catch {
                self.lost += 1;
            };
        }
        if (detail == .off) return;
        self.database = database;
        self.insert = database.prepare("INSERT INTO trace(seq,ts_ns,thread,scope,phase,name,span,payload,target_id,worker_seq,worker_ns) VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11)") catch null;
    }

    pub fn active(self: *const Recorder) bool {
        return self.detail != .off;
    }

    pub fn frames(self: *const Recorder) bool {
        return self.detail == .frames;
    }

    /// Write `run.end`, the last record, and release the statement so that the
    /// database can leave write-ahead mode.
    pub fn finish(self: *Recorder, ending: anytype) void {
        if (!self.active()) return;
        _ = self.point(.host, "run.end", null, ending);
        if (self.insert) |stmt| stmt.finalize();
        self.insert = null;
        self.detail = .off;
    }

    pub fn begin(self: *Recorder, scope: Scope, name: []const u8, span: ?i64, payload: anytype) i64 {
        return self.encode(scope, .begin, name, span, .{}, payload);
    }

    /// `opened` is the number `begin` returned.
    pub fn end(self: *Recorder, scope: Scope, name: []const u8, opened: i64, payload: anytype) void {
        _ = self.encode(scope, .end, name, opened, .{}, payload);
    }

    pub fn point(self: *Recorder, scope: Scope, name: []const u8, span: ?i64, payload: anytype) i64 {
        return self.encode(scope, .point, name, span, .{}, payload);
    }

    fn encode(self: *Recorder, scope: Scope, phase: Phase, name: []const u8, span: ?i64, origin: Origin, payload: anytype) i64 {
        if (!self.active()) return 0;
        if (@TypeOf(payload) == @TypeOf(null)) return self.write(scope, phase, name, span, origin, null);
        const text = std.json.Stringify.valueAlloc(gpa, payload, .{ .emit_null_optional_fields = false }) catch {
            self.lost += 1;
            defer self.next += 1;
            return self.next;
        };
        defer gpa.free(text);
        return self.write(scope, phase, name, span, origin, text);
    }

    fn write(self: *Recorder, scope: Scope, phase: Phase, name: []const u8, span: ?i64, origin: Origin, payload: ?[]const u8) i64 {
        if (!self.active()) return 0;
        const seq = self.next;
        self.next += 1;
        const stmt = self.insert orelse {
            self.lost += 1;
            return seq;
        };
        self.store(stmt, seq, scope, phase, name, span, origin, payload) catch {
            self.lost += 1;
        };
        stmt.reset() catch {};
        return seq;
    }

    fn store(self: *Recorder, stmt: db.Statement, seq: i64, scope: Scope, phase: Phase, name: []const u8, span: ?i64, origin: Origin, payload: ?[]const u8) !void {
        try stmt.bind(1, seq);
        try stmt.bind(2, nowNs() - self.started_ns);
        try stmt.bind(3, @as(u64, std.Thread.getCurrentId()));
        try stmt.bind(4, @tagName(scope));
        try stmt.bind(5, @tagName(phase));
        try stmt.bind(6, name);
        try stmt.bind(7, span);
        try stmt.bind(8, payload);
        try stmt.bind(9, self.target);
        try stmt.bind(10, origin.seq);
        try stmt.bind(11, origin.ns);
        if (try stmt.step() != .done) return error.Sql;
    }

    /// Record a whole frame before the supervisor ingests it. With `relay`,
    /// the events an app marked follow as `app` records inside the frame.
    pub fn frameBegin(self: *Recorder, worker: i64, tag: Tag, payload: []const u8, relay: bool) i64 {
        if (!self.frames()) return 0;
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const parsed: Json = if (parses(tag)) std.json.parseFromSliceLeaky(Json, a, payload, .{ .allocate = .alloc_if_needed, .max_value_len = payload.len, .parse_numbers = false }) catch .null else .null;
        const facts = frameFacts(a, tag, payload, parsed);
        const frame = self.begin(.host, "frame", worker, .{
            .tag = @tagName(tag),
            .len = payload.len,
            .verdict = facts.verdict,
            .sha256 = facts.sha256,
            .needs = facts.needs,
            .names = facts.names,
            .claim = facts.claim,
            .trace = facts.trace,
            .inputs = facts.inputs,
        });
        if (relay and tag == .fuzz_report) self.relayReport(frame, parsed);
        return frame;
    }

    /// `problem` is the error that kept the frame out of the database.
    pub fn frameEnd(self: *Recorder, frame: i64, problem: ?anyerror) void {
        if (!self.frames()) return;
        self.end(.host, "frame", frame, .{ .accepted = problem == null, .@"error" = if (problem) |err| @as(?[]const u8, @errorName(err)) else null });
    }

    /// One transaction for a report's events, so a crash keeps all or none.
    fn relayReport(self: *Recorder, frame: i64, report: Json) void {
        const database = self.database orelse return;
        database.exec("BEGIN") catch {};
        for (items(get(report, "examples"))) |example| {
            self.relayTrace(frame, "example", str(get(example, "name")), get(example, "diagnostics"));
        }
        // As the ingest does, keep the exploration's events only for a finding whose input they belong to.
        const exploration = get(report, "exploration");
        if (str(get(exploration, "finding_kind")) != null and boolean(get(exploration, "original_trace_input_matches"))) {
            self.relayTrace(frame, "finding", null, get(get(report, "suite_finding_evidence"), "trace"));
        }
        database.exec("COMMIT") catch {
            self.lost += 1;
            database.exec("ROLLBACK") catch {};
        };
    }

    /// A worker numbers its events from 1 for each input and keeps the first
    /// `observation.max_trace_events`, while their values fit in
    /// `observation.max_trace_value_bytes`. The events it dropped take no
    /// number here, so that only a lost record leaves one unused; `app.gap`
    /// says how many there were and which of the worker's numbers they had.
    ///
    /// Each record has the worker's number and time for it in `worker_seq`
    /// and `worker_ns`. A region's records say which input they belong to; a
    /// direct event's payload is the app's value alone, or nothing for a
    /// mark, and its `span` is the region that says so. The value is JSON
    /// that was parsed with its frame, so it is written out again here, its
    /// numbers digit for digit; a value that is `null` leaves no payload.
    fn relayTrace(self: *Recorder, frame: i64, source: []const u8, example: ?[]const u8, trace: Json) void {
        const regions = items(get(trace, "regions"));
        const events = items(get(trace, "events"));
        if (events.len == 0 and get(trace, "gap") == .null) return;
        const opened = gpa.alloc(i64, regions.len + 1) catch {
            self.lost += events.len;
            self.next += @intCast(events.len);
            return;
        };
        defer gpa.free(opened);
        @memset(opened, frame);
        for (events) |event| {
            const local = int(get(event, "region_id")) orelse 0;
            const known = local > 0 and local <= regions.len;
            const region: Json = if (known) regions[@intCast(local - 1)] else .null;
            const name = str(get(event, "name")) orelse "";
            const kind = str(get(event, "kind")) orelse "";
            const origin: Origin = .{ .seq = int(get(event, "sequence")), .ns = int(get(event, "ns")) };
            if (std.mem.eql(u8, kind, "begin")) {
                const parent = int(get(region, "parent_id")) orelse 0;
                const outer = if (parent > 0 and parent <= regions.len) opened[@intCast(parent)] else frame;
                const seq = self.encode(.app, .begin, name, outer, origin, .{ .source = source, .example = example, .occurrence = int(get(region, "occurrence")) });
                if (known) opened[@intCast(local)] = seq;
            } else if (std.mem.eql(u8, kind, "end")) {
                const stats = get(region, "stats");
                _ = self.encode(.app, .end, name, if (known) opened[@intCast(local)] else frame, origin, .{
                    .source = source,
                    .example = example,
                    .allocs = int(get(stats, "allocs")),
                    .reallocs = int(get(stats, "reallocs")),
                    .deallocs = int(get(stats, "deallocs")),
                    .requested_bytes = int(get(stats, "requested_bytes")),
                    .peak_live_bytes = int(get(stats, "peak_live_bytes")),
                });
            } else {
                const span = if (known) opened[@intCast(local)] else frame;
                const value = get(event, "value");
                _ = if (value == .null) self.write(.app, .point, name, span, origin, null) else self.encode(.app, .point, name, span, origin, value);
            }
        }
        const gap = get(trace, "gap");
        if (gap == .null) return;
        const dropped = int(get(gap, "dropped")) orelse 0;
        _ = self.point(.host, "app.gap", frame, .{ .source = source, .example = example, .dropped = dropped, .first_worker_seq = int(get(gap, "first_sequence")), .last_worker_seq = int(get(gap, "last_sequence")) });
    }
};

/// Frames whose JSON names a witness, a claim, a trace or a verdict. The
/// supervisor's ingest parses every JSON frame again; this list keeps the
/// recorder's own parse to the frames a rule can be about.
fn parses(tag: Tag) bool {
    return switch (tag) {
        .verdict, .fuzz_example, .fuzz_goal, .fuzz_frontier, .fuzz_shrink, .fuzz_witness_text, .fuzz_report, .solve_start, .solve_claims, .solve_variables, .solve_blast_ops, .solve_eval_nodes, .model_rules, .model_trace_steps, .profile_report => true,
        else => false,
    };
}

/// `parsed` is the frame's JSON, or null for a frame that is not JSON or that
/// `parses` leaves alone. Names borrow from `parsed`; the digest is allocated.
pub fn frameFacts(a: std.mem.Allocator, tag: Tag, payload: []const u8, parsed: Json) Facts {
    var facts: Facts = .{};
    var needs: std.ArrayList([]const u8) = .empty;
    var names: std.ArrayList([]const u8) = .empty;
    switch (tag) {
        .fuzz_witness => facts.sha256 = digest(a, payload),
        .profile_witness => {
            if (payload.len < 4) return facts;
            const shown = std.mem.readInt(u32, payload[0..4], .little);
            if (shown > payload.len - 4) return facts;
            facts.sha256 = digest(a, payload[4 + shown ..]);
        },
        .verdict => facts.verdict = int(parsed),
        .fuzz_example => addName(a, &needs, get(parsed, "input_sha256")),
        .fuzz_frontier => addName(a, &names, get(parsed, "input_sha256")),
        .fuzz_goal => addName(a, &names, wire.goalWitness(get(parsed, "first"))),
        .fuzz_witness_text => addName(a, &names, get(parsed, "sha256")),
        .fuzz_shrink => {
            addName(a, &names, get(parsed, "original_sha256"));
            addName(a, &names, get(parsed, "minimized_sha256"));
        },
        .fuzz_report => {
            for (items(get(parsed, "examples"))) |example| addName(a, &needs, get(example, "input_sha256"));
            for (items(get(get(parsed, "goals"), "inventory"))) |goal| addName(a, &names, wire.goalWitness(get(goal, "first")));
            const exploration = get(parsed, "exploration");
            if (str(get(exploration, "finding_kind")) != null) addName(a, &names, wire.findingWitness(exploration));
        },
        .solve_start, .solve_claims, .solve_variables, .solve_blast_ops, .solve_eval_nodes => facts.claim = int(get(parsed, "claim_index")),
        .model_rules => facts.trace = positive(int(get(parsed, "shortest_trace_id"))),
        .model_trace_steps => facts.trace = positive(int(get(parsed, "trace_id"))),
        .profile_report => facts.inputs = items(get(parsed, "inputs")).len,
        else => {},
    }
    if (needs.items.len > 0) facts.needs = needs.items;
    if (names.items.len > 0) facts.names = names.items;
    return facts;
}

fn digest(a: std.mem.Allocator, bytes: []const u8) ?[]const u8 {
    var sum: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &sum, .{});
    return a.dupe(u8, &std.fmt.bytesToHex(sum, .lower)) catch null;
}

fn addName(a: std.mem.Allocator, names: *std.ArrayList([]const u8), value: Json) void {
    const text = str(value) orelse return;
    for (names.items) |seen| if (std.mem.eql(u8, seen, text)) return;
    names.append(a, text) catch {};
}

fn positive(value: ?i64) ?i64 {
    return if ((value orelse 0) > 0) value else null;
}

fn get(row: Json, key: []const u8) Json {
    return if (row == .object) row.object.get(key) orelse .null else .null;
}

fn items(value: Json) []const Json {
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

fn boolean(value: Json) bool {
    return if (value == .bool) value.bool else (int(value) orelse 0) != 0;
}

/// How a worker ended, as the supervisor saw it. `raw` is the wait status on
/// POSIX and the exit code or NTSTATUS on Windows.
pub const Exit = struct {
    exited: bool,
    exit_code: ?u8 = null,
    signal: ?u32 = null,
    raw: u32,

    pub fn of(bits: u32) Exit {
        if (native.windows) return if (bits <= 255) .{ .exited = true, .exit_code = @intCast(bits), .raw = bits } else .{ .exited = false, .raw = bits };
        if (std.c.W.IFEXITED(bits)) return .{ .exited = true, .exit_code = std.c.W.EXITSTATUS(bits), .raw = bits };
        return .{ .exited = false, .signal = if (std.c.W.IFSIGNALED(bits)) @backingInt(std.c.W.TERMSIG(bits)) else null, .raw = bits };
    }
};

fn testDatabase(dir: std.testing.TmpDir, file: []const u8) !struct { path: [:0]u8, database: db.Database } {
    const root = try dir.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/{s}", .{ root, file }, 0);
    errdefer std.testing.allocator.free(path);
    const database = try db.Database.create(path);
    try database.exec("INSERT INTO targets(target_id,seq_order,name,kind,status) VALUES (1,1,'t','fuzz','running')");
    return .{ .path = path, .database = database };
}

fn expectRow(stmt: db.Statement, seq: i64, scope: []const u8, phase: []const u8, label: []const u8, span: ?i64) !void {
    try std.testing.expectEqual(.row, try stmt.step());
    try std.testing.expectEqual(seq, stmt.column(0).integer);
    try std.testing.expectEqualStrings(scope, stmt.column(1).text);
    try std.testing.expectEqualStrings(phase, stmt.column(2).text);
    try std.testing.expectEqualStrings(label, stmt.column(3).text);
    if (span) |want| try std.testing.expectEqual(want, stmt.column(4).integer) else try std.testing.expect(stmt.column(4) == .null_value);
}

test "records take one sequence, pair each end with its begin and identify the run" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const made = try testDatabase(dir, "trace.sqlite");
    defer std.testing.allocator.free(made.path);
    defer made.database.close();

    var recorder: Recorder = .{};
    recorder.start(made.database, .frames, .{ .app = "suite.exe", .app_build = "abc" });
    const suite = recorder.begin(.host, "suite", null, .{ .members = 1 });
    recorder.target = 1;
    const member = recorder.begin(.host, "member", suite, .{ .target_id = 1, .kind = "fuzz" });
    const stop = recorder.point(.host, "worker.stop", member, .{ .reason = "deadline", .unread_bytes = @as(?u64, null) });
    recorder.end(.host, "member", member, .{ .status = "error", .reason = "deadline" });
    recorder.target = null;
    recorder.end(.host, "suite", suite, .{ .exit_code = 2 });
    recorder.finish(.{ .ending = "exit", .exit_code = 2, .reason = "error" });
    try std.testing.expectEqual(@as(i64, 1), suite);
    try std.testing.expectEqual(@as(i64, 3), stop);
    try std.testing.expectEqual(@as(u64, 0), recorder.lost);
    try std.testing.expect(!recorder.active());

    const rows = try made.database.prepare("SELECT seq,scope,phase,name,span,payload,target_id,ts_ns,thread FROM trace ORDER BY seq");
    defer rows.finalize();
    try expectRow(rows, 1, "host", "begin", "suite", null);
    try std.testing.expectEqualStrings("{\"members\":1}", rows.column(5).text);
    try std.testing.expect(rows.column(6) == .null_value);
    try expectRow(rows, 2, "host", "begin", "member", 1);
    try std.testing.expectEqual(@as(i64, 1), rows.column(6).integer);
    try expectRow(rows, 3, "host", "point", "worker.stop", 2);
    // An absent value is left out, so a query's coalesce sees SQL NULL.
    try std.testing.expectEqualStrings("{\"reason\":\"deadline\"}", rows.column(5).text);
    try expectRow(rows, 4, "host", "end", "member", 2);
    try expectRow(rows, 5, "host", "end", "suite", 1);
    try expectRow(rows, 6, "host", "point", "run.end", null);
    try std.testing.expectEqualStrings("{\"ending\":\"exit\",\"exit_code\":2,\"reason\":\"error\"}", rows.column(5).text);
    try std.testing.expect(rows.column(7).integer >= 0 and rows.column(8).integer != 0);
    try std.testing.expectEqual(.done, try rows.step());

    // The same rows give a member's duration.
    const spans = try made.database.prepare("SELECT name,end_seq,duration_ns >= 0,result ->> 'status' FROM v_trace_spans WHERE target_id=1");
    defer spans.finalize();
    try std.testing.expectEqual(.row, try spans.step());
    try std.testing.expectEqualStrings("member", spans.column(0).text);
    try std.testing.expectEqual(@as(i64, 4), spans.column(1).integer);
    try std.testing.expectEqual(@as(i64, 1), spans.column(2).integer);
    try std.testing.expectEqualStrings("error", spans.column(3).text);

    const meta = try made.database.prepare("SELECT group_concat(key || '=' || value, ';' ORDER BY key) FROM trace_meta WHERE key NOT IN ('host_build')");
    defer meta.finalize();
    try std.testing.expectEqual(.row, try meta.step());
    try std.testing.expectEqualStrings("app=suite.exe;app_build=abc;app_event_limit=1024;app_full_buffer=drop;app_inputs=examples,findings;app_order=relayed;app_value_limit=4096;app_values_limit=262144;detail=frames;driver=spec;frame_bodies=facts;full_buffer=wait;host_os=" ++ @tagName(builtin.os.tag) ++ ";payload_encoding=json;payloads=full;trace_version=" ++ trace_version, meta.column(0).text);

    // The run ended and lost nothing.
    const integrity = try made.database.prepare("SELECT records,lost,ended FROM trace_integrity");
    defer integrity.finalize();
    try std.testing.expectEqual(.row, try integrity.step());
    try std.testing.expectEqual(@as(i64, 6), integrity.column(0).integer);
    try std.testing.expectEqual(@as(i64, 0), integrity.column(1).integer);
    try std.testing.expectEqual(@as(i64, 1), integrity.column(2).integer);
}

test "a record that cannot be written leaves its number unused" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const made = try testDatabase(dir, "lost.sqlite");
    defer std.testing.allocator.free(made.path);
    defer made.database.close();

    var recorder: Recorder = .{};
    recorder.start(made.database, .frames, .{ .app = "suite.exe" });
    try made.database.exec("INSERT INTO trace(seq,ts_ns,thread,scope,phase,name) VALUES (2,0,1,'host','point','squatter')");
    try std.testing.expectEqual(@as(i64, 1), recorder.point(.host, "first", null, null));
    try std.testing.expectEqual(@as(i64, 2), recorder.point(.host, "lost", null, null));
    try std.testing.expectEqual(@as(i64, 3), recorder.point(.host, "third", null, null));
    try std.testing.expectEqual(@as(u64, 1), recorder.lost);

    // Before `run.end` the recording is one that was cut short.
    try made.database.exec("DELETE FROM trace WHERE name = 'squatter'");
    const cut = try made.database.prepare("SELECT records,lost,ended FROM trace_integrity");
    defer cut.finalize();
    try std.testing.expectEqual(.row, try cut.step());
    try std.testing.expectEqual(@as(i64, 2), cut.column(0).integer);
    try std.testing.expectEqual(@as(i64, 1), cut.column(1).integer);
    try std.testing.expectEqual(@as(i64, 0), cut.column(2).integer);

    recorder.finish(.{ .ending = "exit" });
    const rows = try made.database.prepare("SELECT group_concat(name, ',' ORDER BY seq),(SELECT lost FROM trace_integrity),(SELECT ended FROM trace_integrity) FROM trace");
    defer rows.finalize();
    try std.testing.expectEqual(.row, try rows.step());
    try std.testing.expectEqualStrings("first,third,run.end", rows.column(0).text);
    try std.testing.expectEqual(@as(i64, 1), rows.column(1).integer);
    try std.testing.expectEqual(@as(i64, 1), rows.column(2).integer);
}

test "the detail level decides which records a run keeps" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const made = try testDatabase(dir, "detail.sqlite");
    defer std.testing.allocator.free(made.path);
    defer made.database.close();

    var recorder: Recorder = .{};
    recorder.start(made.database, .off, .{ .app = "suite.exe" });
    try std.testing.expectEqual(@as(i64, 0), recorder.begin(.host, "suite", null, null));
    recorder.finish(.{ .ending = "exit" });
    // A run recorded at `off` says so, and has no record and no end.
    const off = try made.database.prepare("SELECT (SELECT value FROM trace_meta WHERE key='detail'),records,lost,ended FROM trace_integrity");
    defer off.finalize();
    try std.testing.expectEqual(.row, try off.step());
    try std.testing.expectEqualStrings("off", off.column(0).text);
    try std.testing.expectEqual(@as(i64, 0), off.column(1).integer);
    try std.testing.expectEqual(@as(i64, 0), off.column(2).integer);
    try std.testing.expectEqual(@as(i64, 0), off.column(3).integer);
    try off.reset();

    recorder.start(made.database, .members, .{ .app = "suite.exe" });
    const worker = recorder.begin(.host, "worker", null, .{ .role = "member" });
    const frame = recorder.frameBegin(worker, .verdict, "0", true);
    recorder.frameEnd(frame, null);
    recorder.end(.host, "worker", worker, null);
    recorder.finish(.{ .ending = "exit" });

    const rows = try made.database.prepare("SELECT group_concat(name, ',' ORDER BY seq),(SELECT value FROM trace_meta WHERE key='detail') FROM trace");
    defer rows.finalize();
    try std.testing.expectEqual(.row, try rows.step());
    try std.testing.expectEqualStrings("worker,worker,run.end", rows.column(0).text);
    try std.testing.expectEqualStrings("members", rows.column(1).text);
}

test "a frame's record names the witness, claim, trace and verdict that the order of frames depends on" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parse = struct {
        fn facts(allocator: std.mem.Allocator, tag: Tag, payload: []const u8) Facts {
            const parsed: Json = if (parses(tag)) std.json.parseFromSliceLeaky(Json, allocator, payload, .{ .parse_numbers = false }) catch .null else .null;
            return frameFacts(allocator, tag, payload, parsed);
        }
    }.facts;

    const abc = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";
    try std.testing.expectEqualStrings(abc, parse(a, .fuzz_witness, "abc").sha256.?);
    try std.testing.expectEqualStrings(abc, parse(a, .profile_witness, "\x02\x00\x00\x00hiabc").sha256.?);
    try std.testing.expect(parse(a, .profile_witness, "\x09\x00\x00\x00hi").sha256 == null);
    try std.testing.expectEqual(@as(?i64, 4), parse(a, .verdict, "4").verdict);
    try std.testing.expectEqual(@as(?i64, null), parse(a, .verdict, "{}").verdict);
    try std.testing.expectEqual(@as(?i64, 2), parse(a, .solve_variables, "{\"claim_index\":2,\"name\":\"x\"}").claim);
    try std.testing.expectEqual(@as(?i64, 7), parse(a, .model_trace_steps, "{\"trace_id\":7,\"step_idx\":0}").trace);
    try std.testing.expectEqual(@as(?i64, null), parse(a, .model_rules, "{\"shortest_trace_id\":0}").trace);
    try std.testing.expectEqual(@as(?usize, 2), parse(a, .profile_report, "{\"inputs\":[{},{}]}").inputs);
    try std.testing.expectEqualStrings("aa", parse(a, .fuzz_example, "{\"name\":\"e\",\"input_sha256\":\"aa\"}").needs.?[0]);
    try std.testing.expectEqualStrings("aa", parse(a, .fuzz_frontier, "{\"metric\":\"allocs\",\"input_sha256\":\"aa\"}").names.?[0]);
    const shrink = parse(a, .fuzz_shrink, "{\"original_sha256\":\"aa\",\"minimized_sha256\":\"bb\"}").names.?;
    try std.testing.expectEqual(@as(usize, 2), shrink.len);
    const report = parse(a, .fuzz_report,
        \\{"examples":[{"name":"e","input_sha256":"aa"},{"name":"f","input_sha256":"aa"}],
        \\ "goals":{"inventory":[{"name":"g","first":{"input_path":"g.bin","input_sha256":"cc"}},{"name":"h","first":null},
        \\   {"name":"unsaved","first":{"input_path":null,"input_sha256":"ee"}}]},
        \\ "exploration":{"finding_kind":"roc_crash","original_input":"o.bin","original_input_sha256":"dd","original_input_complete":true}}
    );
    try std.testing.expectEqual(@as(usize, 1), report.needs.?.len);
    // A goal whose input the worker did not keep names no witness.
    try std.testing.expectEqual(@as(usize, 2), report.names.?.len);
    try std.testing.expectEqualStrings("cc", report.names.?[0]);
    try std.testing.expectEqualStrings("dd", report.names.?[1]);
    // Without a finding the exploration's last input is not a witness, nor is
    // an input the worker captured only part of.
    try std.testing.expect(parse(a, .fuzz_report, "{\"exploration\":{\"original_input\":\"o.bin\",\"original_input_sha256\":\"dd\",\"original_input_complete\":true}}").names == null);
    try std.testing.expect(parse(a, .fuzz_report, "{\"exploration\":{\"finding_kind\":\"roc_crash\",\"original_input\":\"o.bin\",\"original_input_sha256\":\"dd\",\"original_input_complete\":false}}").names == null);
    // A goal frame sent while the campaign runs holds a digest only for a witness it sent.
    try std.testing.expectEqualStrings("cc", parse(a, .fuzz_goal, "{\"name\":\"g\",\"first\":{\"input_sha256\":\"cc\"}}").names.?[0]);
    try std.testing.expect(parse(a, .fuzz_goal, "{\"name\":\"g\",\"first\":{\"input_sha256\":null}}").names == null);
    // A frame the recorder does not read has a tag and a length and nothing else.
    try std.testing.expectEqualDeep(Facts{}, parse(a, .fuzz_tick, "{\"tick_idx\":0}"));
    try std.testing.expectEqualDeep(Facts{}, parse(a, .fuzz_example, "not json"));
}

test "an app's events are relayed inside their frame with their regions, costs and the capture gap" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const made = try testDatabase(dir, "app.sqlite");
    defer std.testing.allocator.free(made.path);
    defer made.database.close();

    const report =
        \\{"outcome":"passed","examples":[
        \\ {"name":"empty","input_sha256":"aa","diagnostics":{
        \\   "regions":[{"id":1,"parent_id":0,"name":"$property","occurrence":1,"stats":{"allocs":3,"reallocs":0,"deallocs":1,"requested_bytes":64,"peak_live_bytes":48}},
        \\              {"id":2,"parent_id":1,"name":"copy","occurrence":1,"stats":{"allocs":1,"reallocs":0,"deallocs":0,"requested_bytes":16,"peak_live_bytes":40}}],
        \\   "events":[{"sequence":1,"kind":"begin","region_id":1,"name":"$property","ns":10,"value":null},{"sequence":2,"kind":"begin","region_id":2,"name":"copy","ns":20,"value":null},
        \\             {"sequence":3,"kind":"end","region_id":2,"name":"copy","ns":30,"value":null},{"sequence":4,"kind":"mark","region_id":1,"name":"checked","ns":40,"value":null},
        \\             {"sequence":5,"kind":"mark","region_id":1,"name":"reserved","ns":50,"value":{"id":7, "amount":18446744073709551615, "note":"a\"b"}}],
        \\   "gap":{"first_sequence":6,"last_sequence":8,"dropped":3}}},
        \\ {"name":"quiet","input_sha256":"bb","diagnostics":{"regions":[],"events":[],"gap":null}}],
        \\ "exploration":{"finding_kind":null,"original_trace_input_matches":true},
        \\ "suite_finding_evidence":{"trace":{"regions":[],"events":[{"sequence":1,"kind":"mark","region_id":0,"name":"not a finding"}]}}}
    ;
    var recorder: Recorder = .{};
    recorder.start(made.database, .frames, .{ .app = "suite.exe" });
    recorder.target = 1;
    const worker = recorder.begin(.host, "worker", null, .{ .role = "member" });
    const frame = recorder.frameBegin(worker, .fuzz_report, report, true);
    recorder.frameEnd(frame, error.MissingExampleWitness);
    const quiet = recorder.frameBegin(worker, .fuzz_report, report, false);
    recorder.frameEnd(quiet, null);
    recorder.finish(.{ .ending = "exit" });
    try std.testing.expectEqual(@as(u64, 0), recorder.lost);

    const rows = try made.database.prepare("SELECT seq,scope,phase,name,span,payload,worker_seq,worker_ns,typeof(payload) FROM trace ORDER BY seq");
    defer rows.finalize();
    try expectRow(rows, 1, "host", "begin", "worker", null);
    try std.testing.expect(rows.column(6) == .null_value and rows.column(7) == .null_value);
    try expectRow(rows, 2, "host", "begin", "frame", 1);
    try std.testing.expectEqualStrings("{\"tag\":\"fuzz_report\",\"len\":" ++ std.fmt.comptimePrint("{d}", .{report.len}) ++ ",\"needs\":[\"aa\",\"bb\"]}", rows.column(5).text);
    // A region's records say which input they belong to, and carry the
    // worker's own number and time in columns.
    try expectRow(rows, 3, "app", "begin", "$property", 2);
    try std.testing.expectEqualStrings("{\"source\":\"example\",\"example\":\"empty\",\"occurrence\":1}", rows.column(5).text);
    try std.testing.expectEqual(@as(i64, 1), rows.column(6).integer);
    try std.testing.expectEqual(@as(i64, 10), rows.column(7).integer);
    try expectRow(rows, 4, "app", "begin", "copy", 3);
    try expectRow(rows, 5, "app", "end", "copy", 4);
    try std.testing.expectEqualStrings("{\"source\":\"example\",\"example\":\"empty\",\"allocs\":1,\"reallocs\":0,\"deallocs\":0,\"requested_bytes\":16,\"peak_live_bytes\":40}", rows.column(5).text);
    try std.testing.expectEqual(@as(i64, 3), rows.column(6).integer);
    // A mark has no payload.
    try expectRow(rows, 6, "app", "point", "checked", 3);
    try std.testing.expect(rows.column(5) == .null_value);
    try std.testing.expectEqual(@as(i64, 4), rows.column(6).integer);
    // An event's payload is the app's value and nothing else, with its
    // numbers digit for digit.
    try expectRow(rows, 7, "app", "point", "reserved", 3);
    try std.testing.expectEqualStrings("text", rows.column(8).text);
    try std.testing.expectEqualStrings("{\"id\":7,\"amount\":18446744073709551615,\"note\":\"a\\\"b\"}", rows.column(5).text);
    try std.testing.expectEqual(@as(i64, 5), rows.column(6).integer);
    try std.testing.expectEqual(@as(i64, 50), rows.column(7).integer);
    // The three events the worker dropped take no number.
    try expectRow(rows, 8, "host", "point", "app.gap", 2);
    try std.testing.expectEqualStrings("{\"source\":\"example\",\"example\":\"empty\",\"dropped\":3,\"first_worker_seq\":6,\"last_worker_seq\":8}", rows.column(5).text);
    try expectRow(rows, 9, "host", "end", "frame", 2);
    try std.testing.expectEqualStrings("{\"accepted\":false,\"error\":\"MissingExampleWitness\"}", rows.column(5).text);
    try expectRow(rows, 10, "host", "begin", "frame", 1);
    try expectRow(rows, 11, "host", "end", "frame", 10);
    try std.testing.expectEqualStrings("{\"accepted\":true}", rows.column(5).text);
    try expectRow(rows, 12, "host", "point", "run.end", null);
    try std.testing.expectEqual(.done, try rows.step());
}
