//! Start a child process that this one supervises. On Windows the child is in
//! a job before it runs. A child that has ended can no longer be put in one,
//! and what a child starts before it is in the job would outlive it.
const std = @import("std");
const native = @import("native.zig");

// Only Windows has these: see `win32` in native.zig.
const win32 = if (native.windows) struct {
    extern fn star_job_limited(*anyopaque, u64, u32) ?*anyopaque;
    extern "kernel32" fn ResumeThread(*anyopaque) callconv(.winapi) u32;
    extern "kernel32" fn GetLastError() callconv(.winapi) u32;
    extern "kernel32" fn OpenProcess(u32, c_int, u32) callconv(.winapi) ?*anyopaque;
} else struct {};

/// `job` is null only on systems without jobs. The caller closes it.
pub const Held = struct { child: std.process.Child, job: ?*anyopaque };

/// Put a process in a new job. Null if Windows refuses, which then says why in
/// `GetLastError`.
pub const Hold = *const fn (process: *anyopaque) ?*anyopaque;

/// A job that ends with its handle, and with it every process inside.
pub fn whole(process: *anyopaque) ?*anyopaque {
    return limited(process, 0, 0);
}

/// `whole`, and no more than this many bytes and processes. 0 is no limit.
pub fn limited(process: *anyopaque, bytes: u64, processes: u32) ?*anyopaque {
    if (!native.windows) return null;
    return win32.star_job_limited(process, bytes, processes);
}

pub fn spawn(io: std.Io, options: std.process.SpawnOptions, hold: Hold) !Held {
    if (!native.windows) return .{ .child = try std.process.spawn(io, options), .job = null };
    var suspended = options;
    suspended.start_suspended = true;
    var child = try std.process.spawn(io, suspended);
    // Nothing else would ever end a child that never ran.
    errdefer child.kill(io);
    const job = hold(child.id.?) orelse return refused("put a child process in a job");
    errdefer _ = native.CloseHandle(job);
    if (win32.ResumeThread(child.thread_handle) == std.math.maxInt(u32)) return refused("let a child process run");
    return .{ .child = child, .job = job };
}

fn refused(what: []const u8) error{CannotSuperviseChild} {
    const code = win32.GetLastError();
    var buffer: [128]u8 = undefined;
    const line = std.fmt.bufPrint(&buffer, "roc-star: cannot {s}: Windows error {d}\n", .{ what, code }) catch unreachable;
    _ = native.write(2, line.ptr, line.len);
    return error.CannotSuperviseChild;
}

test "a child is in its job before it runs, however late that is" {
    if (!native.windows) return error.SkipZigTest;
    const io = std.testing.io;
    const late = struct {
        /// Windows refuses this for a child that has ended by now.
        fn hold(process: *anyopaque) ?*anyopaque {
            _ = native.WaitForSingleObject(process, 2000);
            return whole(process);
        }
    };
    var held = try spawn(io, .{ .argv = &.{ "cmd.exe", "/c", "exit 3" }, .stdin = .ignore }, &late.hold);
    defer _ = native.CloseHandle(held.job.?);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 3 }, try held.child.wait(io));
}

test "a child that cannot be put in a job is ended" {
    if (!native.windows) return error.SkipZigTest;
    const never = struct {
        var process: ?*anyopaque = null;
        fn hold(handle: *anyopaque) ?*anyopaque {
            // A handle of the test's own, to look at the child later.
            const synchronize = 0x100000;
            process = win32.OpenProcess(synchronize, 0, native.GetProcessId(handle));
            return null;
        }
    };
    try std.testing.expectError(error.CannotSuperviseChild, spawn(std.testing.io, .{ .argv = &.{ "cmd.exe", "/c", "exit 3" }, .stdin = .ignore }, &never.hold));
    defer _ = native.CloseHandle(never.process.?);
    try std.testing.expectEqual(0, native.WaitForSingleObject(never.process.?, 5000));
}
