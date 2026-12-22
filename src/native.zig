//! CRT file descriptors are integers even though Zig's Windows fd_t is HANDLE.
const std = @import("std");
pub const windows = @import("builtin").os.tag == .windows;

extern "c" fn _write(c_int, [*]const u8, c_uint) c_int;
extern "c" fn _isatty(c_int) c_int;
extern "c" fn _getpid() c_int;
extern "c" fn _fileno(*std.c.FILE) c_int;
const posix = struct {
    extern "c" fn fileno(*std.c.FILE) c_int;
};
extern "c" fn _get_osfhandle(c_int) isize;
pub extern "c" fn _aligned_malloc(usize, usize) ?*anyopaque;
pub extern "c" fn _aligned_free(*anyopaque) void;
pub extern "c" fn _lseeki64(c_int, i64, c_int) i64;
pub extern "c" fn _commit(c_int) c_int;
pub extern "c" fn __p__environ() *[*:null]const ?[*:0]const u8;
pub extern fn star_utf8_argv(*c_int, *[*][*:0]u8) void;
pub extern "c" fn fflush(?*std.c.FILE) c_int;
pub extern fn star_fopen([*:0]const u8, [*:0]const u8) ?*std.c.FILE;
pub extern fn star_unlink([*:0]const u8) c_int;
pub extern fn star_temp_dir([*]u8, usize) c_int;
pub extern fn star_map(c_int, usize) ?*anyopaque;
pub extern fn star_unmap(*anyopaque) void;
pub extern fn star_attach() c_int;
pub extern fn star_pread(c_int, [*]u8, usize, i64) isize;
pub extern fn star_same_file([*:0]const u8, [*:0]const u8) c_int;
pub extern fn star_replace([*:0]const u8, [*:0]const u8) c_int;
pub extern fn star_job(*anyopaque) ?*anyopaque;
pub extern fn star_job_limited(*anyopaque, u64, u32) ?*anyopaque;
pub extern fn star_read_pipe(*anyopaque, [*]u8, c_uint) c_int;
pub extern fn star_memory() u64;
pub extern fn star_interrupt(*const fn () callconv(.c) void) void;
pub extern "kernel32" fn CloseHandle(*anyopaque) callconv(.winapi) c_int;
pub extern "kernel32" fn WaitForSingleObject(*anyopaque, u32) callconv(.winapi) u32;
pub extern "kernel32" fn GetExitCodeProcess(*anyopaque, *u32) callconv(.winapi) c_int;
pub extern "kernel32" fn Sleep(u32) callconv(.winapi) void;
pub extern "kernel32" fn GetProcessId(*anyopaque) callconv(.winapi) u32;
extern "kernel32" fn PeekNamedPipe(*anyopaque, ?*anyopaque, u32, ?*u32, ?*u32, ?*u32) callconv(.winapi) c_int;
extern "kernel32" fn QueryPerformanceFrequency(*u64) callconv(.winapi) c_int;
extern "kernel32" fn QueryPerformanceCounter(*u64) callconv(.winapi) c_int;
extern "kernel32" fn QueryThreadCycleTime(isize, *u64) callconv(.winapi) c_int;

pub const isatty = if (windows) _isatty else std.c.isatty;
pub const getpid = if (windows) _getpid else std.c.getpid;
pub const fileno = if (windows) _fileno else posix.fileno;
pub const fopen = if (windows) star_fopen else std.c.fopen;
pub const unlink = if (windows) star_unlink else std.c.unlink;
pub const pread = if (windows) star_pread else std.c.pread;
pub const replace = if (windows) star_replace else std.c.rename;

pub fn write(fd: c_int, buf: [*]const u8, len: usize) isize {
    if (windows) return _write(fd, buf, @intCast(@min(len, std.math.maxInt(c_int))));
    return std.c.write(fd, buf, len);
}

pub fn file(fd: c_int) std.Io.File {
    return .{ .handle = if (windows) @ptrFromInt(@as(usize, @bitCast(_get_osfhandle(fd)))) else fd, .flags = .{ .nonblocking = false } };
}

/// Bytes written to a pipe and not yet read, or null if the pipe cannot say.
pub fn pipeUnread(pipe: *anyopaque) ?u32 {
    var ready: u32 = 0;
    return if (PeekNamedPipe(pipe, null, 0, null, &ready, null) != 0) ready else null;
}

pub fn frequency() u64 {
    var hz: u64 = undefined;
    if (QueryPerformanceFrequency(&hz) == 0) unreachable;
    return hz;
}

/// CPU time charged to the calling thread, in units of `threadUnitNs`. It
/// stands still while the thread waits or another program has its CPU.
pub fn threadTime() u64 {
    if (windows) {
        const current_thread: isize = -2;
        var cycles: u64 = 0;
        return if (QueryThreadCycleTime(current_thread, &cycles) != 0) cycles else 0;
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

pub fn nowNs() u64 {
    var tick: u64 = undefined;
    if (QueryPerformanceCounter(&tick) == 0) unreachable;
    return @intCast(@as(u128, tick) * std.time.ns_per_s / frequency());
}
