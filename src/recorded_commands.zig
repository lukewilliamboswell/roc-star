//! The commands that a suite recording offers for what it holds: replay,
//! show, minimize and retain an input, and run a target again. The dashboard
//! and the agent report take them from here, so they never build one.

const std = @import("std");
const builtin = @import("builtin");
pub const commands = @import("commands.zig");
pub const db = @import("report_db.zig");
const environment = @import("suite_environment.zig");
const quality = @import("quality_runner.zig");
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
    const target: Target = .{ .context = context, .name = try arena.dupe(u8, found.column(0).text), .recorded_runs = try isTrace(database, target_id) };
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
        // An input that a run kept though it proves nothing on its own.
        if (try hasColumn(database, "worker_notes", "details_json")) {
            const leads = try database.prepare("SELECT witness_id,substr(sha256,1,12) FROM worker_notes JOIN witnesses ON sha256=json_extract(details_json,'$.input_sha256') WHERE target_id=?1 AND code IN ('campaign_stopped','other_failure') ORDER BY note_id");
            defer leads.finalize();
            try leads.bindInt(1, target_id);
            while (try leads.step() == .row) {
                const input: Input = .{ .kind = .target, .id = target_id, .witness = leads.column(0).integer, .digest = try arena.dupe(u8, leads.column(1).text) };
                try input.add(arena, target, .replay, "Replay the input kept as a lead", &out);
                try input.add(arena, target, .show, "Show the input kept as a lead", &out);
            }
        }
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

fn findingRows(arena: Allocator, database: db.Database, target_id: i64, target: Target, out: *std.ArrayList(Row)) !void {
    const query = try database.prepare(
        \\SELECT finding_id,coalesce(minimized_witness_id,f.witness_id),finding_kind,byte_len,substr(sha256,1,12),message,
        \\ (SELECT coalesce(summary_line,'') FROM targets t WHERE t.target_id=f.target_id)
        \\FROM fuzz_findings f JOIN witnesses w ON w.witness_id=coalesce(f.minimized_witness_id,f.witness_id)
        \\WHERE target_id=?1 AND input_captured<>0 ORDER BY finding_id
    );
    defer query.finalize();
    try query.bindInt(1, target_id);
    while (try query.step() == .row) {
        const input: Input = .{ .kind = .finding, .id = query.column(0).integer, .witness = query.column(1).integer, .digest = try arena.dupe(u8, query.column(4).text) };
        const alone = beyondReplay(query.column(2).text, query.column(5).text) == null;
        // `minimize` and `retain` refuse a larger input.
        const small = query.column(3).integer <= quality.max_input_len;
        if (alone) try input.add(arena, target, .replay, "Replay this failure", out);
        try input.add(arena, target, .show, "Show the failing input", out);
        if (alone and small and !target.recorded_runs and query.column(3).integer > 0 and quality.canMinimize(query.column(2).text) and !isContract(query.column(5).text, query.column(6).text)) {
            try input.add(arena, target, .minimize, "Find a smaller failing input", out);
        }
        if (small) try input.add(arena, target, .retain, "Keep this input as an example", out);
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

/// The arguments that run one target again, under the limits that its result
/// was judged by: without them a failure would pass that nobody has fixed.
pub fn rerunArguments(arena: Allocator, database: db.Database, target_id: i64, name: []const u8, kind: []const u8) ![]const []const u8 {
    const filters = [_]struct { []const u8, []const u8 }{ .{ "model", "model" }, .{ "fuzz", "fuzz" }, .{ "bench", "bench" }, .{ "solve", "solve" }, .{ "profile", "profile" } };
    const filter = for (filters) |f| {
        if (std.mem.startsWith(u8, kind, f[0])) break f[1];
    } else return error.UnknownTargetKind;
    var arguments: std.ArrayList([]const u8) = .empty;
    try arguments.appendSlice(arena, &.{ "suite", commands.targetOption(arena, name), try std.fmt.allocPrint(arena, "--only={s}", .{filter}) });
    if (try hasColumn(database, "solve_claims", "certify_requested") and try exists(database, "SELECT 1 FROM solve_claims WHERE target_id=?1 AND certify_requested<>0", target_id)) try arguments.append(arena, "--certify");
    if (std.mem.eql(u8, filter, "fuzz")) {
        const query = try database.prepare("SELECT config_json FROM targets WHERE target_id=?1");
        defer query.finalize();
        try query.bindInt(1, target_id);
        if (try query.step() == .row and query.column(0) == .text) try arguments.appendSlice(arena, try recordedLimits(arena, query.column(0).text));
    }
    return arguments.items;
}

/// Why `resolve` failed, as a sentence for the person who ran the command.
pub var problem: []const u8 = "";

fn refuse(arena: Allocator, comptime format: []const u8, arguments: anytype) error{Refused} {
    problem = std.fmt.allocPrint(arena, format, arguments) catch "out of memory";
    return error.Refused;
}

/// A command on a recorded input, turned into the same command on a file.
pub const Resolved = struct {
    /// The arguments to run instead, after the program.
    arguments: []const []const u8,
    /// `replay` of a finding: the input as it was found, when `arguments`
    /// name the smaller one made from it.
    original: ?[]const u8 = null,
    /// Null when the command is about a witness and not a failure.
    finding: ?Finding = null,
    /// The lowering policy recorded, or null when the recording is too old.
    policy: ?[]const u8 = null,
    /// Null when the recording does not say which program made it.
    same_program: ?bool = null,
};

pub const Finding = struct {
    id: i64,
    /// Why one replayed input cannot show this failure, or null when it can.
    beyond_replay: ?[]const u8,
};

/// Why replaying one input cannot decide a failure of this kind.
pub fn beyondReplay(kind: []const u8, message: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, kind, "performance_budget") and (std.mem.indexOf(u8, message, "growth of ") != null or std.mem.indexOf(u8, message, " grows faster than ") != null)) return "a growth limit is broken by many inputs together, so one input cannot show that it is fixed";
    return null;
}

/// Whether a crash contract failed. Only `check` and `replay` run the probe
/// that decides one, so the minimizer cannot see the failure. `summary` is the
/// target's, which tells it where the finding only names its example.
fn isContract(message: []const u8, summary: []const u8) bool {
    if (std.ascii.startsWithIgnoreCase(message, "crash contract ")) return true;
    return std.mem.startsWith(u8, message, "Example ") and std.mem.indexOf(u8, summary, "rash contract ") != null;
}

const input_folder = ".roc-star/inputs";

/// Read `COMMAND DATABASE --finding=N` or `--witness=N --target=NAME` out of
/// `arguments` (after the program), save the input to a file, and give the
/// arguments that run the command on that file. Null when the command does not
/// name a recording. On `error.Refused`, `problem` says why.
pub fn resolve(arena: Allocator, io: std.Io, arguments: []const []const u8, program: []const u8) !?Resolved {
    var command: ?[]const u8 = null;
    var path: ?[]const u8 = null;
    var finding_text: ?[]const u8 = null;
    var witness_text: ?[]const u8 = null;
    var target_name: ?[]const u8 = null;
    var positional: usize = 0;
    var rest: std.ArrayList([]const u8) = .empty;
    var at: usize = 0;
    while (at < arguments.len) : (at += 1) {
        const arg = arguments[at];
        if (after(arg, "--finding=")) |value| {
            if (finding_text != null) return refuse(arena, "give one --finding=N", .{});
            finding_text = value;
        } else if (after(arg, "--witness=")) |value| {
            if (witness_text != null) return refuse(arena, "give one --witness=N", .{});
            witness_text = value;
        } else if (after(arg, "--target=")) |value| {
            target_name = value;
        } else if (std.mem.eql(u8, arg, "--target") and at + 1 < arguments.len) {
            at += 1;
            target_name = arguments[at];
        } else if (std.mem.startsWith(u8, arg, "-")) {
            try rest.append(arena, arg);
        } else if (command == null) {
            command = arg;
        } else if (path == null) {
            path = arg;
        } else {
            positional += 1;
            try rest.append(arena, arg);
        }
    }
    const action = std.meta.stringToEnum(Action, command orelse return null) orelse return null;
    if (action == .rerun) return null;
    const selected = finding_text != null or witness_text != null;
    const from = path orelse return if (selected) refuse(arena, "name the recording: {s} RESULTS.sqlite --finding=N", .{@tagName(action)}) else null;
    if (!isSqlite(arena, io, from)) {
        if (!selected) return null;
        return refuse(arena, "{s} is not a recording made by the suite command", .{from});
    }
    const from_z = try arena.dupeSentinel(u8, from, 0);
    const database = db.Database.openReadOnly(from_z) catch return if (selected) refuse(arena, "cannot open the recording {s}", .{from}) else null;
    defer database.close();
    if (!(hasColumn(database, "fuzz_findings", "finding_id") catch false)) return if (selected) refuse(arena, "{s} is not a recording made by the suite command", .{from}) else null;
    if (!selected) return refuse(arena, "{s} is a suite recording: say which input with --finding=N{s}", .{ from, try findingList(arena, database) });
    if (finding_text != null and witness_text != null) return refuse(arena, "give --finding=N or --witness=N, not both", .{});

    var result: Resolved = .{ .arguments = &.{} };
    var witness: i64 = undefined;
    var original: ?i64 = null;
    var out_of_memory = false;
    var recorded_target: ?[]const u8 = null;
    if (finding_text) |text| {
        const id = std.fmt.parseInt(i64, text, 10) catch return refuse(arena, "--finding={s} is not a number", .{text});
        const query = try database.prepare(
            \\SELECT t.name,f.finding_kind,f.message,f.witness_id,f.minimized_witness_id,f.input_captured,coalesce(t.summary_line,'')
            \\FROM fuzz_findings f JOIN targets t USING(target_id) WHERE finding_id=?1
        );
        defer query.finalize();
        try query.bindInt(1, id);
        if (try query.step() != .row) return refuse(arena, "{s} has no finding {d}{s}", .{ from, id, try findingList(arena, database) });
        recorded_target = try arena.dupe(u8, query.column(0).text);
        if (query.column(5).integer == 0) return refuse(arena, "finding {d} has no complete input: the recording holds only part of it", .{id});
        const found = integer(query.column(3));
        const smaller = integer(query.column(4));
        witness = smaller orelse found orelse return refuse(arena, "finding {d} has no saved input", .{id});
        if (smaller != null and found != null and smaller.? != found.?) original = found;
        if (action == .minimize and isContract(query.column(2).text, query.column(6).text)) return refuse(arena, "finding {d} is a failed crash contract, which only check and replay test, so it cannot be minimized; replay it instead", .{id});
        out_of_memory = std.mem.eql(u8, query.column(1).text, "oom");
        result.finding = .{ .id = id, .beyond_replay = beyondReplay(query.column(1).text, query.column(2).text) };
        if (target_name) |asked| if (!std.mem.eql(u8, asked, recorded_target.?)) return refuse(arena, "finding {d} is of the target {s}, not {s}", .{ id, recorded_target.?, asked });
    } else {
        const text = witness_text.?;
        witness = std.fmt.parseInt(i64, text, 10) catch return refuse(arena, "--witness={s} is not a number", .{text});
        recorded_target = target_name orelse return refuse(arena, "name the target that reads this input: --witness={d} --target=NAME", .{witness});
    }
    const name = recorded_target.?;

    const settings = try database.prepare("SELECT config_json FROM targets WHERE name=?1 AND kind IN ('fuzz','profile') ORDER BY kind");
    defer settings.finalize();
    try settings.bindText(1, name);
    if (try settings.step() != .row) return refuse(arena, "{s} has no target named {s} that reads an input", .{ from, name });
    var recorded: []const []const u8 = &.{};
    if (settings.column(0) == .text) recorded = try recordedOptions(arena, settings.column(0).text, action, out_of_memory);

    const input = try extract(arena, io, database, from, witness);
    if (action == .replay) if (original) |id| {
        result.original = (try extract(arena, io, database, from, id)).path;
    };

    var out: std.ArrayList([]const u8) = .empty;
    try out.appendSlice(arena, &.{ @tagName(action), input.path });
    if (action == .minimize and positional == 0) try out.append(arena, try freeOutput(arena, io, if (result.finding) |finding| try std.fmt.allocPrint(arena, "finding-{d}-{s}", .{ finding.id, input.digest[0..12] }) else try std.fmt.allocPrint(arena, "witness-{s}", .{input.digest[0..12]})));
    try out.appendSlice(arena, rest.items);
    if (action == .retain) {
        const placed = for (rest.items) |arg| {
            if (std.mem.startsWith(u8, arg, "--output")) break true;
        } else false;
        if (!placed) try out.append(arena, "--output=.roc-star/retained");
    }
    // An option given now replaces the one recorded.
    for (recorded) |option| {
        const key = option[0 .. (std.mem.indexOfScalar(u8, option, '=') orelse option.len - 1) + 1];
        const replaced = for (rest.items) |arg| {
            if (std.mem.startsWith(u8, arg, key)) break true;
        } else false;
        if (!replaced) try out.append(arena, option);
    }
    try out.append(arena, commands.targetOption(arena, name));
    result.arguments = out.items;

    if (try hasColumn(database, "run_meta", "lowering_policy")) result.policy = try textOf(arena, database, "SELECT lowering_policy FROM run_meta WHERE id=1", null);
    if (try textOf(arena, database, "SELECT binary_sha256 FROM run_meta WHERE id=1", null)) |made_by| {
        if (environment.binaryDigest(arena, program)) |digest| result.same_program = std.mem.eql(u8, made_by, digest);
    }
    return result;
}

fn after(arg: []const u8, prefix: []const u8) ?[]const u8 {
    return if (std.mem.startsWith(u8, arg, prefix)) arg[prefix.len..] else null;
}

fn integer(value: db.Value) ?i64 {
    return if (value == .integer) value.integer else null;
}

fn isSqlite(arena: Allocator, io: std.Io, path: []const u8) bool {
    const magic = "SQLite format 3\x00";
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return false;
    defer file.close(io);
    const head = arena.alloc(u8, magic.len) catch return false;
    const count = file.readPositionalAll(io, head, 0) catch return false;
    return std.mem.eql(u8, head[0..count], magic);
}

/// `: 1 (roc_crash in parser), 2 (...)`, so the reader need not open the report.
fn findingList(arena: Allocator, database: db.Database) ![]const u8 {
    const query = try database.prepare("SELECT finding_id,finding_kind,name FROM fuzz_findings JOIN targets USING(target_id) ORDER BY finding_id LIMIT 9");
    defer query.finalize();
    var out: std.ArrayList(u8) = .empty;
    var count: usize = 0;
    while (try query.step() == .row) : (count += 1) {
        if (count == 8) {
            try out.appendSlice(arena, ", and more");
            break;
        }
        try out.print(arena, "{s}{d} ({s} in {s})", .{ if (count == 0) "; it holds " else ", ", query.column(0).integer, query.column(1).text, query.column(2).text });
    }
    return if (count == 0) "; it holds no findings" else out.items;
}

/// The recorded options that decide whether an input fails.
fn recordedOptions(arena: Allocator, config: []const u8, action: Action, out_of_memory: bool) ![]const []const u8 {
    if (action != .replay and action != .minimize) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, config, .{ .allocate = .alloc_always }) catch return &.{};
    if (parsed != .object) return &.{};
    // Only a run with the campaign's limit can fail again on memory. Without
    // an option of its own a campaign had libFuzzer's limit.
    if (action == .replay) {
        var limit: ?[]const u8 = if (out_of_memory) "2048" else null;
        if (parsed.object.get("exploration_options")) |options| if (options == .array) for (options.array.items) |option| {
            if (option == .string) limit = after(option.string, "-rss_limit_mb=") orelse limit;
        };
        if (limit) |mb| try out.append(arena, try std.fmt.allocPrint(arena, "--memory-limit={s}", .{mb}));
    }
    if (parsed.object.get("performance_options")) |options| if (options == .array) for (options.array.items) |option| {
        if (option != .string) continue;
        const budget = std.mem.startsWith(u8, option.string, "--max-") and !std.mem.startsWith(u8, option.string, "--max-growth=");
        if (budget or std.mem.startsWith(u8, option.string, "--per-byte-floor=")) try out.append(arena, option.string);
    };
    if (parsed.object.get("invocation_deadline_ms")) |deadline| if (deadline == .integer and deadline.integer >= 1000 and deadline.integer != 10_000) {
        try out.append(arena, try std.fmt.allocPrint(arena, "--timeout={d}", .{@divFloor(deadline.integer, 1000)}));
    };
    if (action == .replay) if (parsed.object.get("leak_detection")) |leaks| if (leaks == .bool and !leaks.bool) try out.append(arena, "--no-detect-leaks");
    return out.items;
}

/// What a recorded run was judged by, as options of `suite`.
fn recordedLimits(arena: Allocator, config: []const u8) ![]const []const u8 {
    const Config = struct { allow_unreached_goals: bool = false, exploration_options: []const []const u8 = &.{}, performance_options: []const []const u8 = &.{} };
    const parsed = std.json.parseFromSliceLeaky(Config, arena, config, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    for (parsed.performance_options) |option| {
        if (std.mem.startsWith(u8, option, "--max-") or std.mem.startsWith(u8, option, "--per-byte-floor=")) try out.append(arena, option);
    }
    for (parsed.exploration_options) |option| {
        if (after(option, "-rss_limit_mb=")) |mb| try out.append(arena, try std.fmt.allocPrint(arena, "--memory-limit={s}", .{mb}));
    }
    if (parsed.allow_unreached_goals) try out.append(arena, "--allow-unreached-goals");
    return out.items;
}

const Saved = struct { path: []const u8, digest: []const u8 };

/// Save a recorded input under its own SHA-256, so it is never another input.
fn extract(arena: Allocator, io: std.Io, database: db.Database, from: []const u8, witness: i64) !Saved {
    const query = try database.prepare("SELECT raw_bytes,sha256 FROM witnesses WHERE witness_id=?1");
    defer query.finalize();
    try query.bindInt(1, witness);
    if (try query.step() != .row) return refuse(arena, "{s} has no witness {d}", .{ from, witness });
    const bytes = query.column(0).blob;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const name = try arena.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
    if (!std.mem.eql(u8, name, query.column(1).text)) return refuse(arena, "witness {d} in {s} is damaged: its bytes do not match their checksum", .{ witness, from });
    const cwd = std.Io.Dir.cwd();
    const path = try std.fmt.allocPrint(arena, input_folder ++ "/{s}.bin", .{name});
    cwd.createDirPath(io, input_folder) catch return refuse(arena, "cannot create {s} in this directory to save the input in", .{input_folder});
    cwd.writeFile(io, .{ .sub_path = path, .data = bytes }) catch return refuse(arena, "cannot write the input to {s}", .{path});
    return .{ .path = path, .digest = name };
}

/// A file in `.roc-star/minimized` that is not there yet.
fn freeOutput(arena: Allocator, io: std.Io, name: []const u8) ![]const u8 {
    for (1..1000) |n| {
        const path = if (n == 1) try std.fmt.allocPrint(arena, ".roc-star/minimized/{s}.bin", .{name}) else try std.fmt.allocPrint(arena, ".roc-star/minimized/{s}-{d}.bin", .{ name, n });
        _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch |err| if (err == error.FileNotFound) return path else return err;
    }
    return refuse(arena, "too many results for this input in .roc-star/minimized; name an output file", .{});
}

/// Whether the target's input is a recording of a run (`Model.trace_target`).
pub fn isTrace(database: db.Database, target_id: i64) !bool {
    return exists(database, "SELECT 1 FROM notes WHERE target_id=?1 AND code='trace_target'", target_id);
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
            \\UPDATE targets SET summary_line='example low: crash contract "past the end" did not crash' WHERE target_id=2;
            \\INSERT INTO witnesses(witness_id,sha256,byte_len,raw_bytes) VALUES
            \\  (1,'aaaaaaaaaaaaaaaaaaaa',3,x'010203'),(2,'bbbbbbbbbbbbbbbbbbbb',1,x'01'),(3,'cccccccccccccccccccc',0,x'');
            \\INSERT INTO fuzz_findings(finding_id,target_id,finding_kind,message,witness_id,minimized_witness_id,original_bytes) VALUES
            \\  (1,1,'roc_crash','too long',1,2,3),(2,1,'timeout','slow',1,NULL,3),(3,1,'roc_crash','empty',3,NULL,0),(4,1,'oom','lost',NULL,NULL,0),(5,2,'roc_crash','Example low failed',1,NULL,3);
            \\INSERT INTO fuzz_goals(goal_id,target_id,name,witness_id) VALUES (1,1,'reached',1),(2,1,'never',NULL);
            \\INSERT INTO fuzz_worst_frontier(target_id,metric,size_class_bytes,worst_value,witness_id) VALUES
            \\  (2,'allocs-per-byte',4,2.5,1),(2,'allocs',4,0,1);
            \\INSERT INTO solve_claims(claim_id,target_id,name,query_kind,verdict,conflict_budget,certify_requested) VALUES (1,3,'c','prove','Refuted',100,1);
        );
        return database;
    }

    fn expectArguments(expected: []const []const u8, actual: []const []const u8) !void {
        try std.testing.expectEqual(expected.len, actual.len);
        for (expected, actual) |one, other| try std.testing.expectEqualStrings(one, other);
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

    // An input that was slow once is no finding, and can still be replayed.
    try database.exec("INSERT INTO worker_notes(target_id,severity,code,message,details_json) VALUES (2,'warning','campaign_stopped','','{\"input_sha256\":\"bbbbbbbbbbbbbbbbbbbb\"}')");
    const costs = try rows(arena, database, 2, context);
    try std.testing.expectEqualStrings("app replay r.sqlite --witness=2 --target=costs", testing.find(costs, .replay, .target, 2, null).?.text);
    try std.testing.expectEqualStrings("app minimize r.sqlite --witness=1 --target=costs --keep-cost=allocs-per-byte:90", testing.find(costs, .minimize, .frontier, 1, "allocs-per-byte").?.text);
    try std.testing.expect(testing.find(costs, .minimize, .frontier, 1, "allocs") == null);

    // Neither command takes an input over the limit of its size.
    try database.exec("UPDATE witnesses SET byte_len=2097153 WHERE witness_id=2");
    const oversized = try rows(arena, database, 1, context);
    try std.testing.expect(testing.find(oversized, .replay, .finding, 1, null) != null);
    try std.testing.expect(testing.find(oversized, .minimize, .finding, 1, null) == null);
    try std.testing.expect(testing.find(oversized, .retain, .finding, 1, null) == null);

    // Nor can it run the probe that decides a crash contract.
    try std.testing.expect(testing.find(costs, .replay, .finding, 5, null) != null);
    try std.testing.expect(testing.find(costs, .minimize, .finding, 5, null) == null);
    try std.testing.expect(isContract("Crash contract `x` expected a crash and nothing crashed", ""));
    try std.testing.expect(!isContract("too long", "crash contract \"x\" did not crash"));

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

test "a command on a recording becomes the same command on the saved input" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const path = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/report.sqlite", .{dir.sub_path});
    const digests = [_][]const u8{
        "039058c6f2c0cb492c533b0a4d14ef77cc0f78abccced5287d84a1a2011cfb81", // 01 02 03
        "4bf5122f344554c53bde2ebb8cd2b7e3d1600ad631c385a5d7cce23c7785459a", // 01
    };
    const program = "no such program";
    {
        const database = try testing.create(arena, std.fs.path.dirname(path).?);
        defer database.close();
        try database.exec(
            \\UPDATE witnesses SET sha256='039058c6f2c0cb492c533b0a4d14ef77cc0f78abccced5287d84a1a2011cfb81' WHERE witness_id=1;
            \\UPDATE witnesses SET sha256='4bf5122f344554c53bde2ebb8cd2b7e3d1600ad631c385a5d7cce23c7785459a' WHERE witness_id=2;
            \\UPDATE targets SET config_json='{"performance_options":["--max-allocs=5","--max-growth=allocs:1"],"allow_unreached_goals":true,"invocation_deadline_ms":30000}' WHERE target_id=1;
            \\UPDATE targets SET config_json='{"exploration_options":["-runs=1"]}' WHERE target_id=2;
            \\INSERT INTO fuzz_findings(finding_id,target_id,finding_kind,message,witness_id,original_bytes) VALUES (6,2,'oom','',1,3);
            \\INSERT INTO targets(target_id,seq_order,name,kind,status) VALUES (5,5,'timed','profile','verified');
        );
    }
    const target = "--target=it's \"a\" $parser";
    const small = try std.fmt.allocPrint(arena, ".roc-star/inputs/{s}.bin", .{digests[1]});
    const large = try std.fmt.allocPrint(arena, ".roc-star/inputs/{s}.bin", .{digests[0]});

    const replay = (try resolve(arena, io, &.{ "replay", path, "--finding=1" }, program)).?;
    try testing.expectArguments(&.{ "replay", small, "--max-allocs=5", "--timeout=30", target }, replay.arguments);
    try std.testing.expectEqualStrings(large, replay.original.?);
    const saved = try std.Io.Dir.cwd().readFileAlloc(io, large, arena, .limited(100));
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, saved);

    // An option given with the command replaces the recorded one.
    const looser = (try resolve(arena, io, &.{ "replay", path, "--finding=1", "--max-allocs=9" }, program)).?;
    try testing.expectArguments(&.{ "replay", small, "--max-allocs=9", "--timeout=30", target }, looser.arguments);

    const smaller = (try resolve(arena, io, &.{ "minimize", path, "--finding=1", "out.bin" }, program)).?;
    try testing.expectArguments(&.{ "minimize", small, "out.bin", "--max-allocs=5", "--timeout=30", target }, smaller.arguments);
    const unnamed = (try resolve(arena, io, &.{ "minimize", path, "--finding=1" }, program)).?;
    try std.testing.expect(std.mem.startsWith(u8, unnamed.arguments[2], ".roc-star/minimized/finding-1-4bf5122f3445"));
    const kept = (try resolve(arena, io, &.{ "retain", path, "--witness=1", target, "--name=x" }, program)).?;
    try testing.expectArguments(&.{ "retain", large, "--name=x", "--output=.roc-star/retained", target }, kept.arguments);

    {
        const database = try db.Database.openReadOnly(try arena.dupeSentinel(u8, path, 0));
        defer database.close();
        const context: Context = .{ .database_path = path, .executable = "app", .shells = &.{.sh} };
        // The whole target runs again under the limits that it broke.
        try std.testing.expect(std.mem.endsWith(u8, testing.find(try rows(arena, database, 1, context), .rerun, .target, 1, null).?.text, " --only=fuzz --max-allocs=5 --max-growth=allocs:1 --allow-unreached-goals"));
    }
    // An input of a profile is one of the property of the same name.
    const profiled = (try resolve(arena, io, &.{ "replay", path, "--witness=1", "--target=timed" }, program)).?;
    try testing.expectArguments(&.{ "replay", large, "--target=timed" }, profiled.arguments);

    // Memory is a limit of the campaign, so the replay gets it too.
    const memory = (try resolve(arena, io, &.{ "replay", path, "--finding=6" }, program)).?;
    try testing.expectArguments(&.{ "replay", large, "--memory-limit=2048", "--target=costs" }, memory.arguments);
    try std.testing.expectEqual(@as(?[]const u8, null), memory.finding.?.beyond_replay);
    const limited = try recordedOptions(arena, "{\"exploration_options\":[\"-rss_limit_mb=80\",\"-runs=1\"]}", .replay, false);
    try testing.expectArguments(&.{"--memory-limit=80"}, limited);

    // A file that is no recording goes to the command as it is.
    try std.testing.expect(try resolve(arena, io, &.{ "replay", small }, program) == null);
    for ([_][]const []const u8{
        &.{ "replay", path }, // which input?
        &.{ "replay", path, "--finding=9" },
        &.{ "minimize", path, "--finding=5" }, // a crash contract
        &.{ "replay", path, "--finding=4" }, // no saved input
        &.{ "replay", path, "--finding=3" }, // damaged: another checksum
        &.{ "replay", path, "--witness=1" }, // which target?
        &.{ "replay", path, "--witness=1", "--target=other" },
        &.{ "replay", path, "--witness=1", "--finding=1" },
        &.{ "replay", small, "--finding=1" },
    }) |arguments| try std.testing.expectError(error.Refused, resolve(arena, io, arguments, program));
}
