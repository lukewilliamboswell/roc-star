//! The commands that a suite recording offers for what it holds: replay,
//! show, minimize and retain an input, and run a target again. The dashboard
//! and the agent report take them from here, so they never build one.

const std = @import("std");
const builtin = @import("builtin");
const commands = @import("commands.zig");
const db = @import("report_db.zig");
const Allocator = std.mem.Allocator;

pub const Action = enum { replay, minimize, retain, rerun, show };
pub const Subject = enum { finding, goal, frontier, example, target };

/// One row of the `commands` section of the dashboard's API.
pub const Row = struct {
    command_id: i64 = 0,
    action: Action,
    subject_kind: Subject,
    /// The finding, goal, example or target id. A frontier point has no id of
    /// its own: this is its witness, and `metric` tells its rows apart.
    subject_id: i64,
    shell: commands.Shell = .sh,
    label: []const u8,
    text: []const u8 = "",
    witness_id: ?i64 = null,
    metric: ?[]const u8 = null,
};

pub const Context = struct {
    /// Absolute path of the recording.
    database_path: []const u8,
    /// The program to name in every command.
    executable: []const u8,
    shells: []const commands.Shell = commands.host_shells,
};

/// Whether the program that has the recording open has a target of this name.
/// Set by a program that can answer; asked only when the program that made
/// the recording is not there.
pub var serving_target: ?*const fn ([]const u8) bool = null;

/// The program that can run this recording's commands: the one that made it,
/// while it is still there, or else `serving`, the program that has the
/// recording open, when it has a target of that name. Null when neither can.
pub fn executable(arena: Allocator, io: std.Io, database: db.Database, target_id: i64, serving: ?[]const u8) !?[]const u8 {
    // The commands read an input from a recording, which a program built with
    // an earlier release cannot do. Such a release left this column out.
    const understands = try hasColumn(database, "run_meta", "lowering_policy");
    if (understands) if (try textOf(arena, database, "SELECT executable FROM run_meta WHERE id=1", null)) |path| {
        if (std.fs.path.isAbsolute(path)) {
            if (std.Io.Dir.cwd().statFile(io, path, .{})) |_| return path else |_| {}
        }
    };
    const ask = serving_target orelse return null;
    const name = try textOf(arena, database, "SELECT name FROM targets WHERE target_id=?1", target_id) orelse return null;
    return if (ask(name)) serving else null;
}

/// Every command that can succeed for one target, in every shell asked for.
pub fn rows(arena: Allocator, database: db.Database, target_id: i64, context: Context) ![]const Row {
    var out: std.ArrayList(Row) = .empty;
    const found = try database.prepare("SELECT name,kind FROM targets WHERE target_id=?1");
    defer found.finalize();
    try found.bindInt(1, target_id);
    if (try found.step() != .row) return &.{};
    const target: Target = .{ .context = context, .name = try arena.dupe(u8, found.column(0).text), .recorded_runs = try exists(database, "SELECT 1 FROM notes WHERE target_id=?1 AND code='trace_target'", target_id) };
    const kind = try arena.dupe(u8, found.column(1).text);

    if (std.mem.eql(u8, kind, "fuzz")) {
        try findingRows(arena, database, target_id, target, &out);
        const goals = try database.prepare("SELECT goal_id,witness_id," ++ digest_sql ++ "g.witness_id) FROM fuzz_goals g WHERE target_id=?1 AND witness_id IS NOT NULL ORDER BY goal_id");
        defer goals.finalize();
        try goals.bindInt(1, target_id);
        while (try goals.step() == .row) {
            const input: Input = .{ .kind = .goal, .id = goals.column(0).integer, .witness = goals.column(1).integer, .digest = try arena.dupe(u8, goals.column(2).text) };
            try input.add(arena, target, .replay, "Replay the input that reached this goal", &out);
            try input.add(arena, target, .show, "Show the input that reached this goal", &out);
            try input.add(arena, target, .retain, "Keep this input as an example", &out);
        }
        try frontierRows(arena, database, target_id, target, &out);
        const examples = try database.prepare("SELECT example_id,witness_id," ++ digest_sql ++ "e.witness_id) FROM fuzz_examples e WHERE target_id=?1 ORDER BY example_id");
        defer examples.finalize();
        try examples.bindInt(1, target_id);
        while (try examples.step() == .row) {
            const input: Input = .{ .kind = .example, .id = examples.column(0).integer, .witness = examples.column(1).integer, .digest = try arena.dupe(u8, examples.column(2).text) };
            try input.add(arena, target, .replay, "Replay this example", &out);
            try input.add(arena, target, .show, "Show this example's input", &out);
        }
    } else if (std.mem.eql(u8, kind, "profile")) {
        const inputs = try database.prepare("SELECT input_id,witness_id," ++ digest_sql ++ "i.witness_id) FROM profile_inputs i WHERE target_id=?1 AND accepted<>0 ORDER BY input_id");
        defer inputs.finalize();
        try inputs.bindInt(1, target_id);
        while (try inputs.step() == .row) {
            const input: Input = .{ .kind = .example, .id = inputs.column(0).integer, .witness = inputs.column(1).integer, .digest = try arena.dupe(u8, inputs.column(2).text) };
            try input.add(arena, target, .replay, "Replay this input", &out);
            try input.add(arena, target, .show, "Show this input", &out);
        }
    }
    try addRow(arena, target, .{ .action = .rerun, .subject_kind = .target, .subject_id = target_id, .label = "Run this target again" }, try rerunArguments(arena, database, target_id, target.name, kind), &out);
    for (out.items, 1..) |*row, id| row.command_id = @intCast(id);
    return out.items;
}

const Target = struct { context: Context, name: []const u8, recorded_runs: bool };

const Input = struct {
    kind: Subject,
    id: i64,
    witness: i64,
    /// The start of the input's SHA-256.
    digest: []const u8,
    metric: ?[]const u8 = null,

    fn add(input: Input, arena: Allocator, target: Target, action: Action, label: []const u8, out: *std.ArrayList(Row)) !void {
        var arguments: std.ArrayList([]const u8) = .empty;
        try arguments.appendSlice(arena, &.{ @tagName(action), target.context.database_path });
        if (input.kind == .finding) {
            try arguments.append(arena, try std.fmt.allocPrint(arena, "--finding={d}", .{input.id}));
        } else {
            try arguments.append(arena, try std.fmt.allocPrint(arena, "--witness={d}", .{input.witness}));
            try arguments.append(arena, commands.targetOption(arena, target.name));
        }
        // `retain` refuses a name that another input has taken, so the name
        // says which input this is and not only its number in one recording.
        if (action == .retain) try arguments.append(arena, try std.fmt.allocPrint(arena, "--name={s}-{s}", .{ @tagName(input.kind), input.digest }));
        if (action == .minimize) if (input.metric) |metric| try arguments.append(arena, try std.fmt.allocPrint(arena, "--keep-cost={s}:90", .{metric}));
        try addRow(arena, target, .{ .action = action, .subject_kind = input.kind, .subject_id = input.id, .label = label, .witness_id = input.witness, .metric = input.metric }, arguments.items, out);
    }
};

const digest_sql = "(SELECT substr(sha256,1,12) FROM witnesses WHERE witness_id=";

fn addRow(arena: Allocator, target: Target, row: Row, arguments: []const []const u8, out: *std.ArrayList(Row)) !void {
    const argv = try std.mem.concat(arena, []const u8, &.{ &.{target.context.executable}, arguments });
    for (target.context.shells) |shell| {
        var one = row;
        one.shell = shell;
        one.text = commands.text(arena, shell, argv);
        try out.append(arena, one);
    }
}

/// Whether the minimizer can keep a failure of this kind: it runs the input
/// in one process and keeps what ends that process.
pub fn canMinimize(kind: []const u8) bool {
    for ([_][]const u8{ "roc_crash", "assertion", "performance_budget", "leak", "trace_violation", "invalid_observation", "native_crash" }) |known| if (std.mem.eql(u8, kind, known)) return true;
    return false;
}

fn findingRows(arena: Allocator, database: db.Database, target_id: i64, target: Target, out: *std.ArrayList(Row)) !void {
    const query = try database.prepare(
        \\SELECT finding_id,coalesce(minimized_witness_id,f.witness_id),finding_kind,byte_len,substr(sha256,1,12)
        \\FROM fuzz_findings f JOIN witnesses w ON w.witness_id=coalesce(f.minimized_witness_id,f.witness_id)
        \\WHERE target_id=?1 AND input_captured<>0 ORDER BY finding_id
    );
    defer query.finalize();
    try query.bindInt(1, target_id);
    while (try query.step() == .row) {
        const input: Input = .{ .kind = .finding, .id = query.column(0).integer, .witness = query.column(1).integer, .digest = try arena.dupe(u8, query.column(4).text) };
        try input.add(arena, target, .replay, "Replay this failure", out);
        try input.add(arena, target, .show, "Show the failing input", out);
        if (!target.recorded_runs and query.column(3).integer > 0 and canMinimize(query.column(2).text)) {
            try input.add(arena, target, .minimize, "Find a smaller failing input", out);
        }
        try input.add(arena, target, .retain, "Keep this input as an example", out);
    }
}

fn frontierRows(arena: Allocator, database: db.Database, target_id: i64, target: Target, out: *std.ArrayList(Row)) !void {
    const query = try database.prepare(
        \\SELECT DISTINCT witness_id,metric,worst_value,byte_len,substr(sha256,1,12) FROM fuzz_worst_frontier JOIN witnesses USING(witness_id)
        \\WHERE target_id=?1 ORDER BY metric,size_class_bytes
    );
    defer query.finalize();
    try query.bindInt(1, target_id);
    while (try query.step() == .row) {
        const witness = query.column(0).integer;
        const input: Input = .{ .kind = .frontier, .id = witness, .witness = witness, .digest = try arena.dupe(u8, query.column(4).text), .metric = try arena.dupe(u8, query.column(1).text) };
        try input.add(arena, target, .replay, "Replay this costly input", out);
        try input.add(arena, target, .show, "Show this costly input", out);
        const cost: f64 = switch (query.column(2)) {
            .real => |value| value,
            .integer => |value| @floatFromInt(value),
            else => 0,
        };
        // Wall time varies too much from run to run to be kept.
        if (!target.recorded_runs and cost > 0 and query.column(3).integer > 0 and !std.mem.startsWith(u8, input.metric.?, "ns")) {
            try input.add(arena, target, .minimize, "Find a smaller input that costs as much", out);
        }
        try input.add(arena, target, .retain, "Keep this input as an example", out);
    }
}

/// The arguments that run one target again.
pub fn rerunArguments(arena: Allocator, database: db.Database, target_id: i64, name: []const u8, kind: []const u8) ![]const []const u8 {
    const filters = [_]struct { []const u8, []const u8 }{ .{ "model", "model" }, .{ "fuzz", "fuzz" }, .{ "bench", "bench" }, .{ "solve", "solve" }, .{ "profile", "profile" } };
    const filter = for (filters) |f| {
        if (std.mem.startsWith(u8, kind, f[0])) break f[1];
    } else return error.UnknownTargetKind;
    var arguments: std.ArrayList([]const u8) = .empty;
    try arguments.appendSlice(arena, &.{ "suite", commands.targetOption(arena, name), try std.fmt.allocPrint(arena, "--only={s}", .{filter}) });
    if (try hasColumn(database, "solve_claims", "certify_requested") and try exists(database, "SELECT 1 FROM solve_claims WHERE target_id=?1 AND certify_requested<>0", target_id)) try arguments.append(arena, "--certify");
    return arguments.items;
}

fn exists(database: db.Database, sql: [:0]const u8, id: i64) !bool {
    const query = try database.prepare(sql);
    defer query.finalize();
    try query.bindInt(1, id);
    return try query.step() == .row;
}

fn textOf(arena: Allocator, database: db.Database, sql: [:0]const u8, id: ?i64) !?[]const u8 {
    const query = try database.prepare(sql);
    defer query.finalize();
    if (id) |value| try query.bindInt(1, value);
    if (try query.step() != .row) return null;
    return switch (query.column(0)) {
        .text => |value| try arena.dupe(u8, value),
        else => null,
    };
}

pub fn hasColumn(database: db.Database, table: []const u8, column: []const u8) !bool {
    const query = try database.prepare("SELECT 1 FROM pragma_table_info(?1) WHERE name=?2");
    defer query.finalize();
    try query.bindText(1, table);
    try query.bindText(2, column);
    return try query.step() == .row;
}

const testing = struct {
    /// A recording of a program that is there, in a folder of its own.
    fn create(arena: Allocator, folder: []const u8) !db.Database {
        const path = try std.fmt.allocPrintSentinel(arena, "{s}/report.sqlite", .{folder}, 0);
        const database = try db.Database.create(path);
        const program = try std.process.executablePathAlloc(std.testing.io, arena);
        try database.run("UPDATE run_meta SET executable=?1,lowering_policy='lss-speed' WHERE id=1", .{program});
        try database.exec(
            \\INSERT INTO targets(target_id,seq_order,name,kind,status) VALUES
            \\  (1,1,'it''s "a" $parser','fuzz','finding'),(2,2,'costs','fuzz','finding'),(3,3,'proof','solve','finding'),(4,4,'speed','bench_workload','error');
            \\INSERT INTO witnesses(witness_id,sha256,byte_len,raw_bytes) VALUES
            \\  (1,'aaaaaaaaaaaaaaaaaaaa',3,x'010203'),(2,'bbbbbbbbbbbbbbbbbbbb',1,x'01'),(3,'cccccccccccccccccccc',0,x'');
            \\INSERT INTO fuzz_findings(finding_id,target_id,finding_kind,message,witness_id,minimized_witness_id,original_bytes) VALUES
            \\  (1,1,'roc_crash','too long',1,2,3),(2,1,'timeout','slow',1,NULL,3),(3,1,'roc_crash','empty',3,NULL,0),(4,1,'oom','lost',NULL,NULL,0);
            \\INSERT INTO fuzz_goals(goal_id,target_id,name,witness_id) VALUES (1,1,'reached',1),(2,1,'never',NULL);
            \\INSERT INTO fuzz_worst_frontier(target_id,metric,size_class_bytes,worst_value,witness_id) VALUES
            \\  (2,'allocs-per-byte',4,2.5,1),(2,'allocs',4,0,1);
            \\INSERT INTO solve_claims(claim_id,target_id,name,query_kind,verdict,conflict_budget,certify_requested) VALUES (1,3,'c','prove','Refuted',100,1);
        );
        return database;
    }

    fn find(all: []const Row, action: Action, subject: Subject, id: i64, metric: ?[]const u8) ?Row {
        for (all) |row| {
            if (row.action != action or row.subject_kind != subject or row.subject_id != id) continue;
            if (metric) |wanted| if (!std.mem.eql(u8, wanted, row.metric orelse "")) continue;
            return row;
        }
        return null;
    }
};

test "a recording offers only commands that can succeed" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const database = try testing.create(arena, try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}", .{dir.sub_path}));
    defer database.close();
    const context: Context = .{ .database_path = "r.sqlite", .executable = "app", .shells = &.{.sh} };

    const parser = try rows(arena, database, 1, context);
    for (parser, 1..) |row, id| {
        try std.testing.expectEqual(@as(i64, @intCast(id)), row.command_id);
        try std.testing.expect(std.mem.indexOf(u8, row.text, "TARGET") == null);
    }
    try std.testing.expectEqualStrings("app replay r.sqlite --finding=1", testing.find(parser, .replay, .finding, 1, null).?.text);
    try std.testing.expectEqualStrings("app minimize r.sqlite --finding=1", testing.find(parser, .minimize, .finding, 1, null).?.text);
    try std.testing.expectEqualStrings("app retain r.sqlite --finding=1 --name=finding-bbbbbbbbbbbb", testing.find(parser, .retain, .finding, 1, null).?.text);
    // The minimizer cannot keep a timeout, or make an empty input smaller.
    try std.testing.expect(testing.find(parser, .minimize, .finding, 2, null) == null);
    try std.testing.expect(testing.find(parser, .minimize, .finding, 3, null) == null);
    // There is no input to replay.
    try std.testing.expect(testing.find(parser, .replay, .finding, 4, null) == null);
    try std.testing.expect(testing.find(parser, .replay, .goal, 2, null) == null);
    // An input that passes has no failure to minimize.
    try std.testing.expect(testing.find(parser, .minimize, .goal, 1, null) == null);
    try std.testing.expectEqualStrings("app suite '--target=it'\\''s \"a\" $parser' --only=fuzz", testing.find(parser, .rerun, .target, 1, null).?.text);

    const costs = try rows(arena, database, 2, context);
    try std.testing.expectEqualStrings("app minimize r.sqlite --witness=1 --target=costs --keep-cost=allocs-per-byte:90", testing.find(costs, .minimize, .frontier, 1, "allocs-per-byte").?.text);
    try std.testing.expect(testing.find(costs, .minimize, .frontier, 1, "allocs") == null);

    try std.testing.expectEqualStrings("app suite --target=proof --only=solve --certify", (try rows(arena, database, 3, context))[0].text);
    try std.testing.expectEqualStrings("app suite --target=speed --only=bench", (try rows(arena, database, 4, context))[0].text);
    try std.testing.expectEqual(@as(usize, 0), (try rows(arena, database, 9, context)).len);

    // A trace target's input is a recording of a run, which has no smaller form.
    try database.exec("INSERT INTO notes(target_id,severity,code,message) VALUES (1,'info','trace_target','')");
    try std.testing.expect(testing.find(try rows(arena, database, 1, context), .minimize, .finding, 1, null) == null);
}

fn servesCosts(name: []const u8) bool {
    return std.mem.eql(u8, name, "costs");
}

test "commands name a program that is there and can run them" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const database = try testing.create(arena, try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}", .{dir.sub_path}));
    defer database.close();
    try std.testing.expectEqualStrings(try std.process.executablePathAlloc(io, arena), (try executable(arena, io, database, 2, "/serving")).?);

    // Moved away: the program serving the report stands in for its own targets.
    try database.exec("UPDATE run_meta SET executable='/nowhere/app' WHERE id=1");
    try std.testing.expect(try executable(arena, io, database, 2, "/serving") == null);
    serving_target = &servesCosts;
    defer serving_target = null;
    try std.testing.expectEqualStrings("/serving", (try executable(arena, io, database, 2, "/serving")).?);
    try std.testing.expect(try executable(arena, io, database, 1, "/serving") == null);
}
