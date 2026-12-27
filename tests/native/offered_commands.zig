//! Runs the commands that roc-star offers, unchanged, in the shells of this
//! host. The recordings of `suites` give the commands of `report --agent` and
//! of the dashboard, each run from a new empty directory. `scenarios` bring
//! about the other results after which a report or the console offers a
//! command. Those name files of the run, so they run where it ran.
//! tests/native/offer_sites.zig lists the places in the source that offer one,
//! and each must have been seen.
//!
//! Argument `sites`: only compare that list with the source. Otherwise `shells`,
//! and then the programs that scripts/test_commands.roc builds:
//! offeredCommands.roc with its bugs and without them, offeredModels.roc and
//! onlyBenchmarks.roc the same, everyOffer.roc, and `roc`. It makes the
//! recordings, and starts itself again for each shell, both at the same time, and once
//! more for the fixed programs.
const std = @import("std");
const builtin = @import("builtin");
const recorded = @import("recorded_commands");
const db = recorded.db;
const commands = recorded.commands;
const suite_advice = @import("suite_advice");
const sites = @import("offer_sites.zig");

const windows = builtin.os.tag == .windows;
const Allocator = std.mem.Allocator;
const Mode = sites.Mode;

var arena: Allocator = undefined;
var shell: Shell = undefined;
var io: std.Io = undefined;
var root: []const u8 = undefined;
var environ: *const std.process.Environ.Map = undefined;
var failures: usize = 0;
var ran: usize = 0;
var shortened: usize = 0;
var recordings: std.EnumArray(Recording, [:0]const u8) = undefined;
var programs: std.EnumArray(Program, []const u8) = undefined;

/// In the order of the arguments: those with bugs come twice, then without.
const Program = enum { bugs, models, benchmarks, offers };

/// The suites to record. Together they hold every kind of row.
const Recording = enum { bugs, models, benchmarks, costs, growth, goals, allowed, crash, stopped, profile, mutants, runs };
const suites = std.EnumArray(Recording, struct { Program, []const []const u8 }).init(.{
    .bugs = .{ .bugs, &.{ "--only=fuzz", "--runs=5000", "--shrink-findings" } },
    .models = .{ .models, &.{} },
    .benchmarks = .{ .benchmarks, &.{} },
    .costs = .{ .offers, &.{ "--only=fuzz", "--target=square", "--runs=500", "--max-input-size=2", "--maximize=allocs" } },
    .growth = .{ .offers, &.{ "--only=fuzz", "--target=square", "--runs=50000", "--max-growth=alloc-bytes:1" } },
    .goals = .{ .offers, &.{ "--only=fuzz", "--target=goals", "--runs=500" } },
    .allowed = .{ .offers, &.{ "--only=fuzz", "--target=goals", "--runs=500", "--allow-unreached-goals" } },
    .crash = .{ .offers, &.{ "--only=fuzz", "--target=fails", "--runs=2000" } },
    .stopped = .{ .offers, &.{ "--only=fuzz", "--target=holds", "--runs=200", "--memory-limit=@memory" } },
    .profile = .{ .offers, &.{ "--only=profile", "--target=linear" } },
    .mutants = .{ .offers, &.{ "--only=fuzz", "--target=a mutant" } },
    .runs = .{ .offers, &.{ "--only=fuzz", "--target=broken orders" } },
});

/// `argv` runs the script after it. `loop` is a script that runs each command
/// that it reads: a line with the directory, then one with the command.
const Shell = struct { kind: commands.Shell, argv: []const []const u8, loop: []const u8 };
/// What a loop writes to both outputs after each command.
const mark = "[the command ended] ";
const sh_loop =
    \\while IFS= read -r folder && IFS= read -r text; do
    \\  (cd "$folder" && eval "$text") </dev/null
    \\  code=$?
    \\  printf 'MARK%s\n' $code
    \\  printf 'MARK%s\n' $code >&2
    \\done
;
/// `LASTEXITCODE` stays empty where PowerShell itself refuses the command.
const powershell_loop =
    \\$commands = [IO.StreamReader]::new([Console]::OpenStandardInput(), [Text.UTF8Encoding]::new($false))
    \\while ($null -ne ($folder = $commands.ReadLine())) {
    \\  $text = $commands.ReadLine()
    \\  Set-Location -LiteralPath $folder
    \\  $global:LASTEXITCODE = $null
    \\  try { & ([ScriptBlock]::Create($text)); $code = $LASTEXITCODE } catch { [Console]::Error.WriteLine($_); $code = 255 }
    \\  if ($null -eq $code) { $code = 255 }
    \\  [Console]::Out.Write("MARK$code`n")
    \\  [Console]::Error.Write("MARK$code`n")
    \\}
;
const shells: []const Shell = if (windows) &.{
    .{ .kind = .sh, .argv = &.{ "C:\\Program Files\\Git\\bin\\bash.exe", "-c" }, .loop = sh_loop },
    .{ .kind = .powershell, .argv = &.{ "powershell.exe", "-NoProfile", "-Command" }, .loop = powershell_loop },
} else &.{.{ .kind = .sh, .argv = &.{ "sh", "-c" }, .loop = sh_loop }};

/// What was shown: by which scenario, in which output, after which words.
const Shown = struct { scenario: []const u8, mode: Mode, label: []const u8, text: []const u8 };
var shown: std.ArrayList(Shown) = .empty;

/// A run after which commands are offered. It runs in a directory of its own
/// for each shell and output.
const Scenario = struct {
    name: []const u8,
    program: Program = .offers,
    arguments: []const []const u8,
    exit: u8,
    /// Files to write first, and runs whose result this one needs.
    files: []const [2][]const u8 = &.{},
    first: []const []const u8 = &.{},
    /// In the baseline file, the number to put after the first of these texts.
    edit: ?[2][]const u8 = null,
    modes: []const Mode = &.{ .console, .agent },
    /// What the commands after a label end with, where that is not 0. A part
    /// of the command after the label means only the ones that have it.
    exits: []const struct { []const u8, u8 } = &.{},
    /// The commands name no file of the run, so they run in an empty directory.
    anywhere: bool = false,
};

fn bytes(comptime count: usize) []const u8 {
    const all: [count]u8 = @splat('x');
    return &all;
}

const recording_sql = "CREATE TABLE events(seq INTEGER, payload TEXT); INSERT INTO events VALUES (1,'ship'),(2,'pay')";
/// The same rows as `validate` saves them.
const one_recording =
    \\{"recording":{"version":1,"records":2,"lost":0,"ended":1,"rows":2,"meta":{}}}
    \\{"seq":1,"payload":"ship"}
    \\{"seq":2,"payload":"pay"}
    \\
;
const query = "SELECT seq, payload FROM events ORDER BY seq";
const accepted: []const []const u8 = &.{ "--target=linear", "accept" };

const scenarios = [_]Scenario{
    .{ .name = "run a trace target", .arguments = &.{ "--target=orders", "run" }, .exit = 2, .exits = &.{ .{ "check the recordings a query makes from a database", 1 }, .{ "check one recording", 1 } } },
    .{ .name = "check a trace target", .arguments = &.{ "--target=orders", "check" }, .exit = 0, .exits = &.{ .{ "To check the recordings a query makes from a database", 1 }, .{ "check the recordings a query makes from a database", 1 } } },
    .{ .name = "check a model", .program = .models, .arguments = &.{ "--target=counter; search", "check" }, .exit = 1 },
    .{ .name = "replay with a benchmark", .arguments = &.{ "--target=steep", "replay", "in" }, .exit = 2 },
    .{ .name = "replay without a property", .program = .benchmarks, .arguments = &.{ "replay", "in" }, .exit = 2, .modes = &.{.console}, .exits = &.{.{ "roc-star: nothing was checked: this suite has no property targets; run it with", 1 }} },
    .{ .name = "check a benchmark", .arguments = &.{ "--target=steep", "check" }, .exit = 0 },
    .{ .name = "check without an example", .arguments = &.{ "--target=keeps", "check" }, .exit = 0 },
    .{ .name = "run without an example", .arguments = &.{ "--target=keeps", "run", "--runs=500" }, .exit = 0 },
    .{ .name = "check an example", .arguments = &.{ "--target=linear", "check" }, .exit = 0 },
    .{ .name = "check a recording", .arguments = &.{ "--target=saved orders", "check" }, .exit = 0, .exits = &.{.{ "check runs only the declared recordings", 1 }} },
    .{ .name = "stop at the memory of the process", .arguments = &.{ "--target=holds", "run", "--runs=200", "--memory-limit=@memory" }, .exit = 1, .exits = &.{.{ "re-run", 1 }} },
    .{ .name = "check a bad example", .arguments = &.{ "--target=bad example", "check" }, .exit = 1, .exits = &.{ .{ "replay it", 1 }, .{ "reproduce", 1 }, .{ "re-run", 1 } } },
    .{ .name = "check a costly example", .arguments = &.{ "--target=linear", "check", "--max-allocs=0" }, .exit = 1, .exits = &.{ .{ "replay it", 1 }, .{ "reproduce", 1 }, .{ "re-run", 1 } } },
    .{ .name = "miss a goal", .arguments = &.{ "--target=goals", "run", "--runs=500" }, .exit = 1, .exits = &.{ .{ "search for longer", 1 }, .{ "to reach them: explore longer", 1 }, .{ "re-run", 1 } } },
    .{ .name = "miss a goal and allow it", .arguments = &.{ "--target=goals", "run", "--runs=500", "--allow-unreached-goals" }, .exit = 0, .exits = &.{.{ "to reach them: explore longer", 1 }} },
    .{ .name = "find a crash", .arguments = &.{ "--target=fails", "run", "--runs=2000" }, .exit = 1, .exits = &.{ .{ "replay it", 1 }, .{ "reproduce", 1 }, .{ "re-run", 1 } } },
    .{ .name = "find a crash without input", .arguments = &.{ "--target=fails on nothing", "run", "--runs=2000" }, .exit = 1, .exits = &.{ .{ "replay it", 1 }, .{ "reproduce", 1 }, .{ "re-run", 1 } } },
    .{ .name = "find a costly input", .arguments = &.{ "--target=square", "run", "--runs=20000", "--max-allocs=6" }, .exit = 1, .exits = &.{ .{ "replay it", 1 }, .{ "reproduce", 1 }, .{ "re-run", 1 } } },
    .{ .name = "find a crash under other limits", .arguments = &.{ "--target=fails", "run", "--runs=2000", "--timeout=5", "--memory-limit=512" }, .exit = 1, .exits = &.{ .{ "replay it", 1 }, .{ "reproduce", 1 }, .{ "re-run", 1 } } },
    .{ .name = "grow too fast", .arguments = &.{ "--target=square", "run", "--runs=50000", "--max-growth=alloc-bytes:1" }, .exit = 1, .exits = &.{ .{ "reproduce: many inputs broke this limit together, so no replay of one can; run the search again", 1 }, .{ "re-run", 1 } } },
    .{ .name = "look for the worst input", .arguments = &.{ "--target=square", "run", "--runs=5000", "--maximize=allocs" }, .exit = 0 },
    .{ .name = "exceed the baseline", .arguments = &.{ "--target=linear", "check" }, .first = accepted, .edit = .{ "\"requested_bytes\":", "1" }, .exit = 1 },
    .{ .name = "accept above the baseline", .arguments = accepted, .first = accepted, .edit = .{ "\"requested_bytes\":", "1" }, .exit = 1 },
    .{ .name = "change an example", .arguments = &.{ "--target=linear", "check" }, .first = accepted, .edit = .{ "\"revision\":\"", "2" }, .exit = 1 },
    .{ .name = "improve on the baseline", .arguments = &.{ "--target=linear", "check" }, .first = accepted, .edit = .{ "\"requested_bytes\":", "99999" }, .exit = 0 },
    .{ .name = "replay an undecodable input", .arguments = &.{ "--target=linear", "replay", "in" }, .files = &.{.{ "in", "RFZ\x01\x02\x03\x04\x05\x06" }}, .exit = 1, .exits = &.{.{ "re-run", 1 }} },
    .{ .name = "minimize a failure", .arguments = &.{ "--target=two reasons", "minimize", "in", "out", "--time=1" }, .files = &.{.{ "in", "abcdefghijkl" }}, .exit = 0, .exits = &.{ .{ "replay it", 1 }, .{ "replay the other", 1 }, .{ "reproduce", 1 } } },
    .{ .name = "validate a broken run", .arguments = &.{ "--target=orders", "validate", "DB", "--query=" ++ query }, .exit = 1, .exits = &.{ .{ "repeat without the database", 1 }, .{ "reproduce without the database", 1 }, .{ "re-run", 1 } } },
    .{ .name = "name no target", .arguments = &.{ "suite", "--target=no such target", "--db=none.sqlite" }, .exit = 2, .anywhere = true },
    .{ .name = "compare two recordings", .arguments = &.{ "report", "@crash", "--against=@crash" }, .exit = 0, .anywhere = true },
    .{ .name = "measure a cost", .arguments = &.{ "--target=square", "cost", "in", "--max-allocs=2" }, .files = &.{.{ "in", "abcdefgh" }}, .exit = 1, .exits = &.{ .{ "reproduce", 1 }, .{ "re-run", 1 } } },
    .{ .name = "measure a cost per byte", .arguments = &.{ "--target=square", "cost", "in", "--max-alloc-bytes-per-byte=10", "--per-byte-floor=8" }, .files = &.{.{ "in", "abcdefgh" }}, .exit = 1, .modes = &.{.agent}, .exits = &.{ .{ "reproduce", 1 }, .{ "re-run", 1 } } },
    .{ .name = "profile a slow target", .arguments = &.{ "--target=square", "profile", "c", "--iterations=20", "--source-dir=@source" }, .files = &.{ .{ "c/1", bytes(16) }, .{ "c/2", bytes(64) }, .{ "c/3", bytes(256) }, .{ "c/4", bytes(1024) }, .{ "c/5", bytes(4096) } }, .exit = 0 },
    .{ .name = "measure a crash", .arguments = &.{ "bench", "crashes at 256", "--time=0.05", "--no-cpu" }, .exit = 1, .exits = &.{ .{ "re-check", 1 }, .{ "re-run every workload", 1 } } },
    .{ .name = "measure a growth", .program = .benchmarks, .arguments = &.{ "bench", "slow sum", "--time=0.05", "--no-cpu", "--source-dir=@source" }, .exit = 1, .exits = &.{ .{ "re-check", 1 }, .{ "re-run every workload", 1 } } },
    .{ .name = "profile a workload", .program = .benchmarks, .arguments = &.{ "bench", "slow sum", "--time=0.05", "--cpu-time=0.1", "--sizes=256", "--source-dir=@source" }, .exit = 0, .exits = &.{.{ "re-run every workload", 1 }} },
    .{ .name = "find a crash in a suite", .arguments = &.{ "suite", "--target=fails", "--only=fuzz", "--runs=2000", "--db=r.sqlite" }, .exit = 1, .anywhere = true, .exits = &.{ .{ "fails", 1 }, .{ "verify_fix", 1 }, .{ "re-run suite (agent)", 1 } } },
    .{ .name = sites.failures_report, .program = .bugs, .arguments = &.{ "report", "@bugs" }, .modes = &.{.agent}, .exit = 0, .anywhere = true, .exits = &.{ .{ "verify_fix", 1 }, .{ "re-run suite (agent)", 1 } } },
    .{ .name = models_report, .program = .models, .arguments = &.{ "report", "@models" }, .modes = &.{.agent}, .exit = 0, .anywhere = true, .exits = &.{ .{ "verify_fix", 1 }, .{ "re-run suite (agent)", 1 } } },
    .{ .name = growth_report, .program = .benchmarks, .arguments = &.{ "report", "@benchmarks" }, .modes = &.{.agent}, .exit = 0, .anywhere = true, .exits = &.{ .{ "verify_fix", 1 }, .{ "re-run suite (agent)", 1 } } },
    .{ .name = sites.lead_report, .arguments = &.{ "report", "@stopped" }, .modes = &.{.agent}, .exit = 0, .anywhere = true, .exits = &.{ .{ "verify_fix --only=", 1 }, .{ "re-run suite (agent)", 1 } } },
    .{ .name = "report a growth", .arguments = &.{ "report", "@growth" }, .modes = &.{.agent}, .exit = 0, .anywhere = true, .exits = &.{ .{ "verify_fix", 1 }, .{ "re-run suite (agent)", 1 } } },
};
const models_report = "report the models";
const growth_report = "report the benchmarks";

// Windows ends a program together with everything that it started only when
// they are in one job.
const jobs = struct {
    extern "kernel32" fn CreateJobObjectW(?*anyopaque, ?[*:0]const u16) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn AssignProcessToJobObject(*anyopaque, *anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn ResumeThread(*anyopaque) callconv(.winapi) u32;
    extern "kernel32" fn TerminateJobObject(*anyopaque, u32) callconv(.winapi) c_int;
    extern "kernel32" fn CloseHandle(*anyopaque) callconv(.winapi) c_int;
};

const Ended = struct { code: u8, stdout: []const u8, stderr: []const u8 };

fn emptyDirectory() ![]const u8 {
    const State = struct {
        var count: usize = 0;
    };
    State.count += 1;
    const where = try std.fs.path.join(arena, &.{ root, try std.fmt.allocPrint(arena, "empty-{d}", .{State.count}) });
    try std.Io.Dir.cwd().createDirPath(io, where);
    return where;
}

fn run(where: []const u8, argv: []const []const u8) !Ended {
    const result = try std.process.run(arena, io, .{ .argv = argv, .cwd = .{ .path = where }, .environ_map = environ, .timeout = .{ .duration = .{ .raw = .fromSeconds(180), .clock = .awake } } });
    return .{ .code = switch (result.term) {
        .exited => |code| code,
        else => 255,
    }, .stdout = result.stdout, .stderr = result.stderr };
}

/// One shell that runs the commands one after another, since starting
/// PowerShell takes longer than most of them. Each command has its own exit
/// code, output and directory.
const session = struct {
    var child: ?std.process.Child = null;
    var group: Group = undefined;

    fn begin() !void {
        const script = try std.mem.replaceOwned(u8, arena, shell.loop, "MARK", mark);
        child = try std.process.spawn(io, .{ .argv = try std.mem.concat(arena, []const u8, &.{ shell.argv, &.{script} }), .environ_map = environ, .stdin = .pipe, .stdout = .pipe, .stderr = .pipe, .pgid = if (windows) null else 0, .start_suspended = windows });
        group = try groupOf(&child.?);
    }

    /// End the shell after its last command.
    fn end() !void {
        if (child) |*running| {
            running.stdin.?.close(io);
            running.stdin = null;
            _ = try running.wait(io);
            child = null;
        }
    }

    fn command(where: []const u8, text: []const u8) !Ended {
        if (std.mem.indexOfScalar(u8, text, '\n') != null) return error.CommandOfTwoLines;
        if (child == null) try begin();
        try child.?.stdin.?.writeStreamingAll(io, try std.fmt.allocPrint(arena, "{s}\n{s}\n", .{ where, text }));
        var done: std.atomic.Value(bool) = .init(false);
        const watch = try std.Thread.spawn(.{}, endLate, .{ group, 180, &done });
        var errors: []const u8 = undefined;
        const reader = try std.Thread.spawn(.{}, readErrors, .{&errors});
        const output = untilMark(child.?.stdout.?);
        reader.join();
        done.store(true, .release);
        watch.join();
        const at = std.mem.lastIndexOf(u8, output, mark) orelse {
            // It was ended for taking too long, or the command ended the shell.
            stop(group);
            _ = try child.?.wait(io);
            child = null;
            return .{ .code = 255, .stdout = output, .stderr = errors };
        };
        return .{
            .code = std.fmt.parseInt(u8, std.mem.trim(u8, output[at + mark.len ..], "\r\n"), 10) catch 255,
            .stdout = output[0..at],
            .stderr = errors[0 .. std.mem.lastIndexOf(u8, errors, mark) orelse errors.len],
        };
    }

    fn readErrors(out: *[]const u8) void {
        out.* = untilMark(child.?.stderr.?);
    }

    /// What comes up to the line that ends a command, or all if the shell ends.
    fn untilMark(file: std.Io.File) []const u8 {
        var said: std.ArrayList(u8) = .empty;
        var chunk: [4096]u8 = undefined;
        while (true) {
            const count = file.readStreaming(io, &.{&chunk}) catch break;
            if (count == 0) break;
            said.appendSlice(std.heap.page_allocator, chunk[0..count]) catch break;
            if (chunk[count - 1] != '\n') continue;
            const line = said.items[(std.mem.lastIndexOf(u8, said.items, mark) orelse continue)..];
            if (std.mem.indexOfScalar(u8, line, '\n').? == line.len - 1) break;
        }
        return said.items;
    }
};

/// `text` as a person runs it in `shell`. PowerShell ends with the exit code
/// of its script, not of the last program.
fn inShell(text: []const u8) ![]const []const u8 {
    const script = if (shell.kind == .powershell) try std.fmt.allocPrint(arena, "{s}\nexit $LASTEXITCODE", .{text}) else text;
    return std.mem.concat(arena, []const u8, &.{ shell.argv, &.{script} });
}

fn check(good: bool, what: []const u8, text: []const u8, ended: Ended) void {
    if (good) return;
    failures += 1;
    std.debug.print("FAILED: {s}\n  {s}\n  exit {d}\n  stdout: {s}\n  stderr: {s}\n", .{ what, text, ended.code, ended.stdout[0..@min(ended.stdout.len, 1500)], ended.stderr[0..@min(ended.stderr.len, 1500)] });
}

fn contains(text: []const u8, part: []const u8) bool {
    return std.mem.indexOf(u8, text, part) != null;
}

/// Fill in the names that a command leaves to its reader, as a reader does,
/// and give a search or a measurement that would take its usual minute a
/// second, and a whole suite one target. Everything else stays as it was offered.
fn ready(offered: []const u8, where: []const u8) ![]const u8 {
    var text = offered;
    const here = try std.process.currentPathAlloc(io, arena);
    if (contains(text, " APP.roc")) text = try std.mem.replaceOwned(u8, arena, text, " APP.roc", try std.fmt.allocPrint(arena, " '{s}/tests/targets/fixtures/onlyBenchmarks.roc'", .{here}));
    if (contains(text, " DB ")) {
        try makeDatabase(where);
        text = try std.mem.replaceOwned(u8, arena, text, " DB ", " DB.sqlite ");
        try write(where, "QUERY.sql", query);
    }
    if (std.mem.indexOf(u8, text, " FILE")) |start| if (start + 5 == text.len or text[start + 5] == ' ') {
        try write(where, "FILE", one_recording);
    };
    var more: std.ArrayList(u8) = .empty;
    const limited = for ([_][]const u8{ "--time=", "--runs=", "--iterations=", "--help" }) |option| {
        if (contains(text, option)) break true;
    } else false;
    if (std.mem.indexOf(u8, text, "--time=300")) |_| {
        shortened += 1;
        text = try std.mem.replaceOwned(u8, arena, text, "--time=300", "--runs=2000");
    } else if (contains(text, " bench ") or std.mem.endsWith(u8, text, " bench")) {
        if (!limited) try more.appendSlice(arena, " --time=0.05 --no-cpu");
    } else for ([_][]const u8{ " run", " explore", " minimize", " suite", " profile" }) |word| {
        const start = std.mem.indexOf(u8, text, word) orelse continue;
        if (start + word.len != text.len and text[start + word.len] != ' ') continue;
        const search = !std.mem.eql(u8, word, " minimize") and !std.mem.eql(u8, word, " profile");
        if (!limited) try more.appendSlice(arena, if (search) (if (contains(text, "--max-growth=")) " --runs=50000" else " --runs=2000") else if (std.mem.eql(u8, word, " profile")) " --iterations=20" else " --time=1");
        break;
    }
    // One target stands for a whole suite.
    if (contains(text, " suite") and !contains(text, "--target=") and !contains(text, "--only=") and !contains(text, "--help")) {
        try more.appendSlice(arena, if (contains(text, "the bugs")) " --target='two words' --only=fuzz" else if (contains(text, "the models")) " --only=model" else if (contains(text, "the offers")) " --target=fails --only=fuzz" else " --target='a crash'");
    }
    if (serves(text)) try more.appendSlice(arena, " --no-open --port=0");
    if (more.items.len == 0) return text;
    shortened += 1;
    // PowerShell's form for some arguments is a block, which the options are in.
    if (std.mem.startsWith(u8, text, "& { ")) return std.fmt.allocPrint(arena, "{s}{s} }}", .{ text[0 .. text.len - 2], more.items });
    return std.mem.concat(arena, u8, &.{ text, more.items });
}

fn serves(text: []const u8) bool {
    return contains(text, " serve ") or contains(text, " --serve");
}

fn write(where: []const u8, name: []const u8, data: []const u8) !void {
    const path = try std.fs.path.join(arena, &.{ where, name });
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

fn makeDatabase(where: []const u8) !void {
    const path = try std.fs.path.joinZ(arena, &.{ where, "DB.sqlite" });
    std.Io.Dir.cwd().access(io, path, .{}) catch {
        const made = try db.Database.create(path);
        defer made.close();
        try made.exec(recording_sql);
    };
}

/// Whether this command, which does not depend on where it runs, has run.
fn ranBefore(text: []const u8, anywhere: bool) !bool {
    const State = struct {
        var texts: std.StringHashMapUnmanaged(void) = .empty;
    };
    if (!anywhere and !std.mem.startsWith(u8, text, "roc build ")) return false;
    return (try State.texts.getOrPut(arena, text)).found_existing;
}

/// Run one offered command. `expected` is its exit code.
fn runOffered(offered: []const u8, where: []const u8, expected: u8, what: []const u8) !Ended {
    if (contains(offered, "TARGET")) {
        failures += 1;
        std.debug.print("FAILED: an offered command holds a placeholder for its program\n  {s}\n", .{offered});
    }
    ran += 1;
    const text = try ready(offered, where);
    if (serves(text)) return serve(text, where, what);
    const ended = try session.command(where, text);
    check(ended.code == expected, what, text, ended);
    return ended;
}

const Group = if (windows) *anyopaque else std.posix.pid_t;

/// End a program and everything that it started.
fn stop(group: Group) void {
    if (windows) {
        _ = jobs.TerminateJobObject(group, 0);
    } else std.posix.kill(-group, .TERM) catch {};
}

/// The group that a child leads, which holds what it starts too. On Windows
/// the child was started suspended and runs from here on, since one that has
/// ended can join no job.
fn groupOf(child: *std.process.Child) !Group {
    if (!windows) return child.id.?;
    const group = jobs.CreateJobObjectW(null, null) orelse return error.CannotMakeJob;
    if (jobs.AssignProcessToJobObject(group, child.id.?) == 0) return error.CannotUseJob;
    if (jobs.ResumeThread(child.thread_handle) == std.math.maxInt(u32)) return error.CannotResume;
    return group;
}

fn endLate(group: Group, seconds: usize, done: *std.atomic.Value(bool)) void {
    for (0..seconds * 200) |_| {
        if (done.load(.acquire)) return;
        io.sleep(.fromMilliseconds(5), .awake) catch return;
    }
    stop(group);
}

/// Start a command that serves a page, load the page, and end it.
fn serve(text: []const u8, where: []const u8, what: []const u8) !Ended {
    var child = try std.process.spawn(io, .{ .argv = try inShell(text), .cwd = .{ .path = where }, .environ_map = environ, .stdin = .ignore, .stdout = .pipe, .stderr = .ignore, .pgid = if (windows) null else 0, .start_suspended = windows });
    const group = try groupOf(&child);
    // The pipe ends with the program, so a server that never says where it is
    // is ended after a minute.
    var said: std.ArrayList(u8) = .empty;
    var done: std.atomic.Value(bool) = .init(false);
    const watch = try std.Thread.spawn(.{}, endLate, .{ group, 60, &done });
    var chunk: [4096]u8 = undefined;
    const page = while (true) {
        const count = child.stdout.?.readStreaming(io, &.{&chunk}) catch break null;
        if (count == 0) break null;
        try said.appendSlice(arena, chunk[0..count]);
        const start = std.mem.indexOf(u8, said.items, "http://127.0.0.1:") orelse continue;
        const end = std.mem.indexOfScalarPos(u8, said.items, start, '\n') orelse continue;
        const address = said.items[start..end];
        break address[0 .. std.mem.indexOfScalar(u8, address, '#') orelse address.len];
    };
    var good = false;
    if (page) |address| {
        var client: std.http.Client = .{ .allocator = arena, .io = io };
        defer client.deinit();
        const answer = try client.fetch(.{ .location = .{ .url = address } });
        good = answer.status == .ok;
    }
    done.store(true, .release);
    watch.join();
    stop(group);
    if (windows) _ = jobs.CloseHandle(group);
    _ = try child.wait(io);
    const ended: Ended = .{ .code = 0, .stdout = said.items, .stderr = "" };
    check(good, what, text, ended);
    return ended;
}

const Harvested = struct { label: []const u8, text: []const u8 };

/// The commands in what a run printed, with the words in front of each. A
/// command starts with `program` as this shell writes it, or with `roc build`
/// where it also names the output.
fn harvest(printed: []const u8, program: []const u8, out: *std.ArrayList(Harvested)) !void {
    const plain = commands.text(arena, shell.kind, &.{program});
    // An argument that this shell cannot pass as it is puts a block around both.
    const starts = [_][]const u8{ "MSYS2_ARG_CONV_EXCL='*' ", "& { $PSNativeCommandArgumentPassing='Legacy'; ", plain, "roc build " };
    var lines = std.mem.splitScalar(u8, printed, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const start = for (starts) |one| {
            if (std.mem.indexOf(u8, line, one)) |found| break found;
        } else continue;
        const quoted = start > 0 and line[start - 1] == '`';
        const end = if (quoted) std.mem.indexOfScalarPos(u8, line, start, '`') orelse line.len else line.len;
        const text = line[start..end];
        if (std.mem.startsWith(u8, text, "roc build ") and !contains(text, "--output=")) continue;
        var label = std.mem.trim(u8, line[0..start], " -`:;(");
        if (std.mem.lastIndexOfScalar(u8, label, '\t')) |tab| label = label[tab + 1 ..];
        try out.append(arena, .{ .label = label, .text = text });
    }
}

/// The command that a `report.json` of the run holds for its reader.
fn harvestReports(where: []const u8, out: *std.ArrayList(Harvested)) !void {
    const reports = try std.fs.path.join(arena, &.{ where, ".roc-star/reports" });
    var folder = std.Io.Dir.cwd().openDir(io, reports, .{ .iterate = true }) catch return;
    defer folder.close(io);
    var each = folder.iterate();
    while (try each.next(io)) |entry| {
        const text = folder.readFileAlloc(io, try std.fs.path.join(arena, &.{ entry.name, "report.json" }), arena, .limited(16 << 20)) catch continue;
        const Report = struct { baseline_comparison: struct { next_command: ?[]const u8 = null } = .{} };
        const report = try std.json.parseFromSliceLeaky(Report, arena, text, .{ .ignore_unknown_fields = true });
        if (report.baseline_comparison.next_command) |next| try out.append(arena, .{ .label = "next_command", .text = next });
    }
}

/// An argument with what stands for its `@NAME`: a recording, the folder of
/// the sources, or a memory limit that a campaign keeps only at its start.
fn argumentOf(argument: []const u8) ![]const u8 {
    const start = std.mem.indexOfScalar(u8, argument, '@') orelse return argument;
    const name = argument[start + 1 ..];
    const value = if (std.mem.eql(u8, name, "source"))
        try std.fs.path.join(arena, &.{ try std.process.currentPathAlloc(io, arena), "tests", "targets", "fixtures" })
    else if (std.mem.eql(u8, name, "memory"))
        try std.fmt.allocPrint(arena, "{d}", .{try leastMemory()})
    else
        recordings.get(std.meta.stringToEnum(Recording, name).?);
    return std.mem.concat(arena, u8, &.{ argument[0..start], value });
}

/// A memory limit just over what a campaign holds before its first input, as
/// it says itself. An input of `holds` takes the process over it.
fn leastMemory() !u32 {
    const State = struct {
        var found: ?u32 = null;
    };
    if (State.found) |known| return known;
    const refused = try run(try emptyDirectory(), &.{ programs.get(.offers), "--target=holds", "run", "--runs=1", "--memory-limit=1" });
    // A replay would refuse that limit, so none is offered.
    check(refused.code == 1 and !contains(refused.stdout, "replay") and !contains(refused.stderr, "replay"), "a limit too low to start with blames no input", "--memory-limit=1", refused);
    const words = "to start: it held ";
    const start = (std.mem.indexOf(u8, refused.stdout, words) orelse return error.CampaignDoesNotSayWhatItHeld) + words.len;
    const end = std.mem.indexOfNonePos(u8, refused.stdout, start, "0123456789").?;
    // Some room for what differs from one start to the next.
    State.found = try std.fmt.parseInt(u32, refused.stdout[start..end], 10) + 4;
    return State.found.?;
}

fn play(scenario: Scenario, mode: Mode, verify: ?*std.ArrayList([]const u8)) !void {
    const program = programs.get(scenario.program);
    const where = try emptyDirectory();
    for (scenario.files) |file| try write(where, file[0], file[1]);
    if (scenario.first.len > 0) {
        const first = try run(where, try std.mem.concat(arena, []const u8, &.{ &.{program}, scenario.first }));
        check(first.code == 0, "what a scenario needs first", scenario.name, first);
    }
    if (scenario.edit) |edit| {
        const path = try std.fs.path.join(arena, &.{ where, "linear_baseline.json" });
        const text = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20));
        const start = std.mem.indexOf(u8, text, edit[0]).? + edit[0].len;
        const end = std.mem.indexOfNonePos(u8, text, start, "0123456789").?;
        try write(where, "linear_baseline.json", try std.mem.concat(arena, u8, &.{ text[0..start], edit[1], text[end..] }));
    }
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(arena, program);
    for (scenario.arguments) |argument| {
        if (std.mem.eql(u8, argument, "DB")) try makeDatabase(where);
        try argv.append(arena, if (std.mem.eql(u8, argument, "DB")) "DB.sqlite" else try argumentOf(argument));
    }
    if (mode == .agent) try argv.append(arena, "--agent");
    const text = commands.text(arena, shell.kind, argv.items);
    const ended = try session.command(where, text);
    check(ended.code == scenario.exit, scenario.name, text, ended);
    var offered: std.ArrayList(Harvested) = .empty;
    try harvest(ended.stdout, program, &offered);
    try harvest(ended.stderr, program, &offered);
    try harvestReports(where, &offered);
    check(offered.items.len > 0 or mode == .console, "it offers a command", scenario.name, ended);
    var done: std.StringHashMapUnmanaged(void) = .empty;
    for (offered.items) |one| {
        try shown.append(arena, .{ .scenario = scenario.name, .mode = mode, .label = one.label, .text = one.text });
        if ((try done.getOrPut(arena, one.text)).found_existing) continue;
        if (verify) |list| if (std.mem.eql(u8, one.label, "verify_fix")) try list.append(arena, one.text);
        if (try ranBefore(one.text, scenario.anywhere)) continue;
        const expected = for (scenario.exits) |exit| {
            if (std.mem.startsWith(u8, exit[0], one.label) and contains(one.text, std.mem.trimStart(u8, exit[0][one.label.len..], " "))) break exit[1];
        } else 0;
        // The scenario ran this very command, and what came since is not
        // expected to change how it ends.
        if (std.mem.eql(u8, one.text, text) and expected == ended.code) {
            ran += 1;
            continue;
        }
        _ = try runOffered(one.text, if (scenario.anywhere) try emptyDirectory() else where, expected, try std.fmt.allocPrint(arena, "{s}, {t}: {s}", .{ scenario.name, mode, one.label }));
    }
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

fn isFinding(database: db.Database, target_id: i64, witness: ?i64) !bool {
    const found = try database.prepare("SELECT 1 FROM fuzz_findings WHERE (witness_id=?1 OR minimized_witness_id=?1) AND target_id=?2");
    defer found.finalize();
    try found.bindInt(1, witness orelse return false);
    try found.bindInt(2, target_id);
    return try found.step() == .row;
}

/// Run every command that the dashboard shows for a recording.
fn runRows(recording: Recording) !void {
    const path = recordings.get(recording);
    const executable = programs.get(suites.get(recording)[0]);
    const database = try db.Database.openReadOnly(path);
    defer database.close();
    const targets = try database.prepare("SELECT target_id,name,kind,status FROM targets ORDER BY target_id");
    defer targets.finalize();
    while (try targets.step() == .row) {
        const target_id = targets.column(0).integer;
        const name = try arena.dupe(u8, targets.column(1).text);
        const status = try arena.dupe(u8, targets.column(3).text);
        for (try recorded.rows(arena, database, target_id, .{ .database_path = path, .executable = executable, .shells = &.{shell.kind} })) |row| {
            // The costly inputs of `growth` are more of those of `costs`, and
            // `verify_fix` runs the slow benchmark again.
            if (recording == .growth and row.subject_kind == .frontier) continue;
            if (recording == .benchmarks and std.mem.eql(u8, name, "slow sum")) continue;
            const none: Ended = .{ .code = 0, .stdout = "", .stderr = "" };
            check(try namesSubject(row, name), "an offered command names its subject", row.text, none);
            const label = try std.fmt.allocPrint(arena, "{t}: {s}", .{ row.subject_kind, row.label });
            try shown.append(arena, .{ .scenario = sites.recording, .mode = .agent, .label = label, .text = row.text });
            const expected: u8 = switch (row.action) {
                // An example that is a finding fails again too.
                .replay => @intFromBool(row.subject_kind == .finding or try isFinding(database, target_id, row.witness_id)),
                .rerun => @intFromBool(!std.mem.eql(u8, status, "verified")),
                .show, .minimize, .retain => 0,
            };
            const ended = try runOffered(row.text, try emptyDirectory(), expected, try std.fmt.allocPrint(arena, "{s}: {s}", .{ name, label }));
            if (row.action == .retain or row.action == .minimize) check(contains(ended.stdout, ".roc-star/") or contains(ended.stderr, ".roc-star/"), "it says where the file is", row.text, ended);
        }
    }
}

const Made = struct { recording: Recording, ended: Ended };

fn record(recording: Recording) !Made {
    const program, const wanted = suites.get(recording);
    const path = recordings.get(recording);
    const arguments = try arena.alloc([]const u8, wanted.len);
    for (wanted, arguments) |argument, *copy| copy.* = try argumentOf(argument);
    return .{ .recording = recording, .ended = try run(root, try std.mem.concat(arena, []const u8, &.{ &.{ programs.get(program), "suite", try std.fmt.allocPrint(arena, "--db={s}", .{path}) }, arguments })) };
}

fn recordAlone(recording: Recording, out: *(anyerror!Made)) void {
    out.* = record(recording);
}

/// Make the recordings that every shell reads. The benchmarks take as long as
/// all others together, so they run beside them.
fn recordAll() !void {
    var made: std.ArrayList(Made) = .empty;
    var slow: anyerror!Made = undefined;
    const beside = try std.Thread.spawn(.{}, recordAlone, .{ .benchmarks, &slow });
    for (std.enums.values(Recording)) |recording| if (recording != .benchmarks) try made.append(arena, try record(recording));
    beside.join();
    try made.append(arena, try slow);
    // Under each failed target is the reason, which names what broke.
    var reasons: std.ArrayList(u8) = .empty;
    for (made.items) |one| {
        const passes = switch (one.recording) {
            .costs, .allowed, .profile, .mutants => true,
            else => false,
        };
        check(one.ended.code == @intFromBool(!passes), "a suite to record", @tagName(one.recording), one.ended);
        // A growth limit is short enough to be on the target's own line.
        if (one.recording == .benchmarks) check(contains(one.ended.stdout, "over the declared Linear limit"), "the suite says why a target failed", "slow sum", one.ended);
        var printed = std.mem.splitScalar(u8, one.ended.stdout, '\n');
        while (printed.next()) |line| if (std.mem.startsWith(u8, line, "    ")) try reasons.print(arena, "{s}\n", .{line});
    }
    for ([_][]const u8{ "the text is too long", "budget of 3", "adding past the end", "never reaches four", "say \"hi\"" }) |cause| {
        check(contains(reasons.items, cause), "the suite says why a target failed", cause, .{ .code = 1, .stdout = reasons.items, .stderr = "" });
    }
}

/// Start this program again for every shell of this host, all at once.
fn eachShell(args: []const [:0]const u8, comptime mode: []const u8) !void {
    var children: [shells.len]std.process.Child = undefined;
    for (shells, &children) |one, *child| {
        const argv = try arena.alloc([]const u8, args.len);
        for (args, argv) |argument, *copy| copy.* = argument;
        argv[1] = try std.fmt.allocPrint(arena, mode ++ "{t}", .{one.kind});
        child.* = try std.process.spawn(io, .{ .argv = argv, .stdin = .ignore });
    }
    for (&children) |*child| if (!(try child.wait(io)).success()) {
        failures += 1;
    };
}

/// Copy the programs to a folder that needs quoting. The recordings name them,
/// and so do the commands that a report offers.
fn placePrograms(args: []const [:0]const u8, places: []const usize) !void {
    for (std.enums.values(Program)[0..places.len], places) |program, index| {
        try std.Io.Dir.cwd().copyFile(args[index], std.Io.Dir.cwd(), programs.get(program), io, .{ .permissions = .executable_file });
    }
}

pub fn main(init: std.process.Init) !void {
    arena = init.arena.allocator();
    io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    try sites.verify(arena);
    const problems = try sites.unlisted(arena, io);
    for (problems) |problem| std.debug.print("{s}\n", .{problem});
    if (problems.len > 0) {
        std.debug.print("Each place that offers a command needs a scenario in tests/native/offered_commands.zig and an entry in tests/native/offer_sites.zig\n", .{});
        std.process.exit(1);
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "sites")) return;
    if (args.len != 10) return error.ExpectedShellsAndPrograms;
    var map = try init.environ_map.clone(arena);
    // Each command below says itself whether it is for an agent.
    _ = map.swapRemove("ROC_STAR_AGENT");
    // An offered `roc build` finds the compiler under test.
    const roc = args[9];
    if (std.fs.path.dirname(roc)) |folder| try map.put("PATH", try std.fmt.allocPrint(arena, "{s}{c}{s}", .{ folder, std.fs.path.delimiter, map.get("PATH") orelse "" }));
    environ = &map;

    const cwd = std.Io.Dir.cwd();
    const shared = try std.fs.path.join(arena, &.{ try std.process.currentPathAlloc(io, arena), ".tmp", "offered-commands" });
    const folder = try std.fs.path.join(arena, &.{ shared, "it's a $folder" });
    for (std.enums.values(Recording)) |recording| {
        recordings.set(recording, try std.fs.path.joinZ(arena, &.{ folder, try std.fmt.allocPrint(arena, "a recording of {t}.sqlite", .{recording}) }));
    }
    for (std.enums.values(Program)) |program| {
        programs.set(program, try std.fs.path.join(arena, &.{ folder, try std.fmt.allocPrint(arena, "the {t}{s}", .{ program, if (windows) ".exe" else "" }) }));
    }
    if (std.mem.eql(u8, args[1], "shells")) {
        root = shared;
        cwd.deleteTree(io, root) catch {};
        try cwd.createDirPath(io, folder);
        try placePrograms(args, &.{ 2, 4, 6, 8 });
        try recordAll();
        try eachShell(args, "");
        if (failures != 0) std.process.exit(1);
        // The programs without their bugs take the place of the others, and
        // the commands that verify a fix then pass.
        try placePrograms(args, &.{ 3, 5, 7 });
        try eachShell(args, "fixed-");
        if (failures != 0) std.process.exit(1);
        return cwd.deleteTree(io, root);
    }
    const fixed = std.mem.startsWith(u8, args[1], "fixed-");
    shell = for (shells) |one| {
        if (std.mem.eql(u8, args[1][if (fixed) "fixed-".len else 0..], @tagName(one.kind))) break one;
    } else return error.UnknownShell;
    root = try std.fs.path.join(arena, &.{ shared, args[1] });
    try cwd.createDirPath(io, root);
    const to_verify = try std.fmt.allocPrint(arena, "{s}/verify-{t}", .{ shared, shell.kind });
    if (fixed) {
        var lines = std.mem.tokenizeScalar(u8, try cwd.readFileAlloc(io, to_verify, arena, .limited(1 << 20)), '\n');
        while (lines.next()) |text| {
            const ended = try runOffered(text, try emptyDirectory(), 0, "verify_fix on the fixed program");
            check(!contains(ended.stdout, "failed"), "verify_fix says that it passed", text, ended);
        }
        try session.end();
        if (ran < 8) {
            failures += 1;
            std.debug.print("FAILED: only {d} verify_fix commands were offered\n", .{ran});
        }
        if (failures != 0) std.process.exit(1);
        return std.debug.print("{t}: {d} verify_fix commands failed before the fix and passed after it\n", .{ shell.kind, ran });
    }
    for (std.enums.values(Recording)) |recording| try runRows(recording);

    var verify: std.ArrayList([]const u8) = .empty;
    for (scenarios) |scenario| for (scenario.modes) |mode| {
        const keep = std.mem.eql(u8, scenario.name, sites.failures_report) or std.mem.eql(u8, scenario.name, models_report) or std.mem.eql(u8, scenario.name, growth_report);
        try play(scenario, mode, if (keep) &verify else null);
    };
    for (suite_advice.all) |one| if (one.arguments.len > 0) {
        const text = commands.text(arena, shell.kind, try std.mem.concat(arena, []const u8, &.{ &.{programs.get(.bugs)}, one.arguments }));
        const ended = try runOffered(text, try emptyDirectory(), 0, one.text);
        check(ended.stdout.len > 0, one.text, text, ended);
    };
    for (sites.all) |site| {
        for (shown.items) |one| {
            if (one.mode == site.mode and std.mem.eql(u8, one.scenario, site.scenario) and std.mem.eql(u8, one.label, site.label) and contains(one.text, site.has)) break;
        } else {
            failures += 1;
            std.debug.print("FAILED: no command `{s}` was offered after \"{s}\" ({t}), so {s} {s} was not checked\n", .{ site.label, site.scenario, site.mode, site.file, site.function });
        }
    }

    if (shell.kind == .sh) try snippet(programs.get(.models), recordings.get(.models), roc, "tests/targets/fixtures/offeredModels.roc");

    try session.end();
    if (failures != 0) std.process.exit(1);
    try cwd.writeFile(io, .{ .sub_path = to_verify, .data = try std.mem.join(arena, "\n", verify.items) });
    std.debug.print("{t}: {d} offered commands ran, {d} of them with a short limit added\n", .{ shell.kind, ran, shortened });
}

/// The agent report's Roc test compiles once its one placeholder is filled
/// in, fails on the machine with the bug, and passes on the fixed one.
fn snippet(program: []const u8, path: []const u8, roc: []const u8, source: []const u8) !void {
    const report = try run(root, &.{ program, "report", path, "--agent" });
    check(report.code == 0 and !contains(report.stdout, "TARGET"), "the agent report", path, report);
    var lines = std.mem.splitScalar(u8, report.stdout, '\n');
    const line = while (lines.next()) |line| {
        if (contains(line, "expect Model.replay(your_machine,")) break std.mem.trim(u8, line, " \r");
    } else return check(false, "the agent report offers a test", path, report);
    const filled = try std.mem.replaceOwned(u8, arena, line, "your_machine", "counter");
    const cwd = std.Io.Dir.cwd();
    const text = try cwd.readFileAlloc(io, source, arena, .limited(1 << 20));
    const copy = try std.fmt.allocPrint(arena, "{s}/offeredModelsSnippet.roc", .{std.fs.path.dirname(source).?});
    const whole = try std.fs.path.resolve(arena, &.{ try std.process.currentPathAlloc(io, arena), copy });
    defer cwd.deleteFile(io, copy) catch {};
    for ([_][]const u8{ "broken = Bool.True", "broken = Bool.False" }, [_]bool{ true, false }) |setting, broken| {
        const program_text = try std.mem.replaceOwned(u8, arena, text, "broken = Bool.True", setting);
        try cwd.writeFile(io, .{ .sub_path = copy, .data = try std.fmt.allocPrint(arena, "{s}\n{s}\n", .{ program_text, filled }) });
        const tested = try run(root, &.{ roc, "test", whole });
        const failed = contains(tested.stdout, "Model.replay") or contains(tested.stderr, "Model.replay");
        check(if (broken) tested.code != 0 and failed else tested.code == 0, "the test in the agent report", filled, tested);
    }
}
