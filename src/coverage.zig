//! The program's own coverage counters, and whether libFuzzer is reading them.
//!
//! `roc build --fuzz` gives every edge an 8-bit counter and lists the edges in
//! a PC table. On Linux and macOS the compiled program registers both with
//! libFuzzer from a constructor. A Windows program has the sections and no
//! constructor, so the host registers them there.
//!
//! libFuzzer runs without them too. It then has no way to tell one input from
//! another and becomes a random generator that finds only what chance finds,
//! so a campaign may not call that a pass. `arm` and `observe` establish the
//! fact by what libFuzzer does, and not by who was supposed to register:
//! libFuzzer zeroes every registered counter before each input, so counters
//! set before the first input are zero when it starts only if they are its.
const std = @import("std");
const native = @import("native.zig");
const capture = @import("perf/capture.zig");

extern "c" fn __sanitizer_cov_8bit_counters_init(start: [*]u8, stop: [*]u8) void;
extern "c" fn __sanitizer_cov_pcs_init(begin: [*]const usize, end: [*]const usize) void;

pub const Probe = struct {
    counters: []u8 = &.{},
    armed: bool = false,

    /// Mark every counter, before libFuzzer runs its first input.
    pub fn arm(self: *Probe, counters: []u8) void {
        @memset(counters, 1);
        self.* = .{ .counters = counters, .armed = true };
    }

    /// At the start of the first input: how many counters libFuzzer cleared.
    /// It is all of them or it is 0, since a region is registered as a whole.
    /// Null for every later input.
    pub fn observe(self: *Probe) ?usize {
        if (!self.armed) return null;
        self.armed = false;
        return if (std.mem.allEqual(u8, self.counters, 0)) self.counters.len else 0;
    }
};

pub var probe: Probe = .{};

/// How many counters this executable was built with; 0 without `--fuzz`.
pub fn built() usize {
    return capture.sancov().counters.len;
}

/// Give libFuzzer the program's counters where the program does not, and arm
/// the probe. Call once, before any other region is registered: libFuzzer
/// ignores a region that repeats the last one, so this stays correct if a
/// compiler starts to emit the constructor on Windows as well.
pub fn register() void {
    const program = capture.sancov();
    // libFuzzer exits when the two tables disagree. Without them the campaign
    // reports the missing feedback, which says more.
    if (native.windows and program.counters.len != 0 and program.counters.len == program.pcs.len) {
        const start = program.counters.ptr;
        const pcs: [*]const usize = @ptrCast(program.pcs.ptr);
        __sanitizer_cov_8bit_counters_init(start, start + program.counters.len);
        __sanitizer_cov_pcs_init(pcs, pcs + 2 * program.pcs.len);
    }
    probe.arm(program.counters);
}

test "only counters that libFuzzer clears count as feedback" {
    var counters: [5]u8 = @splat(0);
    var subject: Probe = .{};
    try std.testing.expectEqual(@as(?usize, null), subject.observe());
    subject.arm(&counters);
    try std.testing.expectEqual(@as(?usize, 0), subject.observe());
    subject.arm(&counters);
    @memset(&counters, 0);
    try std.testing.expectEqual(@as(?usize, counters.len), subject.observe());
    // The program sets counters from here on; they say nothing more.
    counters[2] = 1;
    try std.testing.expectEqual(@as(?usize, null), subject.observe());
}

test "a partly cleared region is not feedback" {
    var counters: [5]u8 = @splat(0);
    var subject: Probe = .{};
    subject.arm(&counters);
    @memset(counters[0..4], 0);
    try std.testing.expectEqual(@as(?usize, 0), subject.observe());
}

test "a build without counters has no feedback" {
    var subject: Probe = .{};
    subject.arm(&.{});
    try std.testing.expectEqual(@as(?usize, 0), subject.observe());
}
