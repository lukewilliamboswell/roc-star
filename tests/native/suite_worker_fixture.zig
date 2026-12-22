//! A suite worker that misbehaves on request, for the supervisor's stream and
//! grading tests in `src/suite_command.zig`. No Roc compiler is involved.
//!
//! The supervisor starts it as `FIXTURE __suite_worker __suite_verify
//! --target=CASE` and reads frames from its standard output. `CASE` chooses
//! what it sends and how it ends; see `Case`.
const std = @import("std");
const builtin = @import("builtin");

const is_windows = builtin.os.tag == .windows;
extern "c" fn _write(c_int, [*]const u8, c_uint) c_int;
extern "c" fn _setmode(c_int, c_int) c_int;
extern "kernel32" fn Sleep(u32) callconv(.winapi) void;
extern "kernel32" fn ExitProcess(u32) callconv(.winapi) noreturn;

/// Tags of `src/suite_wire.zig`.
const solve_claims = 7;
const solve_variables = 8;
const solve_start = 11;
const verdict = 12;
const fuzz_example = 14;
const fuzz_goal = 15;
const fuzz_witness = 17;
const worker_note = 29;

fn send(bytes: []const u8) void {
    var left = bytes;
    while (left.len > 0) {
        const n: isize = if (is_windows) _write(1, left.ptr, @intCast(@min(left.len, 1 << 20))) else std.c.write(1, left.ptr, left.len);
        if (n <= 0) std.c._exit(9);
        left = left[@intCast(n)..];
    }
}

fn header(tag: u32, len: u32) void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u32, bytes[0..4], tag, .little);
    std.mem.writeInt(u32, bytes[4..8], len, .little);
    send(&bytes);
}

fn frame(tag: u32, payload: []const u8) void {
    header(tag, @intCast(payload.len));
    send(payload);
}

fn sleepForever() noreturn {
    while (true) {
        if (is_windows) Sleep(1000) else _ = std.c.nanosleep(&.{ .sec = 1, .nsec = 0 }, null);
    }
}

const claim = "{\"claim_index\":0,\"name\":\"c\",\"query_kind\":\"prove\",\"verdict\":\"Proved\",\"conflict_budget\":10}";
const unsent = "0000000000000000000000000000000000000000000000000000000000000000";

/// Each case names what a supervisor must make of it.
const Case = enum { pass, finding, @"passing-verdict-then-exit-3", @"finding-verdict-then-exit-0", @"two-verdicts", @"no-verdict-exit-0", @"no-verdict-exit-1", truncated, @"invalid-tag", @"too-large", @"unknown-claim", @"missing-witness", @"unsent-goal-witness", @"witness-then-example", @"bad-json", crash, hang, flood };

fn run(case: Case) u8 {
    switch (case) {
        // A claim, its verdict and a clean exit.
        .pass => {
            frame(solve_start, "{\"claim_index\":0}");
            frame(solve_claims, claim);
            frame(solve_variables, "{\"claim_index\":0,\"solution_index\":0,\"var_order\":0,\"name\":\"x\",\"sort\":\"uint\",\"width_bits\":8}");
            frame(verdict, "0");
            return 0;
        },
        .finding => {
            frame(verdict, "2");
            return 1;
        },
        // A passing verdict from a worker that then fails.
        .@"passing-verdict-then-exit-3" => {
            frame(verdict, "0");
            return 3;
        },
        .@"finding-verdict-then-exit-0" => {
            frame(verdict, "2");
            return 0;
        },
        .@"two-verdicts" => {
            frame(verdict, "2");
            frame(verdict, "0");
            return 0;
        },
        .@"no-verdict-exit-0" => {
            return 0;
        },
        .@"no-verdict-exit-1" => {
            return 1;
        },
        // The stream stops five bytes into a header.
        .truncated => {
            frame(verdict, "0");
            send(&.{ verdict, 0, 0, 0, 1 });
            return 0;
        },
        .@"invalid-tag" => {
            frame(verdict, "0");
            header(99, 0);
            return 0;
        },
        .@"too-large" => {
            header(worker_note, 64 * 1024 * 1024 + 1);
            return 0;
        },
        // Details of a claim that was never sent.
        .@"unknown-claim" => {
            frame(solve_variables, "{\"claim_index\":7,\"solution_index\":0,\"var_order\":0,\"name\":\"x\",\"sort\":\"uint\",\"width_bits\":8}");
            frame(verdict, "0");
            return 0;
        },
        // An example whose input was never sent as a witness.
        .@"missing-witness" => {
            frame(fuzz_example, "{\"name\":\"e\",\"revision\":\"1\",\"outcome\":\"passed\",\"input_sha256\":\"" ++ unsent ++ "\"}");
            frame(verdict, "0");
            return 0;
        },
        // A goal whose witness was never sent.
        .@"unsent-goal-witness" => {
            frame(fuzz_goal, "{\"name\":\"g\",\"reached\":true,\"inputs\":1,\"first\":{\"source\":\"example\",\"input_sha256\":\"" ++ unsent ++ "\"}}");
            frame(verdict, "0");
            return 0;
        },
        .@"witness-then-example" => {
            frame(fuzz_witness, "abc");
            frame(fuzz_example, "{\"name\":\"e\",\"revision\":\"1\",\"outcome\":\"passed\",\"input_sha256\":\"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad\"}");
            frame(verdict, "0");
            return 0;
        },
        .@"bad-json" => {
            frame(worker_note, "not json");
            return 0;
        },
        // Ends as a native crash does: on Windows an exit status above 255.
        .crash => {
            frame(verdict, "0");
            if (is_windows) ExitProcess(0xC0000005);
            std.c.abort();
        },
        // Sends its verdict and never ends, so only a deadline stops it.
        .hang => {
            frame(verdict, "0");
            sleepForever();
        },
        // Writes notes faster than the supervisor stores them until it is stopped.
        .flood => {
            while (true) frame(worker_note, "{\"code\":\"flood\",\"message\":\"one of many\"}");
        },
    }
}

pub fn main(init: std.process.Init) !void {
    if (is_windows) _ = _setmode(1, 0x8000);
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    // Asked to measure again by a dashboard server: take a moment, then pass.
    if (args.len > 1 and std.mem.eql(u8, args[1], "__suite_probe")) {
        if (is_windows) Sleep(200) else _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 200 * std.time.ns_per_ms }, null);
        std.c._exit(0);
    }
    const prefix = "--target=";
    for (args) |arg| {
        if (!std.mem.startsWith(u8, arg, prefix)) continue;
        if (std.meta.stringToEnum(Case, arg[prefix.len..])) |case| std.c._exit(run(case));
    }
    std.c._exit(64);
}
