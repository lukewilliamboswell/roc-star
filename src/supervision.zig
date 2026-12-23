//! No process outlives the command that started it: not after Ctrl-C, not when
//! the terminal closes, and not when the command is killed and can do nothing
//! itself. A worker has a process group of its own, so a signal from the
//! terminal does not reach it; it asks whether that command is still there.
//! On Windows a job object does this.

const std = @import("std");
const native = @import("native.zig");

const variable = "ROC_STAR_SUPERVISOR";
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;
extern "c" fn getpgrp() c_int;
extern "c" fn pthread_sigmask(how: c_int, set: ?*const std.c.sigset_t, old: ?*std.c.sigset_t) c_int;
extern "c" var environ: [*:null]const ?[*:0]const u8;

/// Who a process has to outlast, as its starter names itself: `ID:GROUP`.
const Supervisor = struct {
    id: c_int,
    /// The group of the command that a person or a script started. Other
    /// programs may be in it, so it is never killed.
    group: c_int,

    fn parse(text: []const u8) ?Supervisor {
        const at = std.mem.indexOfScalar(u8, text, ':') orelse return null;
        return .{
            .id = std.fmt.parseInt(c_int, text[0..at], 10) catch return null,
            .group = std.fmt.parseInt(c_int, text[at + 1 ..], 10) catch return null,
        };
    }
};

var named = false;
var above: ?Supervisor = null;

/// Name this process to those it starts. Call before starting one.
pub fn beginSupervising() !void {
    if (native.windows or named) return;
    var text: [32]u8 = undefined;
    const group = if (above) |one| one.group else getpgrp();
    if (setenv(variable, try std.fmt.bufPrintSentinel(&text, "{d}:{d}", .{ std.c.getpid(), group }, 0), 1) != 0) return error.CannotNameSupervisor;
    // Processes are started with the environment that the library read first.
    const threaded = std.Io.Threaded.global_single_threaded;
    threaded.environ = .{ .process_environ = .{ .block = .{ .slice = std.mem.span(environ) } } };
    threaded.environ_initialized = false;
    named = true;
}

/// Call early in every process. One that a supervisor started ends when that
/// one is gone. It is told who that is, for its parent may be gone before it
/// can ask. `stop` first asks a server to end what it started, and asked twice
/// it ends at once.
pub fn endWithSupervisor(stop: ?*const fn () callconv(.c) void) void {
    if (native.windows) return;
    above = Supervisor.parse(std.mem.span(std.c.getenv(variable) orelse return)) orelse return;
    _ = unsetenv(variable);
    // Signals stay with the thread that runs the target's code.
    var every: std.c.sigset_t = undefined;
    var before: std.c.sigset_t = undefined;
    _ = std.c.sigfillset(&every);
    _ = pthread_sigmask(std.c.SIG.BLOCK, &every, &before);
    defer _ = pthread_sigmask(std.c.SIG.SETMASK, &before, null);
    const thread = std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, watch, .{ above.?, stop }) catch return;
    thread.detach();
}

fn watch(supervisor: Supervisor, stop: ?*const fn () callconv(.c) void) void {
    while (std.c.getppid() == supervisor.id) nap(200);
    if (stop) |ask| {
        ask();
        nap(3000);
        ask();
    }
    if (getpgrp() != supervisor.group) _ = std.c.kill(0, .KILL);
    _ = std.c.kill(std.c.getpid(), .KILL);
}

fn nap(ms: isize) void {
    _ = std.c.nanosleep(&.{ .sec = @divTrunc(ms, 1000), .nsec = @rem(ms, 1000) * std.time.ns_per_ms }, null);
}

test "a supervisor is named by its process and the group that is not its own" {
    try std.testing.expectEqual(Supervisor{ .id = 12, .group = 7 }, Supervisor.parse("12:7").?);
    for ([_][]const u8{ "", "12", "12:", ":7", "a:7" }) |text| try std.testing.expectEqual(null, Supervisor.parse(text));
}
