//! Lets libFuzzer report a stack overflow, and save the input that caused it.
//!
//! libFuzzer installs crash handlers but gives them no stack, so the handler
//! of an overflow faults at once and the process ends without a word.
const std = @import("std");
const native = @import("native.zig");

const reserved_bytes = 256 * 1024;

/// Call before libFuzzer installs its handlers, on the thread that runs inputs.
pub fn reserve() void {
    if (native.windows) windows.reserve() else posix.reserve();
}

const posix = struct {
    var stack: [reserved_bytes]u8 align(16) = undefined;

    fn reserve() void {
        var alternate: std.c.stack_t = undefined;
        alternate.sp = &stack;
        alternate.size = stack.len;
        alternate.flags = 0;
        if (std.c.sigaltstack(&alternate, null) != 0) return;
        // libFuzzer replaces a default handler and keeps this flag of it.
        var action: std.c.Sigaction = .{ .handler = .{ .handler = std.c.SIG.DFL }, .mask = undefined, .flags = std.c.SA.ONSTACK };
        _ = std.c.sigemptyset(&action.mask);
        _ = std.c.sigaction(.SEGV, &action, null);
        // macOS reports the guard page as a bus error.
        _ = std.c.sigaction(.BUS, &action, null);
    }
};

const windows = struct {
    const stack_overflow: u32 = 0xC00000FD;
    const continue_search: c_long = 0;
    const Pointers = extern struct { record: *const extern struct { code: u32 }, context: *anyopaque };
    const Filter = *const fn (*const Pointers) callconv(.winapi) c_long;

    extern "kernel32" fn SetThreadStackGuarantee(*u32) callconv(.winapi) c_int;
    extern "kernel32" fn AddVectoredExceptionHandler(u32, Filter) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn SetUnhandledExceptionFilter(?Filter) callconv(.winapi) ?Filter;

    fn reserve() void {
        var bytes: u32 = reserved_bytes;
        _ = SetThreadStackGuarantee(&bytes);
        _ = AddVectoredExceptionHandler(1, &onException);
    }

    /// Windows walks the stack to find a handler and gives up on a deep one,
    /// before it asks the filter that libFuzzer installed. Ask it here: it
    /// reports the crash, saves the input and ends the process.
    fn onException(pointers: *const Pointers) callconv(.winapi) c_long {
        if (pointers.record.code != stack_overflow) return continue_search;
        const filter = SetUnhandledExceptionFilter(null) orelse return continue_search;
        return filter(pointers);
    }
};
