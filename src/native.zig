//! CRT file descriptors are integers even though Zig's Windows fd_t is HANDLE.
const std = @import("std");
const builtin = @import("builtin");
pub const windows = builtin.os.tag == .windows;

pub extern "c" fn fflush(?*std.c.FILE) c_int;
const posix = struct {
    extern "c" fn fileno(*std.c.FILE) c_int;
};

// Calls that only Windows has. Elsewhere they are not declared, so code that
// reaches one is refused when its types are checked, and not only when it is
// compiled or linked for that system.
const win32 = if (windows) struct {
    extern "c" fn _write(c_int, [*]const u8, c_uint) c_int;
    extern "c" fn _isatty(c_int) c_int;
    extern "c" fn _getpid() c_int;
    extern "c" fn _fileno(*std.c.FILE) c_int;
    extern "c" fn _get_osfhandle(c_int) isize;
    extern "c" fn _aligned_malloc(usize, usize) ?*anyopaque;
    extern "c" fn _aligned_free(*anyopaque) void;
    extern "c" fn _lseeki64(c_int, i64, c_int) i64;
    extern "c" fn _commit(c_int) c_int;
    extern "c" fn __p__environ() *[*:null]const ?[*:0]const u8;
    extern fn star_utf8_argv(*c_int, *[*][*:0]u8) void;
    extern fn star_fopen([*:0]const u8, [*:0]const u8) ?*std.c.FILE;
    extern fn star_unlink([*:0]const u8) c_int;
    extern fn star_temp_dir([*]u8, usize) c_int;
    extern fn star_map(c_int, usize) ?*anyopaque;
    extern fn star_unmap(*anyopaque) void;
    extern fn star_attach() c_int;
    extern fn star_pread(c_int, [*]u8, usize, i64) isize;
    extern fn star_same_file([*:0]const u8, [*:0]const u8) c_int;
    extern fn star_replace([*:0]const u8, [*:0]const u8) c_int;
    extern fn star_job(*anyopaque) ?*anyopaque;
    extern fn star_job_limited(*anyopaque, u64, u32) ?*anyopaque;
    extern fn star_read_pipe(*anyopaque, [*]u8, c_uint) c_int;
    extern fn star_memory() u64;
    extern fn star_interrupt(*const fn () callconv(.c) void) void;
    extern "kernel32" fn CloseHandle(*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn WaitForSingleObject(*anyopaque, u32) callconv(.winapi) u32;
    extern "kernel32" fn GetExitCodeProcess(*anyopaque, *u32) callconv(.winapi) c_int;
    extern "kernel32" fn Sleep(u32) callconv(.winapi) void;
    extern "kernel32" fn GetProcessId(*anyopaque) callconv(.winapi) u32;
    extern "kernel32" fn PeekNamedPipe(*anyopaque, ?*anyopaque, u32, ?*u32, ?*u32, ?*u32) callconv(.winapi) c_int;
    extern "kernel32" fn QueryPerformanceFrequency(*u64) callconv(.winapi) c_int;
    extern "kernel32" fn QueryPerformanceCounter(*u64) callconv(.winapi) c_int;
    extern "kernel32" fn QueryThreadCycleTime(isize, *u64) callconv(.winapi) c_int;
} else struct {};
pub const _aligned_malloc = win32._aligned_malloc;
pub const _aligned_free = win32._aligned_free;
pub const _lseeki64 = win32._lseeki64;
pub const _commit = win32._commit;
pub const __p__environ = win32.__p__environ;
pub const star_utf8_argv = win32.star_utf8_argv;
pub const star_fopen = win32.star_fopen;
pub const star_unlink = win32.star_unlink;
pub const star_temp_dir = win32.star_temp_dir;
pub const star_map = win32.star_map;
pub const star_unmap = win32.star_unmap;
pub const star_attach = win32.star_attach;
pub const star_pread = win32.star_pread;
pub const star_same_file = win32.star_same_file;
pub const star_replace = win32.star_replace;
pub const star_job = win32.star_job;
pub const star_job_limited = win32.star_job_limited;
pub const star_read_pipe = win32.star_read_pipe;
pub const star_memory = win32.star_memory;
pub const star_interrupt = win32.star_interrupt;
pub const CloseHandle = win32.CloseHandle;
pub const WaitForSingleObject = win32.WaitForSingleObject;
pub const GetExitCodeProcess = win32.GetExitCodeProcess;
pub const Sleep = win32.Sleep;
pub const GetProcessId = win32.GetProcessId;

pub const isatty = if (windows) win32._isatty else std.c.isatty;
pub const getpid = if (windows) win32._getpid else std.c.getpid;
pub const fileno = if (windows) win32._fileno else posix.fileno;
pub const fopen = if (windows) win32.star_fopen else std.c.fopen;
pub const unlink = if (windows) win32.star_unlink else std.c.unlink;
pub const pread = if (windows) win32.star_pread else std.c.pread;
pub const replace = if (windows) win32.star_replace else std.c.rename;

pub fn write(fd: c_int, buf: [*]const u8, len: usize) isize {
    if (windows) return win32._write(fd, buf, @intCast(@min(len, std.math.maxInt(c_int))));
    return std.c.write(fd, buf, len);
}

pub fn file(fd: c_int) std.Io.File {
    return .{ .handle = if (windows) @ptrFromInt(@as(usize, @bitCast(win32._get_osfhandle(fd)))) else fd, .flags = .{ .nonblocking = false } };
}

/// Bytes written to a pipe and not yet read, or null if the pipe cannot say.
pub fn pipeUnread(pipe: *anyopaque) ?u32 {
    var ready: u32 = 0;
    return if (win32.PeekNamedPipe(pipe, null, 0, null, &ready, null) != 0) ready else null;
}

fn frequency() u64 {
    var hz: u64 = undefined;
    if (win32.QueryPerformanceFrequency(&hz) == 0) unreachable;
    return hz;
}

/// CPU time charged to the calling thread, in units of `threadUnitNs`. It
/// stands still while the thread waits or another program has its CPU.
pub fn threadTime() u64 {
    if (windows) {
        const current_thread: isize = -2;
        var cycles: u64 = 0;
        return if (win32.QueryThreadCycleTime(current_thread, &cycles) != 0) cycles else 0;
    }
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.THREAD_CPUTIME_ID, &ts) != 0) return 0;
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// The length of a unit of `threadTime`. Windows counts at a fixed rate that
/// it does not name; the most counted in a stretch of time is of a stretch in
/// which nothing else had the CPU.
pub fn threadUnitNs() f64 {
    if (!windows) return 1;
    var most: f64 = 0;
    for (0..20) |_| {
        const t0 = nowNs();
        const c0 = threadTime();
        while (nowNs() - t0 < 200_000) {}
        const c1 = threadTime();
        most = @max(most, @as(f64, @floatFromInt(c1 -| c0)) / @as(f64, @floatFromInt(nowNs() - t0)));
    }
    return if (most > 0) 1 / most else 0;
}

const MachTimebase = extern struct { numer: u32, denom: u32 };
extern "c" fn mach_timebase_info(info: *MachTimebase) c_int;
extern "c" fn mach_absolute_time() u64;
/// `numer` is read only once `denom` is set.
var timebase: MachTimebase = .{ .numer = 1, .denom = 0 };

fn machTimebase() MachTimebase {
    const known = @atomicLoad(u32, &timebase.denom, .acquire);
    if (known != 0) return .{ .numer = timebase.numer, .denom = known };
    var asked: MachTimebase = .{ .numer = 1, .denom = 1 };
    if (mach_timebase_info(&asked) != 0 or asked.denom == 0) return .{ .numer = 1, .denom = 1 };
    @atomicStore(u32, &timebase.numer, asked.numer, .monotonic);
    @atomicStore(u32, &timebase.denom, asked.denom, .release);
    return asked;
}

/// Nanoseconds of the clock that never goes back: the one clock for deadlines
/// and measurements, on every system. On macOS it is `mach_absolute_time` (the
/// 24 MHz tick, 41.7 ns) with the timebase read once: `clock_gettime` has only
/// microseconds for it, and `clock_gettime_nsec_np` asks for the timebase on
/// every call.
pub fn nowNs() u64 {
    if (windows) {
        var tick: u64 = undefined;
        if (win32.QueryPerformanceCounter(&tick) == 0) unreachable;
        return @intCast(@as(u128, tick) * std.time.ns_per_s / frequency());
    }
    if (builtin.os.tag == .macos) {
        const base = machTimebase();
        const t = mach_absolute_time();
        if (base.numer == base.denom) return t;
        return @intCast(@as(u128, t) * base.numer / base.denom);
    }
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// `nowNs` in milliseconds.
pub fn nowMs() u64 {
    return nowNs() / std.time.ns_per_ms;
}

extern "c" fn clock_getres(clock: std.c.clockid_t, resolution: *std.c.timespec) c_int;

/// The length of a tick of `nowNs`, null when the system does not say.
pub fn clockTickNs() ?f64 {
    if (windows) return 1e9 / @as(f64, @floatFromInt(frequency()));
    if (builtin.os.tag == .macos) {
        const base = machTimebase();
        return @as(f64, @floatFromInt(base.numer)) / @as(f64, @floatFromInt(base.denom));
    }
    var ts: std.c.timespec = undefined;
    if (clock_getres(.MONOTONIC, &ts) != 0) return null;
    return @floatFromInt(ts.sec * std.time.ns_per_s + ts.nsec);
}

test "the clock moves forward at the rate of its unit" {
    const io = std.testing.io;
    const from = nowNs();
    const from_ms = nowMs();
    const other = std.Io.Timestamp.now(io, .awake);
    while (other.durationTo(.now(io, .awake)).toMilliseconds() < 20) {}
    const ns = nowNs() - from;
    // More is the machine's doing. Less, or another unit, is not.
    try std.testing.expect(ns >= 19 * std.time.ns_per_ms and ns < 60 * std.time.ns_per_s);
    try std.testing.expect(nowMs() - from_ms >= 19);
    try std.testing.expect(clockTickNs().? > 0 and clockTickNs().? < 20 * std.time.ns_per_ms);
}
