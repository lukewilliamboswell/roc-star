//! `--memory-limit`: how much memory this process may have used at its peak.
//! An input fails only if the memory that it held itself, allocated and not
//! yet freed, passes the limit. The peak of the process also holds what earlier
//! inputs left behind and what libFuzzer and roc-star keep. If that takes the
//! process over the limit, the run ends without a verdict on any input.
//! libFuzzer's own limit is off, since it blames the input that happens to run.
//!
//! The thread that runs the inputs judges each one when it ends. A second
//! thread looks at an input that never ends, and at the time between inputs.

const std = @import("std");
const builtin = @import("builtin");
const native = @import("native.zig");

/// The start of the line that says an input passed the limit.
pub const mark = "[roc-star memory limit] ";
/// The start of the line that says the process passed it, and no input did.
pub const unclear_mark = "[roc-star memory unclear] ";
/// The start of the line that says the process passed it before any input ran.
pub const start_mark = "[roc-star memory start] ";

/// What ends the process once a line has said why. It does not return.
pub var finish: *const fn () void = &leave;

fn leave() void {
    std.c._exit(1);
}

/// In MiB; 0 is no limit.
var limit_mb: u64 = 0;
var watching = false;
/// What was allocated and not freed when the input began, and the most since.
var held_before: u64 = 0;
var held_most: u64 = 0;
/// Odd while an input runs, and `claimed` once one thread has judged.
var turn: u64 = 0;
const claimed = std.math.maxInt(u64);
/// The process has passed the limit.
var passed: bool = false;

/// Hold each input from here on to `megabytes`.
pub fn set(megabytes: u64) void {
    limit_mb = megabytes;
}

/// False if the process has passed the limit before any input ran, or if this
/// system cannot say how much memory it uses.
pub fn canBeKept() bool {
    return !(exceeded() orelse true);
}

/// Whether the process has passed the limit, whoever holds the memory. Null
/// when this system cannot say.
pub fn exceeded() ?bool {
    if (limit_mb == 0) return false;
    return (peakBytes() orelse return null) >> 20 > limit_mb;
}

var started = false;

/// End a campaign whose process has passed the limit before its first input:
/// it would blame whatever input came first. A replay starts with less than a
/// campaign, so it can keep each limit that a campaign gets past here with.
pub fn start() void {
    if (started or limit_mb == 0) return;
    started = true;
    const used = (peakBytes() orelse return) >> 20;
    if (used <= limit_mb) return;
    var buffer: [160]u8 = undefined;
    const line = startLine(&buffer, .{ .process_mb = used, .limit_mb = limit_mb });
    _ = native.write(2, line.ptr, line.len);
    std.c._exit(1);
}

/// The figures of a process that passed the limit before any input ran.
pub const Start = struct { process_mb: u64, limit_mb: u64 };

fn startLine(buffer: *[160]u8, used: Start) []const u8 {
    return std.fmt.bufPrint(buffer, "\n" ++ start_mark ++ "process {d} MiB, limit {d} MiB\n", .{ used.process_mb, used.limit_mb }) catch unreachable;
}

pub fn readStart(line: []const u8) ?Start {
    var figures: [2]u64 = undefined;
    if (!readFigures(line, start_mark, &figures)) return null;
    return .{ .process_mb = figures[0], .limit_mb = figures[1] };
}

pub fn whyStart(allocator: std.mem.Allocator, used: Start) ![]const u8 {
    return std.fmt.allocPrint(allocator, "the limit of {d} MiB is below what the program needs to start: it held {d} MiB before its first input, so no input was checked; give --memory-limit more than {d}", .{ used.limit_mb, used.process_mb, used.process_mb });
}

test "a limit below what the program needs to start is said to be that" {
    var buffer: [160]u8 = undefined;
    const line = std.mem.trim(u8, startLine(&buffer, .{ .process_mb = 35, .limit_mb = 8 }), "\n");
    const used = readStart(line).?;
    try std.testing.expectEqual(Start{ .process_mb = 35, .limit_mb = 8 }, used);
    try std.testing.expectEqual(null, readUnclear(line));
    const words = try whyStart(std.testing.allocator, used);
    defer std.testing.allocator.free(words);
    try std.testing.expect(std.mem.startsWith(u8, words, "the limit of 8 MiB is below what the program needs to start: it held 35 MiB"));
}

/// The input starts now, when `held` bytes are allocated and not freed.
pub fn begin(held: u64) void {
    if (limit_mb == 0) return;
    if (!watching) {
        watching = true;
        const thread = std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, watch, .{}) catch {
            _ = native.write(2, no_thread.ptr, no_thread.len);
            std.c._exit(2);
        };
        thread.detach();
    }
    @atomicStore(u64, &held_before, held, .monotonic);
    @atomicStore(u64, &held_most, held, .monotonic);
    _ = @atomicRmw(u64, &turn, .Add, 1, .release);
}
const no_thread = "roc-star: cannot start the thread that holds an input to --memory-limit\n";

/// `held` bytes are allocated and not freed now. Called for each allocation.
pub inline fn grew(held: u64) void {
    if (held > held_most) {
        @atomicStore(u64, &held_most, held, .monotonic);
        if (held > stop_at) stop(held);
    }
}

/// A bench case stops at the allocation that takes it past this, so no peak is
/// missed, however short. Only a new peak is compared: runs that repeat the
/// first one pay nothing for it.
var stop_at: u64 = std.math.maxInt(u64);
var stop: *const fn (held: u64) void = undefined;

/// Call `action` when more than `bytes` are allocated and not freed. `held` are
/// now.
pub fn stopAt(held: u64, bytes: u64, action: *const fn (held: u64) void) void {
    held_most = held;
    stop_at = bytes;
    stop = action;
}

test "the allocation that passes the limit stops the case, however short the peak" {
    const Stopped = struct {
        var at: ?u64 = null;
        fn note(held: u64) void {
            at = held;
        }
    };
    const before = held_most;
    defer {
        held_most = before;
        stop_at = std.math.maxInt(u64);
    }
    // An earlier peak, such as one of the process that this one was forked
    // from, hides nothing.
    held_most = 1000;
    stopAt(10, 100, &Stopped.note);
    for ([_]u64{ 50, 100, 20 }) |held| grew(held);
    try std.testing.expectEqual(null, Stopped.at);
    for ([_]u64{ 101, 20 }) |held| grew(held);
    try std.testing.expectEqual(101, Stopped.at.?);
}

/// The input is done. Does not return if a limit was passed.
pub fn end() void {
    if (limit_mb == 0) return;
    const now = @atomicLoad(u64, &turn, .monotonic);
    // Asking the system takes longer than a small input does. The watcher asks
    // for those.
    if (now != claimed and (held_most - held_before >= 1 << 20 or @atomicLoad(bool, &passed, .monotonic))) {
        const used: Used = .{ .process = peakBytes() orelse 0, .input = held_most - held_before };
        const verdict = judge(limit_mb, used, true);
        if (verdict != .within) settle(now, verdict, used);
    }
    if (now != claimed and @cmpxchgStrong(u64, &turn, now, now + 1, .acq_rel, .acquire) == null) return;
    while (true) nap();
}

const Used = struct { process: u64, input: u64 };
const Verdict = enum { within, over, unclear };

/// Never `over` for an input that did not hold that much itself. One that still
/// runs may yet do so, and is judged when it ends, unless the rest of the
/// process passes the limit without it.
fn judge(limit: u64, used: Used, ended: bool) Verdict {
    if (used.process >> 20 <= limit) return .within;
    if (used.input >> 20 > limit) return .over;
    return if (ended or (used.process -| used.input) >> 20 > limit) .unclear else .within;
}

test "an input passes the memory limit only with what it held itself" {
    const mb = 1 << 20;
    for ([_]struct { u64, u64, bool, Verdict }{
        .{ 60, 60, true, .within },
        // Allocated and never touched: the process did not use it.
        .{ 40, 90, true, .within },
        .{ 90, 61, true, .over },
        .{ 90, 61, false, .over },
        .{ 90, 60, true, .unclear },
        .{ 90, 0, true, .unclear },
        // It may still pass the limit by itself.
        .{ 90, 40, false, .within },
        .{ 101, 40, false, .unclear },
        .{ 90, 0, false, .unclear },
    }) |case| try std.testing.expectEqual(case[3], judge(60, .{ .process = case[0] * mb, .input = case[1] * mb }, case[2]));
}

fn watch() void {
    while (true) : (nap()) {
        const now = @atomicLoad(u64, &turn, .acquire);
        if (now == claimed) continue;
        const process = peakBytes() orelse continue;
        if (process >> 20 <= limit_mb) continue;
        @atomicStore(bool, &passed, true, .monotonic);
        // Between two inputs neither holds anything.
        const input = if (now % 2 == 1) @atomicLoad(u64, &held_most, .monotonic) -| @atomicLoad(u64, &held_before, .monotonic) else 0;
        const used: Used = .{ .process = process, .input = input };
        const verdict = judge(limit_mb, used, false);
        if (verdict != .within) settle(now, verdict, used);
    }
}

/// End the process, unless the input ended or was judged in the meantime.
fn settle(now: u64, verdict: Verdict, used: Used) void {
    if (@cmpxchgStrong(u64, &turn, now, claimed, .acq_rel, .acquire) != null) return;
    var buffer: [160]u8 = undefined;
    const line = lineFor(&buffer, verdict, used, limit_mb);
    _ = native.write(2, line.ptr, line.len);
    finish();
}

/// What to say about the end of the process. It starts with a line break: the
/// other thread may be in the middle of a line of libFuzzer's, and a mark that
/// does not start a line is not found, which reads as a failure of the input.
fn lineFor(buffer: *[160]u8, verdict: Verdict, used: Used, limit: u64) []const u8 {
    return (if (verdict == .over)
        std.fmt.bufPrint(buffer, "\n" ++ mark ++ "one input held {d} MiB, over the limit of {d} MiB\n", .{ used.input >> 20, limit })
    else
        std.fmt.bufPrint(buffer, "\n" ++ unclear_mark ++ "process {d} MiB, input {d} MiB, limit {d} MiB\n", .{ used.process >> 20, used.input >> 20, limit })) catch unreachable;
}

test "the line about the limit is found though it comes in the middle of another" {
    var buffer: [160]u8 = undefined;
    const line = lineFor(&buffer, .unclear, .{ .process = 35 << 20, .input = 0 }, 20);
    const log = try std.mem.concat(std.testing.allocator, u8, &.{ "INFO: A corpus is not provided, starti", line, "ng from an empty corpus\n" });
    defer std.testing.allocator.free(log);
    var lines = std.mem.splitScalar(u8, log, '\n');
    const found = while (lines.next()) |one| {
        if (readUnclear(one)) |figures| break figures;
    } else null;
    try std.testing.expectEqual(Unclear{ .process_mb = 35, .input_mb = 0, .limit_mb = 20 }, found);
}

fn nap() void {
    if (native.windows) native.Sleep(20) else _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 20 * std.time.ns_per_ms }, null);
}

/// The figures of a line that says no input is known to have passed the limit.
pub const Unclear = struct { process_mb: u64, input_mb: u64, limit_mb: u64 };

pub fn readUnclear(line: []const u8) ?Unclear {
    var figures: [3]u64 = undefined;
    if (!readFigures(line, unclear_mark, &figures)) return null;
    return .{ .process_mb = figures[0], .input_mb = figures[1], .limit_mb = figures[2] };
}

/// Read the numbers of `NAME N MiB, NAME N MiB` after the mark.
fn readFigures(line: []const u8, start_of_line: []const u8, figures: []u64) bool {
    if (!std.mem.startsWith(u8, line, start_of_line)) return false;
    var words = std.mem.tokenizeAny(u8, line[start_of_line.len..], " ,");
    for (figures) |*figure| {
        _ = words.next();
        figure.* = std.fmt.parseInt(u64, words.next() orelse return false, 10) catch return false;
        _ = words.next();
    }
    return true;
}

pub fn why(allocator: std.mem.Allocator, used: Unclear) ![]const u8 {
    return std.fmt.allocPrint(allocator, "the process used {d} MiB, over the limit of {d} MiB, but the input that ran held at most {d} MiB of it: memory kept from earlier inputs, or by roc-star itself, is in the rest, so no input is known to be at fault", .{ used.process_mb, used.limit_mb, used.input_mb });
}

test "the figures of an unclear memory failure are read back" {
    const used = readUnclear(unclear_mark ++ "process 90 MiB, input 3 MiB, limit 60 MiB").?;
    try std.testing.expectEqual(Unclear{ .process_mb = 90, .input_mb = 3, .limit_mb = 60 }, used);
    try std.testing.expectEqual(null, readUnclear(unclear_mark ++ "process 90"));
    const words = try why(std.testing.allocator, used);
    defer std.testing.allocator.free(words);
    try std.testing.expect(std.mem.indexOf(u8, words, "used 90 MiB, over the limit of 60 MiB, but the input that ran held at most 3 MiB") != null);
}

const MemoryCounters = extern struct {
    size: u32,
    page_faults: u32,
    peak_working_set: usize,
    working_set: usize,
    others: [6]usize,
};
// Only Windows has these: see `win32` in native.zig.
const win32 = if (native.windows) struct {
    extern "kernel32" fn K32GetProcessMemoryInfo(*anyopaque, *MemoryCounters, u32) callconv(.winapi) c_int;
    extern "kernel32" fn GetCurrentProcess() callconv(.winapi) *anyopaque;
} else struct {};

/// The most memory that this process has had resident.
fn peakBytes() ?u64 {
    if (native.windows) {
        var counters: MemoryCounters = undefined;
        counters.size = @sizeOf(MemoryCounters);
        return if (win32.K32GetProcessMemoryInfo(win32.GetCurrentProcess(), &counters, counters.size) != 0) counters.peak_working_set else null;
    }
    // On Linux `getrusage` starts from the peak of the process that started
    // this one, so ask the system about this program alone.
    if (builtin.os.tag == .linux) if (linuxPeak()) |bytes| return bytes;
    var usage: std.c.rusage = undefined;
    if (std.c.getrusage(std.c.rusage.SELF, &usage) != 0) return null;
    const peak: u64 = @intCast(usage.maxrss);
    return if (builtin.os.tag == .macos) peak else peak * 1024;
}

fn linuxPeak() ?u64 {
    const fd = std.c.open("/proc/self/status", .{});
    if (fd < 0) return null;
    defer _ = std.c.close(fd);
    var buffer: [4096]u8 = undefined;
    const got = std.c.read(fd, &buffer, buffer.len);
    if (got <= 0) return null;
    return parsePeak(buffer[0..@intCast(got)]);
}

fn parsePeak(status: []const u8) ?u64 {
    const name = "VmHWM:";
    const at = std.mem.indexOf(u8, status, name) orelse return null;
    var words = std.mem.tokenizeAny(u8, status[at + name.len ..], " \t\n");
    return (std.fmt.parseUnsigned(u64, words.next() orelse return null, 10) catch return null) * 1024;
}

test "the peak grows with what the process touches" {
    try std.testing.expectEqual(@as(?u64, 1234 * 1024), parsePeak("Name:\tx\nVmPeak:\t  99 kB\nVmHWM:\t    1234 kB\nVmRSS:\t 1 kB\n"));
    const before = peakBytes().?;
    try std.testing.expect(before > 0);
    const bytes = try std.heap.page_allocator.alloc(u8, @intCast(before + (32 << 20)));
    defer std.heap.page_allocator.free(bytes);
    @memset(bytes, 1);
    std.mem.doNotOptimizeAway(bytes.ptr);
    try std.testing.expect(peakBytes().? >= bytes.len);
    defer set(0);
    set((bytes.len >> 20) + (1 << 20));
    try std.testing.expect(canBeKept());
    set(1);
    try std.testing.expect(!canBeKept());
}
