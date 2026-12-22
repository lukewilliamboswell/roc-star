//! `--timeout`: how much processor time one input may use. Time on the clock
//! also counts what other programs do while the input waits for its turn, so
//! on a busy machine it says nothing about the input. The process that runs
//! the input judges this itself, in every command, so that an input that is
//! too slow in one is too slow in the others.
//!
//! A thread looks at the thread that runs the inputs, also when an input never
//! returns. libFuzzer's own timer reads the clock; it is set far beyond this.

const std = @import("std");
const builtin = @import("builtin");
const native = @import("native.zig");

/// The start of the line that says an input used up its time.
pub const mark = "[roc-star time limit] ";
/// The start of the line that says an input was given up without a verdict.
pub const held_mark = "[roc-star held up] ";

/// What the input that runs now has used, for a supervisor that ends it.
pub const Progress = extern struct {
    /// `unknown` when this system cannot say.
    cpu_ms: u64 = 0,
    wall_ms: u64 = 0,
};
pub const unknown = std.math.maxInt(u64);

/// Where `Progress` is written, and what ends the process, once a line has
/// said why. It runs on the watching thread and does not return.
pub var progress: ?*Progress = null;
pub var finish: *const fn () void = &leave;
/// In a child process that runs one crash probe: what ends it instead, when the
/// probe used up its time. That is an answer for the parent, and no line says it.
var probe_over: ?*const fn () void = null;

fn leave() void {
    std.c._exit(1);
}

var limit_ms: u64 = 0;
/// Odd while an input runs, and `claimed` once the watcher has judged it.
var turn: u64 = 0;
const claimed = std.math.maxInt(u64);
var watched: ?Clock = null;

/// Hold each input from here on to `milliseconds` of processor time.
pub fn set(milliseconds: u64) void {
    limit_ms = milliseconds;
}

/// In a child process, from the crash probe that it runs: hold the probe to
/// `milliseconds`. A process made by `fork` has no watching thread yet.
pub fn beginProbe(milliseconds: u64, over: *const fn () void, held: *const fn () void) void {
    limit_ms = milliseconds;
    turn = 0;
    watched = null;
    progress = null;
    probe_over = over;
    finish = held;
    begin();
}

/// How long an input may stay unfinished before it is given up, although it
/// has not used its time. It bounds a wait that never ends.
pub fn patience(limit: u64) u64 {
    return @max(limit *| 10, 10_000);
}

/// The input starts now, on this thread.
pub fn begin() void {
    if (limit_ms == 0) return;
    if (watched == null) {
        watched = Clock.ofThisThread();
        startWatching() catch {
            _ = native.write(2, no_thread.ptr, no_thread.len);
            std.c._exit(2);
        };
    }
    _ = @atomicRmw(u64, &turn, .Add, 1, .release);
}
const no_thread = "roc-star: cannot start the thread that holds an input to --timeout\n";

/// The input is done. Does not return if it was judged just before.
pub fn end() void {
    if (limit_ms == 0) return;
    const now = @atomicLoad(u64, &turn, .monotonic);
    if (now != claimed and @cmpxchgStrong(u64, &turn, now, now + 1, .acq_rel, .acquire) == null) return;
    while (true) nap(1000);
}

extern "c" fn pthread_sigmask(how: c_int, set: ?*const std.c.sigset_t, old: ?*std.c.sigset_t) c_int;

fn startWatching() !void {
    // Signals stay with the thread that runs the target's code.
    var before: if (native.windows) void else std.c.sigset_t = undefined;
    if (!native.windows) {
        var every: std.c.sigset_t = undefined;
        _ = std.c.sigfillset(&every);
        _ = pthread_sigmask(std.c.SIG.BLOCK, &every, &before);
    }
    defer if (!native.windows) {
        _ = pthread_sigmask(std.c.SIG.SETMASK, &before, null);
    };
    // libFuzzer writes the input down on this stack.
    const thread = try std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, watch, .{watched.?});
    thread.detach();
}

const Verdict = enum { running, over, held };

/// Never `over` for an input that has not used its time: all time that cannot
/// be put on the input for certain counts for it.
fn judge(limit: u64, used: Progress) Verdict {
    if (used.cpu_ms != unknown and used.cpu_ms >= limit +| Clock.error_ms) return .over;
    return if (used.wall_ms >= patience(limit)) .held else .running;
}

fn watch(clock: Clock) void {
    var seen: u64 = 0;
    var cpu_before: ?u64 = null;
    var wall_before: u64 = 0;
    while (true) : (nap(20)) {
        const now = @atomicLoad(u64, &turn, .acquire);
        if (now % 2 == 0) continue;
        if (now != seen) {
            // It began a moment ago, and what it used until now is forgiven.
            seen = now;
            cpu_before = clock.read();
            wall_before = monotonicMs();
            publish(.{});
            continue;
        }
        const wall = monotonicMs() -| wall_before;
        // It cannot have used more than has passed.
        if (wall < @min(limit_ms, 1000)) continue;
        const cpu = if (cpu_before) |before| if (clock.read()) |total| (total -| before) / std.time.ns_per_ms else unknown else unknown;
        const used: Progress = .{ .cpu_ms = cpu, .wall_ms = wall };
        publish(used);
        const verdict = judge(limit_ms, used);
        if (verdict == .running or @cmpxchgStrong(u64, &turn, now, claimed, .acq_rel, .acquire) != null) continue;
        if (verdict == .over) if (probe_over) |answer| answer();
        say(verdict, used);
        finish();
    }
}

fn publish(used: Progress) void {
    const place = progress orelse return;
    @atomicStore(u64, &place.cpu_ms, used.cpu_ms, .release);
    @atomicStore(u64, &place.wall_ms, used.wall_ms, .release);
}

fn say(verdict: Verdict, used: Progress) void {
    var buffer: [128]u8 = undefined;
    const line = (if (verdict == .over)
        std.fmt.bufPrint(&buffer, mark ++ "used {d} ms of processor time, over the limit of {d} ms\n", .{ used.cpu_ms, limit_ms })
    else if (used.cpu_ms == unknown)
        std.fmt.bufPrint(&buffer, held_mark ++ "after {d} ms, processor time unknown\n", .{used.wall_ms})
    else
        std.fmt.bufPrint(&buffer, held_mark ++ "after {d} ms, {d} ms of processor time\n", .{ used.wall_ms, used.cpu_ms })) catch return;
    _ = native.write(2, line.ptr, line.len);
}

/// Say that what runs was given up after `wall_ms` without a verdict.
pub fn giveUp(wall_ms: u64) void {
    say(.held, .{ .cpu_ms = unknown, .wall_ms = wall_ms });
}

/// What a line that `say` wrote for a held-up input says.
pub fn readHeld(line: []const u8) ?Progress {
    if (!std.mem.startsWith(u8, line, held_mark)) return null;
    var words = std.mem.tokenizeScalar(u8, line[held_mark.len..], ' ');
    _ = words.next();
    const wall = std.fmt.parseInt(u64, words.next() orelse return null, 10) catch return null;
    _ = words.next();
    return .{ .wall_ms = wall, .cpu_ms = std.fmt.parseInt(u64, words.next() orelse return null, 10) catch unknown };
}

/// Why an input that was given up has no verdict.
pub fn why(allocator: std.mem.Allocator, used: Progress) ![]const u8 {
    const seconds = @as(f64, @floatFromInt(used.wall_ms)) / 1000;
    if (used.cpu_ms == unknown) return std.fmt.allocPrint(allocator, "an input did not finish in {d:.1} s, and this system does not say how much processor time it used, so it is not known to be slow", .{seconds});
    const cpu = @as(f64, @floatFromInt(used.cpu_ms)) / 1000;
    // A blocked thread and one that gets no turn look the same from here.
    if (used.cpu_ms *| 100 < used.wall_ms) return std.fmt.allocPrint(allocator, "an input did not finish in {d:.1} s, and used only {d:.1} s of processor time: it waited for something that did not come, or the machine gave it no time", .{ seconds, cpu });
    return std.fmt.allocPrint(allocator, "an input did not finish in {d:.1} s, but used only {d:.1} s of processor time, which is within `--timeout`: the machine was too busy to judge it", .{ seconds, cpu });
}

/// The processor time of one thread, which any thread of the process may read.
const Clock = struct {
    id: Id,

    const darwin = builtin.os.tag.isDarwin();
    const Id = if (native.windows) ?*anyopaque else if (darwin) u32 else c_int;
    /// Windows charges a thread for whole ticks of 1/64 s: one may be charged
    /// that began before the input, and one that is not over yet.
    const error_ms: u64 = if (native.windows) 32 else 0;

    const FileTime = extern struct { low: u32, high: u32 };
    extern "kernel32" fn GetCurrentThread() callconv(.winapi) *anyopaque;
    extern "kernel32" fn GetCurrentProcess() callconv(.winapi) *anyopaque;
    extern "kernel32" fn DuplicateHandle(*anyopaque, *anyopaque, *anyopaque, *?*anyopaque, u32, c_int, u32) callconv(.winapi) c_int;
    extern "kernel32" fn GetThreadTimes(*anyopaque, *FileTime, *FileTime, *FileTime, *FileTime) callconv(.winapi) c_int;
    extern "c" fn pthread_getcpuclockid(std.c.pthread_t, *c_int) c_int;
    extern "c" fn clock_gettime(c_int, *std.c.timespec) c_int;
    extern "c" fn mach_thread_self() u32;
    extern "c" fn thread_info(u32, c_int, *BasicInfo, *u32) c_int;
    const TimeValue = extern struct { seconds: i32, microseconds: i32 };
    const BasicInfo = extern struct { user: TimeValue, system: TimeValue, usage: i32, policy: i32, state: i32, flags: i32, suspended: i32, slept: i32 };

    fn ofThisThread() Clock {
        if (native.windows) {
            var handle: ?*anyopaque = null;
            const same_access = 2;
            if (DuplicateHandle(GetCurrentProcess(), GetCurrentThread(), GetCurrentProcess(), &handle, 0, 0, same_access) == 0) handle = null;
            return .{ .id = handle };
        }
        if (darwin) return .{ .id = mach_thread_self() };
        var id: c_int = 0;
        return .{ .id = if (pthread_getcpuclockid(std.c.pthread_self(), &id) == 0) id else 0 };
    }

    /// In nanoseconds, or null when this system cannot say.
    fn read(self: Clock) ?u64 {
        if (native.windows) {
            var times: [4]FileTime = undefined;
            if (GetThreadTimes(self.id orelse return null, &times[0], &times[1], &times[2], &times[3]) == 0) return null;
            var total: u64 = 0;
            for (times[2..]) |one| total += (@as(u64, one.high) << 32) + one.low;
            return total * 100;
        }
        if (darwin) {
            var info: BasicInfo = undefined;
            var count: u32 = @sizeOf(BasicInfo) / @sizeOf(u32);
            const thread_basic_info = 3;
            if (thread_info(self.id, thread_basic_info, &info, &count) != 0) return null;
            var total: u64 = 0;
            for ([_]TimeValue{ info.user, info.system }) |one| total += @as(u64, @intCast(one.seconds)) * std.time.ns_per_s + @as(u64, @intCast(one.microseconds)) * std.time.ns_per_us;
            return total;
        }
        var now: std.c.timespec = undefined;
        // 0 is the clock of the wall, which is never a thread's.
        if (self.id == 0 or clock_gettime(self.id, &now) != 0) return null;
        return @as(u64, @intCast(now.sec)) * std.time.ns_per_s + @as(u64, @intCast(now.nsec));
    }
};

/// The processor time that this thread has used, in milliseconds.
pub fn usedHere() ?u64 {
    return (Clock.ofThisThread().read() orelse return null) / std.time.ns_per_ms;
}

extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;

fn nap(ms: u32) void {
    if (native.windows) return native.Sleep(ms);
    _ = std.c.nanosleep(&.{ .sec = ms / 1000, .nsec = @as(isize, ms % 1000) * std.time.ns_per_ms }, null);
}

fn monotonicMs() u64 {
    if (native.windows) return GetTickCount64();
    var now: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &now);
    return @as(u64, @intCast(now.sec)) * 1000 + @as(u64, @intCast(now.nsec)) / std.time.ns_per_ms;
}

test "only processor time makes an input too slow" {
    const cases = [_]struct { u64, u64, Verdict }{
        .{ 0, 500, .running },
        .{ 999, 1000, .running },
        .{ 1032, 1040, .over },
        // A busy machine: much time has passed, and little of it was used.
        .{ 999, 9_999, .running },
        .{ 1032, 9_999, .over },
        .{ 999, 10_000, .held },
        .{ 0, 10_000, .held },
        .{ unknown, 9_999, .running },
        .{ unknown, 10_000, .held },
    };
    for (cases) |case| try std.testing.expectEqual(case[2], judge(1000, .{ .cpu_ms = case[0], .wall_ms = case[1] }));
    try std.testing.expectEqual(100_000, patience(10_000));
}

test "a line about a held-up input gives both figures" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { []const u8, Progress, []const u8 }{
        .{ held_mark ++ "after 10020 ms, 4 ms of processor time", .{ .wall_ms = 10020, .cpu_ms = 4 }, "waited for something" },
        .{ held_mark ++ "after 10020 ms, 700 ms of processor time", .{ .wall_ms = 10020, .cpu_ms = 700 }, "10.0 s, but used only 0.7 s" },
        .{ held_mark ++ "after 10020 ms, processor time unknown", .{ .wall_ms = 10020, .cpu_ms = unknown }, "does not say" },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case[1], readHeld(case[0]).?);
        try std.testing.expect(std.mem.indexOf(u8, try why(a, case[1]), case[2]) != null);
    }
    try std.testing.expectEqual(null, readHeld(mark ++ "used 9 ms"));
}

test "the clock of a thread counts its work and not its sleep" {
    const clock: Clock = .ofThisThread();
    const started = clock.read().?;
    nap(200);
    const slept = clock.read().? - started;
    try std.testing.expect(slept < 100 * std.time.ns_per_ms);
    var turns: u64 = 0;
    const from = monotonicMs();
    while (clock.read().? - started < 200 * std.time.ns_per_ms) turns += 1;
    std.mem.doNotOptimizeAway(turns);
    try std.testing.expect(monotonicMs() - from >= 60);
}
