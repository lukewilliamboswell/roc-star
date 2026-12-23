//! Build quality_runner_fixture first, then run this executable with its path.
//! Exercises the public CLI through real execs, crash signals and hard deadlines.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

const is_windows = builtin.os.tag == .windows;
extern "c" fn _getpid() c_int;
extern "kernel32" fn CreateHardLinkA([*:0]const u8, [*:0]const u8, ?*anyopaque) callconv(.winapi) c_int;

fn getpid() c_int {
    return if (is_windows) _getpid() else std.c.getpid();
}

const Suite = struct {
    allocator: Allocator,
    io: std.Io,
    fixture: []const u8,
    root: []const u8,
    environ: *const std.process.Environ.Map,

    fn path(self: Suite, relative: []const u8) ![]const u8 {
        return std.fs.path.join(self.allocator, &.{ self.root, relative });
    }

    fn read(self: Suite, relative: []const u8) ![]const u8 {
        return std.Io.Dir.cwd().readFileAlloc(self.io, try self.path(relative), self.allocator, .limited(32 * 1024 * 1024));
    }

    fn run(self: Suite, label: []const u8, arguments: []const []const u8, mode: []const u8, expected_exit: u8) !std.json.Value {
        var environ = try self.environ.clone(self.allocator);
        try environ.put("ROCSTAR_FIXTURE_CASE", mode);
        try environ.put("ROCSTAR_FIXTURE_COUNT", try self.path("calls.txt"));
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(self.allocator, self.fixture);
        try argv.appendSlice(self.allocator, arguments);
        try argv.append(self.allocator, try std.fmt.allocPrint(self.allocator, "--report-dir={s}", .{try self.path(label)}));
        const result = try std.process.run(self.allocator, self.io, .{ .argv = argv.items, .cwd = .{ .path = self.root }, .environ_map = &environ, .timeout = .{ .duration = .{ .raw = .fromSeconds(120), .clock = .awake } } });
        if (result.term != .exited or result.term.exited != expected_exit) {
            std.debug.print("{s}: unexpected termination {any}; stdout={s}; stderr={s}\n", .{ label, result.term, result.stdout, result.stderr });
            return error.UnexpectedExitStatus;
        }
        const report_path = try std.fmt.allocPrint(self.allocator, "{s}/report.json", .{label});
        const report = try std.json.parseFromSlice(std.json.Value, self.allocator, try self.read(report_path), .{});
        const measures = arguments.len > 0 and std.mem.eql(u8, arguments[0], "measure");
        if (!measures) try self.expectVerdict(report.value, result.stdout);
        return report.value;
    }

    /// `check`, `run` and `replay` say on stdout the outcome that the report
    /// holds, and no other command says anything there.
    fn expectVerdict(self: Suite, report: std.json.Value, stdout: []const u8) !void {
        const command_name = (try field(report, "command")).string;
        const judges = for ([_][]const u8{ "check", "run", "replay" }) |one| {
            if (std.mem.eql(u8, one, command_name)) break true;
        } else false;
        if (!judges) return std.testing.expectEqualStrings("", stdout);
        const outcome = (try field(report, "outcome")).string;
        const words = [_][2][]const u8{ .{ "passed", "passed" }, .{ "inconclusive", "inconclusive" }, .{ "infrastructure_error", "error" } };
        const word = for (words) |pair| {
            if (std.mem.eql(u8, pair[0], outcome)) break pair[1];
        } else "failed";
        const nothing = std.mem.eql(u8, outcome, "nothing_to_check");
        const line = if (nothing) "NIL targets to check\n" else try std.fmt.allocPrint(self.allocator, "{s}: {s}\n", .{ (try field(report, "target")).string, word });
        if (std.mem.eql(u8, word, "passed")) return std.testing.expectEqualStrings(line, stdout);
        try std.testing.expectStringStartsWith(stdout, line);
        // A reason follows, and nothing that differs from run to run.
        try std.testing.expect(stdout.len > line.len + 3);
        for ([_][]const u8{ self.root, ".roc-star", " ms", "roc-star:" }) |unstable| try std.testing.expect(std.mem.indexOf(u8, stdout, unstable) == null);
    }

    /// A campaign command's console output (stderr) or, with `--agent`, its
    /// report (stdout).
    fn console(self: Suite, label: []const u8, arguments: []const []const u8, mode: []const u8, expected_exit: u8) ![]const u8 {
        var environ = try self.environ.clone(self.allocator);
        try environ.put("ROCSTAR_FIXTURE_CASE", mode);
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(self.allocator, self.fixture);
        try argv.appendSlice(self.allocator, arguments);
        try argv.append(self.allocator, try std.fmt.allocPrint(self.allocator, "--report-dir={s}", .{try self.path(label)}));
        const result = try std.process.run(self.allocator, self.io, .{ .argv = argv.items, .cwd = .{ .path = self.root }, .environ_map = &environ, .timeout = .{ .duration = .{ .raw = .fromSeconds(120), .clock = .awake } } });
        if (result.term != .exited or result.term.exited != expected_exit) {
            std.debug.print("{s}: unexpected termination {any}; stdout={s}; stderr={s}\n", .{ label, result.term, result.stdout, result.stderr });
            return error.UnexpectedExitStatus;
        }
        for (arguments) |argument| if (std.mem.eql(u8, argument, "--agent")) return result.stdout;
        return result.stderr;
    }

    /// End a campaign from outside while its worker runs an input that does
    /// not return. The worker, which has a process group of its own, must go
    /// too, also when the campaign is killed and can do nothing itself.
    fn leavesNoWorker(self: Suite, signal: std.c.SIG) !void {
        const label = try std.fmt.allocPrint(self.allocator, "ended-{s}", .{@tagName(signal)});
        const pid_path = try self.path(try std.fmt.allocPrint(self.allocator, "{s}.pid", .{label}));
        var environ = try self.environ.clone(self.allocator);
        try environ.put("ROCSTAR_FIXTURE_CASE", "explore-hang");
        try environ.put("ROCSTAR_FIXTURE_PID", pid_path);
        var campaign = try std.process.spawn(self.io, .{
            .argv = &.{ self.fixture, "run", "--time=60", "--timeout=30", try std.fmt.allocPrint(self.allocator, "--report-dir={s}", .{try self.path(label)}) },
            .cwd = .{ .path = self.root },
            .environ_map = &environ,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        const worker = for (0..1000) |_| {
            pause();
            const text = std.Io.Dir.cwd().readFileAlloc(self.io, pid_path, self.allocator, .limited(32)) catch continue;
            if (std.mem.endsWith(u8, text, "\n")) break try std.fmt.parseInt(std.c.pid_t, text[0 .. text.len - 1], 10);
        } else return error.WorkerDidNotStart;
        try std.testing.expectEqual(0, std.c.kill(campaign.id.?, signal));
        const ended = try campaign.wait(self.io);
        if (signal == .INT or signal == .TERM) {
            try std.testing.expect(ended == .exited and ended.exited == 130);
        } else {
            try std.testing.expect(ended == .signal and ended.signal == signal);
        }
        for (0..500) |_| {
            if (std.c.kill(worker, @fromBackingInt(@intCast(0))) != 0) return;
            pause();
        }
        std.debug.print("{s} left the worker {d} running\n", .{ @tagName(signal), worker });
        _ = std.c.kill(worker, .KILL);
        return error.WorkerLeftRunning;
    }

    /// The memory shared with a worker is a file of some megabytes. By now
    /// checks, campaigns and replays have passed, failed, timed out and been
    /// ended from outside, and none of them may have left one.
    fn leavesNoScratch(self: Suite) !void {
        var root = try std.Io.Dir.cwd().openDir(self.io, self.root, .{ .iterate = true });
        defer root.close(self.io);
        var walker = try root.walk(self.allocator);
        defer walker.deinit();
        var left: usize = 0;
        while (try walker.next(self.io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".shared")) continue;
            std.debug.print("scratch file left: {s}\n", .{entry.path});
            left += 1;
        }
        try std.testing.expectEqual(0, left);
    }

    /// The input gets a small share of one processor here, so it takes far
    /// longer on the clock than the limit. Only the work it does may count.
    /// The other processors stay free for the rest of the machine.
    fn judgesUnderLoad(self: Suite) !void {
        const before = OneProcessor.take();
        defer OneProcessor.release(before);
        var stop = false;
        var threads: [2]std.Thread = undefined;
        for (&threads) |*thread| thread.* = try std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, burn, .{&stop});
        defer {
            @atomicStore(bool, &stop, true, .release);
            for (threads) |thread| thread.join();
        }
        try expectString(try self.run("loaded-slow", &.{ "explore", "--runs=5", "--timeout=1" }, "explore-slow", 0), "outcome", "passed");
        const looped = try self.run("loaded-loop", &.{ "explore", "--time=60", "--timeout=1" }, "explore-loop", 1);
        try expectString(looped, "outcome", "finding");
        try expectString(try field(looped, "exploration"), "finding_kind", "timeout");
    }

    /// Holds this process, and those it starts, to one processor. macOS has
    /// no such call, and the test runs there without the load.
    const OneProcessor = struct {
        const windows = builtin.os.tag == .windows;
        const linux = builtin.os.tag == .linux;
        const Set = if (linux) std.os.linux.cpu_set_t else usize;
        extern "kernel32" fn GetCurrentProcess() callconv(.winapi) *anyopaque;
        extern "kernel32" fn GetProcessAffinityMask(*anyopaque, *usize, *usize) callconv(.winapi) c_int;
        extern "kernel32" fn SetProcessAffinityMask(*anyopaque, usize) callconv(.winapi) c_int;

        fn take() Set {
            var before: Set = std.mem.zeroes(Set);
            if (windows) {
                var system: usize = 0;
                std.debug.assert(GetProcessAffinityMask(GetCurrentProcess(), &before, &system) != 0);
                release(before & (~before +% 1));
            } else if (linux) {
                std.debug.assert(std.os.linux.sched_getaffinity(0, @sizeOf(Set), &before) == 0);
                var one = std.mem.zeroes(Set);
                for (before, &one) |word, *only| if (word != 0) {
                    only.* = word & (~word +% 1);
                    break;
                };
                release(one);
            }
            return before;
        }

        fn release(set: Set) void {
            if (windows) std.debug.assert(SetProcessAffinityMask(GetCurrentProcess(), set) != 0);
            if (linux) std.os.linux.sched_setaffinity(0, &set) catch unreachable;
        }
    };

    fn burn(stop: *const bool) void {
        var turns: u64 = 0;
        while (!@atomicLoad(bool, stop, .acquire)) turns +%= 1;
        std.mem.doNotOptimizeAway(turns);
    }

    fn pause() void {
        _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 10 * std.time.ns_per_ms }, null);
    }

    fn expectBaselineUnchanged(self: Suite, prior: []const u8) !void {
        try std.testing.expectEqualStrings(prior, try self.read("fixture_target_baseline.json"));
    }

    fn command(self: Suite, arguments: []const []const u8, mode: []const u8, expected_exit: u8) !void {
        var environ = try self.environ.clone(self.allocator);
        try environ.put("ROCSTAR_FIXTURE_CASE", mode);
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(self.allocator, self.fixture);
        try argv.appendSlice(self.allocator, arguments);
        const result = try std.process.run(self.allocator, self.io, .{ .argv = argv.items, .cwd = .{ .path = self.root }, .environ_map = &environ, .timeout = .{ .duration = .{ .raw = .fromSeconds(120), .clock = .awake } } });
        if (result.term != .exited or result.term.exited != expected_exit) {
            std.debug.print("arguments={any}; termination={any}; stdout={s}; stderr={s}\n", .{ arguments, result.term, result.stdout, result.stderr });
            return error.UnexpectedExitStatus;
        }
        try std.testing.expectEqualStrings("", result.stdout);
    }
};

fn field(value: std.json.Value, key: []const u8) !std.json.Value {
    return value.object.get(key) orelse error.MissingReportField;
}

fn expectString(value: std.json.Value, key: []const u8, expected: []const u8) !void {
    const actual = try field(value, key);
    try std.testing.expectEqualStrings(expected, actual.string);
}

/// A report object has exactly the properties the published schema lists for
/// it, and every one the schema requires.
fn expectSchemaShape(definition: std.json.Value, value: std.json.Value) !void {
    const properties = (try field(definition, "properties")).object;
    var keys = value.object.iterator();
    while (keys.next()) |entry| if (properties.get(entry.key_ptr.*) == null) {
        std.debug.print("report property {s} is not in the schema\n", .{entry.key_ptr.*});
        return error.UndocumentedReportProperty;
    };
    for ((try field(definition, "required")).array.items) |name| if (value.object.get(name.string) == null) {
        std.debug.print("schema property {s} is missing from the report\n", .{name.string});
        return error.MissingReportProperty;
    };
}

fn assertFreshCalls(bytes: []const u8, count: usize) !void {
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    var pids: [128][]const u8 = undefined;
    var index: usize = 0;
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.InvalidInvocationRecord;
        const pid = line[0..colon];
        for (pids[0..index]) |other| try std.testing.expect(!std.mem.eql(u8, pid, other));
        pids[index] = pid;
        index += 1;
    }
    try std.testing.expectEqual(count, index);
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);
    if (args.len != 2) return error.ExpectedFixtureExecutablePath;
    const fixture = try std.Io.Dir.cwd().realPathFileAlloc(init.io, args[1], allocator);
    const cwd = try std.process.currentPathAlloc(init.io, allocator);
    const root = try std.fmt.allocPrint(allocator, "{s}/.zig-cache/quality-runner-{d}", .{ cwd, getpid() });
    try std.Io.Dir.createDirPath(.cwd(), init.io, root);
    defer std.Io.Dir.cwd().deleteTree(init.io, root) catch {};
    const suite = Suite{ .allocator = allocator, .io = init.io, .fixture = fixture, .root = root, .environ = init.environ_map };

    const unbaselined = try suite.run("unbaselined", &.{"check"}, "", 0);
    try expectString(unbaselined, "metric_version", "roc-star-allocations/1");
    const default_configuration = try field(unbaselined, "configuration");
    try std.testing.expect((try field(default_configuration, "leak_detection")).bool);
    try std.testing.expectEqual(@as(i64, 10_000), (try field(default_configuration, "invocation_deadline_ms")).integer);
    try std.testing.expect((try field(default_configuration, "campaign_deadline_ms")) == .null);
    try expectString(unbaselined, "baseline_status", "unbaselined");
    try assertFreshCalls(try suite.read("calls.txt"), 2);
    const accepted = try suite.run("accepted", &.{"accept"}, "", 0);
    try expectString(accepted, "baseline_status", "accepted");
    try assertFreshCalls(try suite.read("calls.txt"), 4);
    const baseline = try suite.read("fixture_target_baseline.json");
    const matched = try suite.run("matched", &.{"check"}, "", 0);
    try expectString(matched, "baseline_status", "matched");
    try assertFreshCalls(try suite.read("calls.txt"), 6);
    const write_failure = try suite.run("report-write-failure", &.{"accept"}, "report-write-failure", 2);
    try expectString(write_failure, "baseline_status", "write_failed");
    try suite.expectBaselineUnchanged(baseline);
    for ([_][]const u8{ "prepare-crash", "prepare-timeout" }) |mode| {
        const prepared_failure = try suite.run(mode, &.{ "accept", "--timeout=1" }, mode, 2);
        try expectString(prepared_failure, "outcome", "infrastructure_error");
        try expectString(try field(prepared_failure, "exploration"), "skipped_reason", "example_preparation_failed");
        try std.testing.expectEqual(@as(usize, 0), (try field(prepared_failure, "examples")).array.items.len);
        try suite.expectBaselineUnchanged(baseline);
    }

    // The accepted values are ceilings. A value above one is a finding that
    // stops the campaign before exploration.
    for ([_][]const u8{ "check", "run" }) |command| {
        const label = try std.fmt.allocPrint(allocator, "exceeded-{s}", .{command});
        const exceeded = try suite.run(label, &.{ command, "--runs=5" }, "increase", 1);
        try expectString(exceeded, "outcome", "finding");
        try expectString(exceeded, "baseline_status", "exceeded");
        const comparison = try field(exceeded, "baseline_comparison");
        const above = (try field(comparison, "exceeded")).array.items;
        try std.testing.expectEqual(@as(usize, 2), above.len);
        try expectString(above[0], "example", "first");
        try expectString(above[0], "region", "$property");
        try expectString(above[0], "statistic", "allocs");
        try std.testing.expectEqual(@as(i64, 2), (try field(above[0], "accepted")).integer);
        try std.testing.expectEqual(@as(i64, 3), (try field(above[0], "observed")).integer);
        try expectString(comparison, "next_command", "TARGET accept --allow-increase");
        if (std.mem.eql(u8, command, "run")) try expectString(try field(exceeded, "exploration"), "skipped_reason", "baseline_exceeded");
        try suite.expectBaselineUnchanged(baseline);
    }
    const exceeded_console = try suite.console("exceeded-console", &.{"check"}, "increase", 1);
    try expectContains(exceeded_console, "fixture_target: finding; baseline exceeded;");
    try expectContains(exceeded_console, "Above the baseline (2 values):\n  first: $property allocs 3, accepted 2\n  second: $property allocs 3, accepted 2\n");
    try expectContains(exceeded_console, "If the increase is intended, raise the baseline: TARGET accept --allow-increase\n");
    // A value below its ceiling is an improvement: it passes, exploration runs,
    // and the report names the accept that tightens the baseline.
    for ([_][]const u8{ "check", "run" }) |command| {
        const label = try std.fmt.allocPrint(allocator, "improved-{s}", .{command});
        const improved = try suite.run(label, &.{ command, "--runs=5" }, "reduction", 0);
        try expectString(improved, "outcome", "passed");
        try expectString(improved, "baseline_status", "improved");
        const comparison = try field(improved, "baseline_comparison");
        const below = (try field(comparison, "improved")).array.items;
        try std.testing.expectEqual(@as(usize, 2), below.len);
        try expectString(below[0], "statistic", "allocs");
        try std.testing.expectEqual(@as(i64, 1), (try field(below[0], "observed")).integer);
        try expectString(comparison, "next_command", "TARGET accept");
        if (std.mem.eql(u8, command, "run")) try expectString(try field(improved, "exploration"), "status", "passed");
        try suite.expectBaselineUnchanged(baseline);
    }
    const improved_console = try suite.console("improved-console", &.{"check"}, "reduction", 0);
    try expectContains(improved_console, "Below the baseline (2 values; this does not fail the run):\n  first: $property allocs 1, accepted 2\n  second: $property allocs 1, accepted 2\nTighten the baseline: TARGET accept\n");
    const improved_agent = try suite.console("improved-agent", &.{ "check", "--agent" }, "reduction", 0);
    try expectContains(improved_agent, "verdict: passed (exit 0): 2 examples passed, 2 allocation values below the baseline");
    try expectContains(improved_agent, "- tighten the allocation baseline to 2 lower values: `TARGET accept --agent`\n  - `first`, region `$property`: allocs 1, accepted 2\n");
    // A lower value never hides a higher one.
    const traded = try suite.run("peak-trade", &.{"check"}, "peak-trade", 1);
    try expectString(traded, "baseline_status", "exceeded");
    try expectString((try field(try field(traded, "baseline_comparison"), "exceeded")).array.items[0], "statistic", "peak_live_bytes");
    // Ceilings for another input, revision or region inventory say nothing
    // about this one: the example needs fresh acceptance, and the campaign
    // stops before exploration.
    for ([_][3][]const u8{ .{ "revision", "revision", "first" }, .{ "input", "input", "first" }, .{ "regions", "regions", "first" }, .{ "added", "new", "third" } }) |case| {
        const label = try std.fmt.allocPrint(allocator, "changed-{s}", .{case[0]});
        const drift = try suite.run(label, &.{ "run", "--runs=5" }, case[0], 1);
        try expectString(drift, "outcome", "baseline_changed");
        try expectString(drift, "baseline_status", "changed");
        const changed = (try field(try field(drift, "baseline_comparison"), "changed_examples")).array.items;
        try std.testing.expectEqual(@as(usize, if (std.mem.eql(u8, case[0], "regions")) 2 else 1), changed.len);
        try expectString(changed[0], "reason", case[1]);
        try expectString(changed[0], "example", case[2]);
        const exploration = try field(drift, "exploration");
        try expectString(exploration, "status", "skipped");
        try expectString(exploration, "skipped_reason", "baseline_changed");
        try suite.expectBaselineUnchanged(baseline);
    }
    const changed_agent = try suite.console("changed-agent", &.{ "check", "--agent" }, "revision", 1);
    try expectContains(changed_agent, "verdict: baseline_changed (exit 1): 1 example needs acceptance");
    try expectContains(changed_agent, "- `first`: revision 2, accepted 1\n");
    try expectContains(changed_agent, "- record ceilings for them: `TARGET accept --agent`\n");
    // A failure of roc-star itself is named only when there is one.
    try std.testing.expect(std.mem.indexOf(u8, changed_agent, "infrastructure error") == null);

    // `accept` lowers ceilings and records changed examples by itself, and
    // refuses to raise one without --allow-increase.
    const refused = try suite.run("accept-refused", &.{"accept"}, "increase", 1);
    try expectString(refused, "outcome", "finding");
    try expectString(refused, "baseline_status", "exceeded");
    try suite.expectBaselineUnchanged(baseline);
    const refused_console = try suite.console("accept-refused-console", &.{"accept"}, "increase", 1);
    try expectContains(refused_console, "accept refused: 2 values would rise above the baseline; nothing was written:\n  first: $property allocs 3, accepted 2\n");
    try expectContains(refused_console, "To raise them, if the increase is intended: TARGET accept --allow-increase\n");
    const refused_agent = try suite.console("accept-refused-agent", &.{ "accept", "--agent" }, "increase", 1);
    try expectContains(refused_agent, "verdict: finding (exit 1): accept refused and wrote nothing; 2 allocation values would rise above the baseline, such as first: $property allocs 3, accepted 2");
    try expectContains(refused_agent, "raise the ceilings: `TARGET accept --allow-increase --agent`");
    try suite.expectBaselineUnchanged(baseline);
    try suite.command(&.{ "check", "--allow-increase" }, "", 2);
    const raised = try suite.console("accept-raised", &.{ "accept", "--allow-increase" }, "increase", 0);
    try expectContains(raised, "Raised 2 values (--allow-increase):\n  first: $property allocs 2 -> 3\n");
    const after_raise = try suite.run("after-raise", &.{"check"}, "", 0);
    try expectString(after_raise, "baseline_status", "improved");
    const tightened = try suite.console("accept-tightened", &.{"accept"}, "", 0);
    try expectContains(tightened, "Tightened 2 values:\n  first: $property allocs 3 -> 2\n");
    try suite.expectBaselineUnchanged(baseline);
    const recorded = try suite.run("accept-revision", &.{"accept"}, "revision", 0);
    try expectString(recorded, "baseline_status", "accepted");
    try expectString((try field(try field(recorded, "baseline_comparison"), "changed_examples")).array.items[0], "reason", "revision");
    _ = try suite.run("accept-restored", &.{"accept"}, "", 0);
    // Whatever a target is called, its baseline is accepted and found again.
    inline for (.{ "is it ok?", "a <b>", "say \"hi\"", "encode/decode", "json: round trip" }, .{ "is it ok%3F", "a %3Cb%3E", "say %22hi%22", "encode%2Fdecode", "json%3A round trip" }, 0..) |name, file, index| {
        const label = std.fmt.comptimePrint("named-{d}", .{index});
        try expectString(try suite.run(label ++ "-first", &.{"check"}, "name:" ++ name, 0), "baseline_status", "unbaselined");
        try expectString(try suite.run(label ++ "-accept", &.{"accept"}, "name:" ++ name, 0), "baseline_status", "accepted");
        try expectString(try suite.run(label ++ "-check", &.{"check"}, "name:" ++ name, 0), "baseline_status", "matched");
        try expectContains(try suite.read(file ++ "_baseline.json"), "\"target\"");
    }
    // A baseline accepted under a name that only Windows refuses stays in use.
    if (!is_windows) {
        const plain = try allocator.dupeSentinel(u8, try suite.path("is it ok?_baseline.json"), 0);
        const encoded = try allocator.dupeSentinel(u8, try suite.path("is it ok%3F_baseline.json"), 0);
        if (std.c.rename(encoded.ptr, plain.ptr) != 0) return error.CannotRenameBaseline;
        try expectString(try suite.run("named-plain", &.{"check"}, "name:is it ok?", 0), "baseline_status", "matched");
    }
    try suite.expectBaselineUnchanged(baseline);

    for ([_][]const u8{ "reject", "invalid", "trace", "unfinished", "crash", "timeout", "assertion", "roc-crash", "leak", "oom" }) |mode| {
        const label = try std.fmt.allocPrint(allocator, "failed-accept-{s}", .{mode});
        const rejected = try suite.run(label, &.{ "accept", "--timeout=1" }, mode, 1);
        try expectString(rejected, "baseline_status", "not_checked");
        const examples = try field(rejected, "examples");
        try std.testing.expectEqual(@as(usize, 2), examples.array.items.len);
        const kind: ?[]const u8 = if (std.mem.eql(u8, mode, "reject")) null else if (std.mem.eql(u8, mode, "invalid") or std.mem.eql(u8, mode, "unfinished")) "invalid_observation" else if (std.mem.eql(u8, mode, "trace")) "trace_violation" else if (std.mem.eql(u8, mode, "crash")) "native_crash" else if (std.mem.eql(u8, mode, "roc-crash")) "roc_crash" else mode;
        if (kind) |expected| try expectString(examples.array.items[0], "finding_kind", expected) else try std.testing.expect((try field(examples.array.items[0], "finding_kind")) == .null);
        if (std.mem.eql(u8, mode, "timeout") or std.mem.eql(u8, mode, "crash")) {
            try std.testing.expect((try field(examples.array.items[0], "metric_valid")) == .null);
            try std.testing.expect((try field(examples.array.items[0], "trace_rules_passed")) == .null);
            try std.testing.expect((try field(examples.array.items[0], "capture_complete")) == .null);
            const original = try suite.read(try std.fmt.allocPrint(allocator, "{s}/example-0-original-trace.json", .{label}));
            try std.testing.expectEqualStrings("{\"original\":17}", original);
        }
        if (std.mem.eql(u8, mode, "trace")) {
            try std.testing.expect((try field(examples.array.items[0], "metric_valid")).bool);
            try std.testing.expect(!(try field(examples.array.items[0], "trace_rules_passed")).bool);
            try std.testing.expect((try field(examples.array.items[0], "capture_complete")).bool);
        }
        try suite.expectBaselineUnchanged(baseline);
    }
    const mixed = try suite.run("mixed-failures", &.{"check"}, "mixed-failures", 1);
    const mixed_examples = try field(mixed, "examples");
    try expectString(mixed_examples.array.items[0], "finding_kind", "leak");
    try expectString(mixed_examples.array.items[1], "finding_kind", "assertion");
    const first_log = try field(mixed_examples.array.items[0], "log");
    const second_log = try field(mixed_examples.array.items[1], "log");
    try std.testing.expect((try field(second_log, "offset")).integer >= (try field(first_log, "offset")).integer + (try field(first_log, "length")).integer);

    // Diagnostic truncation is independent of metric and trace-rule validity.
    const truncated = try suite.run("truncated", &.{"check"}, "truncated", 0);
    try expectString(truncated, "baseline_status", "matched");
    const truncated_examples = try field(truncated, "examples");
    try std.testing.expect(!(try field(truncated_examples.array.items[0], "capture_complete")).bool);

    // An explicit path must not affect the default file or other profiles.
    const profile = try suite.run("profile", &.{ "accept", "--profile=optimised" }, "", 0);
    try expectString(profile, "baseline_status", "accepted");
    const multiple = try std.json.parseFromSlice(std.json.Value, allocator, try suite.read("fixture_target_baseline.json"), .{});
    try std.testing.expectEqual(@as(usize, 2), (try field(multiple.value, "entries")).array.items.len);
    const default_again = try suite.run("default-again", &.{"check"}, "", 0);
    try expectString(default_again, "baseline_status", "matched");
    const explicit = try suite.run("explicit", &.{ "accept", "--baseline=explicit.json" }, "", 0);
    try expectString(explicit, "baseline_path", "explicit.json");
    _ = try suite.read("explicit.json");

    // A full valid run checks both examples and starts one exploration worker.
    const run = try suite.run("run", &.{ "run", "--runs=5" }, "", 0);
    try expectString(run, "baseline_status", "matched");
    const campaign = try field(run, "exploration");
    try expectString(campaign, "status", "passed");
    try std.testing.expectEqual(@as(i64, 40), (try field(campaign, "coverage_counters")).integer);
    try std.testing.expectEqual(@as(i64, 1), (try field(campaign, "accepted")).integer);
    try std.testing.expectEqualStrings("one", try suite.read(".roc-star/corpus/7692c3ad3540bb803c020b3aee66cd8887123234ea0c6e7143c0add73ff431ed"));
    try std.testing.expectEqualStrings("two", try suite.read(".roc-star/corpus/3fc4ccfe745870e2c0d99f71f30ff0656c8dedd41cc1d7d3d376b0dbe685e2f3"));
    const default_run = try suite.run("default-run", &.{"--runs=5"}, "", 0);
    try expectString(default_run, "command", "run");
    try expectString(default_run, "baseline_status", "matched");
    const configured = try suite.run("configured", &.{ "run", "--time=2", "--timeout=3", "--seed=7", "--max-input-size=128", "--memory-limit=64", "--no-detect-leaks", "--detailed" }, "", 0);
    const controls = try field(configured, "configuration");
    try std.testing.expect(!(try field(controls, "leak_detection")).bool);
    try std.testing.expect((try field(controls, "detailed_capture")).bool);
    try std.testing.expectEqual(@as(i64, 3000), (try field(controls, "invocation_deadline_ms")).integer);
    try std.testing.expectEqual(@as(i64, 10_000), (try field(controls, "campaign_deadline_ms")).integer);
    try expectString(controls, "corpus", ".roc-star/corpus");
    const native_controls = try field(controls, "exploration_options");
    for ([_][]const u8{ "-max_total_time=2", "-timeout=3", "-seed=7", "-max_len=128", "-rss_limit_mb=64" }) |expected| {
        var found = false;
        for (native_controls.array.items) |argument| if (std.mem.eql(u8, argument.string, expected)) {
            found = true;
        };
        try std.testing.expect(found);
    }
    // Exercise the supervised input bound through a captured finding and its
    // follow-up commands. Use bytes near both ends to catch partial copies.
    const large_input = try allocator.alloc(u8, 2 * 1024 * 1024);
    @memset(large_input, 0x5a);
    large_input[large_input.len - 1] = 0x7f;
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = try suite.path("large-input.bin"), .data = large_input });
    const large_finding = try suite.run("large-finding", &.{ "explore", "--runs=1", "--max-input-size=2097152" }, "large-input-crash", 1);
    try expectString(large_finding, "outcome", "finding");
    const large_exploration = try field(large_finding, "exploration");
    try std.testing.expect((try field(large_exploration, "original_input_complete")).bool);
    try std.testing.expectEqual(@as(i64, @intCast(large_input.len)), (try field(large_exploration, "original_input_length")).integer);
    try std.testing.expectEqualSlices(u8, large_input, try suite.read("large-finding/original-input.bin"));
    const large_replay = try suite.run("large-replay", &.{ "replay", "large-finding/original-input.bin" }, "", 0);
    try expectString(large_replay, "outcome", "passed");
    try std.testing.expectEqualSlices(u8, large_input, try suite.read("large-replay/example-0.bin"));
    try suite.command(&.{ "minimize", "large-finding/original-input.bin", "large-minimum.bin", "--time=1" }, "", 0);
    try std.testing.expectEqualSlices(u8, large_input, try suite.read("large-minimum.bin"));
    try suite.command(&.{ "explore", "--runs=1", "--max-input-size=2097153" }, "", 2);

    const rejection = try suite.run("all-rejected", &.{ "run", "--runs=5" }, "all-rejected", 1);
    try expectString(rejection, "outcome", "inconclusive");
    const rejected_campaign = try field(rejection, "exploration");
    try std.testing.expectEqual(@as(i64, 1), (try field(rejected_campaign, "attempted")).integer);
    try std.testing.expectEqual(@as(i64, 0), (try field(rejected_campaign, "accepted")).integer);
    try std.testing.expectEqual(@as(i64, 1), (try field(rejected_campaign, "rejected")).integer);
    // A campaign that libFuzzer could not guide is no evidence that a property
    // holds: it never passes, and it says which build would be guided.
    inline for (.{ "no-counters", "unread-counters" }) |mode| {
        const blind = try suite.run(mode, &.{ "run", "--runs=5" }, mode, 1);
        try expectString(blind, "outcome", "inconclusive");
        const search = try field(blind, "exploration");
        try expectString(search, "status", "inconclusive");
        try std.testing.expectEqual(@as(i64, 1), (try field(search, "accepted")).integer);
        try std.testing.expectEqual(@as(i64, 0), (try field(search, "coverage_counters")).integer);
        try expectContains((try field(blind, "error_message")).string, "without coverage feedback");
        const said = try suite.console(mode ++ "-console", &.{ "explore", "--runs=5" }, mode, 1);
        try expectContains(said, if (std.mem.eql(u8, mode, "no-counters")) "build the target with `roc build --fuzz`" else "libFuzzer did not read the coverage counters");
        const told = try suite.console(mode ++ "-agent", &.{ "explore", "--runs=5", "--agent" }, mode, 1);
        try expectContains(told, "verdict: inconclusive (exit 1): exploration ran without coverage feedback");
        try expectContains(told, "trust: degraded (no_coverage_feedback)");
    }
    // What a blind campaign finds is still a finding.
    try expectString(try suite.run("unread-crash", &.{ "explore", "--runs=5" }, "unread-crash", 1), "outcome", "finding");
    // A growth limit that the search could not judge is not a limit that holds.
    _ = try suite.run("growth-judged", &.{ "run", "--runs=5", "--max-growth=allocs:1" }, "growth-judged", 0);
    for ([_][2][]const u8{ .{ "growth-poor-fit", "too few sizes of input" }, .{ "growth-cut-short", "did not reach its end" } }) |case| {
        for ([_][]const u8{ "run", "explore" }) |command| {
            const label = try std.fmt.allocPrint(allocator, "{s}-{s}", .{ case[0], command });
            const unjudged = try suite.run(label, &.{ command, "--runs=5", "--max-growth=allocs:1" }, case[0], 1);
            try expectString(unjudged, "outcome", "inconclusive");
            try expectString(try field(unjudged, "exploration"), "status", "inconclusive");
            try expectContains((try field(unjudged, "error_message")).string, "the growth limit on allocs was not judged");
            try expectContains((try field(unjudged, "error_message")).string, case[1]);
        }
        const told = try suite.console(try std.fmt.allocPrint(allocator, "{s}-agent", .{case[0]}), &.{ "run", "--runs=5", "--max-growth=allocs:1", "--agent" }, case[0], 1);
        try expectContains(told, "verdict: inconclusive (exit 1): the growth limit on allocs was not judged");
    }
    // `check` cannot judge a growth limit. That takes away a pass, and never a
    // failure that an example showed.
    try expectString(try suite.run("growth-check", &.{ "check", "--max-growth=allocs:1" }, "", 1), "outcome", "inconclusive");
    try expectString(try suite.run("growth-check-failing", &.{ "check", "--max-growth=allocs:1" }, "assertion", 1), "outcome", "finding");
    // Many inputs break a growth limit together, so no replay is offered.
    const grown = try suite.console("growth-exceeded", &.{ "run", "--runs=5", "--max-growth=allocs:1", "--agent" }, "growth-exceeded", 1);
    try expectContains(grown, "- reproduce: many inputs broke this limit together");
    try std.testing.expect(std.mem.indexOf(u8, grown, "TARGET replay ") == null and std.mem.indexOf(u8, grown, "fixture.exe' replay ") == null);
    // Only the memory that an input held itself is evidence against it.
    const memory = try suite.console("explore-memory", &.{ "run", "--runs=5", "--memory-limit=64", "--agent" }, "explore-memory", 1);
    try expectContains(memory, "### 1. exploration: oom");
    try expectContains(memory, "--memory-limit=64 --agent");
    const innocent = try suite.run("explore-memory-unclear", &.{ "run", "--runs=5", "--memory-limit=64" }, "explore-memory-unclear", 1);
    try expectString(innocent, "outcome", "inconclusive");
    try expectContains((try field(innocent, "error_message")).string, "held at most 3 MiB of it");
    try std.testing.expect((try field(try field(innocent, "exploration"), "finding_kind")) == .null);
    // Ctrl-C ends the command as it ends a suite, with what was checked.
    const interrupted = try suite.run("explore-interrupted", &.{"run"}, "explore-interrupted", 130);
    try expectString(interrupted, "outcome", "inconclusive");
    try expectContains((try field(interrupted, "error_message")).string, "it was interrupted");
    for ((try field(interrupted, "examples")).array.items) |example| try expectString(example, "outcome", "passed");
    // What ended a run from outside is no finding against the program, and no
    // pass either: the input that was running is only a lead.
    for ([_][]const u8{ "check", "run" }) |command| {
        const stopped = try suite.run(try std.fmt.allocPrint(allocator, "stopped-{s}", .{command}), &.{command}, "stopped", 1);
        try expectString(stopped, "outcome", "inconclusive");
        try expectContains((try field(stopped, "error_message")).string, "something outside stopped the run");
        const first = (try field(stopped, "examples")).array.items[0];
        try expectString(first, "outcome", "stopped");
        try std.testing.expect((try field(first, "finding_kind")) == .null);
        const broken = try suite.run(try std.fmt.allocPrint(allocator, "host-error-{s}", .{command}), &.{command}, "host-error", 2);
        try expectString(broken, "outcome", "infrastructure_error");
        try expectContains((try field(broken, "error_message")).string, "the host could not go on");
    }
    try expectString(try suite.run("stopped-replay", &.{ "replay", "run/example-0.bin" }, "stopped", 1), "outcome", "inconclusive");
    for ([_][2][]const u8{ .{ "explore-stopped", "something outside stopped the run" }, .{ "explore-slow-corpus", "while the saved corpus was being read" } }) |case| {
        const ended = try suite.run(case[0], &.{ "run", "--time=1", "--timeout=1" }, case[0], 1);
        try expectString(ended, "outcome", "inconclusive");
        try expectContains((try field(ended, "error_message")).string, case[1]);
        const search = try field(ended, "exploration");
        try expectString(search, "status", "inconclusive");
        try std.testing.expect((try field(search, "finding_kind")) == .null);
        try std.testing.expectEqualStrings("original entropy", try suite.read(try std.fmt.allocPrint(allocator, "{s}/original-input.bin", .{case[0]})));
    }
    const led = try suite.console("explore-stopped-agent", &.{ "explore", "--time=1", "--timeout=1", "--agent" }, "explore-stopped", 1);
    try expectContains(led, "verdict: inconclusive (exit 1): something outside stopped the run");
    try expectContains(led, "only a lead");
    const no_search = try suite.run("explore-host-error", &.{ "run", "--time=1", "--timeout=1" }, "explore-host-error", 2);
    try expectString(no_search, "outcome", "infrastructure_error");
    try expectContains((try field(no_search, "error_message")).string, "the search could not go on");
    // An input that waits and never ends was not slow, and a campaign that has
    // no more time says how far the input got.
    const blocked = try suite.run("explore-blocked", &.{ "run", "--runs=5", "--timeout=1" }, "explore-blocked", 1);
    try expectString(blocked, "outcome", "inconclusive");
    try expectContains((try field(blocked, "error_message")).string, "it waited for something");
    try std.testing.expect((try field(try field(blocked, "exploration"), "finding_kind")) == .null);
    try std.testing.expectEqualStrings("original entropy", try suite.read("explore-blocked/original-input.bin"));
    try expectContains((try field(try suite.run("explore-cut-short", &.{ "run", "--time=1", "--timeout=1" }, "explore-blocked", 1), "error_message")).string, "the time ran out while one input had been running for");
    try expectContains(try suite.console("explore-blocked-console", &.{ "run", "--time=1", "--timeout=1" }, "explore-blocked", 1), " --timeout=1");
    const waited = try suite.run("blocked", &.{ "check", "--timeout=1" }, "blocked", 1);
    try expectString(waited, "outcome", "inconclusive");
    try expectContains((try field(waited, "error_message")).string, "it waited for something");
    try suite.judgesUnderLoad();
    const crashed = try suite.run("explore-crash", &.{ "explore", "--runs=5" }, "explore-crash", 1);
    try expectString(crashed, "outcome", "finding");
    try std.testing.expect((try field(try field(crashed, "exploration"), "original_trace_input_matches")).bool);
    try std.testing.expectEqualStrings("original entropy", try suite.read("explore-crash/original-input.bin"));
    try std.testing.expectEqualStrings("{\"original\":31}", try suite.read("explore-crash/original-trace.json"));
    try std.testing.expectEqualStrings("{\"mark\":\"original-run\"}", try suite.read("explore-crash/original-breadcrumbs.json"));
    const replay = try suite.run("replay", &.{ "replay", "run/example-0.bin", "--detailed" }, "", 0);
    try expectString(replay, "outcome", "passed");
    _ = try suite.read("replay/trace.json");
    _ = try suite.run("measure", &.{ "measure", "run/example-0.bin" }, "", 0);
    const retained = try std.process.run(allocator, init.io, .{
        .argv = &.{ fixture, "retain", "run/example-0.bin", "--name", "previous-crash", "--output=witnesses" },
        .cwd = .{ .path = root },
    });
    try std.testing.expect(retained.term == .exited and retained.term.exited == 0);
    try std.testing.expect(std.mem.indexOf(u8, retained.stdout, "Fuzz.saved({") != null);
    try std.testing.expect(std.mem.indexOf(u8, retained.stdout, "representative(one)") != null);
    try std.testing.expectEqualStrings("one", try suite.read("witnesses/previous-crash.bin"));
    var render_crash_environment = try init.environ_map.clone(allocator);
    try render_crash_environment.put("ROCSTAR_FIXTURE_CASE", "show-crash");
    const rendering_crash = try std.process.run(allocator, init.io, .{
        .argv = &.{ fixture, "retain", "run/example-0.bin", "--name", "render-crash", "--output", "witnesses" },
        .cwd = .{ .path = root },
        .environ_map = &render_crash_environment,
    });
    try std.testing.expect(rendering_crash.term == .exited and rendering_crash.term.exited == 1);
    try std.testing.expectEqualStrings("one", try suite.read("witnesses/render-crash.bin"));
    try std.testing.expect(std.mem.indexOf(u8, rendering_crash.stdout, "Fuzz.saved({") != null);
    const conflicting_witness = try std.process.run(allocator, init.io, .{
        .argv = &.{ fixture, "retain", "run/example-1.bin", "--name", "previous-crash", "--output", "witnesses" },
        .cwd = .{ .path = root },
    });
    try std.testing.expect(conflicting_witness.term == .exited and conflicting_witness.term.exited == 2);
    try std.testing.expectEqualStrings("one", try suite.read("witnesses/previous-crash.bin"));

    // Goals grade the campaign a command runs. An unreached goal is missing
    // evidence: never a finding, and never a pass unless the run allows it.
    const ungraded = try field(run, "goals");
    try expectString(ungraded, "status", "none_declared");
    const goals_check = try suite.run("goals-check", &.{"check"}, "goals", 1);
    try expectString(goals_check, "outcome", "inconclusive");
    try expectString(goals_check, "baseline_status", "matched");
    const checked_goals = try field(goals_check, "goals");
    try expectString(checked_goals, "status", "unreached");
    try std.testing.expect((try field(checked_goals, "required")).bool);
    try std.testing.expectEqual(@as(i64, 3), (try field(checked_goals, "declared")).integer);
    try std.testing.expectEqual(@as(i64, 2), (try field(checked_goals, "reached")).integer);
    const never = (try field(checked_goals, "unreached")).array.items;
    try std.testing.expectEqual(@as(usize, 1), never.len);
    try std.testing.expectEqualStrings("far", never[0].string);
    const checked_inventory = (try field(checked_goals, "inventory")).array.items;
    try expectString(checked_inventory[1], "name", "right");
    const right_witness = try field(checked_inventory[1], "first");
    try expectString(right_witness, "source", "example");
    try expectString(right_witness, "example", "second");
    try std.testing.expectEqualStrings("two", try std.Io.Dir.cwd().readFileAlloc(init.io, (try field(right_witness, "input_path")).string, allocator, .limited(1024)));
    try std.testing.expect((try field(checked_inventory[2], "first")) == .null);
    try std.testing.expectEqualStrings("left", (try field((try field(goals_check, "examples")).array.items[0], "goals_reached")).array.items[0].string);
    // The summary names each goal once: never reached in a list, reached in
    // the table.
    const goals_summary = try suite.read("goals-check/summary.md");
    try std.testing.expect(std.mem.indexOf(u8, goals_summary, "Reached 2 of 3 declared goals.") != null);
    try std.testing.expect(std.mem.indexOf(u8, goals_summary, "Never reached (1):\n\n- far\n") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, goals_summary, "far"));
    try std.testing.expect(std.mem.indexOf(u8, goals_summary, "| right | 1 | example second |") != null);
    // A rejected input reaches nothing, whatever it marked before rejecting.
    const goals_rejected = try suite.run("goals-reject", &.{"check"}, "goals-reject", 1);
    try expectString(goals_rejected, "outcome", "finding");
    try std.testing.expectEqual(@as(i64, 0), (try field(try field(goals_rejected, "goals"), "reached")).integer);
    try std.testing.expectEqual(@as(usize, 0), (try field((try field(goals_rejected, "examples")).array.items[0], "goals_reached")).array.items.len);
    const goals_allowed = try suite.run("goals-allowed", &.{ "check", "--allow-unreached-goals" }, "goals", 0);
    try expectString(goals_allowed, "outcome", "passed");
    try expectString(try field(goals_allowed, "goals"), "status", "unreached");
    try std.testing.expect(!(try field(try field(goals_allowed, "goals"), "required")).bool);
    const goals_accept = try suite.run("goals-accept", &.{ "accept", "--baseline=goals-baseline.json" }, "goals", 0);
    try expectString(goals_accept, "baseline_status", "accepted");
    try std.testing.expect(!(try field(try field(goals_accept, "goals"), "required")).bool);
    // Exploration reaches the third goal, and its first input is the witness.
    const goals_run = try suite.run("goals-run", &.{ "run", "--runs=5" }, "goals-explore", 0);
    try expectString(goals_run, "outcome", "passed");
    const run_goals = try field(goals_run, "goals");
    try expectString(run_goals, "status", "reached");
    const far = (try field(run_goals, "inventory")).array.items[2];
    try std.testing.expectEqual(@as(i64, 1), (try field(far, "inputs")).integer);
    const far_witness = try field(far, "first");
    try expectString(far_witness, "source", "exploration");
    try std.testing.expectEqual(@as(i64, 1), (try field(far_witness, "attempt")).integer);
    try std.testing.expectEqual(@as(i64, 16), (try field(far_witness, "input_length")).integer);
    try std.testing.expectEqualStrings("original entropy", try suite.read("goals-run/goals/goal-2.bin"));
    // The report is the format the published schema describes.
    const schema = (try std.json.parseFromSlice(std.json.Value, allocator, try std.Io.Dir.cwd().readFileAlloc(init.io, "docs/roc-star-ci-report.schema.json", allocator, .limited(1024 * 1024)), .{})).value;
    const definitions = try field(schema, "$defs");
    try expectString(goals_run, "format", (try field(try field(try field(schema, "properties"), "format"), "const")).string);
    try expectSchemaShape(schema, goals_run);
    try expectSchemaShape(try field(definitions, "configuration"), try field(goals_run, "configuration"));
    try expectSchemaShape(try field(definitions, "exploration"), try field(goals_run, "exploration"));
    try expectSchemaShape(try field(definitions, "goals"), run_goals);
    for ((try field(goals_run, "examples")).array.items) |example| try expectSchemaShape(try field(definitions, "example"), example);
    for ([_][]const u8{ "improved-check", "exceeded-check", "changed-revision" }) |label| {
        const compared = (try std.json.parseFromSlice(std.json.Value, allocator, try suite.read(try std.fmt.allocPrint(allocator, "{s}/report.json", .{label})), .{})).value;
        const comparison = try field(compared, "baseline_comparison");
        try expectSchemaShape(schema, compared);
        try expectSchemaShape(try field(definitions, "baselineComparison"), comparison);
        for ([_][]const u8{ "exceeded", "improved" }) |key| for ((try field(comparison, key)).array.items) |change| try expectSchemaShape(try field(definitions, "statisticChange"), change);
        for ((try field(comparison, "changed_examples")).array.items) |change| try expectSchemaShape(try field(definitions, "exampleChange"), change);
    }
    for ((try field(run_goals, "inventory")).array.items) |goal| {
        try expectSchemaShape(try field(definitions, "goal"), goal);
        try expectSchemaShape(try field(definitions, "goalWitness"), try field(goal, "first"));
    }
    const far_path = (try field(far_witness, "input_path")).string;
    const far_norm = try std.mem.replaceOwned(u8, allocator, far_path, "\\", "/");
    try std.testing.expect(std.mem.endsWith(u8, far_norm, "goals-run/goals/goal-2.bin"));
    // Exploration alone grades what exploration reached. A goal first reached
    // by an input the corpus already held is the corpus's, not the search's.
    try std.Io.Dir.cwd().createDirPath(init.io, try suite.path("goal-corpus"));
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = try suite.path("goal-corpus/saved"), .data = "original entropy" });
    const goals_explore = try suite.run("goals-explore", &.{ "explore", "goal-corpus", "--runs=5" }, "goals-explore", 1);
    try expectString(goals_explore, "outcome", "inconclusive");
    try expectString(try field(goals_explore, "exploration"), "status", "passed");
    try std.testing.expectEqual(@as(usize, 2), (try field(try field(goals_explore, "goals"), "unreached")).array.items.len);
    try expectString(try field((try field(try field(goals_explore, "goals"), "inventory")).array.items[2], "first"), "source", "corpus");
    try std.testing.expect(std.mem.indexOf(u8, try suite.read("goals-explore/summary.md"), "| far | 1 | corpus input 1 |") != null);
    // A worker that dies leaves the goals it had reached, and their witnesses.
    const goals_crash = try suite.run("goals-explore-crash", &.{ "explore", "--runs=5" }, "goals-explore-crash", 1);
    try expectString(goals_crash, "outcome", "finding");
    const crash_far = (try field(try field(goals_crash, "goals"), "inventory")).array.items[2];
    try std.testing.expect((try field(crash_far, "reached")).bool);
    try std.testing.expectEqualStrings("original entropy", try suite.read("goals-explore-crash/goals/goal-2.bin"));
    // One replayed input is not a campaign: it reports what it reached.
    const goals_replay = try suite.run("goals-replay", &.{ "replay", "goals-run/example-1.bin" }, "goals", 0);
    try expectString(try field(goals_replay, "goals"), "status", "not_graded");
    try std.testing.expectEqual(@as(i64, 3), (try field(try field(goals_replay, "goals"), "declared")).integer);
    try std.testing.expectEqual(@as(i64, 1), (try field(try field(goals_replay, "goals"), "reached")).integer);
    try std.testing.expectEqualStrings("right", (try field((try field(goals_replay, "examples")).array.items[0], "goals_reached")).array.items[0].string);
    const goals_invalid = try suite.run("goals-duplicate", &.{"check"}, "goals-duplicate", 2);
    try expectString(goals_invalid, "outcome", "infrastructure_error");

    // The exact old file survives a failed atomic rename, even after every
    // declared example completed successfully.
    const bad_baseline = try suite.path("baseline-directory");
    try std.Io.Dir.createDirPath(.cwd(), init.io, bad_baseline);
    const invalid_baseline = try suite.run("invalid-baseline", &.{ "accept", try std.fmt.allocPrint(allocator, "--baseline={s}", .{bad_baseline}) }, "", 2);
    try expectString(invalid_baseline, "baseline_status", "invalid");
    const empty = try suite.run("empty-accept", &.{"accept"}, "empty", 2);
    try expectString(empty, "error_message", "CannotAcceptEmptyExampleInventory");
    const unrecorded = try suite.run("empty-check", &.{ "check", "--baseline=empty-baseline.json", "--max-growth=alloc-bytes:1.5" }, "empty", 0);
    try expectString(unrecorded, "outcome", "nothing_to_check");
    try expectString((try field(unrecorded, "nothing_to_check")).array.items[0], "target", "fixture_target");
    const listed = try std.process.run(allocator, init.io, .{ .argv = &.{ fixture, "examples" }, .cwd = .{ .path = root } });
    try std.testing.expect(listed.term == .exited and listed.term.exited == 0);
    try std.testing.expect(std.mem.indexOf(u8, listed.stdout, "first\trevision 1\tSHA-256") != null);
    const missing_measure_input = try std.process.run(allocator, init.io, .{ .argv = &.{ fixture, "measure" }, .cwd = .{ .path = root } });
    try std.testing.expect(missing_measure_input.term == .exited and missing_measure_input.term.exited == 2);
    try std.testing.expect(std.mem.indexOf(u8, missing_measure_input.stderr, "ExpectedOneInput") != null);
    var preparation_crash_environment = try init.environ_map.clone(allocator);
    try preparation_crash_environment.put("ROCSTAR_FIXTURE_CASE", "prepare-crash");
    const failed_listing = try std.process.run(allocator, init.io, .{ .argv = &.{ fixture, "examples" }, .cwd = .{ .path = root }, .environ_map = &preparation_crash_environment });
    try std.testing.expect(failed_listing.term == .exited and failed_listing.term.exited == 2);
    try std.testing.expect(std.mem.indexOf(u8, failed_listing.stderr, "infrastructure_error") != null);

    // Minimize always has a campaign bound. A successful no-op still produces
    // OUTPUT, while an input that does not fail preserves the destination.
    try suite.command(&.{ "minimize", "run/example-0.bin", "minimum.bin", "--time=1", "--report-dir=minimize-report" }, "", 0);
    try std.testing.expectEqualStrings("one", try suite.read("minimum.bin"));
    try std.testing.expectEqualStrings("one", try suite.read("run/example-0.bin"));
    const minimize_steps = try engineSteps(allocator, try suite.read("minimize-report/run.log"));
    // The input on its own, then one search, which ends by itself.
    try std.testing.expectEqual(@as(usize, 2), minimize_steps.len);
    for (minimize_steps) |arguments| try expectArgument(arguments, "-timeout=10");
    try expectContains(try suite.read("minimize-report/run.log"), "no smaller input in a complete pass");
    const smaller = try suite.console("minimize-smaller", &.{ "minimize", "run/example-0.bin", "minimum-smaller.bin" }, "minimize-smaller", 0);
    try expectContains(smaller, "no smaller input: there is none to try");
    try std.testing.expectEqual(@as(usize, 1), (try suite.read("minimum-smaller.bin")).len);
    // Each other end is told apart, and is no complete pass.
    for ([_]struct { []const u8, []const u8, []const u8, u8 }{
        // Mode, limit, words, exit status.
        .{ "", "--runs=3", "stopped after 3 inputs (--runs)", 0 },
        .{ "minimize-slow", "--time=1", "stopped at the time limit; a longer --time may find a smaller one", 0 },
        .{ "minimize-stopped", "--time=60", "got no verdict, so a smaller one may fail: something outside stopped", 0 },
        .{ "minimize-interrupted", "--time=60", "interrupted; a complete search may find a smaller one", 130 },
    }) |case| {
        const said = try suite.console(try std.fmt.allocPrint(allocator, "minimize-end-{s}", .{case[0]}), &.{ "minimize", "run/example-0.bin", "minimum-end.bin", case[1] }, case[0], case[3]);
        try expectContains(said, case[2]);
        try std.testing.expect(std.mem.indexOf(u8, said, "complete pass") == null);
        // What was found before is kept.
        const kept = try suite.read("minimum-end.bin");
        try std.testing.expectEqual(@as(usize, if (case[0].len == 0) 3 else 2), kept.len);
    }
    const passes = try suite.console("minimize-passes", &.{ "minimize", "run/example-0.bin", "minimum.bin", "--time=1" }, "minimize-passes", 1);
    try expectContains(passes, "the input did not fail when it was run again");
    try std.testing.expectEqualStrings("one", try suite.read("minimum.bin"));
    // An engine that cannot start is not a failing input.
    const broken = try suite.console("minimize-broken", &.{ "minimize", "run/example-0.bin", "minimum.bin", "--time=1" }, "minimize-broken", 2);
    try expectContains(broken, "EngineDidNotRunTheInput");
    // An input that fails only within a search is not a smaller failure.
    try suite.command(&.{ "minimize", "run/example-0.bin", "minimum-stable.bin", "--time=1" }, "minimize-unstable", 0);
    try std.testing.expectEqual(@as(usize, 2), (try suite.read("minimum-stable.bin")).len);
    // Arguments reach every step whole, whatever is in the paths.
    try std.Io.Dir.cwd().createDirPath(init.io, try suite.path("a folder & more"));
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = try suite.path("a folder & more/an input"), .data = "one" });
    try suite.command(&.{ "minimize", "a folder & more/an input", "a folder & more/an output", "--time=5" }, "minimize-smaller", 0);
    try std.testing.expectEqual(@as(usize, 1), (try suite.read("a folder & more/an output")).len);
    try suite.command(&.{ "minimize", "run/example-0.bin", "run/../run/example-0.bin", "--time=1" }, "", 2);
    try suite.command(&.{ "minimize", "run/example-0.bin", "run/missing-parent/../example-0.bin", "--time=1" }, "", 2);
    const original_path = try allocator.dupeSentinel(u8, try suite.path("run/example-0.bin"), 0);
    const hardlink_path = try allocator.dupeSentinel(u8, try suite.path("input-alias.bin"), 0);
    if (is_windows) {
        if (CreateHardLinkA(hardlink_path.ptr, original_path.ptr, null) == 0) return error.CannotCreateAliasFixture;
    } else {
        if (std.c.link(original_path.ptr, hardlink_path.ptr) != 0) return error.CannotCreateAliasFixture;
    }
    try suite.command(&.{ "minimize", "run/example-0.bin", "input-alias.bin", "--time=1" }, "", 2);
    try std.testing.expectEqualStrings("one", try suite.read("run/example-0.bin"));
    // The step after a failing input goes on with the next one. What is kept
    // is named by its SHA-1, as libFuzzer names a corpus file.
    try std.Io.Dir.cwd().createDirPath(init.io, try suite.path("some inputs/more"));
    for ([_][2][]const u8{ .{ "some inputs/a", "useful" }, .{ "some inputs/more/b", "failing" }, .{ "some inputs/c", "longest one" }, .{ "some inputs/empty", "" } }) |file| {
        try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = try suite.path(file[0]), .data = file[1] });
    }
    for ([_][2][]const u8{ .{ "reduce-broken", "libFuzzer could not start" }, .{ "reduce-blind", "no input reached a coverage counter" } }) |case| {
        const failed = try suite.console(case[0], &.{ "reduce-corpus", "some inputs", "reduced-corpus", "--time=5" }, case[0], 1);
        try expectContains(failed, case[1]);
    }
    const reduced = try suite.console("reduce-console", &.{ "reduce-corpus", "some inputs", "reduced-corpus", "--time=5" }, "", 0);
    try expectContains(reduced, "kept 2 of 3 inputs; left out 1 that make the target fail");
    try std.testing.expectEqualStrings("useful", try suite.read("reduced-corpus/" ++ comptime sha1("useful")));
    try std.testing.expectEqualStrings("longest one", try suite.read("reduced-corpus/" ++ comptime sha1("longest one")));
    try suite.command(&.{ "reduce-corpus", ".roc-star/corpus", "reduced-corpus", "--time=1" }, "", 2);
    try suite.command(&.{ "reduce-corpus", ".roc-star/corpus", ".roc-star/corpus/descendant", "--time=1" }, "", 2);
    try suite.command(&.{ "reduce-corpus", ".roc-star/corpus", ".roc-star", "--time=1" }, "", 2);
    if (!is_windows) {
        const source_path = try allocator.dupeSentinel(u8, try suite.path(".roc-star/corpus"), 0);
        const alias_path = try allocator.dupeSentinel(u8, try suite.path("corpus-alias"), 0);
        if (std.c.symlink(source_path.ptr, alias_path.ptr) != 0) return error.CannotCreateAliasFixture;
        try suite.command(&.{ "reduce-corpus", ".roc-star/corpus", "corpus-alias/descendant", "--time=1" }, "", 2);
    }
    if (!is_windows) for ([_]std.c.SIG{ .INT, .TERM, .HUP, .KILL }) |signal| try suite.leavesNoWorker(signal);
    try suite.leavesNoScratch();
    std.debug.print("quality runner integration: all checks passed\n", .{});
}

fn expectContains(text: []const u8, expected: []const u8) !void {
    if (std.mem.indexOf(u8, text, expected) != null) return;
    if (is_windows) {
        const clean = std.mem.replaceOwned(u8, std.heap.page_allocator, text, "\r\n", "\n") catch text;
        defer if (clean.ptr != text.ptr) std.heap.page_allocator.free(clean);
        if (std.mem.indexOf(u8, clean, expected) != null) return;
    }
    std.debug.print("expected output to contain:\n{s}\nbut it was:\n{s}\n", .{ expected, text });
    return error.MissingOutput;
}

/// The arguments of each engine step the fixture recorded in a run's log.
fn engineSteps(allocator: std.mem.Allocator, log: []const u8) ![]const []const []const u8 {
    var steps: std.ArrayList([]const []const u8) = .empty;
    var lines = std.mem.tokenizeAny(u8, log, "\r\n");
    while (lines.next()) |line| {
        if (line[0] == '[') try steps.append(allocator, (try std.json.parseFromSlice([]const []const u8, allocator, line, .{})).value);
    }
    return steps.items;
}

fn sha1(bytes: []const u8) [40]u8 {
    @setEvalBranchQuota(100_000);
    var digest: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn expectArgument(arguments: []const []const u8, expected: []const u8) !void {
    for (arguments) |argument| if (std.mem.eql(u8, argument, expected)) return;
    return error.MissingNativeArgument;
}
