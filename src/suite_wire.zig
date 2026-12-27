//! Target-to-supervisor telemetry. Only the suite worker owns this descriptor.
//! Its subprocesses retain their ordinary stdout/stderr and close the stream
//! on exec. The supervisor commits complete frames, independently of exit.
const std = @import("std");
const native = @import("native.zig");
const verdicts = @import("verdict.zig");

pub const max_payload = 64 * 1024 * 1024;
pub const header_size = 8;
var fd: ?c_int = null;

pub const Tag = enum(u32) {
    model_runs = 1,
    model_depth_frontier,
    model_rules,
    model_events,
    model_trace_steps,
    model_abstract_edges,
    solve_claims,
    solve_variables,
    solve_blast_ops,
    solve_eval_nodes,
    solve_start,
    verdict,
    fuzz_tick,
    fuzz_example,
    fuzz_goal,
    fuzz_report,
    fuzz_witness,
    bench_case,
    bench_report,
    profile_report,
    profile_witness,
    run_measurement,
    fuzz_frontier = 24,
    model_fuzz,
    fuzz_region_summary = 26,
    fuzz_witness_text,
    fuzz_shrink,
    worker_note = 29,
    mutant_summary = 30,
    mutant_result = 31,
};

/// The witness a goal's first input names, as a digest or null. A report's
/// inventory holds an `input_path`, which is null when the worker kept no
/// copy of the input and so sent none. A `fuzz_goal` frame has no path, and
/// holds a digest only for an input the worker sent.
pub fn goalWitness(first: std.json.Value) std.json.Value {
    if (first != .object) return .null;
    if (first.object.get("input_path")) |path| if (path == .null) return .null;
    return first.object.get("input_sha256") orelse .null;
}

/// The witness an exploration finding names, as a digest or null. The worker
/// sends the input it captured, which is the finding's input only when the
/// capture is complete.
pub fn findingWitness(exploration: std.json.Value) std.json.Value {
    if (exploration != .object) return .null;
    const complete = exploration.object.get("original_input_complete") orelse return .null;
    if (complete != .bool or !complete.bool) return .null;
    const path = exploration.object.get("original_input") orelse return .null;
    if (path == .null) return .null;
    return exploration.object.get("original_input_sha256") orelse .null;
}

pub fn attach() !void {
    if (native.windows) {
        const channel = native.star_attach();
        if (channel < 0) return error.NoTelemetryChannel;
        fd = channel;
        return;
    }
    const channel = std.c.fcntl(1, std.c.F.DUPFD_CLOEXEC, @as(c_int, 3));
    if (channel < 0) return error.NoTelemetryChannel;
    errdefer _ = std.c.close(channel);
    if (std.c.dup2(2, 1) < 0) return error.CannotRedirectWorkerOutput;
    fd = channel;
}

pub fn active() bool {
    return fd != null;
}

/// Close the inherited telemetry descriptor copy inside a forked probe child.
pub fn detachForProbeChild() void {
    const channel = fd orelse return;
    if (!native.windows) _ = std.c.close(channel);
    fd = null;
}

/// End the worker, and say why on the line that the supervisor takes the
/// target's reason from.
fn stop(comptime fmt: []const u8, args: anytype) noreturn {
    var buffer: [512]u8 = undefined;
    const line = std.fmt.bufPrint(&buffer, verdicts.worker_mark ++ fmt ++ "\n", args) catch verdicts.worker_mark ++ "the worker could not report to the suite\n";
    _ = native.write(2, line.ptr, line.len);
    std.c._exit(2);
}

/// The most bytes one message may hold. A test lowers it with
/// ROC_STAR_SUITE_MESSAGE_LIMIT, in bytes; nothing raises it.
pub fn messageLimit() usize {
    const lower = std.c.getenv("ROC_STAR_SUITE_MESSAGE_LIMIT") orelse return max_payload;
    return @min(max_payload, std.fmt.parseUnsigned(usize, std.mem.span(lower), 10) catch stop("ROC_STAR_SUITE_MESSAGE_LIMIT needs a whole number of bytes", .{}));
}

fn checkLength(tag: Tag, length: usize) void {
    const limit = messageLimit();
    if (length > limit) stop("the {s} message to the suite holds {d} bytes, over the limit of {d}", .{ @tagName(tag), length, limit });
}

fn write(channel: c_int, bytes: []const u8) void {
    var left = bytes;
    while (left.len > 0) {
        const n = native.write(channel, left.ptr, left.len);
        if (!native.windows and n < 0 and std.posix.errno(n) == .INTR) continue;
        if (n <= 0) stop("the suite stopped reading what its worker reports", .{});
        left = left[@intCast(n)..];
    }
}

/// Set by a run outside a suite that reports on its own rows.
pub var observer: ?*const fn (Tag, []const u8) void = null;

pub fn emitRaw(tag: Tag, payload: []const u8) void {
    const channel = fd orelse {
        if (observer) |observe| observe(tag, payload);
        return;
    };
    checkLength(tag, payload.len);
    var header: [header_size]u8 = undefined;
    std.mem.writeInt(u32, header[0..4], @backingInt(tag), .little);
    std.mem.writeInt(u32, header[4..8], @intCast(payload.len), .little);
    write(channel, &header);
    write(channel, payload);
}

pub fn emit(tag: Tag, value: anytype) void {
    if (!active()) return;
    const gpa = std.heap.c_allocator;
    const bytes = std.json.Stringify.valueAlloc(gpa, value, .{}) catch stop("out of memory for the {s} message to the suite", .{@tagName(tag)});
    defer gpa.free(bytes);
    emitRaw(tag, bytes);
}

/// Binary witness records preserve arbitrary bytes without JSON escaping.
pub fn emitWitness(bytes: []const u8, shown: ?[]const u8) void {
    const channel = fd orelse return;
    const shown_text = shown orelse "";
    checkLength(.profile_witness, bytes.len + shown_text.len + 4);
    var header: [header_size + 4]u8 = undefined;
    std.mem.writeInt(u32, header[0..4], @backingInt(Tag.profile_witness), .little);
    std.mem.writeInt(u32, header[4..8], @intCast(bytes.len + shown_text.len + 4), .little);
    std.mem.writeInt(u32, header[8..12], @intCast(shown_text.len), .little);
    write(channel, &header);
    write(channel, shown_text);
    write(channel, bytes);
}
