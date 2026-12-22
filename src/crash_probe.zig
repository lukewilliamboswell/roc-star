//! Supervised crash-contract isolation for single-threaded workers (`check`,
//! `replay`, and `suite`). Probes never fork or spawn inside libFuzzer
//! `explore`.
const std = @import("std");
const builtin = @import("builtin");
const native = @import("native.zig");
const observation = @import("observation.zig");
const goals = @import("goals.zig");
const time_limit = @import("time_limit.zig");
const exit_cause = @import("exit_cause.zig");

pub const frame_magic = "RCP1";
pub const frame_header_size: usize = 24;
pub const max_tag_bytes: usize = goals.max_name_bytes - "crash:".len;
pub const max_expected_bytes: usize = 4096;
pub const max_status_bytes: usize = 4096;
pub const default_max_probes: usize = 64;
pub const hard_max_probes: usize = 256;
pub const default_timeout_ms: u64 = 2000;
pub const max_timeout_ms: u64 = 600_000;
/// The deadline of one input when `--timeout` does not set it, as in
/// quality_runner.zig.
const default_input_timeout_ms: u64 = 10_000;
pub const windows_job_memory_bytes: u64 = 512 * 1024 * 1024;
pub const windows_job_active_processes: u32 = 1;

/// Exit codes returned by an isolated probe child.
pub const exit_matched: u8 = 86;
pub const exit_mismatch: u8 = 87;
pub const exit_did_not_crash: u8 = 88;
pub const exit_nondeterminism: u8 = 89;
/// The probe used up its processor time.
pub const exit_timed_out: u8 = 90;
/// It was given up before it had, and has said so.
pub const exit_held: u8 = 91;

/// Outcome codes returned to `Star.crash_probe_enter!`.
pub const status_run_here: u8 = 0;
pub const status_matched: u8 = 1;
pub const status_did_not_crash: u8 = 2;
pub const status_wrong_message: u8 = 3;
pub const status_timed_out: u8 = 4;
pub const status_signaled: u8 = 5;
pub const status_skipped_in_explore: u8 = 6;

const env_mode = "ROC_STAR_CRASH_PROBE_MODE";
const env_max_probes = "ROC_STAR_CRASH_PROBE_MAX";
const env_timeout_ms = "ROC_STAR_CRASH_PROBE_TIMEOUT_MS";
const env_input_timeout_ms = "ROC_STAR_INPUT_TIMEOUT_MS";
const env_require = "ROC_STAR_REQUIRE_CRASH_PROBES";

extern "c" fn getenv(name: [*:0]const u8) ?[*:0]u8;
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn _close(fd: c_int) c_int;

pub const Mode = enum {
    auto,
    fork,
    reexec,

    pub fn name(self: Mode) [:0]const u8 {
        return switch (self) {
            .auto => "auto",
            .fork => "fork",
            .reexec => "reexec",
        };
    }
};

pub const Error = error{
    InvalidMode,
    ForkUnsupportedOnWindows,
    InvalidTagLength,
    ExpectedTooLong,
    InsideBenchRegion,
    InsideUserMeasureScope,
    InvalidFrame,
    FrameTooLarge,
    InvalidPriorOutcome,
};

pub const Frame = struct {
    probe_index: u32,
    tag: []const u8,
    expected: []const u8,
    input: []const u8,
    prior_outcomes: []const u8,
};

pub const HostHooks = struct {
    /// Rebind `engine` to private child storage and detach shared supervisor
    /// mappings (`worker_health`, `worker_regions`, `suite_wire`) after `fork()`.
    detach_for_child: *const fn () void,
    /// Returns `--target=NAME` (or empty if single-target).
    target_arg: *const fn () []const u8,
    /// Returns the active input bytes for the current worker invocation.
    current_input: *const fn () []const u8,
    /// Marks `"crash:<tag>"` in `goal_tracker` without polluting `healthUnmatchedMark`.
    on_goal_matched: *const fn (tag: []const u8) void,
    /// Fails the current input loudly (does not return).
    on_fail_input: *const fn (msg: []const u8) noreturn,
    /// The probe itself could not run: ends with exit status 2, which is no
    /// finding against the program (does not return).
    on_host_error: *const fn (msg: []const u8) noreturn,
    /// The probe was given up before it had used its time. A line says so, and
    /// the input is not judged (does not return).
    on_held: *const fn () noreturn,
};

var configured_mode: Mode = .auto;
var configured_max_probes: usize = default_max_probes;
var configured_timeout_ms: u64 = default_timeout_ms;
var configured_require: bool = false;
/// The supervisor stops this worker's input after this long.
var input_timeout_ms: u64 = default_input_timeout_ms;
var input_started: u64 = 0;

var in_child: bool = false;
var in_reexec_mode: bool = false;
var reexec_target_index: u32 = 0;
var reexec_entered_target: bool = false;
var reexec_tag_buf: [max_tag_bytes]u8 = undefined;
var reexec_tag_len: usize = 0;
var reexec_expected_buf: [max_expected_bytes]u8 = undefined;
var reexec_expected_len: usize = 0;
var reexec_prior_outcomes: [hard_max_probes]u8 = undefined;
var reexec_prior_count: usize = 0;
var reexec_cursor: usize = 0;

var active_expected_buf: [max_expected_bytes]u8 = undefined;
var active_expected_len: usize = 0;
var probe_status_fd: c_int = -1;
var probe_status_written: bool = false;
var probe_depth: u32 = 0;

var probe_count: usize = 0;
var prior_outcomes: [hard_max_probes]u8 = undefined;
var spawn_seq: u64 = 0;

fn io() std.Io {
    std.Io.Threaded.global_single_threaded.allocator = std.heap.c_allocator;
    return std.Io.Threaded.global_single_threaded.io();
}

fn writeFd(fd: c_int, bytes: []const u8) void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = native.write(fd, rest.ptr, rest.len);
        if (!native.windows and n < 0 and std.posix.errno(n) == .INTR) continue;
        if (n <= 0) return;
        rest = rest[@intCast(n)..];
    }
}

fn writeErr(bytes: []const u8) void {
    writeFd(2, bytes);
}

fn closeRawFd(fd: c_int) void {
    if (fd < 0) return;
    if (native.windows) {
        _ = _close(fd);
    } else {
        _ = std.c.close(fd);
    }
}

fn fatalUsage(message: []const u8) noreturn {
    writeErr("roc-star: ");
    writeErr(message);
    writeErr("\n");
    std.c._exit(2);
}

fn nowMs() u64 {
    if (native.windows) return native.nowNs() / std.time.ns_per_ms;
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ms_per_s + @as(u64, @intCast(ts.nsec)) / std.time.ns_per_ms;
}

fn sleepOneMs() void {
    if (native.windows) {
        native.Sleep(1);
    } else {
        var req: std.c.timespec = .{ .sec = 0, .nsec = std.time.ns_per_ms };
        _ = std.c.nanosleep(&req, null);
    }
}

pub fn parseMode(raw: []const u8, is_windows: bool) Error!Mode {
    if (std.mem.eql(u8, raw, "auto")) return .auto;
    if (std.mem.eql(u8, raw, "fork")) {
        if (is_windows) return error.ForkUnsupportedOnWindows;
        return .fork;
    }
    if (std.mem.eql(u8, raw, "reexec")) return .reexec;
    return error.InvalidMode;
}

pub fn effectiveMode(mode: Mode, is_windows: bool) Mode {
    return switch (mode) {
        .auto => if (is_windows) .reexec else .fork,
        .fork => .fork,
        .reexec => .reexec,
    };
}

pub fn checkTagAndExpected(tag: []const u8, expected: []const u8) Error!void {
    if (tag.len == 0 or tag.len > max_tag_bytes) return error.InvalidTagLength;
    if (expected.len > max_expected_bytes) return error.ExpectedTooLong;
}

/// Allow only the implicit `"$property"` wrapper from `Fuzz.target_with!`;
/// reject any user `Star.measure!` scope above the probe call.
pub fn checkMeasureGuard(eng: *const observation.Engine) Error!void {
    for (eng.stack[0..eng.depth]) |region_idx| {
        const name = &eng.regions[region_idx].name;
        const region_name = name.bytes[0..name.len];
        if (!std.mem.eql(u8, region_name, "$property")) return error.InsideUserMeasureScope;
    }
}

/// Length-prefixed substring match (safe for embedded NUL bytes).
/// Empty `expected` matches any crash message.
pub fn matchesExpected(message: []const u8, expected: []const u8) bool {
    if (expected.len == 0) return true;
    return std.mem.indexOf(u8, message, expected) != null;
}

pub fn encodeFrame(allocator: std.mem.Allocator, frame: Frame) ![]u8 {
    try checkTagAndExpected(frame.tag, frame.expected);
    if (frame.probe_index >= hard_max_probes) return error.InvalidFrame;
    if (frame.prior_outcomes.len != frame.probe_index) return error.InvalidFrame;
    for (frame.prior_outcomes) |outcome| {
        if (outcome < status_matched or outcome > status_signaled) return error.InvalidPriorOutcome;
    }
    const total = frame_header_size + frame.tag.len + frame.expected.len + frame.input.len + frame.prior_outcomes.len;
    const out = try allocator.alloc(u8, total);
    errdefer allocator.free(out);
    @memcpy(out[0..4], frame_magic);
    std.mem.writeInt(u32, out[4..8], frame.probe_index, .little);
    std.mem.writeInt(u32, out[8..12], @intCast(frame.tag.len), .little);
    std.mem.writeInt(u32, out[12..16], @intCast(frame.expected.len), .little);
    std.mem.writeInt(u32, out[16..20], @intCast(frame.input.len), .little);
    std.mem.writeInt(u32, out[20..24], @intCast(frame.prior_outcomes.len), .little);
    var pos: usize = frame_header_size;
    @memcpy(out[pos .. pos + frame.tag.len], frame.tag);
    pos += frame.tag.len;
    @memcpy(out[pos .. pos + frame.expected.len], frame.expected);
    pos += frame.expected.len;
    @memcpy(out[pos .. pos + frame.input.len], frame.input);
    pos += frame.input.len;
    @memcpy(out[pos .. pos + frame.prior_outcomes.len], frame.prior_outcomes);
    return out;
}

pub fn decodeFrame(bytes: []const u8, max_input_bytes: usize) Error!Frame {
    if (bytes.len < frame_header_size) return error.InvalidFrame;
    if (!std.mem.eql(u8, bytes[0..4], frame_magic)) return error.InvalidFrame;
    const probe_index = std.mem.readInt(u32, bytes[4..8], .little);
    const tag_len = std.mem.readInt(u32, bytes[8..12], .little);
    const expected_len = std.mem.readInt(u32, bytes[12..16], .little);
    const input_len = std.mem.readInt(u32, bytes[16..20], .little);
    const prior_count = std.mem.readInt(u32, bytes[20..24], .little);
    if (probe_index >= hard_max_probes) return error.InvalidFrame;
    if (tag_len == 0 or tag_len > max_tag_bytes) return error.InvalidTagLength;
    if (expected_len > max_expected_bytes) return error.ExpectedTooLong;
    if (input_len > max_input_bytes) return error.FrameTooLarge;
    if (prior_count != probe_index) return error.InvalidFrame;
    const total: u64 = @as(u64, frame_header_size) + tag_len + expected_len + input_len + prior_count;
    if (total != bytes.len) return error.InvalidFrame;
    var pos: usize = frame_header_size;
    const tag = bytes[pos .. pos + tag_len];
    pos += tag_len;
    const expected = bytes[pos .. pos + expected_len];
    pos += expected_len;
    const input = bytes[pos .. pos + input_len];
    pos += input_len;
    const priors = bytes[pos .. pos + prior_count];
    for (priors) |outcome| {
        if (outcome < status_matched or outcome > status_signaled) return error.InvalidPriorOutcome;
    }
    return .{
        .probe_index = probe_index,
        .tag = tag,
        .expected = expected,
        .input = input,
        .prior_outcomes = priors,
    };
}

fn parseMaxProbes(raw: []const u8) usize {
    const parsed = std.fmt.parseUnsigned(usize, raw, 10) catch fatalUsage("invalid --max-crash-probes value (expected integer in 1..256)");
    if (parsed == 0 or parsed > hard_max_probes) fatalUsage("--max-crash-probes must be in 1..256");
    return parsed;
}

fn parseTimeoutMs(raw: []const u8) u64 {
    const parsed = std.fmt.parseUnsigned(u64, raw, 10) catch fatalUsage("invalid --crash-probe-timeout-ms value (expected integer in 1..600000)");
    if (parsed == 0 or parsed > max_timeout_ms) fatalUsage("--crash-probe-timeout-ms must be in 1..600000");
    return parsed;
}

fn parseModeOrFatal(source: []const u8, raw: []const u8) Mode {
    return parseMode(raw, native.windows) catch |err| switch (err) {
        error.ForkUnsupportedOnWindows => fatalUsage("--crash-probes=fork is not supported on Windows; use auto or reexec"),
        else => {
            var buf: [256]u8 = undefined;
            fatalUsage(std.fmt.bufPrint(&buf, "invalid crash-probe mode in {s}: '{s}' (expected auto, fork, or reexec)", .{ source, raw }) catch "invalid crash-probe mode");
        },
    };
}

fn setEnvOrFatal(key: [*:0]const u8, value: [*:0]const u8) void {
    if (setenv(key, value, 1) != 0) fatalUsage("cannot propagate crash-probe settings to workers");
}

/// Strip crash-probe flags from argv (stopping before `raw`), validate them,
/// and propagate scalar configuration to child workers via environment variables.
/// Probe payloads (`tag`, `expected`, `input`) never enter environment variables.
pub fn configure(argc: *c_int, argv: *[*][*:0]u8) void {
    var mode_arg: ?Mode = null;
    var max_arg: ?usize = null;
    var timeout_arg: ?u64 = null;
    var require_arg: bool = false;
    var saw_command = false;
    var input: usize = 1;
    var output: usize = 1;
    const original_count: usize = @intCast(argc.*);

    while (input < original_count) : (input += 1) {
        const arg = std.mem.span(argv.*[input]);
        if (!saw_command and !std.mem.startsWith(u8, arg, "-")) {
            saw_command = true;
            if (std.mem.eql(u8, arg, "raw")) {
                while (input < original_count) : (input += 1) {
                    argv.*[output] = argv.*[input];
                    output += 1;
                }
                break;
            }
        }
        if (std.mem.eql(u8, arg, "--target") or std.mem.eql(u8, arg, "--mutant") or std.mem.eql(u8, arg, "--policy")) {
            argv.*[output] = argv.*[input];
            output += 1;
            if (input + 1 < original_count) {
                input += 1;
                argv.*[output] = argv.*[input];
                output += 1;
            }
            continue;
        }
        if (std.mem.eql(u8, arg, "--crash-probes") or std.mem.startsWith(u8, arg, "--crash-probes=")) {
            const raw = if (std.mem.eql(u8, arg, "--crash-probes")) blk: {
                input += 1;
                if (input >= original_count) fatalUsage("--crash-probes requires auto, fork, or reexec");
                break :blk std.mem.span(argv.*[input]);
            } else arg["--crash-probes=".len..];
            mode_arg = parseModeOrFatal("--crash-probes", raw);
        } else if (std.mem.eql(u8, arg, "--max-crash-probes") or std.mem.startsWith(u8, arg, "--max-crash-probes=")) {
            const raw = if (std.mem.eql(u8, arg, "--max-crash-probes")) blk: {
                input += 1;
                if (input >= original_count) fatalUsage("--max-crash-probes requires an integer");
                break :blk std.mem.span(argv.*[input]);
            } else arg["--max-crash-probes=".len..];
            max_arg = parseMaxProbes(raw);
        } else if (std.mem.eql(u8, arg, "--crash-probe-timeout-ms") or std.mem.startsWith(u8, arg, "--crash-probe-timeout-ms=")) {
            const raw = if (std.mem.eql(u8, arg, "--crash-probe-timeout-ms")) blk: {
                input += 1;
                if (input >= original_count) fatalUsage("--crash-probe-timeout-ms requires milliseconds");
                break :blk std.mem.span(argv.*[input]);
            } else arg["--crash-probe-timeout-ms=".len..];
            timeout_arg = parseTimeoutMs(raw);
        } else if (std.mem.eql(u8, arg, "--crash-probe-timeout") or std.mem.startsWith(u8, arg, "--crash-probe-timeout=")) {
            const raw = if (std.mem.eql(u8, arg, "--crash-probe-timeout")) blk: {
                input += 1;
                if (input >= original_count) fatalUsage("--crash-probe-timeout requires milliseconds");
                break :blk std.mem.span(argv.*[input]);
            } else arg["--crash-probe-timeout=".len..];
            timeout_arg = parseTimeoutMs(raw);
        } else if (std.mem.eql(u8, arg, "--require-crash-probes")) {
            require_arg = true;
        } else {
            argv.*[output] = argv.*[input];
            output += 1;
        }
    }
    argc.* = @intCast(output);

    if (mode_arg) |m| {
        configured_mode = m;
        setEnvOrFatal(env_mode, m.name().ptr);
    } else if (getenv(env_mode)) |inherited| {
        const raw = std.mem.span(inherited);
        configured_mode = if (raw.len == 0) .auto else parseModeOrFatal(env_mode, raw);
    } else {
        configured_mode = .auto;
    }

    if (max_arg) |m| {
        configured_max_probes = m;
        var buf: [32]u8 = undefined;
        const val = std.fmt.bufPrintSentinel(&buf, "{d}", .{m}, 0) catch unreachable;
        setEnvOrFatal(env_max_probes, val.ptr);
    } else if (getenv(env_max_probes)) |inherited| {
        const raw = std.mem.span(inherited);
        configured_max_probes = if (raw.len == 0) default_max_probes else parseMaxProbes(raw);
    } else {
        configured_max_probes = default_max_probes;
    }

    if (timeout_arg) |t| {
        configured_timeout_ms = t;
        var buf: [32]u8 = undefined;
        const val = std.fmt.bufPrintSentinel(&buf, "{d}", .{t}, 0) catch unreachable;
        setEnvOrFatal(env_timeout_ms, val.ptr);
    } else if (getenv(env_timeout_ms)) |inherited| {
        const raw = std.mem.span(inherited);
        configured_timeout_ms = if (raw.len == 0) default_timeout_ms else parseTimeoutMs(raw);
    } else {
        configured_timeout_ms = default_timeout_ms;
    }

    configureInputTimeout(argv.*[1..@intCast(@max(argc.*, 1))]);

    if (require_arg) {
        configured_require = true;
        setEnvOrFatal(env_require, "1");
    } else if (getenv(env_require)) |inherited| {
        configured_require = std.mem.eql(u8, std.mem.span(inherited), "1");
    } else {
        configured_require = false;
    }
}

/// A command says how long one input may take, or takes the default, and its
/// workers inherit that. A suite's own `--timeout` is for a whole target, and
/// each of its workers is a command that sets this again.
fn configureInputTimeout(arguments: []const [*:0]u8) void {
    var seconds: ?u64 = null;
    for (arguments) |argument| {
        const arg = std.mem.span(argument);
        if (std.mem.eql(u8, arg, "__quality-worker")) {
            const inherited = getenv(env_input_timeout_ms) orelse return;
            input_timeout_ms = std.fmt.parseUnsigned(u64, std.mem.span(inherited), 10) catch default_input_timeout_ms;
            return;
        }
        if (std.mem.startsWith(u8, arg, "--timeout=")) seconds = std.fmt.parseUnsigned(u64, arg["--timeout=".len..], 10) catch null;
    }
    input_timeout_ms = if (seconds) |given| given *| std.time.ms_per_s else default_input_timeout_ms;
    var buf: [32]u8 = undefined;
    const val = std.fmt.bufPrintSentinel(&buf, "{d}", .{input_timeout_ms}, 0) catch unreachable;
    setEnvOrFatal(env_input_timeout_ms, val.ptr);
}

/// Whether `--require-crash-probes` must reject `command` with exit code 2.
pub fn shouldRejectRequireCommand(command: []const u8, suite_worker: bool) bool {
    return std.mem.eql(u8, command, "explore") or
        std.mem.eql(u8, command, "run") or
        (std.mem.startsWith(u8, command, "-") and !std.mem.eql(u8, command, "--help") and !std.mem.eql(u8, command, "-h")) or
        (std.mem.eql(u8, command, "__quality-explore") and !suite_worker);
}

/// Fail immediately with exit code 2 when `--require-crash-probes` is passed
/// to `explore` or `run`.
pub fn validateCommand(argc: c_int, argv: [*][*:0]u8, suite_worker: bool) void {
    if (!configured_require) return;
    const command: []const u8 = if (argc >= 2) std.mem.span(argv[1]) else "run";
    if (shouldRejectRequireCommand(command, suite_worker)) {
        fatalUsage("--require-crash-probes cannot be used with explore or run; crash probes execute only in check, replay, and suite");
    }
}

/// Reset per-input probe state at the start of a single-threaded worker input.
pub fn beginInput() void {
    probe_count = 0;
    probe_depth = 0;
    in_child = false;
    input_started = nowMs();
}

pub fn inChild() bool {
    return in_child;
}

pub fn inReexecBeforeTarget() bool {
    return in_reexec_mode and !in_child;
}

/// Called inside a probe child on `roc_crashed`. Uses only stack buffers and
/// raw `write` + `_exit` so `perf.flushWitnesses()` and `atexit` never run.
pub fn childCrashed(msg: []const u8) noreturn {
    if (probe_status_fd >= 0 and !probe_status_written) {
        const cap = @min(msg.len, max_status_bytes);
        writeFd(probe_status_fd, msg[0..cap]);
        probe_status_written = true;
    }
    closeRawFd(probe_status_fd);
    probe_status_fd = -1;
    const matched = matchesExpected(msg, active_expected_buf[0..active_expected_len]);
    std.c._exit(if (matched) exit_matched else exit_mismatch);
}

/// Called inside a probe child on `roc_expect_failed`. An inline `expect`
/// failure must never satisfy a crash contract (`_exit(87)`).
pub fn childExpectFailed(msg: []const u8) noreturn {
    if (probe_status_fd >= 0 and !probe_status_written) {
        const cap = @min(msg.len, max_status_bytes);
        writeFd(probe_status_fd, msg[0..cap]);
        probe_status_written = true;
    }
    closeRawFd(probe_status_fd);
    probe_status_fd = -1;
    std.c._exit(exit_mismatch);
}

/// Called at the very top of `finishRocFailure()` inside a probe child, before
/// `perf.flushWitnesses()`.
pub fn childUnexpectedFailure() noreturn {
    if (probe_status_fd >= 0 and !probe_status_written) {
        writeFd(probe_status_fd, "unexpected host failure");
        probe_status_written = true;
    }
    closeRawFd(probe_status_fd);
    probe_status_fd = -1;
    std.c._exit(exit_mismatch);
}

/// Called when `body!()` returns normally inside a probe child.
pub fn childDidNotCrash() noreturn {
    closeRawFd(probe_status_fd);
    probe_status_fd = -1;
    std.c._exit(exit_did_not_crash);
}

pub fn reexecDidNotReachTarget() noreturn {
    writeErr("[roc-star crash probe] reexec child exited without reaching target probe\n");
    closeRawFd(probe_status_fd);
    probe_status_fd = -1;
    std.c._exit(exit_nondeterminism);
}

/// Prepare a `reexec` child process from a validated `RCP1` frame and raw
/// status file descriptor.
pub fn enterReexecChild(frame: Frame, status_fd: c_int) void {
    in_reexec_mode = true;
    in_child = false;
    reexec_target_index = frame.probe_index;
    reexec_entered_target = false;
    reexec_tag_len = frame.tag.len;
    @memcpy(reexec_tag_buf[0..frame.tag.len], frame.tag);
    reexec_expected_len = frame.expected.len;
    @memcpy(reexec_expected_buf[0..frame.expected.len], frame.expected);
    reexec_prior_count = frame.prior_outcomes.len;
    @memcpy(reexec_prior_outcomes[0..frame.prior_outcomes.len], frame.prior_outcomes);
    reexec_cursor = 0;
    probe_status_fd = status_fd;
    probe_status_written = false;
    probe_depth = 0;
}

/// Enter a crash-contract probe. Caller must already have decref'd the RocStr
/// arguments after copying them into stack slices or checking bounds.
pub fn enter(
    tag: []const u8,
    expected: []const u8,
    standalone_worker: bool,
    bench_measuring: bool,
    eng: *const observation.Engine,
    hooks: HostHooks,
) u8 {
    checkTagAndExpected(tag, expected) catch |err| switch (err) {
        error.InvalidTagLength => hooks.on_fail_input("crash probe tag must be 1..122 UTF-8 bytes"),
        error.ExpectedTooLong => hooks.on_fail_input("crash probe expected substring exceeds 4096 bytes"),
        else => hooks.on_fail_input("invalid crash probe arguments"),
    };
    if (bench_measuring) {
        hooks.on_fail_input("crash probes are forbidden inside Bench timed regions");
    }
    checkMeasureGuard(eng) catch {
        hooks.on_fail_input("crash probes are forbidden inside user Star.measure! scopes");
    };
    if (probe_depth > 0 or in_child) {
        writeErr("[roc-star crash probe] nested crash probes are forbidden\n");
        std.c._exit(exit_nondeterminism);
    }
    if (in_reexec_mode) {
        if (reexec_cursor < reexec_target_index) {
            const outcome = reexec_prior_outcomes[reexec_cursor];
            reexec_cursor += 1;
            return outcome;
        }
        if (reexec_cursor > reexec_target_index or reexec_entered_target) {
            writeErr("[roc-star crash probe] reexec probe index mismatch\n");
            std.c._exit(exit_nondeterminism);
        }
        if (!std.mem.eql(u8, tag, reexec_tag_buf[0..reexec_tag_len]) or
            !std.mem.eql(u8, expected, reexec_expected_buf[0..reexec_expected_len]))
        {
            writeErr("[roc-star crash probe] reexec control-flow mismatch at target probe\n");
            std.c._exit(exit_nondeterminism);
        }
        reexec_entered_target = true;
        reexec_cursor += 1;
        // The parent starts the probe's clock when it sees this.
        writeFd(probe_status_fd, &.{at_probe});
        active_expected_len = expected.len;
        @memcpy(active_expected_buf[0..expected.len], expected);
        probe_depth = 1;
        in_child = true;
        time_limit.beginProbe(configured_timeout_ms, &leaveTimedOut, &leaveHeld);
        return status_run_here;
    }
    if (!standalone_worker) {
        return status_skipped_in_explore;
    }
    if (probe_count >= configured_max_probes or probe_count >= hard_max_probes) {
        hooks.on_fail_input("crash probe limit exceeded for this input");
    }

    const mode = effectiveMode(configured_mode, native.windows);
    const outcome = switch (mode) {
        .fork => if (native.windows) unreachable else runForkProbe(tag, expected, hooks),
        .reexec => runReexecProbe(tag, expected, hooks),
        .auto => unreachable,
    };
    const result = switch (outcome) {
        .status => |code| code,
        .fail => |msg| hooks.on_fail_input(msg),
        .host => |msg| hooks.on_host_error(msg),
        .held => hooks.on_held(),
    };

    prior_outcomes[probe_count] = result;
    probe_count += 1;
    if (result == status_matched) {
        hooks.on_goal_matched(tag);
    }
    return result;
}

fn emitMismatchDiagnostic(tag: []const u8, captured: []const u8) void {
    writeErr("[roc-star crash probe] \"");
    writeErr(tag);
    writeErr("\" crashed with wrong message");
    if (captured.len > 0) {
        writeErr(": ");
        const shown = @min(captured.len, 256);
        writeErr(captured[0..shown]);
        if (captured.len > shown) writeErr("...");
    }
    writeErr("\n");
}

const ProbeOutcome = union(enum) {
    status: u8,
    /// The input is at fault.
    fail: []const u8,
    /// The host could not run the probe, so the input is not judged.
    host: []const u8,
    /// The probe did not end, and is not known to be slow.
    held,
};

fn leaveTimedOut() void {
    std.c._exit(exit_timed_out);
}

fn leaveHeld() void {
    std.c._exit(exit_held);
}

/// The child holds the probe to its time itself. This parent goes by the clock,
/// and only for a child that can no longer do so.
fn probeDeadline() u64 {
    return time_limit.patience(configured_timeout_ms) + 5000;
}

fn giveUp(waited_ms: u64) ProbeOutcome {
    time_limit.giveUp(waited_ms);
    return .held;
}

/// The first byte of a status file: the child reached the probe. What the
/// child has to say follows it.
const at_probe: u8 = 1;

/// A re-executed child replays the input before it reaches the probe, and the
/// probe's own limit is only for what follows. The replay takes about as long
/// as the input has taken so far. What is left of the time on the clock that the
/// supervisor gives the input bounds it.
const Deadline = struct {
    spawned: u64,
    replay_ms: u64,
    probe_ms: u64,
    reached: ?u64 = null,

    fn check(self: *Deadline, now: u64, child_at_probe: bool) enum { running, replay_over, probe_over } {
        if (self.reached == null and child_at_probe) self.reached = now;
        if (self.reached) |since| return if (now - since >= self.probe_ms) .probe_over else .running;
        return if (now - self.spawned >= self.replay_ms) .replay_over else .running;
    }
};

/// What is left of an input's time, less a margin: the supervisor stops this
/// process at the end of it, before it could say why.
fn replayBudget(input_ms: u64, used_ms: u64) u64 {
    const timeout_ms = time_limit.patience(input_ms);
    return timeout_ms -| used_ms -| @max(timeout_ms / 10, 250);
}

var replay_message: [512]u8 = undefined;

fn replayTooSlow(tag: []const u8) ProbeOutcome {
    return .{ .host = std.fmt.bufPrint(&replay_message, "crash probe \"{s}\" was not checked: the probe replays the input in a second process, and that did not reach the probe within the {d} s after which an input is given up. Give it longer with --timeout=SECONDS", .{ tag, time_limit.patience(input_timeout_ms) / std.time.ms_per_s }) catch "a crash probe was not checked: replaying the input took longer than the input's time. Give it longer with --timeout=SECONDS" };
}

fn probeTimedOut(tag: []const u8) ProbeOutcome {
    writeErr("[roc-star crash probe] \"");
    writeErr(tag);
    writeErr("\" timed out before crashing\n");
    return .{ .status = status_timed_out };
}

/// How a child ended that gave no answer. Only a fault is one of the probe's.
fn endedOtherwise(tag: []const u8, status: ?exit_cause.Status) ProbeOutcome {
    if (exit_cause.cause(status, false) != .target) return .{ .host = std.fmt.bufPrint(&replay_message, "crash probe \"{s}\" was not checked: its process ended without an answer, or something outside stopped it", .{tag}) catch "a crash probe was not checked: its process ended without an answer" };
    var buf: [256]u8 = undefined;
    writeErr(switch (status.?) {
        .exit => |code| std.fmt.bufPrint(&buf, "[roc-star crash probe] \"{s}\" died with status 0x{X}\n", .{ tag, code }),
        .signal => |signal| std.fmt.bufPrint(&buf, "[roc-star crash probe] \"{s}\" died from signal {d}\n", .{ tag, signal }),
    } catch "[roc-star crash probe] child died\n");
    return .{ .status = status_signaled };
}

fn mapExitCode(tag: []const u8, exit_code: u8, captured: []const u8) ProbeOutcome {
    return switch (exit_code) {
        exit_matched => .{ .status = status_matched },
        exit_did_not_crash => blk: {
            writeErr("[roc-star crash probe] \"");
            writeErr(tag);
            writeErr("\" did not crash\n");
            break :blk .{ .status = status_did_not_crash };
        },
        exit_mismatch => blk: {
            emitMismatchDiagnostic(tag, captured);
            break :blk .{ .status = status_wrong_message };
        },
        exit_timed_out => probeTimedOut(tag),
        exit_held => .held,
        exit_nondeterminism => .{ .fail = "crash probe child reported nondeterminism or forbidden nesting" },
        else => endedOtherwise(tag, .{ .exit = exit_code }),
    };
}

fn resetFaultSignals() void {
    var dfl: std.c.Sigaction = .{
        .handler = .{ .handler = std.c.SIG.DFL },
        .mask = undefined,
        .flags = 0,
    };
    _ = std.c.sigemptyset(&dfl.mask);
    _ = std.c.sigaction(.SEGV, &dfl, null);
    _ = std.c.sigaction(.ABRT, &dfl, null);
    _ = std.c.sigaction(.FPE, &dfl, null);
    _ = std.c.sigaction(.ILL, &dfl, null);
}

fn disableCoreDumps() void {
    if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
        const zero: std.c.rlimit = .{ .cur = 0, .max = 0 };
        _ = std.c.setrlimit(.CORE, &zero);
    }
}

fn drainNonblocking(fd: c_int, out: []u8, len: *usize) void {
    while (len.* < out.len) {
        const n = std.c.read(fd, out[len.*..].ptr, out.len - len.*);
        if (n > 0) {
            len.* += @intCast(n);
            continue;
        }
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        break;
    }
    if (len.* == out.len) {
        var discard: [256]u8 = undefined;
        while (true) {
            const n = std.c.read(fd, &discard, discard.len);
            if (n > 0) continue;
            if (n < 0 and std.posix.errno(n) == .INTR) continue;
            break;
        }
    }
}

fn runForkProbe(tag: []const u8, expected: []const u8, hooks: HostHooks) ProbeOutcome {
    var fds: [2]c_int = undefined;
    if (std.c.pipe(&fds) != 0) return .{ .host = "cannot create crash-probe status pipe" };
    _ = std.c.fcntl(fds[0], std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
    _ = std.c.fcntl(fds[1], std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));

    const pid = std.c.fork();
    if (pid < 0) {
        _ = std.c.close(fds[0]);
        _ = std.c.close(fds[1]);
        return .{ .host = "cannot fork crash-probe child" };
    }
    if (pid == 0) {
        hooks.detach_for_child();
        _ = std.c.close(fds[0]);
        const devnull = std.c.open("/dev/null", .{ .ACCMODE = .WRONLY });
        if (devnull >= 0) {
            _ = std.c.dup2(devnull, 1);
            if (devnull > 2) _ = std.c.close(devnull);
        }
        resetFaultSignals();
        disableCoreDumps();
        active_expected_len = expected.len;
        @memcpy(active_expected_buf[0..expected.len], expected);
        probe_status_fd = fds[1];
        probe_status_written = false;
        probe_depth = 1;
        in_child = true;
        time_limit.beginProbe(configured_timeout_ms, &leaveTimedOut, &leaveHeld);
        return .{ .status = status_run_here };
    }

    _ = std.c.close(fds[1]);
    defer _ = std.c.close(fds[0]);
    const nb_flags: u32 = @bitCast(std.c.O{ .NONBLOCK = true });
    _ = std.c.fcntl(fds[0], std.c.F.SETFL, nb_flags);

    var status_buf: [max_status_bytes]u8 = undefined;
    var status_len: usize = 0;
    const started = nowMs();
    var wait_status: c_int = 0;

    while (true) {
        drainNonblocking(fds[0], &status_buf, &status_len);
        const reaped = std.c.waitpid(pid, &wait_status, std.c.W.NOHANG);
        if (reaped > 0) break;
        if (reaped < 0) {
            if (std.posix.errno(reaped) == .INTR) continue;
            return endedOtherwise(tag, null);
        }
        const waited = nowMs() - started;
        if (waited >= probeDeadline()) {
            _ = std.c.kill(pid, .KILL);
            while (true) {
                const killed = std.c.waitpid(pid, &wait_status, 0);
                if (killed < 0 and std.posix.errno(killed) == .INTR) continue;
                break;
            }
            return giveUp(waited);
        }
        sleepOneMs();
    }

    drainNonblocking(fds[0], &status_buf, &status_len);
    const bits: u32 = @bitCast(wait_status);
    if (std.c.W.IFEXITED(bits)) {
        return mapExitCode(tag, @intCast(std.c.W.EXITSTATUS(bits)), status_buf[0..status_len]);
    }
    return endedOtherwise(tag, exit_cause.Status.of(bits));
}

fn tempBaseDir(buf: []u8) []const u8 {
    if (native.windows) {
        const n = native.star_temp_dir(buf.ptr, buf.len);
        if (n > 0) return buf[0..@intCast(n)];
        return ".";
    }
    if (getenv("TMPDIR")) |dir| {
        const s = std.mem.span(dir);
        if (s.len > 0) {
            if (s.len > 1 and s[s.len - 1] == '/') return s[0 .. s.len - 1];
            return s;
        }
    }
    return "/tmp";
}

/// A file that did not exist before and that only this user can open. The
/// temporary directory may be shared, and a name in it can be guessed: a file
/// or link that another user put there first is refused, never followed.
const OwnFile = struct {
    fd: c_int,
    stream: if (native.windows) *std.c.FILE else void,

    fn create(path: [*:0]const u8) ?OwnFile {
        if (native.windows) {
            const stream = native.star_fopen(path, "w+bx") orelse return null;
            return .{ .fd = native.fileno(stream), .stream = stream };
        }
        const fd = std.c.open(path, .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, @as(c_uint, 0o600));
        return if (fd < 0) null else .{ .fd = fd, .stream = {} };
    }

    fn close(self: OwnFile) void {
        if (native.windows) _ = std.c.fclose(self.stream) else _ = std.c.close(self.fd);
    }

    fn writeAll(self: OwnFile, bytes: []const u8) bool {
        var rest = bytes;
        while (rest.len > 0) {
            const n = native.write(self.fd, rest.ptr, rest.len);
            if (!native.windows and n < 0 and std.posix.errno(n) == .INTR) continue;
            if (n <= 0) return false;
            rest = rest[@intCast(n)..];
        }
        return true;
    }

    fn read(self: OwnFile, out: []u8, offset: i64) usize {
        const n = native.pread(self.fd, out.ptr, out.len, offset);
        return if (n > 0) @intCast(n) else 0;
    }
};

/// The frame that a re-executed child reads, and the file it answers in.
const Exchange = struct {
    frame_path: [1200]u8 = undefined,
    status_path: [1200]u8 = undefined,
    status: OwnFile = undefined,

    fn framePath(self: *const Exchange) [:0]const u8 {
        return std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&self.frame_path)), 0);
    }

    fn statusPath(self: *const Exchange) [:0]const u8 {
        return std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&self.status_path)), 0);
    }

    /// Create both files under new names, passing over any that is taken.
    fn open(self: *Exchange, base: []const u8, frame_bytes: []const u8) error{ PathTooLong, CannotCreate, CannotWrite }!void {
        const sep: []const u8 = if (native.windows) "\\" else "/";
        for (0..16) |_| {
            const seq = spawn_seq;
            spawn_seq += 1;
            const name = .{ base, sep, native.getpid(), seq };
            _ = std.fmt.bufPrintSentinel(&self.frame_path, "{s}{s}roc-star-probe-{d}-{d}.bin", name, 0) catch return error.PathTooLong;
            _ = std.fmt.bufPrintSentinel(&self.status_path, "{s}{s}roc-star-probe-{d}-{d}.out", name, 0) catch return error.PathTooLong;
            const frame = OwnFile.create(self.framePath().ptr) orelse continue;
            const written = frame.writeAll(frame_bytes);
            frame.close();
            if (!written) {
                _ = native.unlink(self.framePath().ptr);
                return error.CannotWrite;
            }
            self.status = OwnFile.create(self.statusPath().ptr) orelse {
                _ = native.unlink(self.framePath().ptr);
                continue;
            };
            return;
        }
        return error.CannotCreate;
    }

    fn atProbe(self: *const Exchange) bool {
        var first: [1]u8 = undefined;
        return self.status.read(&first, 0) == 1 and first[0] == at_probe;
    }

    fn said(self: *const Exchange, out: []u8) []const u8 {
        return out[0..self.status.read(out, 1)];
    }

    fn remove(self: *const Exchange) void {
        self.status.close();
        _ = native.unlink(self.statusPath().ptr);
        _ = native.unlink(self.framePath().ptr);
    }
};

fn runReexecCommand(
    tag: []const u8,
    exchange: *const Exchange,
    command_argv: []const []const u8,
) ProbeOutcome {
    var deadline: Deadline = .{ .spawned = nowMs(), .replay_ms = replayBudget(input_timeout_ms, nowMs() - input_started), .probe_ms = probeDeadline() };
    var child = std.process.spawn(io(), .{
        .argv = command_argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .inherit,
    }) catch return .{ .host = "cannot spawn crash-probe reexec child" };

    var status_buf: [max_status_bytes]u8 = undefined;
    if (native.windows) {
        defer child.kill(io());
        const job = native.star_job_limited(child.id.?, windows_job_memory_bytes, windows_job_active_processes) orelse return .{ .host = "cannot limit Windows crash-probe job" };
        defer _ = native.CloseHandle(job);
        while (true) {
            const wait = native.WaitForSingleObject(child.id.?, 10);
            switch (wait) {
                0 => {
                    var raw_code: u32 = 1;
                    const got_code = native.GetExitCodeProcess(child.id.?, &raw_code) != 0;
                    _ = child.wait(io()) catch {};
                    if (!got_code or raw_code > 255) return endedOtherwise(tag, if (got_code) .{ .exit = raw_code } else null);
                    return mapExitCode(tag, @intCast(raw_code), exchange.said(&status_buf));
                },
                258 => switch (deadline.check(nowMs(), exchange.atProbe())) {
                    .running => {},
                    .replay_over => return replayTooSlow(tag),
                    .probe_over => return giveUp(probeDeadline()),
                },
                else => return endedOtherwise(tag, null),
            }
        }
    }

    var wait_status: c_int = 0;
    while (true) {
        const reaped = std.c.waitpid(child.id.?, &wait_status, std.c.W.NOHANG);
        if (reaped > 0) {
            child.id = null;
            break;
        }
        if (reaped < 0) {
            if (std.posix.errno(reaped) == .INTR) continue;
            child.kill(io());
            return endedOtherwise(tag, null);
        }
        const late = deadline.check(nowMs(), exchange.atProbe());
        if (late != .running) {
            _ = std.c.kill(child.id.?, .KILL);
            while (true) {
                const killed = std.c.waitpid(child.id.?, &wait_status, 0);
                if (killed < 0 and std.posix.errno(killed) == .INTR) continue;
                break;
            }
            child.id = null;
            return if (late == .replay_over) replayTooSlow(tag) else giveUp(probeDeadline());
        }
        sleepOneMs();
    }

    const bits: u32 = @bitCast(wait_status);
    if (std.c.W.IFEXITED(bits)) {
        return mapExitCode(tag, @intCast(std.c.W.EXITSTATUS(bits)), exchange.said(&status_buf));
    }
    return endedOtherwise(tag, exit_cause.Status.of(bits));
}

fn runReexecProbe(tag: []const u8, expected: []const u8, hooks: HostHooks) ProbeOutcome {
    const allocator = std.heap.c_allocator;
    const frame_bytes = encodeFrame(allocator, .{
        .probe_index = @intCast(probe_count),
        .tag = tag,
        .expected = expected,
        .input = hooks.current_input(),
        .prior_outcomes = prior_outcomes[0..probe_count],
    }) catch return .{ .host = "cannot encode crash-probe frame" };
    defer allocator.free(frame_bytes);

    var tmp_buf: [1024]u8 = undefined;
    const base = tempBaseDir(&tmp_buf);
    var exchange: Exchange = .{};
    exchange.open(base, frame_bytes) catch |err| return .{ .host = switch (err) {
        error.PathTooLong => "crash-probe temp path too long",
        error.CannotCreate => "cannot create the files of a crash probe in the temporary directory",
        error.CannotWrite => "cannot write crash-probe frame file",
    } };
    defer exchange.remove();

    const self_exe = std.process.executablePathAlloc(io(), allocator) catch return .{ .host = "cannot resolve executable path for crash-probe reexec" };
    defer allocator.free(self_exe);

    var frame_arg_buf: [1240]u8 = undefined;
    const frame_arg = std.fmt.bufPrint(&frame_arg_buf, "--probe-frame={s}", .{exchange.framePath()}) catch return .{ .host = "crash-probe frame argument too long" };
    var status_arg_buf: [1240]u8 = undefined;
    const status_arg = std.fmt.bufPrint(&status_arg_buf, "--probe-status={s}", .{exchange.statusPath()}) catch return .{ .host = "crash-probe status argument too long" };

    const target_arg = hooks.target_arg();
    var argv_buf: [6][]const u8 = undefined;
    var argc_len: usize = 0;
    argv_buf[argc_len] = self_exe;
    argc_len += 1;
    if (target_arg.len > 0) {
        argv_buf[argc_len] = target_arg;
        argc_len += 1;
    }
    argv_buf[argc_len] = "__crash_probe";
    argc_len += 1;
    argv_buf[argc_len] = frame_arg;
    argc_len += 1;
    argv_buf[argc_len] = status_arg;
    argc_len += 1;

    return runReexecCommand(tag, &exchange, argv_buf[0..argc_len]);
}

/// Open the status file that the parent created for a `reexec` child.
pub fn openStatusFd(path: []const u8) !c_int {
    var path_buf: [1280]u8 = undefined;
    const path_z = std.fmt.bufPrintSentinel(&path_buf, "{s}", .{path}, 0) catch return error.InvalidFrame;
    if (native.windows) {
        const file = native.star_fopen(path_z.ptr, "r+b") orelse return error.InvalidFrame;
        return native.fileno(file);
    }
    const fd = std.c.open(path_z.ptr, .{ .ACCMODE = .WRONLY, .NOFOLLOW = true, .CLOEXEC = true });
    if (fd < 0) return error.InvalidFrame;
    return fd;
}

/// Read a binary frame file written by `runReexecProbe`.
pub fn readFrameFile(allocator: std.mem.Allocator, path: []const u8, max_frame_bytes: usize) ![]u8 {
    var path_buf: [1280]u8 = undefined;
    const path_z = std.fmt.bufPrintSentinel(&path_buf, "{s}", .{path}, 0) catch return error.InvalidFrame;
    const file = native.fopen(path_z.ptr, "rb") orelse return error.InvalidFrame;
    defer _ = std.c.fclose(file);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var chunk: [64 * 1024]u8 = undefined;
    while (true) {
        const n = std.c.fread(&chunk, 1, chunk.len, file);
        if (n == 0) break;
        if (out.items.len + n > max_frame_bytes) return error.FrameTooLarge;
        try out.appendSlice(allocator, chunk[0..n]);
    }
    return out.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------------
// Unit tests (`zig test src/crash_probe.zig -lc`)

test "parseMode and effectiveMode validate OS constraints" {
    try std.testing.expectEqual(Mode.auto, try parseMode("auto", false));
    try std.testing.expectEqual(Mode.fork, try parseMode("fork", false));
    try std.testing.expectEqual(Mode.reexec, try parseMode("reexec", true));
    try std.testing.expectError(error.ForkUnsupportedOnWindows, parseMode("fork", true));
    try std.testing.expectError(error.InvalidMode, parseMode("bogus", false));
    try std.testing.expectEqual(Mode.fork, effectiveMode(.auto, false));
    try std.testing.expectEqual(Mode.reexec, effectiveMode(.auto, true));
    try std.testing.expectEqual(Mode.reexec, effectiveMode(.reexec, false));
}

test "matchesExpected is length-prefixed and embedded-NUL safe" {
    try std.testing.expect(matchesExpected("anything", ""));
    try std.testing.expect(matchesExpected("integer overflow", "overflow"));
    try std.testing.expect(!matchesExpected("division by zero", "overflow"));
    try std.testing.expect(matchesExpected("ab\x00cd\x00ef", "b\x00c"));
    try std.testing.expect(!matchesExpected("ab\x00xd\x00ef", "b\x00c"));
}

test "RCP1 frame round-trips embedded NULs, prior outcomes, and 2 MiB input" {
    const allocator = std.testing.allocator;
    const big = try allocator.alloc(u8, 2 * 1024 * 1024);
    defer allocator.free(big);
    @memset(big, 0x5a);
    big[0] = 0x00;
    big[big.len - 1] = 0xff;
    const priors = [_]u8{ status_matched, status_did_not_crash, status_wrong_message };
    const encoded = try encodeFrame(allocator, .{
        .probe_index = 3,
        .tag = "i8_negate_lowest",
        .expected = "over\x00flow",
        .input = big,
        .prior_outcomes = &priors,
    });
    defer allocator.free(encoded);
    const decoded = try decodeFrame(encoded, 32 * 1024 * 1024);
    try std.testing.expectEqual(@as(u32, 3), decoded.probe_index);
    try std.testing.expectEqualStrings("i8_negate_lowest", decoded.tag);
    try std.testing.expectEqualSlices(u8, "over\x00flow", decoded.expected);
    try std.testing.expectEqual(big.len, decoded.input.len);
    try std.testing.expectEqualSlices(u8, &priors, decoded.prior_outcomes);
}

test "RCP1 decodeFrame rejects malformed frames" {
    const allocator = std.testing.allocator;
    const valid = try encodeFrame(allocator, .{
        .probe_index = 1,
        .tag = "ok",
        .expected = "boom",
        .input = "x",
        .prior_outcomes = &.{status_matched},
    });
    defer allocator.free(valid);
    // Bad magic
    var bad_magic = try allocator.dupe(u8, valid);
    defer allocator.free(bad_magic);
    bad_magic[0] = 'X';
    try std.testing.expectError(error.InvalidFrame, decodeFrame(bad_magic, 1024));
    // Truncated
    try std.testing.expectError(error.InvalidFrame, decodeFrame(valid[0 .. valid.len - 1], 1024));
    // Trailing byte
    const trailing = try allocator.alloc(u8, valid.len + 1);
    defer allocator.free(trailing);
    @memcpy(trailing[0..valid.len], valid);
    trailing[valid.len] = 0;
    try std.testing.expectError(error.InvalidFrame, decodeFrame(trailing, 1024));
    // Invalid prior outcome
    var bad_prior = try allocator.dupe(u8, valid);
    defer allocator.free(bad_prior);
    bad_prior[bad_prior.len - 1] = 6;
    try std.testing.expectError(error.InvalidPriorOutcome, decodeFrame(bad_prior, 1024));
    // Tag length cap
    const long_tag: [max_tag_bytes + 1]u8 = @splat('a');
    try std.testing.expectError(error.InvalidTagLength, checkTagAndExpected(&long_tag, ""));
    try std.testing.expectError(error.InvalidTagLength, checkTagAndExpected("", ""));
    // Expected length cap
    const long_expected: [max_expected_bytes + 1]u8 = @splat('e');
    try std.testing.expectError(error.ExpectedTooLong, checkTagAndExpected("t", &long_expected));
}

test "checkMeasureGuard allows only $property wrapper" {
    var eng: observation.Engine = .{};
    eng.reset(0, 0);
    try checkMeasureGuard(&eng);
    const prop = try eng.start("$property");
    try checkMeasureGuard(&eng);
    const user = try eng.start("user_scope");
    try std.testing.expectError(error.InsideUserMeasureScope, checkMeasureGuard(&eng));
    _ = try eng.finish(user);
    try checkMeasureGuard(&eng);
    _ = try eng.finish(prop);
}

var test_parent_engine: observation.Engine = .{};
var test_child_engine: observation.Engine = .{};
var test_detached = false;
var test_matched_goal: [128]u8 = undefined;
var test_matched_goal_len: usize = 0;

fn testDetach() void {
    test_child_engine = test_parent_engine;
    test_detached = true;
}

fn testTargetArg() []const u8 {
    return "";
}

fn testCurrentInput() []const u8 {
    return "abc";
}

fn testOnGoalMatched(tag: []const u8) void {
    @memcpy(test_matched_goal[0..tag.len], tag);
    test_matched_goal_len = tag.len;
}

fn testOnHeld() noreturn {
    @panic("unexpected held probe");
}

fn testOnFailInput(_: []const u8) noreturn {
    @panic("unexpected fail input");
}

test "POSIX fork probe isolates engine, ignores roc_dbg, and maps exit statuses" {
    if (native.windows) return;
    configured_mode = .fork;
    configured_timeout_ms = 500;
    configured_max_probes = default_max_probes;
    test_parent_engine.reset(42, 4096);
    _ = try test_parent_engine.start("$property");
    const hooks: HostHooks = .{
        .detach_for_child = &testDetach,
        .target_arg = &testTargetArg,
        .current_input = &testCurrentInput,
        .on_goal_matched = &testOnGoalMatched,
        .on_fail_input = &testOnFailInput,
        .on_host_error = &testOnFailInput,
        .on_held = &testOnHeld,
    };

    // 1. Matching crash with roc_dbg noise and child engine mutation leaves parent clean.
    beginInput();
    test_matched_goal_len = 0;
    const matched = enter("match_tag", "over\x00flow", true, false, &test_parent_engine, hooks);
    if (matched == status_run_here) {
        test_child_engine.alloc(9999) catch {};
        writeErr("[roc dbg] noise on stderr\n");
        childCrashed("integer over\x00flow happened");
    }
    try std.testing.expectEqual(status_matched, matched);
    try std.testing.expectEqual(@as(u64, 42), test_parent_engine.live_allocs);
    try std.testing.expectEqual(@as(u64, 4096), test_parent_engine.live_bytes);
    try std.testing.expectEqualStrings("match_tag", test_matched_goal[0..test_matched_goal_len]);

    // 2. DidNotCrash -> 2
    const did_not = enter("no_crash", "boom", true, false, &test_parent_engine, hooks);
    if (did_not == status_run_here) {
        childDidNotCrash();
    }
    try std.testing.expectEqual(status_did_not_crash, did_not);

    // 3. Expect failed -> 3 (never satisfies crash contract)
    const exp_fail = enter("expect_tag", "assertion", true, false, &test_parent_engine, hooks);
    if (exp_fail == status_run_here) {
        childExpectFailed("assertion failed");
    }
    try std.testing.expectEqual(status_wrong_message, exp_fail);

    // 4. Signal -> 5
    const signaled = enter("sig_tag", "", true, false, &test_parent_engine, hooks);
    if (signaled == status_run_here) {
        _ = std.c.kill(std.c.getpid(), .ABRT);
        std.c._exit(0);
    }
    try std.testing.expectEqual(status_signaled, signaled);

    // 5. Timeout -> 4
    configured_timeout_ms = 50;
    const timed = enter("slow_tag", "", true, false, &test_parent_engine, hooks);
    if (timed == status_run_here) {
        while (true) std.atomic.spinLoopHint();
    }
    try std.testing.expectEqual(status_timed_out, timed);

    // 6. Explore mode skips without spawning or marking goals.
    configured_timeout_ms = 500;
    test_matched_goal_len = 0;
    const skipped = enter("skip_tag", "boom", false, false, &test_parent_engine, hooks);
    try std.testing.expectEqual(status_skipped_in_explore, skipped);
    try std.testing.expectEqual(@as(usize, 0), test_matched_goal_len);
}

test "shouldRejectRequireCommand blocks single-dash, double-dash, explore, and run" {
    try std.testing.expect(shouldRejectRequireCommand("explore", false));
    try std.testing.expect(shouldRejectRequireCommand("run", false));
    try std.testing.expect(shouldRejectRequireCommand("-runs=10", false));
    try std.testing.expect(shouldRejectRequireCommand("--runs=10", false));
    try std.testing.expect(shouldRejectRequireCommand("__quality-explore", false));
    try std.testing.expect(!shouldRejectRequireCommand("__quality-explore", true));
    try std.testing.expect(!shouldRejectRequireCommand("--help", false));
    try std.testing.expect(!shouldRejectRequireCommand("-h", false));
    try std.testing.expect(!shouldRejectRequireCommand("check", false));
    try std.testing.expect(!shouldRejectRequireCommand("replay", false));
    try std.testing.expect(!shouldRejectRequireCommand("suite", false));
}

fn openTestExchange(exchange: *Exchange) !void {
    var tmp_buf: [1024]u8 = undefined;
    try exchange.open(tempBaseDir(&tmp_buf), "RCP1");
}

fn expectRemoved(exchange: *const Exchange) !void {
    try std.testing.expect(native.fopen(exchange.framePath().ptr, "rb") == null);
    try std.testing.expect(native.fopen(exchange.statusPath().ptr, "rb") == null);
}

test "runReexecCommand reports a spawn failure as the host's and exit 89 as the input's" {
    if (native.windows) return;
    beginInput();
    var exchange: Exchange = .{};
    try openTestExchange(&exchange);
    const spawn_fail = runReexecCommand("spawn_fail", &exchange, &.{"/nonexistent/roc-star-probe-missing-bin"});
    try std.testing.expect(spawn_fail == .host);

    configured_timeout_ms = 2000;
    const exit89 = runReexecCommand("exit_89", &exchange, &.{ "/bin/sh", "-c", "exit 89" });
    try std.testing.expect(exit89 == .fail);
    try std.testing.expectEqualStrings("crash probe child reported nondeterminism or forbidden nesting", exit89.fail);
    exchange.remove();
    try expectRemoved(&exchange);
}

test "the probe's clock starts when a re-executed child reaches the probe" {
    if (native.windows) return;
    defer configured_timeout_ms = default_timeout_ms;
    defer input_timeout_ms = default_input_timeout_ms;
    configured_timeout_ms = 200;
    beginInput();
    // The replay takes longer than the probe may, and the probe then crashes.
    var slow_replay: Exchange = .{};
    try openTestExchange(&slow_replay);
    defer slow_replay.remove();
    const matched = runReexecCommand("late", &slow_replay, &.{ "/bin/sh", "-c", "sleep 0.6; printf '\\001boom' > \"$0\"; exit 86", slow_replay.statusPath() });
    try std.testing.expectEqual(status_matched, matched.status);
    var said: [16]u8 = undefined;
    try std.testing.expectEqualStrings("boom", slow_replay.said(&said));

    // The replay does not finish: nothing is known about the probe.
    beginInput();
    input_started -|= time_limit.patience(input_timeout_ms);
    var no_probe: Exchange = .{};
    try openTestExchange(&no_probe);
    defer no_probe.remove();
    const unjudged = runReexecCommand("never", &no_probe, &.{ "/bin/sh", "-c", "exec sleep 5" });
    try std.testing.expect(std.mem.indexOf(u8, unjudged.host, "\"never\" was not checked") != null);
}

test "Deadline gives the replay and the probe a limit each" {
    var deadline: Deadline = .{ .spawned = 100, .replay_ms = 9000, .probe_ms = 2000 };
    try std.testing.expect(deadline.check(6000, false) == .running);
    try std.testing.expect(deadline.check(6001, true) == .running);
    try std.testing.expect(deadline.check(8000, true) == .running);
    try std.testing.expect(deadline.check(8001, true) == .probe_over);
    var stuck: Deadline = .{ .spawned = 100, .replay_ms = 9000, .probe_ms = 2000 };
    try std.testing.expect(stuck.check(9099, false) == .running);
    try std.testing.expect(stuck.check(9100, false) == .replay_over);

    try std.testing.expectEqual(@as(u64, 86_000), replayBudget(10_000, 4000));
    try std.testing.expectEqual(@as(u64, 0), replayBudget(10_000, 95_000));
    try std.testing.expectEqual(@as(u64, 9000), replayBudget(1000, 0));
}

test "a crash probe times out only when its child says that it used its time" {
    try std.testing.expectEqual(ProbeOutcome{ .status = status_timed_out }, mapExitCode("slow", exit_timed_out, ""));
    try std.testing.expectEqual(ProbeOutcome.held, mapExitCode("blocked", exit_held, ""));
    // A child that was killed says nothing about the probe.
    try std.testing.expect(mapExitCode("killed", 1, "") == .host);
    if (!native.windows) try std.testing.expect(endedOtherwise("killed", .{ .signal = @backingInt(std.c.SIG.KILL) }) == .host);
    try std.testing.expectEqual(ProbeOutcome{ .status = status_signaled }, endedOtherwise("fault", .{ .signal = @backingInt(std.c.SIG.SEGV) }));
    // The clock alone never says so.
    try std.testing.expect(probeDeadline() > time_limit.patience(configured_timeout_ms));
    try std.testing.expectEqual(ProbeOutcome.held, giveUp(probeDeadline()));
}

test "probe files are new ones, never a file or link that was there" {
    beginInput();
    var tmp_buf: [1024]u8 = undefined;
    const base = tempBaseDir(&tmp_buf);
    const sep: []const u8 = if (native.windows) "\\" else "/";
    var planted_buf: [1200]u8 = undefined;
    // The name that the next probe would use.
    const planted = try std.fmt.bufPrintSentinel(&planted_buf, "{s}{s}roc-star-probe-{d}-{d}.out", .{ base, sep, native.getpid(), spawn_seq }, 0);
    const file = OwnFile.create(planted.ptr) orelse return error.CannotPlant;
    try std.testing.expect(file.writeAll("keep"));
    file.close();
    defer _ = native.unlink(planted.ptr);

    var exchange: Exchange = .{};
    try exchange.open(base, "RCP1");
    try std.testing.expect(!std.mem.eql(u8, planted, exchange.statusPath()));
    exchange.remove();
    try expectRemoved(&exchange);
    const left = native.fopen(planted.ptr, "rb") orelse return error.PlantedFileRemoved;
    defer _ = std.c.fclose(left);
    var bytes: [8]u8 = undefined;
    try std.testing.expectEqualStrings("keep", bytes[0..std.c.fread(&bytes, 1, bytes.len, left)]);
}
