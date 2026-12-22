//! `--memory-limit`: how much memory this process may have used at its peak.
//! libFuzzer holds a campaign to it, looking once a second. This holds a
//! worker that runs one input to it, so that a failure of a campaign fails
//! again on its own, and it looks after an input of a campaign that asked for
//! much memory, so that the failure is put on the right input.

const std = @import("std");
const builtin = @import("builtin");
const native = @import("native.zig");

/// The start of the line that says the limit was passed.
pub const mark = "[roc-star memory limit] ";

/// In MiB; 0 is no limit.
var limit_mb: u64 = 0;

/// Hold the process to `megabytes` when `exceeded` is called.
pub fn set(megabytes: u64) void {
    limit_mb = megabytes;
}

/// Look every few milliseconds from now on, for an input that never returns
/// while it asks for more. False if the limit is passed before any input ran,
/// or if this system cannot say how much memory is in use.
pub fn watch(megabytes: u64) bool {
    set(megabytes);
    if (megabytes == 0) return true;
    if (exceeded() orelse return false) return false;
    const thread = std.Thread.spawn(.{ .stack_size = 128 * 1024 }, poll, .{}) catch return false;
    thread.detach();
    return true;
}

fn poll() void {
    while (true) {
        if (native.windows) native.Sleep(20) else _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 20 * std.time.ns_per_ms }, null);
        enforce();
    }
}

/// End the process if it has passed the limit.
pub fn enforce() void {
    if (!(exceeded() orelse false)) return;
    say();
    std.c._exit(1);
}

pub fn say() void {
    var buffer: [160]u8 = undefined;
    const line = std.fmt.bufPrint(&buffer, mark ++ "used {d} MiB, over the limit of {d} MiB\n", .{ (peakBytes() orelse 0) >> 20, limit_mb }) catch return;
    _ = native.write(2, line.ptr, line.len);
}

/// Null when this system cannot say.
pub fn exceeded() ?bool {
    if (limit_mb == 0) return false;
    return (peakBytes() orelse return null) >> 20 > limit_mb;
}

const MemoryCounters = extern struct {
    size: u32,
    page_faults: u32,
    peak_working_set: usize,
    working_set: usize,
    others: [6]usize,
};
extern "kernel32" fn K32GetProcessMemoryInfo(*anyopaque, *MemoryCounters, u32) callconv(.winapi) c_int;
extern "kernel32" fn GetCurrentProcess() callconv(.winapi) *anyopaque;

/// The most memory that this process has had resident.
fn peakBytes() ?u64 {
    if (native.windows) {
        var counters: MemoryCounters = undefined;
        counters.size = @sizeOf(MemoryCounters);
        return if (K32GetProcessMemoryInfo(GetCurrentProcess(), &counters, counters.size) != 0) counters.peak_working_set else null;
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
    try std.testing.expectEqual(@as(?bool, false), exceeded());
    set(1);
    try std.testing.expectEqual(@as(?bool, true), exceeded());
    set(0);
    try std.testing.expectEqual(@as(?bool, false), exceeded());
}
