//! Records tests/targets/fixtures/offeredCommands.roc and runs one command of
//! each shape that its recording offers, unchanged, in the shells of this host,
//! each from a new empty directory. The others are checked for the input and
//! target that they name. Arguments: the program with its bugs, the same
//! program with them fixed, `roc`, the fixture's source, and the program with
//! its bugs without `--fuzz`, for its benchmark: a --fuzz build does not judge
//! a limit on time. scripts/test_commands.roc builds the programs.
const std = @import("std");
const builtin = @import("builtin");
const recorded = @import("recorded_commands");
const db = recorded.db;
const commands = recorded.commands;
const suite_advice = @import("suite_advice");

const windows = builtin.os.tag == .windows;
const Allocator = std.mem.Allocator;

var arena: Allocator = undefined;
var io: std.Io = undefined;
var root: []const u8 = undefined;
var environ: *const std.process.Environ.Map = undefined;
var failures: usize = 0;

const Shell = struct { kind: commands.Shell, argv: []const []const u8 };
const shells: []const Shell = if (windows) &.{
    .{ .kind = .sh, .argv = &.{ "C:\\Program Files\\Git\\bin\\bash.exe", "-c" } },
    .{ .kind = .powershell, .argv = &.{ "powershell.exe", "-NoProfile", "-Command" } },
} else &.{.{ .kind = .sh, .argv = &.{ "sh", "-c" } }};

const Ended = struct { code: u8, stdout: []const u8, stderr: []const u8, where: []const u8 };

fn run(argv: []const []const u8) !Ended {
    const State = struct {
        var count: usize = 0;
    };
    State.count += 1;
    const where = try std.fmt.allocPrint(arena, "{s}/empty-{d}", .{ root, State.count });
    try std.Io.Dir.cwd().createDirPath(io, where);
    const result = try std.process.run(arena, io, .{ .argv = argv, .cwd = .{ .path = where }, .environ_map = environ, .timeout = .{ .duration = .{ .raw = .fromSeconds(180), .clock = .awake } } });
    return .{ .code = if (result.term == .exited) result.term.exited else 255, .stdout = result.stdout, .stderr = result.stderr, .where = where };
}

fn check(ok: bool, what: []const u8, text: []const u8, ended: Ended) void {
    if (ok) return;
    failures += 1;
    std.debug.print("FAILED: {s}\n  {s}\n  exit {d}\n  stdout: {s}\n  stderr: {s}\n", .{ what, text, ended.code, ended.stdout, ended.stderr });
}

fn contains(text: []const u8, part: []const u8) bool {
    return std.mem.indexOf(u8, text, part) != null;
}

/// What makes a command different to a shell and to the program: the shell, the
/// action, what it acts on, and what its text needs quoting for. Commands of
/// one shape differ only in ids and letters. How a finding fails, and what
/// kind of target runs again, is part of the shape too, so those keep `target`.
/// `minimize` takes the minute it is given, and its text differs from that of
/// `replay` only in the word, so one of them runs, in one shell.
fn shape(row: recorded.Row, target: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (row.action == .minimize) return "minimize";
    const own = row.action == .rerun or (row.subject_kind == .finding and row.action == .replay);
    try out.print(arena, "{t} {t} {t} {d}", .{ row.shell, row.action, row.subject_kind, if (own) target else 0 });
    var words = std.mem.splitSequence(u8, row.text, "--");
    _ = words.next();
    while (words.next()) |word| try out.print(arena, " {s}", .{word[0 .. std.mem.indexOfScalar(u8, word, '=') orelse word.len]});
    // The path of the program and of the recording has a quote and a dollar
    // sign in every command, so only the target's name can differ.
    const at = std.mem.lastIndexOf(u8, row.text, "--target=") orelse return out.items;
    for ("'\"$%&; ") |character| if (std.mem.indexOfScalar(u8, row.text[at..], character) != null) try out.append(arena, character);
    return out.items;
}

/// Whether the text names the input, and the target that it belongs to.
fn namesSubject(row: recorded.Row, name: []const u8) !bool {
    if (row.subject_kind == .finding) return contains(row.text, try std.fmt.allocPrint(arena, "--finding={d}", .{row.subject_id}));
    if (row.witness_id) |id| if (!contains(row.text, try std.fmt.allocPrint(arena, "--witness={d}", .{id}))) return false;
    // The option as this shell writes it, without the program before it and,
    // in PowerShell, the block around both.
    const alone = commands.text(arena, row.shell, &.{ "PROGRAM", commands.targetOption(arena, name) });
    const after = std.mem.indexOf(u8, alone, "PROGRAM").?;
    const option = alone[std.mem.indexOfScalarPos(u8, alone, after, ' ').? + 1 ..];
    return contains(row.text, if (contains(alone, "& { ")) std.mem.trimEnd(u8, option, " }") else option);
}

pub fn main(init: std.process.Init) !void {
    arena = init.arena.allocator();
    io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 6) return error.ExpectedBrokenFixedRocSourcePlain;
    var map = try init.environ_map.clone(arena);
    // Each command below says itself whether it is for an agent.
    _ = map.swapRemove("ROC_STAR_AGENT");
    environ = &map;

    const cwd = std.Io.Dir.cwd();
    const here = try std.process.currentPathAlloc(io, arena);
    root = try std.fmt.allocPrint(arena, "{s}/.tmp/offered-commands", .{here});
    cwd.deleteTree(io, root) catch {};
    // The program and its recording are in a folder that needs quoting.
    const folder = try std.fmt.allocPrint(arena, "{s}/it's a $folder", .{root});
    try cwd.createDirPath(io, folder);
    const extension = if (windows) ".exe" else "";
    const program = try std.fs.path.join(arena, &.{ folder, "the program" ++ extension });
    const fixed = try std.fs.path.join(arena, &.{ folder, "the program-next" ++ extension });
    try cwd.copyFile(args[1], cwd, program, io, .{ .permissions = .executable_file });
    try cwd.copyFile(args[2], cwd, fixed, io, .{ .permissions = .executable_file });
    const plain = try std.fs.path.join(arena, &.{ folder, "the plain program" ++ extension });
    try cwd.copyFile(args[5], cwd, plain, io, .{ .permissions = .executable_file });
    const path = try std.fs.path.joinZ(arena, &.{ folder, "a recording.sqlite" });

    const suite = try run(&.{ program, "suite", try std.fmt.allocPrint(arena, "--db={s}", .{path}), "--time=10", "--shrink-findings", "--only=model,solve,fuzz" });
    check(suite.code == 1, "the suite finds the planted bugs", path, suite);
    // Under each failed target is the reason, which names what broke.
    var reasons: std.ArrayList(u8) = .empty;
    var printed = std.mem.splitScalar(u8, suite.stdout, '\n');
    while (printed.next()) |line| if (std.mem.startsWith(u8, line, "    ")) try reasons.print(arena, "{s}\n", .{line});
    for ([_][]const u8{ "the text is too long", "budget of 3", "adding past the end", "never reaches four", "say \"hi\"" }) |cause| {
        check(contains(reasons.items, cause), "the suite says why a target failed", cause, suite);
    }
    // A growth limit is short enough to be on the target's own line.
    const plain_path = try std.fs.path.joinZ(arena, &.{ folder, "a benchmark.sqlite" });
    const benchmark = try run(&.{ plain, "suite", try std.fmt.allocPrint(arena, "--db={s}", .{plain_path}), "--only=bench" });
    check(benchmark.code == 1 and contains(benchmark.stdout, "over the declared Linear limit"), "the suite says why a target failed", "slow sum", benchmark);

    var shapes: std.StringHashMapUnmanaged(void) = .empty;
    var offers: usize = 0;
    var ran: usize = 0;
    var replays: usize = 0;
    var benchmarks: usize = 0;
    for ([_][:0]const u8{ path, plain_path }, [_][]const u8{ program, plain }) |recording, executable| for (1..100) |target_id| {
        const database = try db.Database.openReadOnly(recording);
        defer database.close();
        const query = try database.prepare("SELECT name FROM targets WHERE target_id=?1");
        defer query.finalize();
        try query.bindInt(1, @intCast(target_id));
        if (try query.step() != .row) break;
        const name = try arena.dupe(u8, query.column(0).text);
        const offered = try recorded.rows(arena, database, @intCast(target_id), .{ .database_path = recording, .executable = executable });
        for (offered) |row| {
            offers += 1;
            if (!try namesSubject(row, name) or contains(row.text, "TARGET")) {
                failures += 1;
                std.debug.print("FAILED: an offered command does not name its subject\n  {s} {s}\n  {s}\n", .{ name, row.label, row.text });
            }
            // Only one command of each shape runs.
            if ((try shapes.getOrPut(arena, try shape(row, if (executable.ptr == plain.ptr) 100 + target_id else target_id))).found_existing) continue;
            const shell = for (shells) |one| {
                if (one.kind == row.shell) break one;
            } else return error.UnexpectedShell;
            // PowerShell ends with the exit code of its script, not of the last program.
            const script = if (row.shell == .powershell) try std.fmt.allocPrint(arena, "{s}\nexit $LASTEXITCODE", .{row.text}) else row.text;
            const ended = try run(try std.mem.concat(arena, []const u8, &.{ shell.argv, &.{script} }));
            ran += 1;
            if (executable.ptr == plain.ptr) benchmarks += 1;
            const failing = row.subject_kind == .finding or row.subject_kind == .target;
            const expected: u8 = switch (row.action) {
                // A finding fails again, and so does a declared example that is one.
                .replay => if (failing) 1 else ended.code & 1,
                .rerun => 1,
                .show, .minimize, .retain => 0,
            };
            check(ended.code == expected, @tagName(row.action), row.text, ended);
            if (row.action == .retain or row.action == .minimize) check(contains(ended.stdout, ".roc-star/") or contains(ended.stderr, ".roc-star/"), "it says where the file is", row.text, ended);
            if (row.action != .replay or row.subject_kind != .finding or row.shell != .sh) continue;
            // The same command shows that a fixed program is fixed.
            replays += 1;
            const verified = try run(&.{ fixed, "replay", path, try std.fmt.allocPrint(arena, "--finding={d}", .{row.subject_id}) });
            check(verified.code == 0 and contains(verified.stdout, ": passed\n"), "a fixed program passes", row.text, verified);
        }
    };
    if (ran < 20 or replays < 3 or benchmarks == 0) {
        std.debug.print("only {d} commands, {d} of them for a benchmark, and {d} findings were offered\n", .{ ran, benchmarks, replays });
        failures += 1;
    }
    try snippet(program, path, args[3], args[4]);
    try advised(program);
    if (failures != 0) std.process.exit(1);
    std.debug.print("{d} of {d} offered commands ran unchanged, one of each shape; {d} findings failed before the fix and passed after it\n", .{ ran, offers, replays });
    cwd.deleteTree(io, root) catch {};
}

/// The commands that an error offers run, whether the text names them or a
/// failed command prints them.
fn advised(program: []const u8) !void {
    for (shells) |shell| {
        for (suite_advice.all) |one| if (one.arguments.len > 0) {
            const text = commands.text(arena, shell.kind, try std.mem.concat(arena, []const u8, &.{ &.{program}, one.arguments }));
            const ended = try run(try std.mem.concat(arena, []const u8, &.{ shell.argv, &.{text} }));
            check(ended.code == 0 and ended.stdout.len > 0, one.text, text, ended);
        };
    }
    for ([_]bool{ false, true }) |for_agent| {
        const failed = try run(&.{ program, "suite", "--target=no such target", "--db=none.sqlite", if (for_agent) "--agent" else "--time=1" });
        check(failed.code == 2, "a suite without a target", "", failed);
        var found: usize = 0;
        var lines = std.mem.splitScalar(u8, if (for_agent) failed.stdout else failed.stderr, '\n');
        while (lines.next()) |line| {
            const at = std.mem.indexOf(u8, line, ": ") orelse continue;
            if (!std.mem.startsWith(u8, line, if (for_agent) "- " else "  ") or !contains(line, "the program")) continue;
            found += 1;
            const text = std.mem.trim(u8, line[at + 2 ..], " \r`");
            const shell = for (shells) |one| {
                if (std.mem.startsWith(u8, text, "&") == (one.kind == .powershell)) break one;
            } else shells[0];
            const ended = try run(try std.mem.concat(arena, []const u8, &.{ shell.argv, &.{text} }));
            check(ended.code == 0, "a command that an error prints", text, ended);
        }
        check(found == if (for_agent) @as(usize, 2) else 1, "an error prints its commands", "", failed);
    }
}

/// The agent report's Roc test compiles once its one placeholder is filled
/// in, fails on the machine with the bug, and passes on the fixed one.
fn snippet(program: []const u8, path: []const u8, roc: []const u8, source: []const u8) !void {
    const report = try run(&.{ program, "report", path, "--agent" });
    check(report.code == 0 and !contains(report.stdout, "TARGET"), "the agent report", path, report);
    var lines = std.mem.splitScalar(u8, report.stdout, '\n');
    const line = while (lines.next()) |line| {
        if (contains(line, "expect Model.replay(your_machine,")) break std.mem.trim(u8, line, " \r");
    } else return check(false, "the agent report offers a test", path, report);
    const filled = try std.mem.replaceOwned(u8, arena, line, "your_machine", "counter");
    const cwd = std.Io.Dir.cwd();
    const text = try cwd.readFileAlloc(io, source, arena, .limited(1 << 20));
    const copy = try std.fmt.allocPrint(arena, "{s}/offeredCommandsSnippet.roc", .{std.fs.path.dirname(source).?});
    const whole = try std.fs.path.resolve(arena, &.{ try std.process.currentPathAlloc(io, arena), copy });
    defer cwd.deleteFile(io, copy) catch {};
    for ([_][]const u8{ "broken = Bool.True", "broken = Bool.False" }, [_]bool{ true, false }) |setting, broken| {
        const program_text = try std.mem.replaceOwned(u8, arena, text, "broken = Bool.True", setting);
        try cwd.writeFile(io, .{ .sub_path = copy, .data = try std.fmt.allocPrint(arena, "{s}\n{s}\n", .{ program_text, filled }) });
        const tested = try run(&.{ roc, "test", whole });
        const failed = contains(tested.stdout, "Model.replay") or contains(tested.stderr, "Model.replay");
        check(if (broken) tested.code != 0 and failed else tested.code == 0, "the test in the agent report", filled, tested);
    }
}
