//! Whether a process ended because of the code it ran or because of something
//! outside: another program, the user or the system. Every supervisor asks
//! here before it looks at anything else the process left behind, because a
//! process that is killed in the middle of its work leaves the same traces as
//! one that crashed there.

const std = @import("std");
const native = @import("native.zig");

pub const Cause = enum {
    /// It ended with status 0.
    clean,
    /// The code that it ran failed.
    target,
    /// Another program or the system ended it. This proves nothing.
    outside,
    /// Nothing says which. This proves nothing either.
    unknown,
};

/// How a process ended. On Windows `exit` holds all 32 bits of its status, and
/// there is no signal.
pub const Status = union(enum) {
    exit: u32,
    signal: u32,

    /// From what `waitpid` gives, or from a Windows exit status.
    pub fn of(bits: u32) ?Status {
        if (native.windows) return .{ .exit = bits };
        if (std.c.W.IFEXITED(bits)) return .{ .exit = std.c.W.EXITSTATUS(bits) };
        return if (std.c.W.IFSIGNALED(bits)) .{ .signal = @backingInt(std.c.W.TERMSIG(bits)) } else null;
    }
};

/// `named`: the process wrote down a failure of its own before it ended. That
/// stands, whatever ended the process afterwards.
pub fn cause(status: ?Status, named: bool) Cause {
    const known = status orelse return if (named) .target else .unknown;
    if (known == .exit and known.exit == 0) return .clean;
    if (named or isFault(known)) return .target;
    return if (isOutside(known)) .outside else .unknown;
}

/// The status with which libFuzzer ends when an input failed. It has others for
/// a time limit, a memory limit and an interrupt.
pub const engine_failure = 77;

/// Statuses that only the process's own code gives.
pub fn isFault(status: Status) bool {
    switch (status) {
        .signal => |signal| {
            for (if (native.windows) [_]std.c.SIG{ .SEGV, .ILL, .FPE, .ABRT } else [_]std.c.SIG{ .SEGV, .BUS, .ILL, .FPE, .TRAP, .ABRT }) |fault| if (signal == @backingInt(fault)) return true;
            return false;
        },
        .exit => |code| {
            if (code == engine_failure) return true;
            if (!native.windows) return false;
            for ([_]u32{
                0xC000_0005, // access violation
                0xC000_001D, // illegal instruction
                0xC000_0094, // integer division by zero
                0xC000_0095, // integer overflow
                0xC000_0096, // privileged instruction
                0xC000_00FD, // stack overflow
                0xC000_0374, // heap corruption
                0xC000_0409, // stack buffer overrun, and a fast fail
                0x8000_0003, // breakpoint
                3, // `abort`
            }) |fault| if (code == fault) return true;
            return false;
        },
    }
}

/// On POSIX no code raises these signals by going wrong. SIGKILL is also what
/// Linux sends when the machine runs out of memory.
///
/// On Windows a process that is terminated ends with the status that its killer
/// chose: 1 from `taskkill` and Task Manager, -1 from .NET, which PowerShell
/// uses, and STATUS_CONTROL_C_EXIT from Ctrl-C and a closed console.
fn isOutside(status: Status) bool {
    return switch (status) {
        .signal => |signal| if (native.windows) false else for ([_]std.c.SIG{ .KILL, .TERM, .INT, .HUP, .QUIT, .XCPU }) |outside| {
            if (signal == @backingInt(outside)) break true;
        } else false,
        .exit => |code| native.windows and (code == 1 or code == 0xFFFF_FFFF or code == 0xC000_013A),
    };
}

test "only a fault or the process's own words put its end on the code it ran" {
    for ([_]bool{ false, true }) |named| {
        try std.testing.expectEqual(Cause.clean, cause(.{ .exit = 0 }, named));
        try std.testing.expectEqual(if (named) Cause.target else .unknown, cause(null, named));
        try std.testing.expectEqual(if (named) Cause.target else .unknown, cause(.{ .exit = 71 }, named));
        try std.testing.expectEqual(if (named) Cause.target else if (native.windows) .outside else .unknown, cause(.{ .exit = 1 }, named));
        if (!native.windows) for ([_]std.c.SIG{ .KILL, .TERM, .INT }) |signal| try std.testing.expectEqual(if (named) Cause.target else .outside, cause(.{ .signal = @backingInt(signal) }, named));
        for ([_]std.c.SIG{ .SEGV, .ABRT }) |signal| try std.testing.expectEqual(Cause.target, cause(.{ .signal = @backingInt(signal) }, named));
    }
    try std.testing.expectEqual(Cause.target, cause(.{ .exit = engine_failure }, false));
    if (native.windows) {
        for ([_]u32{ 0xC000_0005, 0xC000_00FD, 3 }) |code| try std.testing.expectEqual(Cause.target, cause(.{ .exit = code }, false));
        for ([_]u32{ 0xFFFF_FFFF, 0xC000_013A }) |code| try std.testing.expectEqual(Cause.outside, cause(.{ .exit = code }, false));
        try std.testing.expectEqual(Cause.unknown, cause(.{ .exit = 0xC000_0142 }, false));
    }
}
