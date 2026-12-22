//! Native supervisor fixture; no Roc compiler or libFuzzer dependency.
const std = @import("std");
const builtin = @import("builtin");
const quality = @import("quality_runner");
const Allocator = std.mem.Allocator;

const is_windows = builtin.os.tag == .windows;
extern "c" fn _getpid() c_int;
extern "c" fn _write(c_int, [*]const u8, c_uint) c_int;
extern "kernel32" fn Sleep(u32) callconv(.winapi) void;
extern "kernel32" fn GetConsoleProcessList([*]u32, u32) callconv(.winapi) u32;
extern "kernel32" fn GenerateConsoleCtrlEvent(u32, u32) callconv(.winapi) c_int;
extern fn star_fast_crash() void;

fn getpid() c_int {
    return if (is_windows) _getpid() else std.c.getpid();
}

fn writeErr(bytes: []const u8) void {
    if (is_windows) {
        _ = _write(2, bytes.ptr, @intCast(bytes.len));
    } else {
        _ = std.c.write(2, bytes.ptr, bytes.len);
    }
}

fn sleepSeconds(secs: u32) void {
    if (is_windows) {
        Sleep(secs * 1000);
    } else {
        const delay = std.c.timespec{ .sec = secs, .nsec = 0 };
        _ = std.c.nanosleep(&delay, null);
    }
}

/// Compute until `milliseconds` of processor time are used, however long the
/// machine takes to give them. 0 is for ever.
fn compute(milliseconds: u64) !void {
    const started = quality.time_limit.usedHere() orelse return error.NoClock;
    var turns: u64 = 0;
    while (milliseconds == 0 or (quality.time_limit.usedHere() orelse return error.NoClock) - started < milliseconds) turns += 1;
    std.mem.doNotOptimizeAway(turns);
}

/// End this process as `kill -9` or `taskkill` would.
fn stopFromOutside() noreturn {
    if (is_windows) std.c._exit(1);
    _ = std.c.raise(.KILL);
    unreachable;
}

/// The length of the input that a search makes smaller.
var searched: usize = 0;

/// One input of a search for a smaller one, which ends the process if it fails.
fn smallerInput(input: []const u8) void {
    if (searched == 3 and input.len == 1) return;
    if (modeIs("minimize-interrupted") and input.len == 1) interruptSupervisor();
    if (modeIs("minimize-slow") and input.len == 1) return sleepSeconds(2);
    for ([_][]const u8{ "minimize-smaller", "minimize-unstable", "minimize-stopped", "minimize-interrupted", "minimize-slow" }) |mode| {
        if (modeIs(mode)) std.c._exit(77);
    }
}

/// Ask the supervisor to stop, as Ctrl-C does. On Windows that reaches every
/// process of the console, and the test gives the supervisor one of its own.
fn interruptSupervisor() void {
    if (is_windows) {
        var others: [4]u32 = undefined;
        if (GetConsoleProcessList(&others, others.len) != 2 or GenerateConsoleCtrlEvent(1, 0) == 0) return writeErr("no console of its own to interrupt\n");
    } else _ = std.c.kill(std.c.getppid(), .INT);
    sleepSeconds(60);
}

var call_count: usize = 0;
var worker_output_directory: ?[]const u8 = null;

fn env(name: [*:0]const u8) []const u8 {
    return if (std.c.getenv(name)) |value| std.mem.span(value) else "";
}

fn targetName() []const u8 {
    const mode = env("ROCSTAR_FIXTURE_CASE");
    return if (std.mem.startsWith(u8, mode, "name:")) mode[5..] else "fixture_target";
}

/// What libFuzzer's inner merge step does with the control file, for three
/// files of which the second one fails.
fn mergeStep(io: std.Io, allocator: std.mem.Allocator, path: []const u8) !void {
    if (modeIs("reduce-broken")) std.c._exit(1);
    const text = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024));
    const blind = modeIs("reduce-blind");
    const first = std.mem.indexOf(u8, text, "STARTED") == null;
    const more = if (blind)
        "STARTED 0 1\nFT 0\nCOV 0\nSTARTED 1 1\nFT 1\nCOV 1\nSTARTED 2 1\nFT 2\nCOV 2\n"
    else if (first)
        "STARTED 0 1\nFT 0 4 5\nCOV 0 1\nSTARTED 1 1\n"
    else
        "STARTED 2 1\nFT 2 6\nCOV 2\n";
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = try std.mem.concat(allocator, u8, &.{ text, more }) });
    if (first and !blind) std.c._exit(77);
}

fn modeIs(expected: []const u8) bool {
    return std.mem.eql(u8, env("ROCSTAR_FIXTURE_CASE"), expected);
}

/// Goal cases declare three goals: the first example reaches `left`, the
/// second `right`, and only exploration can reach `far`. In `goals-reject` the
/// adapter reports goals for inputs it rejects, which must not count.
fn goalMode() bool {
    return std.mem.startsWith(u8, env("ROCSTAR_FIXTURE_CASE"), "goals");
}

fn goals(allocator: Allocator) ![]const []const u8 {
    if (!goalMode()) return &.{};
    return allocator.dupe([]const u8, if (modeIs("goals-duplicate")) &.{ "left", "left" } else &.{ "left", "right", "far" });
}

fn examples(allocator: Allocator) ![]const quality.Example {
    if (modeIs("prepare-crash")) std.c.abort();
    if (modeIs("prepare-timeout")) sleepSeconds(20);
    const output = try allocator.alloc(quality.Example, if (modeIs("empty")) 0 else if (modeIs("added")) 3 else 2);
    if (output.len == 0) return output;
    output[0] = .{ .name = "first", .revision = if (modeIs("revision")) "2" else "1", .bytes = if (modeIs("input")) "changed" else "one" };
    output[1] = .{ .name = "second", .revision = "1", .bytes = "two" };
    if (output.len == 3) output[2] = .{ .name = "third", .revision = "1", .bytes = "three" };
    return output;
}

fn runOne(allocator: Allocator, input: []const u8, capture: quality.Capture) !quality.WorkerResult {
    _ = capture;
    call_count += 1;
    if (call_count != 1) return error.WorkerReused;
    const count_path = env("ROCSTAR_FIXTURE_COUNT");
    if (count_path.len != 0) {
        const path = try allocator.dupeSentinel(u8, count_path, 0);
        const file = std.c.fopen(path.ptr, "ab") orelse return error.CannotOpenCountFile;
        defer _ = std.c.fclose(file);
        const line = try std.fmt.allocPrint(allocator, "{d}:{s}\n", .{ getpid(), input });
        if (std.c.fwrite(line.ptr, 1, line.len, file) != line.len) return error.CannotWriteCountFile;
    }
    quality.healthAttempt(input);
    const storage = quality.sharedObservation(u64) orelse return error.MissingSharedObservationStorage;
    storage.* = 17;
    quality.healthObservationReady();
    const first = std.mem.eql(u8, input, "one");
    if (modeIs("mixed-failures") or (first and (modeIs("assertion") or modeIs("roc-crash") or modeIs("leak") or modeIs("oom")))) {
        const message: []const u8 = if (modeIs("assertion") or (modeIs("mixed-failures") and !first)) "[roc expect failed] fixture assertion\n" else if (modeIs("roc-crash")) "[roc crashed] fixture panic\n" else if (modeIs("oom")) "[roc-star out of memory] the system refused an allocation\n[roc crashed] out of memory\n" else "[roc-star leak] fixture leak\n";
        writeErr(message);
        std.c._exit(1);
    }
    if (modeIs("report-write-failure")) {
        const summary_path = try std.fs.path.join(allocator, &.{ worker_output_directory.?, "summary.md" });
        try std.Io.Dir.createDirPath(.cwd(), std.Io.Threaded.global_single_threaded.io(), summary_path);
    }
    quality.time_limit.begin();
    defer quality.time_limit.end();
    if (modeIs("blocked") and first) sleepSeconds(60);
    if (modeIs("slow") and std.mem.eql(u8, input, "one")) try compute(700);
    if (modeIs("stopped") and std.mem.eql(u8, input, "one")) stopFromOutside();
    if (modeIs("host-error") and std.mem.eql(u8, input, "one")) {
        writeErr("roc-star: the host could not go on\n");
        std.c._exit(2);
    }
    if (modeIs("crash") and std.mem.eql(u8, input, "one")) std.c.abort();
    if (modeIs("timeout") and first) try compute(0);
    // Allocation cases: `increase` and `reduction` move the property's
    // allocations, `peak-trade` lowers them and raises the peak, and
    // `regions` adds a measured region.
    const cost: u64 = if (modeIs("increase")) 3 else if (modeIs("reduction") or modeIs("peak-trade")) 1 else 2;
    const peak: u64 = if (modeIs("peak-trade")) 32 else 24;
    const regions = [_]Region{ .{
        .id = 1,
        .parent_id = 0,
        .name = "$property",
        .complete = !modeIs("unfinished"),
        .stats = .{ .allocs = cost, .deallocs = cost, .peak_live_bytes = peak },
    }, .{
        .id = 2,
        .parent_id = 1,
        .name = "decode",
        .complete = true,
        .stats = .{ .allocs = 0, .deallocs = 0, .peak_live_bytes = 8 },
    } };
    const accepted = !modeIs("reject") and !modeIs("goals-reject");
    quality.healthFinish(accepted);
    return .{
        .goals_declared = if (goalMode()) 3 else 0,
        .goals_reached = if (!goalMode()) &.{} else if (first) &.{"left"} else &.{"right"},
        .accepted = accepted,
        .metric_valid = !modeIs("invalid"),
        .trace_rules_passed = !modeIs("trace"),
        .capture_complete = !modeIs("truncated"),
        .observations_json = try std.json.Stringify.valueAlloc(allocator, regions[0..if (modeIs("regions")) 2 else 1], .{}),
    };
}

const Region = struct {
    id: u64,
    parent_id: u64,
    name: []const u8,
    occurrence: u64 = 1,
    complete: bool,
    stats: struct {
        allocs: u64,
        reallocs: u64 = 0,
        deallocs: u64,
        requested_bytes: u64 = 16,
        entry_live_allocs: u64 = 1,
        entry_live_bytes: u64 = 8,
        exit_live_allocs: u64 = 1,
        exit_live_bytes: u64 = 8,
        peak_live_bytes: u64,
    },
};

fn show(allocator: Allocator, input: []const u8) ![]const u8 {
    if (modeIs("show-crash")) std.c.abort();
    return std.fmt.allocPrint(allocator, "representative({s})", .{input});
}

fn snapshot(allocator: Allocator, storage: []align(64) const u8) ![]const u8 {
    const value: *const u64 = @ptrCast(storage.ptr);
    return std.fmt.allocPrint(allocator, "{{\"original\":{d}}}", .{value.*});
}

pub fn main(init: std.process.Init) !void {
    // Exercise signal classification, without waiting for a host's piped core
    // collector (which can outlive the fixture's one-second deadline).
    if (@import("builtin").os.tag == .linux) {
        if (std.os.linux.prctl(@backingInt(std.os.linux.PR.SET_DUMPABLE), 0, 0, 0, 0) != 0)
            return error.CannotDisableFixtureCoreDump;
    } else if (is_windows) {
        star_fast_crash();
    }
    quality.supervision.endWithSupervisor(null);
    const allocator = init.arena.allocator();
    var kept: std.ArrayList([:0]const u8) = .empty;
    var performance: std.ArrayList([]const u8) = .empty;
    for (try init.minimal.args.toSlice(allocator)) |argument| {
        if (std.mem.startsWith(u8, argument, "--max-growth=")) try performance.append(allocator, argument) else try kept.append(allocator, argument);
    }
    const args = kept.items;
    quality.setPerformanceArguments(performance.items);
    if (args.len >= 4 and std.mem.eql(u8, args[1], "__quality-worker")) worker_output_directory = std.fs.path.dirname(args[3]);
    const argv = try allocator.alloc([*:0]u8, args.len);
    for (args, argv) |argument, *slot| slot.* = (try allocator.dupeSentinel(u8, argument, 0)).ptr;
    const adapter = quality.Adapter{ .prepare_examples = examples, .prepare_goals = goals, .run_one = runOne, .show = show, .original_snapshot = snapshot };
    var argc: c_int = @intCast(argv.len);
    var argv_ptr: [*][*:0]u8 = argv.ptr;
    quality.agent.configure(&argc, &argv_ptr);
    if (quality.dispatch(@intCast(argc), argv_ptr, targetName(), adapter)) return;
    if (args.len >= 2 and std.mem.eql(u8, args[1], "raw")) {
        const encoded = try std.json.Stringify.valueAlloc(allocator, args, .{});
        writeErr(encoded);
        writeErr("\n");
        for (args) |argument| {
            if (std.mem.startsWith(u8, argument, "-merge_control_file=")) return mergeStep(init.io, allocator, argument[20..]);
        }
        const input = try std.Io.Dir.cwd().readFileAlloc(init.io, args[args.len - 1], allocator, .limited(4 * 1024 * 1024));
        for (args) |argument| {
            // The search for a smaller input than the last argument.
            if (!std.mem.startsWith(u8, argument, quality.minimize.argument)) continue;
            try quality.minimize.assign(argument[quality.minimize.argument.len..]);
            searched = input.len;
            if (!quality.minimize.work(input, &smallerInput)) std.c._exit(2);
            return;
        }
        // One input on its own: it fails, unless the case says otherwise.
        if (modeIs("minimize-broken")) std.c._exit(1);
        writeErr("Running: the input\n");
        if (modeIs("minimize-passes") or (modeIs("minimize-unstable") and input.len == 1)) return;
        if (modeIs("minimize-stopped") and input.len == 1) stopFromOutside();
        std.c._exit(77);
    }
    if (args.len >= 2 and std.mem.eql(u8, args[1], "__quality-explore")) {
        const storage = quality.sharedObservation(u64).?;
        storage.* = 31;
        for (args) |argument| if (std.mem.startsWith(u8, argument, "--timeout=")) quality.time_limit.set(try std.fmt.parseInt(u64, argument[10..], 10) * 1000);
        const input = if (modeIs("large-input-crash"))
            try std.Io.Dir.cwd().readFileAlloc(init.io, "large-input.bin", allocator, .limited(2 * 1024 * 1024 + 1))
        else
            "original entropy";
        if (modeIs("no-counters")) quality.healthCoverage(0, 0) else quality.healthCoverage(40, if (modeIs("unread-counters") or modeIs("unread-crash")) 0 else 40);
        quality.healthAttempt(input);
        quality.healthObservationReady();
        quality.healthFinish(!modeIs("all-rejected"));
        quality.breadcrumb("{\"mark\":\"original-run\"}");
        if (modeIs("growth-judged")) quality.healthGrowth("");
        if (modeIs("growth-poor-fit")) quality.healthGrowth("allocs");
        if (goalMode()) {
            for (args) |argument| if (std.mem.startsWith(u8, argument, "--goal-dir=")) quality.setGoalDirectory(argument[11..]);
            quality.healthGoalInventory(3);
            if (modeIs("goals-explore") or modeIs("goals-explore-crash")) quality.healthGoalsReached(&.{2}, "original entropy");
        }
        if (modeIs("growth-exceeded")) {
            writeErr("[roc-star budget exceeded] growth of allocs: 2.00 (r2 0.99) claimed at most 1.00\n");
            std.c._exit(77);
        }
        if (modeIs("explore-memory") or modeIs("explore-memory-unclear")) {
            writeErr(if (modeIs("explore-memory")) "[roc-star memory limit] one input held 99 MiB, over the limit of 64 MiB\n" else "[roc-star memory unclear] process 99 MiB, input 3 MiB, limit 64 MiB\n");
            std.c._exit(77);
        }
        if (modeIs("explore-stopped")) stopFromOutside();
        if (modeIs("explore-interrupted")) interruptSupervisor();
        if (modeIs("explore-host-error")) {
            writeErr("roc-star: the search could not go on\n");
            std.c._exit(2);
        }
        // A saved corpus that takes longer to read than the campaign may last,
        // though none of its inputs is slow.
        if (modeIs("explore-slow-corpus")) while (true) {
            quality.healthAttempt(input);
            if (is_windows) Sleep(100) else _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 100_000_000 }, null);
            quality.healthFinish(true);
        };
        if (modeIs("explore-loop") or modeIs("explore-blocked") or modeIs("explore-slow")) {
            quality.healthAttempt(input);
            quality.time_limit.begin();
            if (modeIs("explore-blocked")) sleepSeconds(60) else try compute(if (modeIs("explore-slow")) 700 else 0);
            quality.time_limit.end();
            quality.healthFinish(true);
        }
        if (modeIs("explore-hang")) {
            const pid_path = env("ROCSTAR_FIXTURE_PID");
            if (pid_path.len != 0) try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = pid_path, .data = try std.fmt.allocPrint(allocator, "{d}\n", .{getpid()}) });
            quality.healthAttempt(input);
            sleepSeconds(20);
        }
        if (modeIs("explore-crash") or modeIs("goals-explore-crash") or modeIs("large-input-crash") or modeIs("unread-crash")) std.c.abort();
        return;
    }
    return error.UnhandledCommand;
}
