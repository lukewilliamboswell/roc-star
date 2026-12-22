//! No worker outlives the command that started it: not after Ctrl-C, not when
//! the terminal closes, and not when the command is killed and can do nothing
//! itself. A worker has a process group of its own, so a signal from the
//! terminal does not reach it; it asks whether that command is still there.
//! On Windows a job object does this.

const std = @import("std");
const native = @import("native.zig");

const parent_variable = "ROC_STAR_SUPERVISOR";
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;
extern "c" fn pthread_sigmask(how: c_int, set: ?*const std.c.sigset_t, old: ?*std.c.sigset_t) c_int;
extern "c" var environ: [*:null]const ?[*:0]const u8;

var ready = false;

/// Call before starting a worker.
pub fn beginSupervising() !void {
    if (native.windows) return;
    if (ready) return;
    var text: [16]u8 = undefined;
    if (setenv(parent_variable, try std.fmt.bufPrintSentinel(&text, "{d}", .{std.c.getpid()}, 0), 1) != 0) return error.CannotNameSupervisor;
    // Processes are started with the environment that the library read first.
    const threaded = std.Io.Threaded.global_single_threaded;
    threaded.environ = .{ .process_environ = .{ .block = .{ .slice = std.mem.span(environ) } } };
    threaded.environ_initialized = false;
    ready = true;
}

/// Call early in every process. One that a supervisor started ends when that
/// one is gone. It is told who that is, for its parent may be gone before it
/// can ask.
pub fn endWithSupervisor() void {
    if (native.windows) return;
    const parent = std.fmt.parseInt(c_int, std.mem.span(std.c.getenv(parent_variable) orelse return), 10) catch return;
    _ = unsetenv(parent_variable);
    // Signals stay with the thread that runs the target's code.
    var every: std.c.sigset_t = undefined;
    var before: std.c.sigset_t = undefined;
    _ = std.c.sigfillset(&every);
    _ = pthread_sigmask(std.c.SIG.BLOCK, &every, &before);
    defer _ = pthread_sigmask(std.c.SIG.SETMASK, &before, null);
    const thread = std.Thread.spawn(.{ .stack_size = 64 * 1024 }, watch, .{parent}) catch return;
    thread.detach();
}

fn watch(parent: c_int) void {
    while (std.c.getppid() == parent) _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 200 * std.time.ns_per_ms }, null);
    _ = std.c.kill(0, .KILL);
}
